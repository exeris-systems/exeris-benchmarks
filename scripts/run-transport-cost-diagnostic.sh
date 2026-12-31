#!/usr/bin/env bash
# run-transport-cost-diagnostic.sh — TCP segments and system calls per request at a fixed rate.
#
# Runs in the guest of topology single-guest-loopback (for three guests see --db-host below):
#   sudo -v && JDK25_HOME=/opt/jdk25 taskset -c 12-19 scripts/run-transport-cost-diagnostic.sh \
#     --diagnostic-mode transport-cost --rate 20000
#
# DIAGNOSTIC ONLY. It observes Exeris 0.13.2 and quarkus-benchmark-app-tuned one after the other,
# under a profile that refuses cross-runtime comparison. --diagnostic-mode is therefore mandatory,
# no result.json is written, claim-status.json says non_eligible, and the output goes to
# results/diagnostic/, which no comparative tool reads.
#
# Each trial restarts PostgreSQL and the server, then drives the light contract's request with wrk2:
#   warm-up (its own wrk2 process) | 12 s settling | segment and CPU window | system-call window
# Errors of the warm-up, on a cold server, are recorded; one error after it fails the trial.
# Tracing is on only in the last one, so it does not enter the CPU figures. The order of servers is
# reversed on every second round.
#
# With --db-host and --driver-host (SSH names with key login) PostgreSQL and wrk2 run in guests of
# their own, topology single-host-vm-bridge. The script then runs in the target's guest, CPU sets are
# those of each guest, and during a window the only SSH connection in use is the idle one of wrk2.
#
# Options: --rate N (20000)  --rounds N (2)  --warmup S (60)  --window S (30)  --syscall-window S (20)
#          --sut-cpus (0-3)  --db-cpus (4-11)  --driver-cpus (12-19)  --output DIR
#          --db-host NAME  --driver-host NAME  (then --db-cpus and --driver-cpus default to 0-7)
#          --samples N   one Exeris process, N samples 30 s apart under one uninterrupted load, in place of
#                        the rounds: 18 s of CPU time without tracing, then 9 s of system calls (series.csv)
#          --reconnect 1  with --samples N: N windows of --window and --syscall-window seconds, each under a
#                        wrk2 process of its own, so with new connections to the same Exeris process
#          --capture S   with --reconnect: after the system-call window of each sample, S seconds of the
#                        arrival times of request packets at the server port (tcpdump, headers only); kept
#                        as histograms in arrivals.json, the packet list is deleted
#          --threads N --connections N  for wrk2, in place of the contract's; recorded in trial.json
#          --profile S   without --samples: after the window, S seconds of CPU profile of user code alone,
#                        <trial>/user.collapsed (ASYNC_PROFILER = its directory); compare with cpu-profile.py
#          --jfr 1       with --samples: JIT compilations and deoptimisations from the start (jit.jfr)
#          --jfr-off FILE  with --jfr: event names, one a line, to switch off. A server's own events are on
#                        by default in any recording; jfr-summary.txt lists what was recorded, and the run
#                        fails when an event it did not ask for was recorded more than once a second
#          --futex-above X --tries N  with --samples: go on only with a process whose first sample shows more
#                        than X futex calls per request; otherwise start another, at most N
#          --servers LIST  in place of "exeris-0.13.2 quarkus-tuned"; one round runs the list once, every
#                        second round in reverse. exeris-0.11.0 and exeris-0.12.0 are known too.
#          --pin-threads FILE  Exeris only: after the warm-up, pin threads. Lines "<name>#<n> <guest CPUs>",
#                        n in order of thread id among threads of that name, as in thread-placement.json
#
# Every trial also records each thread's context switches, migrations and allowed CPUs, read from /proc at
# both ends of the CPU window (thread-counters.json), and the CPU each thread was last on, read every
# second (thread-placement.json; the physical cores come from guest_cpu_to_host_cpu in the host facts).
set -euo pipefail
export LC_ALL=C
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO_ROOT="$PWD"
source tools/bench/lib/hardware-profile-policy.sh
source tools/bench/lib/target-arm.sh
source tools/bench/lib/thread-counters.sh
die() { echo "ERROR: $*" >&2; exit 1; }

PROFILE=lab-pve-vm-amd64 TOPOLOGY=single-guest-loopback CONTRACT=fixed_contract_lab_loopback_h1_single_read_v1
MODE="" RATE=20000 ROUNDS=2 WARMUP=60 WINDOW=30 SYSCALL_WINDOW=20 SUT="" DB="" DRIVER="" OUT="" DB_HOST="" DRIVER_HOST="" SAMPLES=0 SERVERS="exeris-0.13.2 quarkus-tuned" PIN="" RECONNECT=0 JFR=0 JFR_OFF="" CPU_PROFILE=0 FUTEX_ABOVE="" TRIES=1 CAPTURE=0 THREADS_OPT="" CONNECTIONS_OPT=""
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "$1 needs a value"
  case "$1" in
    --diagnostic-mode) MODE="$2" ;; --rate) RATE="$2" ;; --rounds) ROUNDS="$2" ;;
    --warmup) WARMUP="$2" ;; --window) WINDOW="$2" ;; --syscall-window) SYSCALL_WINDOW="$2" ;;
    --sut-cpus) SUT="$2" ;; --db-cpus) DB="$2" ;; --driver-cpus) DRIVER="$2" ;; --output) OUT="$2" ;;
    --servers) SERVERS="$2" ;; --pin-threads) PIN="$2" ;; --reconnect) RECONNECT="$2" ;; --jfr) JFR="$2" ;; --jfr-off) JFR_OFF="$2" ;; --profile) CPU_PROFILE="$2" ;;
    --capture) CAPTURE="$2" ;; --threads) THREADS_OPT="$2" ;; --connections) CONNECTIONS_OPT="$2" ;; --futex-above) FUTEX_ABOVE="$2" ;; --tries) TRIES="$2" ;; --samples) SAMPLES="$2" ;; --db-host) DB_HOST="$2" ;; --driver-host) DRIVER_HOST="$2" ;;
    *) die "unknown option $1" ;;
  esac
  shift 2
done
assert_cross_runtime_diagnostic_allowed_for_profile "$PROFILE" "$MODE" || exit 1
OUT="${OUT:-results/diagnostic/transport-cost/$(date -u +%Y%m%d-%H%M%S)-r${RATE}}"
[[ "$(realpath -m "$OUT")" == "$REPO_ROOT/results/diagnostic/"* ]] || die "the output belongs under results/diagnostic/"
[[ ! -e "$OUT" ]] || die "$OUT exists"

[[ -n "$DB_HOST" && -n "$DRIVER_HOST" || -z "$DB_HOST$DRIVER_HOST" ]] || die "give both --db-host and --driver-host, or neither"
SSH=(ssh -o BatchMode=yes -o ControlMaster=auto -o "ControlPath=/tmp/exeris-transport-cost-%C" -o ControlPersist=10m)
on() { local host="$1"; shift; if [[ -n "$host" ]]; then "${SSH[@]}" -n "$host" "$(printf '%q ' "$@")"; else "$@"; fi; }
DB_ADDRESS=localhost TARGET_ADDRESS=127.0.0.1
if [[ -n "$DB_HOST" ]]; then
  TOPOLOGY=single-host-vm-bridge CONTRACT=fixed_contract_lab_pve_h1_single_read_v1
  DB_ADDRESS="$(ssh -G "$DB_HOST" | sed -n 's/^hostname //p')"
  DB_ADDRESS="$(getent ahostsv4 "$DB_ADDRESS" | awk '{ print $1; exit }')"
  TARGET_ADDRESS="$(ip -4 route get "$DB_ADDRESS" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  [[ -n "$DB_ADDRESS" && -n "$TARGET_ADDRESS" ]] || die "no IPv4 address for $DB_HOST"
fi
SUT="${SUT:-0-3}" DB="${DB:-$([[ -n "$DB_HOST" ]] && echo 0-7 || echo 4-11)}"
DRIVER="${DRIVER:-$([[ -n "$DB_HOST" ]] && echo 0-7 || echo 12-19)}"

for tool in perf ss psql jq curl python3 taskset; do command -v "$tool" >/dev/null || die "$tool is missing"; done
WRK2="$(on "$DRIVER_HOST" bash -c 'command -v wrk2')" || die "wrk2 is missing"
sudo -n true 2>/dev/null || die "sudo asks for a password"
[[ -x "${JDK25_HOME:-}/bin/java" ]] || die "JDK25_HOME names no JDK"
[[ "$("$JDK25_HOME/bin/java" -version 2>&1)" == *'"25'* ]] || die "JDK25_HOME is not a JDK 25"
export JDK25_HOME JAVA_HOME="$JDK25_HOME"
contract() { jq -r --arg c "$CONTRACT" ".fixed_contracts[\$c].$1" scenarios/entity-read-by-id/scenario.json; }
ENDPOINT="$(contract endpoint)"; URL_PATH="${ENDPOINT#GET }"
THREADS="$(contract threads)" CONNECTIONS="$(contract connections)"
[[ "$CAPTURE" =~ ^[0-9]+$ && "${THREADS_OPT:-1}" =~ ^[1-9][0-9]*$ && "${CONNECTIONS_OPT:-1}" =~ ^[1-9][0-9]*$ ]] \
  || die "--capture, --threads and --connections take whole numbers"
THREADS="${THREADS_OPT:-$THREADS}" CONNECTIONS="${CONNECTIONS_OPT:-$CONNECTIONS}"

declare -A PORT=([exeris-0.11.0]=9023 [exeris-0.12.0]=9029 [exeris-0.13.2]=9030 [quarkus-tuned]=9003)
declare -A ENV_FILE=([exeris-0.11.0]=runtime/drivers/env/exeris-k0110-j25.env [exeris-0.12.0]=runtime/drivers/env/exeris-k0120-j25.env
  [exeris-0.13.2]=runtime/drivers/env/exeris-k0132-j25.env [quarkus-tuned]=runtime/drivers/env/quarkus-tuned.env)
declare -A JAR=([exeris-0.11.0]=targets/_staging/exeris-community-app-k0.11.0-r25.jar
  [exeris-0.12.0]=targets/_staging/exeris-community-app-k0.12.0-r25.jar [exeris-0.13.2]=targets/_staging/exeris-community-app-k0.13.2-r25.jar
  [quarkus-tuned]=targets/quarkus-benchmark-app-tuned/target/quarkus-benchmark-app-tuned-1.0.0-SNAPSHOT-runner.jar)
read -r -a SERVER_LIST <<< "$SERVERS"
(( ${#SERVER_LIST[@]} )) || die "--servers is empty"
(( SAMPLES == 0 )) || SERVER_LIST=(exeris-0.13.2)
for s in "${SERVER_LIST[@]}"; do
  [[ -n "${JAR[$s]:-}" ]] || die "unknown server $s"
  [[ -f "${JAR[$s]}" ]] || die "missing jar ${JAR[$s]}"
  [[ -z "$PIN" || "$s" == exeris-* ]] || die "--pin-threads is for Exeris"
done
(( SAMPLES > 0 )) || [[ "$RECONNECT$JFR$FUTEX_ABOVE" == 00 ]] || die "--reconnect, --jfr and --futex-above need --samples"
(( CAPTURE == 0 )) || { (( RECONNECT )) && command -v tcpdump >/dev/null; } || die "--capture needs --reconnect 1 and tcpdump"
if [[ "$CPU_PROFILE" != 0 ]]; then
  [[ "$CPU_PROFILE" =~ ^[0-9]+$ && "$SAMPLES" == 0 ]] || die "--profile takes whole seconds and excludes --samples"
  [[ -x "${ASYNC_PROFILER:-}/bin/asprof" ]] || die "--profile needs ASYNC_PROFILER, the directory of async-profiler"
  (( $(cat /proc/sys/kernel/perf_event_paranoid) <= 2 )) || die "--profile needs kernel.perf_event_paranoid of 2 or less"
fi
[[ -z "$PIN" || -r "$PIN" ]] || die "cannot read $PIN"
[[ -z "$JFR_OFF" || ( "$JFR" == 1 && -r "$JFR_OFF" ) ]] || die "--jfr-off needs --jfr 1 and a readable file"

EVENTS="$(bench_syscall_events)"

PID="" DRIVER_PID="" WATCH_PID=""
stop_trial() {
  [[ -z "$WATCH_PID" ]] || { kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; }
  WATCH_PID=""
  [[ -z "$DRIVER_PID" ]] || { kill "$DRIVER_PID" 2>/dev/null || true; wait "$DRIVER_PID" 2>/dev/null || true; }
  [[ -z "$DRIVER_HOST" ]] || on "$DRIVER_HOST" pkill -x wrk2 || true
  [[ -z "$PID" ]] || bench_arm_stop "$PID"
  PID="" DRIVER_PID=""
}
trap 'stop_trial; on "$DB_HOST" sudo -n systemctl stop postgresql@16-main' EXIT

watch_threads() {  # <dir>: one read of /proc a second until stopped
  while [[ -d "/proc/$PID" ]]; do
    { echo "at ${EPOCHREALTIME//[!0-9]/}"; cat "/proc/$PID"/task/*/stat; } 2>/dev/null || true
    sleep 1
  done > "$1/threads-watch"
}

pin_threads() {  # <dir>
  local want cpus tid
  while read -r want cpus; do
    [[ -n "$want" ]] || continue
    tid="$(for t in /proc/"$PID"/task/*; do printf '%s %s\n' "${t##*/}" "$(cat "$t/comm")"; done | sort -n \
      | awk -v name="${want%#*}" -v n="${want##*#}" '{ id = $1; sub(/^[0-9]+ /, "") } $0 == name && ++k == n { print id }')"
    [[ -n "$tid" ]] || die "no thread $want"
    taskset -pc "$cpus" "$tid" >> "$1/pinned.log" || die "cannot pin $want"
  done < "$PIN"
  cp "$PIN" "$1/pinned.conf"
}

snapshot() {  # <dir> <start|end>
  [[ "$2" == end ]] || python3 tools/bench/lib/thread-counters.py selectors "$PID" "$port" > "$1/selectors.json" || true
  [[ "$2" == end ]] || bench_thread_counters "$PID" "$1/thread-counters-start"
  { echo "at ${EPOCHREALTIME//[!0-9]/}"; ss -tinHO state established "sport = :$port" | sed 's/^/ESTAB /'; } > "$1/http-$2.ss"
  cat "/proc/$PID/stat" > "$1/stat-$2"
  grep '^cpu[0-9]' /proc/stat > "$1/cpus-$2"; cat "/proc/$PID"/task/*/stat > "$1/threads-$2" 2>/dev/null || true
  { echo "at ${EPOCHREALTIME//[!0-9]/}"; ss -tinHO state established "dport = :5432" | sed 's/^/ESTAB /'; } > "$1/db-$2.ss"
  [[ "$2" == start ]] || bench_thread_counters "$PID" "$1/thread-counters-end"
}

sample_dir() {  # <trial dir> <number>: creates it and prints it
  local one; one="$1/samples/$(printf '%03d' "$2")"; mkdir -p "$one"
  jq --argjson i "$2" '. + {sample: $i}' "$1/trial.json" > "$one/trial.json"
  echo "$one"
}

finish_series() {  # <trial dir> <request bytes>
  local one
  if [[ "$JFR" == 1 ]]; then
    "$JDK25_HOME/bin/jcmd" "$PID" JFR.stop name=jit "filename=$(realpath "$1")/jit.jfr" > "$1/jfr-stop.log" || die "no JFR recording"
    "$JDK25_HOME/bin/jfr" summary "$1/jit.jfr" > "$1/jfr-summary.txt"
    awk -v s="$SECONDS" '$1 ~ /\./ && $1 !~ /^jdk\.(Compilation|Deoptimization|Metadata|Checkpoint)$/ && $2 > s { print; bad = 1 } END { exit bad }' \
      "$1/jfr-summary.txt" || die "the recording holds events that were not asked for (above): name them in --jfr-off"
  fi
  stop_trial
  for one in "$1"/samples/*; do
    python3 tools/bench/lib/transport-cost.py trial "$one" "$2" "$RATE" "$(getconf CLK_TCK)"
  done
  python3 tools/bench/lib/transport-cost.py series "$1"
  [[ -z "$CORES" || ! -f "$1/threads-watch" ]] || python3 tools/bench/lib/thread-counters.py placement "$1" "$CORES"
}

trial() {  # <server> <number>
  local server="$1" port="${PORT[$1]}" dir="$OUT/$2-$1" pid_file="/tmp/exeris-transport-cost.pid" url body
  mkdir -p "$dir"
  echo "== trial $2: $server"
  on "$DB_HOST" sudo -n systemctl set-property --runtime postgresql@16-main "AllowedCPUs=$DB"
  on "$DB_HOST" cat /etc/postgresql/16/main/conf.d/exeris-benchmark.conf | cmp -s - runtime/db/native/entity-read-by-id.conf \
    || die "the installed PostgreSQL settings differ from the repository's; run runtime/db/native/provision.sh"
  on "$DB_HOST" sudo -n systemctl restart postgresql@16-main
  for _ in {1..30}; do pg_isready -q -h "$DB_ADDRESS" && break; sleep 1; done
  PGPASSWORD=benchmark PGHOST="$DB_ADDRESS" bash runtime/db/seed/seed-apply.sh > "$dir/seed.log" 2>&1 || die "seed, see $dir/seed.log"
  PGPASSWORD=benchmark PGHOST="$DB_ADDRESS" bash scenarios/entity-read-by-id/seed/verify-seed.sh >> "$dir/seed.log" 2>&1 || die "seed check, see $dir/seed.log"
  (
    export EXERIS_DB_JDBC_URL="jdbc:postgresql://${DB_ADDRESS}:5432/benchmark_db?preferQueryMode=extended&prepareThreshold=1&defaultRowFetchSize=0&adaptiveFetch=false"
    export EXERIS_DB_USERNAME=benchmark EXERIS_DB_PASSWORD=benchmark EXERIS_DB_POOL_MIN_SIZE=16 EXERIS_DB_POOL_MAX_SIZE=256
    export SERVER_CPU_AFFINITY="$SUT"
    # Exeris listens on localhost unless told otherwise.
    [[ -z "$DRIVER_HOST" ]] || export EXERIS_HTTP_BIND_HOST="$TARGET_ADDRESS"
    # The start command redirects the server's own output; the pid file is the script's.
    source "${ENV_FILE[$server]}"
    EXTERNAL_PID_FILE="$pid_file"; rm -f "$pid_file"
    [[ -z "$(ss -ltnH "sport = :$port")" ]] || die "port $port has a listener"
    eval "$EXTERNAL_START_CMD"
  )
  PID="$(cat "$pid_file")"; rm -f "$pid_file"
  url="http://${TARGET_ADDRESS}:${port}${URL_PATH}"
  for _ in {1..60}; do body="$(curl -fsS "$url" 2>/dev/null)" && break; sleep 1; done
  [[ -n "${body:-}" ]] || die "$server does not answer $url"
  [[ "$(taskset -cp "$PID")" == *": $SUT" ]] || die "$server is not on CPUs $SUT"
  jq -n --arg server "$server" --argjson trial "$2" --arg endpoint "$ENDPOINT" --arg topology "$TOPOLOGY" \
    --arg profile "$PROFILE" --arg contract "$CONTRACT" --arg body "$(sha256sum <<<"$body" | cut -d' ' -f1)" \
    --arg jar "$(sha256sum "${JAR[$server]}" | cut -d' ' -f1)" --arg sut "$SUT" --arg db "$DB" --arg driver "$DRIVER" \
    --arg cmdline "$(tr '\0' ' ' < "/proc/$PID/cmdline")" --argjson threads "$THREADS" --argjson connections "$CONNECTIONS" \
    '{server: $server, trial: $trial, endpoint: $endpoint, hardware_profile: $profile, topology: $topology,
      workload_contract: $contract, driver_threads: $threads, client_connections_requested: $connections, guest_cpus: {sut: $sut, db: $db, loadgen: $driver},
      body_sha256: $body, jar_sha256: $jar, command_line: $cmdline}' > "$dir/trial.json"

  drive() { on "$DRIVER_HOST" taskset -c "$DRIVER" "$WRK2" -t "$THREADS" -c "$CONNECTIONS" -R "$RATE" -d "$1s" "$url"; }
  if [[ "$JFR" == 1 ]]; then
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><configuration version="2.0">' \
      '<event name="jdk.Compilation"><setting name="enabled">true</setting><setting name="threshold">0 ms</setting></event>' \
      '<event name="jdk.Deoptimization"><setting name="enabled">true</setting><setting name="stackTrace">true</setting></event>' \
      $([[ -z "$JFR_OFF" ]] || sed -E '/^[[:alnum:]_.$]+$/!d; s|.*|<event name="&"><setting name="enabled">false</setting></event>|' "$JFR_OFF") \
      '</configuration>' > "$dir/jit.jfc"
    "$JDK25_HOME/bin/jcmd" "$PID" JFR.start name=jit "settings=$(realpath "$dir")/jit.jfc" > "$dir/jfr-start.log" || die "JFR did not start"
  fi
  drive "$WARMUP" > "$dir/wrk2-warmup.log" 2>&1 || die "wrk2 failed, see $dir/wrk2-warmup.log"
  jq --arg errors "$(grep -E 'Socket errors|Non-2xx' "$dir/wrk2-warmup.log" | xargs || true)" '. + {warmup_errors: $errors}' \
    "$dir/trial.json" > "$dir/.trial" && mv "$dir/.trial" "$dir/trial.json"
  [[ -z "$PIN" ]] || pin_threads "$dir"
  # wrk2 calibrates for its first 10 s.
  local load=$((12 + WINDOW + SYSCALL_WINDOW + 5 + (CPU_PROFILE > 0 ? CPU_PROFILE + 10 : 0) + (CAPTURE > 0 ? CAPTURE + 3 : 0))) request_bytes i at one
  # wrk2 sends the request line, the Host header with the port, and nothing else.
  request_bytes="$(printf 'GET %s HTTP/1.1\r\nHost: %s:%s\r\n\r\n' "$URL_PATH" "$TARGET_ADDRESS" "$port" | wc -c)"
  if (( RECONNECT )); then
    for ((i = 1; i <= SAMPLES; i++)); do
      one="$(sample_dir "$dir" "$i")"
      drive "$load" > "$one/wrk2.log" 2>&1 &
      DRIVER_PID=$!
      sleep 12
      snapshot "$one" start; sleep "$WINDOW"; snapshot "$one" end
      rm -f "$one/db-start.ss" "$one/db-end.ss"
      bench_count_syscalls "$PID" "$one" "$SYSCALL_WINDOW" "$EVENTS"
      if (( CAPTURE > 0 )); then
        # Packets towards the server port that carry data: one a request on this contract.
        sudo -n timeout "$CAPTURE" tcpdump -i any -n -tt -q -s 96 -B 32768 \
          "tcp dst port $port and dst host $TARGET_ADDRESS and tcp[tcpflags] & tcp-push != 0" > "$one/arrivals.txt" 2> "$one/tcpdump.log" || true
        python3 tools/bench/lib/arrivals.py "$one/arrivals.txt" "$one/tcpdump.log" "$RATE" > "$one/arrivals.json" || die "no arrivals, see $one/tcpdump.log"
        rm -f "$one/arrivals.txt"
      fi
      wait "$DRIVER_PID" || die "wrk2 failed, see $one/wrk2.log"
      DRIVER_PID=""
      ! grep -E "Socket errors|Non-2xx" "$one/wrk2.log" || die "the load driver saw errors"
      sleep 5
    done
    finish_series "$dir" "$request_bytes"
    return
  fi
  (( SAMPLES == 0 )) || load=$((12 + 30 * SAMPLES + 5))
  drive "$load" > "$dir/wrk2.log" 2>&1 &
  DRIVER_PID=$!
  sleep 12
  if (( SAMPLES > 0 )); then
    watch_threads "$dir" & WATCH_PID=$!
    at=$SECONDS
    for ((i = 1; i <= SAMPLES; i++)); do
      one="$(sample_dir "$dir" "$i")"
      snapshot "$one" start; sleep 18; snapshot "$one" end
      # The pool closes and opens connections over a long run, so segments to PostgreSQL are left out.
      rm -f "$one/db-start.ss" "$one/db-end.ss"
      bench_count_syscalls "$PID" "$one" 9 "$EVENTS"
      if [[ "$i" == 1 && -n "$FUTEX_ABOVE" ]]; then
        python3 tools/bench/lib/transport-cost.py trial "$one" "$request_bytes" "$RATE" "$(getconf CLK_TCK)"
        if jq -e --argjson x "$FUTEX_ABOVE" '.syscalls_per_request.by_name.futex <= $x' "$one/diagnostic.json" >/dev/null; then
          echo "futex/request $(jq '.syscalls_per_request.by_name.futex' "$one/diagnostic.json"): not above $FUTEX_ABOVE, next process"
          stop_trial
          UNWANTED=1
          return 0
        fi
      fi
      at=$((at + 30)); (( at <= SECONDS )) || sleep $((at - SECONDS))
    done
    wait "$DRIVER_PID" || die "wrk2 failed, see $dir/wrk2.log"
    DRIVER_PID=""
    ! grep -E "Socket errors|Non-2xx" "$dir/wrk2.log" || die "the load driver saw errors"
    finish_series "$dir" "$request_bytes"
    return
  fi
  watch_threads "$dir" & WATCH_PID=$!
  snapshot "$dir" start; sleep "$WINDOW"; snapshot "$dir" end
  kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; WATCH_PID=""
  # A sample every ms of CPU time spent outside the kernel; the thread's name is the first frame.
  [[ "$CPU_PROFILE" == 0 ]] || "$ASYNC_PROFILER/bin/asprof" -e cpu-clock --all-user -i 1ms -t -d "$CPU_PROFILE" -o collapsed \
    -f "$(realpath "$dir")/user.collapsed" "$PID" > "$dir/asprof.log" 2>&1 || die "no CPU profile, see $dir/asprof.log"
  bench_count_syscalls "$PID" "$dir" "$SYSCALL_WINDOW" "$EVENTS"
  wait "$DRIVER_PID" || die "wrk2 failed, see $dir/wrk2.log"
  DRIVER_PID=""
  ! grep -E "Socket errors|Non-2xx" "$dir/wrk2.log" || die "the load driver saw errors"
  jq -n --argjson from "$(sed -n '1s/at //p' "$dir/http-start.ss")" --argjson to "${EPOCHREALTIME//[!0-9]/}" \
    '{host_window_us: [$from, $to]}' > "$dir/guest-window.json"
  python3 tools/bench/lib/transport-cost.py trial "$dir" "$request_bytes" "$RATE" "$(getconf CLK_TCK)"
  [[ -z "$CORES" ]] || python3 tools/bench/lib/thread-counters.py placement "$dir" "$CORES"
  stop_trial
}

[[ -r "${BENCH_HOST_FACTS_FILE:-}" ]] || die "BENCH_HOST_FACTS_FILE names no host-facts file (runtime/env/lab-pve-vm-amd64.loopback.host-facts.example.json)"
# guest CPU = physical core of the host; the SMT sibling of host core n is CPU n + cores
CORES="$(jq -r '(.hypervisor_host.cores // 0) as $n | [.guests[] | select(.role == "all" or .role == "sut")][0].guest_cpu_to_host_cpu // {}
  | to_entries | map("\(.key)=\(if $n > 0 then .value % $n else .value end)") | join(",")' "$BENCH_HOST_FACTS_FILE")"
mkdir -p "$OUT"
lscpu -e=CPU,CORE,SOCKET,CACHE > "$OUT/guest-cpus.txt" || true
scripts/capture-env.sh --profile "$PROFILE" --topology "$TOPOLOGY" > "$OUT/env.json"
jq -n '{claim_status: "non_eligible", reason: "diagnostic_only", final_reason: "diagnostic_only",
  rejection_codes: ["DIAGNOSTIC_ONLY"]}' > "$OUT/claim-status.json"
jq -n --arg commit "$(git rev-parse HEAD)" --arg dirty "$(git status --porcelain --untracked-files=no | wc -l)" \
  --arg kernel "$(uname -r)" --arg jdk "$("$JDK25_HOME/bin/java" -version 2>&1 | sed -n 2p)" \
  --arg wrk2 "$(on "$DRIVER_HOST" sha256sum "$WRK2" | cut -d' ' -f1)" --arg perf "$(perf --version)" \
  --arg pg "$(psql --version)" --arg start "$(date -u +%FT%TZ)" \
  '{kind: "diagnostic", started_at: $start, commit: $commit, modified_files: ($dirty | tonumber), guest_kernel: $kernel,
    jdk: $jdk, wrk2_sha256: $wrk2, perf: $perf, postgresql: $pg}' > "$OUT/diagnostic-env.json"
n=0
if (( SAMPLES > 0 )); then
  for ((n = 1; n <= TRIES; n++)); do
    # Not "trial || ...": that would switch set -e off inside it.
    UNWANTED=0; trial exeris-0.13.2 "$n"
    [[ "$UNWANTED" == 1 ]] || break
  done
  [[ "$UNWANTED" == 0 ]] || die "no process of the wanted kind in $TRIES starts"
  cat "$OUT/$n-exeris-0.13.2/series.csv"; echo "output: $OUT"
  exit 0
fi
for ((round = 1; round <= ROUNDS; round++)); do
  order=("${SERVER_LIST[@]}")
  (( round % 2 )) || { order=(); for s in "${SERVER_LIST[@]}"; do order=("$s" "${order[@]}"); done; }
  for server in "${order[@]}"; do n=$((n + 1)); trial "$server" "$n"; done
done
python3 tools/bench/lib/transport-cost.py summary "$OUT"
cat "$OUT/DIAGNOSTIC.md"
echo "output: $OUT"
