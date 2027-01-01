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
# their own, topology single-host-vm-bridge, or three-host-lan-1g when --topology says that the three
# guests are on three hosts. The script then runs in the target's guest, CPU sets are
# those of each guest, and during a window the only SSH connection in use is the idle one of wrk2.
#
# Options: --rate N (20000)  --rounds N (2)  --warmup S (60)  --window S (30)  --syscall-window S (20)
#          --sut-cpus (0-3)  --db-cpus (4-11)  --driver-cpus (12-19)  --output DIR
#          --topology ID  with --db-host: single-host-vm-bridge (default) or three-host-lan-1g; selects the
#                        contract and the label of the output
#          --db-host NAME  --driver-host NAME  (then --db-cpus and --driver-cpus default to 0-7)
#          --samples N   one Exeris process, N samples 30 s apart under one uninterrupted load, in place of
#                        the rounds: 18 s of CPU time without tracing, then 9 s of system calls (series.csv)
#          --reconnect 1  with --samples N: N windows of --window and --syscall-window seconds, each under a
#                        wrk2 process of its own, so with new connections to the same Exeris process
#          --capture S   (10; 0 for none) after the system-call window of a trial or of each --reconnect sample,
#                        and once after the last sample of an uninterrupted series: S seconds of the arrival
#                        times of request packets at the server port (tcpdump, headers only); kept as
#                        histograms in arrivals.json and in diagnostic.json, the packet list is deleted
#          --generator LIST   (wrk2) the fixed-rate load generator, or with --reconnect a comma-separated list
#                        that the samples go through in turn against the same server process:
#                          wrk2              batches of each of its threads
#                          hyperfoil         Hyperfoil's wrk2 command: evenly spaced starts; no port in the Host header
#                          hyperfoil-random  a Hyperfoil benchmark of the same phases whose starts are random
#                                            (exponential gaps, constantRate with variance)
#                        alternate stands for wrk2,hyperfoil. Hyperfoil runs through jbang (JBANG, default
#                        ~/.jbang/bin/jbang) on JDK25_HOME, single guest only; the warm-up is the first of the list.
#                        Every window records the generator's CPU time and epoll calls, for Hyperfoil also
#                        version, JVM flags, collector, safepoint pauses and blocked time (generator.json).
#                        BENCH_HYPERFOIL_JVM_OPTS adds JVM options to Hyperfoil (none by default).
#                        BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX (0) allows that many connection errors a
#                        Hyperfoil run: a server that closes idle connections can close one as it is taken.
#                        When the server closes idle connections, Hyperfoil's pool replaces them inside a
#                        window; requests are then counted from Hyperfoil's own count, as a rate (requests_from)
#          Schedule-lag gate, every window with a capture (schedule_lag in diagnostic.json, two columns of series.csv).
#                        CPU cost of a window is valid (gate) when the captured rate is within
#                        BENCH_SCHEDULE_RATE_ERROR_MAX_PCT (0.05) of the requested one, for random starts within
#                        BENCH_SCHEDULE_RANDOM_RATE_ERROR_MAX_PCT (0.5) widened by three standard errors of the
#                        count, and the generator's report is sound. Latency of a window is valid (latency) when,
#                        besides, the arrivals of wrk2 and hyperfoil are within BENCH_SCHEDULE_DEVIATION_MAX_MS
#                        (8, interim) of an even schedule and Hyperfoil's sessions waited for a connection at most
#                        BENCH_SCHEDULE_BLOCKED_MAX_MS_PER_S (1) per second. Every window reports the three
#                        figures. A window that fails the gate is kept and marked, and the run ends with status 1;
#                        thresholds_basis in each window names the date and the calibration they rest on.
#          --handoffs S  (0) after the capture of a trial or of each --reconnect sample: S seconds of futex calls
#                        per thread (all, waits, wakes) and 2 s of every wake-up in the guest (sched:sched_waking),
#                        kept as wake-ups per request between named threads (handoffs.json)
#          --wake-stacks S  (0) after that: S seconds of the stacks the server's threads wake other threads from
#                        (wake-stacks.json). The server must run with -XX:+PreserveFramePointer, which
#                        EXERIS_JAVA_OPTS or QUARKUS_JAVA_OPTS adds; such a process is not a cost measurement.
#          --path P      request P in place of the contract's endpoint, for an endpoint that reads no database;
#                        recorded as the endpoint of every window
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
#                        With --samples the default is exeris-0.13.2 alone and one round; --servers and --rounds
#                        together give every server of the list a series of its own in each round.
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
MODE="" TOPOLOGY_OPT="" RATE=20000 ROUNDS=2 WARMUP=60 WINDOW=30 SYSCALL_WINDOW=20 SUT="" DB="" DRIVER="" OUT="" DB_HOST="" DRIVER_HOST="" SAMPLES=0 SERVERS="exeris-0.13.2 quarkus-tuned" PIN="" RECONNECT=0 JFR=0 JFR_OFF="" CPU_PROFILE=0 FUTEX_ABOVE="" TRIES=1 CAPTURE=10 GENERATOR=wrk2 THREADS_OPT="" CONNECTIONS_OPT="" HANDOFFS=0 WAKE_STACKS=0 PATH_OPT="" SERVERS_GIVEN=0 ROUNDS_GIVEN=0
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "$1 needs a value"
  case "$1" in
    --diagnostic-mode) MODE="$2" ;; --rate) RATE="$2" ;; --rounds) ROUNDS="$2" ROUNDS_GIVEN=1 ;; --handoffs) HANDOFFS="$2" ;; --wake-stacks) WAKE_STACKS="$2" ;; --path) PATH_OPT="$2" ;;
    --warmup) WARMUP="$2" ;; --window) WINDOW="$2" ;; --syscall-window) SYSCALL_WINDOW="$2" ;;
    --sut-cpus) SUT="$2" ;; --db-cpus) DB="$2" ;; --driver-cpus) DRIVER="$2" ;; --output) OUT="$2" ;;
    --servers) SERVERS="$2" SERVERS_GIVEN=1 ;; --pin-threads) PIN="$2" ;; --reconnect) RECONNECT="$2" ;; --jfr) JFR="$2" ;; --jfr-off) JFR_OFF="$2" ;; --profile) CPU_PROFILE="$2" ;;
    --capture) CAPTURE="$2" ;; --generator) GENERATOR="$2" ;; --threads) THREADS_OPT="$2" ;; --connections) CONNECTIONS_OPT="$2" ;; --futex-above) FUTEX_ABOVE="$2" ;; --tries) TRIES="$2" ;; --samples) SAMPLES="$2" ;; --db-host) DB_HOST="$2" ;; --driver-host) DRIVER_HOST="$2" ;; --topology) TOPOLOGY_OPT="$2" ;;
    *) die "unknown option $1" ;;
  esac
  shift 2
done
assert_cross_runtime_diagnostic_allowed_for_profile "$PROFILE" "$MODE" || exit 1
OUT="${OUT:-results/diagnostic/transport-cost/$(date -u +%Y%m%d-%H%M%S)-r${RATE}}"
[[ "$(realpath -m "$OUT")" == "$REPO_ROOT/results/diagnostic/"* ]] || die "the output belongs under results/diagnostic/"
[[ ! -e "$OUT" ]] || die "$OUT exists"

[[ -n "$DB_HOST" && -n "$DRIVER_HOST" || -z "$DB_HOST$DRIVER_HOST" ]] || die "give both --db-host and --driver-host, or neither"
case "$TOPOLOGY_OPT" in
  "") ;;
  single-host-vm-bridge | three-host-lan-1g) [[ -n "$DB_HOST" ]] || die "--topology $TOPOLOGY_OPT needs --db-host and --driver-host" ;;
  *) die "--topology is single-host-vm-bridge or three-host-lan-1g" ;;
esac
SSH=(ssh -o BatchMode=yes -o ControlMaster=auto -o "ControlPath=/tmp/exeris-transport-cost-%C" -o ControlPersist=10m)
on() { local host="$1"; shift; if [[ -n "$host" ]]; then "${SSH[@]}" -n "$host" "$(printf '%q ' "$@")"; else "$@"; fi; }
DB_ADDRESS=localhost TARGET_ADDRESS=127.0.0.1
if [[ -n "$DB_HOST" ]]; then
  TOPOLOGY=single-host-vm-bridge CONTRACT=fixed_contract_lab_pve_h1_single_read_v1
  [[ "$TOPOLOGY_OPT" != three-host-lan-1g ]] || TOPOLOGY=three-host-lan-1g CONTRACT=fixed_contract_lab_lan1g_h1_single_read_v1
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
[[ -z "$PATH_OPT" || "$PATH_OPT" == /* ]] || die "--path starts with /"
[[ -z "$PATH_OPT" ]] || { URL_PATH="$PATH_OPT"; ENDPOINT="GET $PATH_OPT"; }
THREADS="$(contract threads)" CONNECTIONS="$(contract connections)"
[[ "$CAPTURE" =~ ^[0-9]+$ && "$HANDOFFS" =~ ^[0-9]+$ && "$WAKE_STACKS" =~ ^[0-9]+$ && "${THREADS_OPT:-1}" =~ ^[1-9][0-9]*$ && "${CONNECTIONS_OPT:-1}" =~ ^[1-9][0-9]*$ ]] \
  || die "--capture, --handoffs, --wake-stacks, --threads and --connections take whole numbers"
THREADS="${THREADS_OPT:-$THREADS}" CONNECTIONS="${CONNECTIONS_OPT:-$CONNECTIONS}"

declare -A PORT=([exeris-0.11.0]=9023 [exeris-0.12.0]=9029 [exeris-0.13.2]=9030 [quarkus-tuned]=9003)
declare -A ENV_FILE=([exeris-0.11.0]=runtime/drivers/env/exeris-k0110-j25.env [exeris-0.12.0]=runtime/drivers/env/exeris-k0120-j25.env
  [exeris-0.13.2]=runtime/drivers/env/exeris-k0132-j25.env [quarkus-tuned]=runtime/drivers/env/quarkus-tuned.env)
declare -A JAR=([exeris-0.11.0]=targets/_staging/exeris-community-app-k0.11.0-r25.jar
  [exeris-0.12.0]=targets/_staging/exeris-community-app-k0.12.0-r25.jar [exeris-0.13.2]=targets/_staging/exeris-community-app-k0.13.2-r25.jar
  [quarkus-tuned]=targets/quarkus-benchmark-app-tuned/target/quarkus-benchmark-app-tuned-1.0.0-SNAPSHOT-runner.jar)
read -r -a SERVER_LIST <<< "$SERVERS"
(( ${#SERVER_LIST[@]} )) || die "--servers is empty"
if (( SAMPLES > 0 )); then
  (( SERVERS_GIVEN && ROUNDS_GIVEN )) || SERVER_LIST=(exeris-0.13.2)
  (( SERVERS_GIVEN && ROUNDS_GIVEN )) || ROUNDS=1
  [[ -z "$FUTEX_ABOVE" && "$TRIES" == 1 ]] || [[ "${SERVER_LIST[*]}" == exeris-0.13.2 && "$ROUNDS" == 1 ]] \
    || die "--futex-above and --tries are for one series of exeris-0.13.2"
fi
for s in "${SERVER_LIST[@]}"; do
  [[ -n "${JAR[$s]:-}" ]] || die "unknown server $s"
  [[ -f "${JAR[$s]}" ]] || die "missing jar ${JAR[$s]}"
  [[ -z "$PIN" || "$s" == exeris-* ]] || die "--pin-threads is for Exeris"
done
(( SAMPLES > 0 )) || [[ "$RECONNECT$JFR$FUTEX_ABOVE" == 00 ]] || die "--reconnect, --jfr and --futex-above need --samples"
(( CAPTURE == 0 )) || command -v tcpdump >/dev/null || die "arrival capture needs tcpdump (--capture 0 leaves it out)"
JBANG="${JBANG:-$HOME/.jbang/bin/jbang}"
[[ "$GENERATOR" != alternate ]] || GENERATOR=wrk2,hyperfoil
IFS=, read -r -a GENERATORS <<< "$GENERATOR"
(( ${#GENERATORS[@]} )) || die "--generator is empty"
(( ${#GENERATORS[@]} == 1 )) || [[ "$RECONNECT" == 1 ]] || die "a list of generators needs --reconnect 1"
for g in "${GENERATORS[@]}"; do
  case "$g" in
    wrk2) ;;
    hyperfoil|hyperfoil-random)
      [[ -z "$DRIVER_HOST" && -x "$JBANG" ]] || die "--generator $g runs in the target's guest and needs jbang (JBANG)" ;;
    *) die "--generator is a list of wrk2, hyperfoil and hyperfoil-random" ;;
  esac
done
(( HANDOFFS + WAKE_STACKS == 0 )) || [[ -z "$DRIVER_HOST" ]] || die "--handoffs and --wake-stacks run in the single guest"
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
    python3 tools/bench/lib/transport-cost.py trial "$one" "$(cat "$one/request-bytes" 2>/dev/null || echo "$2")" "$RATE" "$(getconf CLK_TCK)"
  done
  python3 tools/bench/lib/transport-cost.py series "$1"
  [[ -z "$CORES" || ! -f "$1/threads-watch" ]] || python3 tools/bench/lib/thread-counters.py placement "$1" "$CORES"
}

trial() {  # <server> <number>
  local server="$1" port="${PORT[$1]}" dir="$OUT/$2-$1" pid_file="/tmp/exeris-transport-cost.pid" url body answered=0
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
  # A response without a body is an answer too: the status decides, not the length.
  for _ in {1..60}; do body="$(curl -fsS "$url" 2>/dev/null)" && { answered=1; break; }; sleep 1; done
  (( answered )) || die "$server does not answer $url"
  [[ "$(taskset -cp "$PID")" == *": $SUT" ]] || die "$server is not on CPUs $SUT"
  (( WAKE_STACKS == 0 )) || grep -qa -e '-XX:+PreserveFramePointer' "/proc/$PID/cmdline" \
    || die "--wake-stacks needs $server started with -XX:+PreserveFramePointer"
  jq -n --arg server "$server" --argjson trial "$2" --arg endpoint "$ENDPOINT" --arg topology "$TOPOLOGY" \
    --arg profile "$PROFILE" --arg contract "$CONTRACT" --arg body "$(sha256sum <<<"$body" | cut -d' ' -f1)" \
    --arg jar "$(sha256sum "${JAR[$server]}" | cut -d' ' -f1)" --arg sut "$SUT" --arg db "$DB" --arg driver "$DRIVER" \
    --arg cmdline "$(tr '\0' ' ' < "/proc/$PID/cmdline")" --argjson threads "$THREADS" --argjson connections "$CONNECTIONS" --arg generator "${GENERATORS[0]}" \
    '{server: $server, generator: $generator, trial: $trial, endpoint: $endpoint, hardware_profile: $profile, topology: $topology,
      workload_contract: $contract, driver_threads: $threads, client_connections_requested: $connections, guest_cpus: {sut: $sut, db: $db, loadgen: $driver},
      body_sha256: $body, jar_sha256: $jar, command_line: $cmdline}' > "$dir/trial.json"

  # drive <seconds of load> [generator] [directory for the generator's own files]
  # Hyperfoil starts in about 3 s and calibrates for 6 s before the duration it is given; wrk2 calibrates
  # inside its duration. LEAD is the time from the start of either to a settled load.
  declare -A LEAD=([wrk2]=12 [hyperfoil]=15 [hyperfoil-random]=15)
  # Hyperfoil keeps the statistics of every run under its root directory; the newest is the run just ended.
  hyperfoil_run() { ls -d "${HYPERFOIL_ROOT:-/tmp/hyperfoil}"/run/*/ 2>/dev/null | tail -n 1; }
  drive() {
    local gen="${2:-$FIRST_GENERATOR}" to opt
    local -a jvm=()
    if [[ "$gen" == hyperfoil* ]]; then
      to="$(realpath "${3:-$dir}")"
      jvm=("-R-Xlog:gc:file=$to/generator-gc.log:tm" "-R-Xlog:safepoint:file=$to/generator-safepoint.log:tm" -R--enable-native-access=ALL-UNNAMED)
      for opt in ${BENCH_HYPERFOIL_JVM_OPTS:-}; do jvm+=("-R$opt"); done
    fi
    if [[ "$gen" == hyperfoil ]]; then
      JAVA_HOME="$JDK25_HOME" taskset -c "$DRIVER" "$JBANG" "${jvm[@]}" wrk2@hyperfoil \
        -t "$THREADS" -c "$CONNECTIONS" -R "$RATE" -d "$(( $1 - 9 ))s" "$url"
    elif [[ "$gen" == hyperfoil-random ]]; then
      # The phases of Hyperfoil's wrk2 command, with random starts in place of evenly spaced ones.
      sed -e "s|@HOST@|http://${TARGET_ADDRESS}:${port}|; s|@PATH@|${URL_PATH}|; s|@THREADS@|${THREADS}|; s|@CONNECTIONS@|${CONNECTIONS}|" \
        -e "s|@RATE@|${RATE}|g; s|@CALIBRATION_SESSIONS@|$(( RATE * 6 ))|; s|@TEST_SESSIONS@|$(( RATE * 15 ))|; s|@SECONDS@|$(( $1 - 9 ))|" \
        runtime/drivers/hyperfoil/fixed-rate-random.yaml > "$to/hyperfoil.yaml"
      JAVA_HOME="$JDK25_HOME" taskset -c "$DRIVER" "$JBANG" "${jvm[@]}" run@hyperfoil "$to/hyperfoil.yaml"
    else
      on "$DRIVER_HOST" taskset -c "$DRIVER" "$WRK2" -t "$THREADS" -c "$CONNECTIONS" -R "$RATE" -d "$1s" "$url"
    fi
  }
  # The generator's process: the newest wrk2, or the newest JVM whose command line names Hyperfoil's wrk2.
  generator_pid() {
    local p found=""
    if [[ "$1" == wrk2 ]]; then on "$DRIVER_HOST" pgrep -n -x "$(basename "$WRK2")"; return; fi
    for p in $(pgrep -x java); do ! grep -qaE 'hyperfoil\.cli\.commands\.(Wrk2|LoadAndRun)' "/proc/$p/cmdline" 2>/dev/null || found="$p"; done
    [[ -n "$found" ]] && echo "$found"
  }
  generator_stat() {  # <generator> <dir> <start|end>
    GENERATOR_PID="$(generator_pid "$1")" || die "no $1 process"
    { echo "at ${EPOCHREALTIME//[!0-9]/}"; on "$DRIVER_HOST" cat "/proc/$GENERATOR_PID/stat"; } > "$2/generator-stat-$3"
  }
  # After the system-call window: the arrival times of requests, and what the generator's event loop calls.
  capture() {  # <generator> <dir>
    (( CAPTURE > 0 )) || return 0
    [[ -n "$DRIVER_HOST" ]] || sudo -n perf stat -x, -o "$2/generator-epoll.csv" -p "$(generator_pid "$1")" \
      -e syscalls:sys_enter_epoll_wait,syscalls:sys_enter_epoll_pwait,syscalls:sys_enter_epoll_pwait2 -- sleep "$CAPTURE" &
    # Packets towards the server port that carry data: one a request on this contract.
    sudo -n timeout "$CAPTURE" tcpdump -i any -n -tt -q -s 96 -B 32768 \
      "tcp dst port $port and dst host $TARGET_ADDRESS and tcp[tcpflags] & tcp-push != 0" > "$2/arrivals.txt" 2> "$2/tcpdump.log" || true
    wait $! 2>/dev/null || true
    [[ ! -f "$2/generator-epoll.csv" ]] || sudo -n chown "$(id -u)" "$2/generator-epoll.csv"
    python3 tools/bench/lib/arrivals.py "$2/arrivals.txt" "$2/tcpdump.log" "$RATE" > "$2/arrivals.json" || die "no arrivals, see $2/tcpdump.log"
    rm -f "$2/arrivals.txt"
    [[ "$1" != hyperfoil* ]] || { "$JDK25_HOME/bin/jcmd" "$GENERATOR_PID" VM.version; "$JDK25_HOME/bin/jcmd" "$GENERATOR_PID" VM.flags; } > "$2/generator-jvm.txt" 2>&1 || true
  }
  # Which thread wakes which: futex calls per thread, then every wake-up in the guest for 2 s.
  handoffs() {  # <dir>
    (( HANDOFFS > 0 )) || return 0
    local waits='op == 0 || op == 128 || op == 9 || op == 137 || op == 393' wakes='op == 1 || op == 129'
    sudo -n perf stat --per-thread -x, -o "$1/futex-threads.csv" -p "$PID" -e syscalls:sys_enter_futex \
      -e syscalls:sys_enter_futex --filter "$waits" -e syscalls:sys_enter_futex --filter "$wakes" -- sleep "$HANDOFFS" \
      || die "no futex counts per thread"
    bench_thread_counters "$PID" "$1/handoff-threads"
    sudo -n perf record -q -a -e sched:sched_waking -o /tmp/exeris-handoffs.data -- sleep 2 2> "$1/handoffs.log" || die "no wake-ups, see $1/handoffs.log"
    sudo -n perf script -i /tmp/exeris-handoffs.data -F comm,pid,tid,trace 2>> "$1/handoffs.log" > "$1/wakeups.txt"
    sudo -n rm -f /tmp/exeris-handoffs.data; sudo -n chown "$(id -u)" "$1/futex-threads.csv"
    python3 tools/bench/lib/handoffs.py "$1/futex-threads.csv" "$HANDOFFS" "$1/wakeups.txt" 2 "$1/handoff-threads" "$PID" "$RATE" > "$1/handoffs.json" \
      || die "no hand-offs, see $1/handoffs.log"
    rm -f "$1/wakeups.txt" "$1/handoff-threads"
  }
  # The stacks a thread of the server wakes another thread from; the JVM writes the names of its compiled code first.
  wake_stacks() {  # <dir>
    (( WAKE_STACKS > 0 )) || return 0
    "$JDK25_HOME/bin/jcmd" "$PID" Compiler.perfmap > "$1/wake-stacks.log" 2>&1 && sudo -n chown root "/tmp/perf-$PID.map" \
      || die "no map of compiled code, see $1/wake-stacks.log"
    bench_thread_counters "$PID" "$1/wake-threads"
    # Every system call of the server over the same seconds says what a woken thread did before it parked again.
    sudo -n perf record -q -p "$PID" -e raw_syscalls:sys_enter -o /tmp/exeris-wake-syscalls.data -- sleep "$WAKE_STACKS" 2>> "$1/wake-stacks.log" &
    sudo -n perf record -q -g -p "$PID" -e sched:sched_waking -o /tmp/exeris-wake-stacks.data -- sleep "$WAKE_STACKS" 2>> "$1/wake-stacks.log" \
      || die "no wake-up stacks, see $1/wake-stacks.log"
    wait $! || die "no system calls beside the wake-up stacks, see $1/wake-stacks.log"
    sudo -n perf script --ns -i /tmp/exeris-wake-stacks.data -F comm,tid,time,trace,ip,sym 2>> "$1/wake-stacks.log" > "$1/wake-stacks.txt"
    sudo -n perf script --ns -i /tmp/exeris-wake-syscalls.data -F tid,time,trace 2>> "$1/wake-stacks.log" > "$1/wake-syscalls.txt"
    sudo -n rm -f /tmp/exeris-wake-stacks.data /tmp/exeris-wake-syscalls.data "/tmp/perf-$PID.map"
    python3 tools/bench/lib/wake-stacks.py "$1/wake-stacks.txt" "$1/wake-threads" "$WAKE_STACKS" "$RATE" "$1/wake-syscalls.txt" > "$1/wake-stacks.json" \
      || die "no wake-up stacks, see $1/wake-stacks.log"
    rm -f "$1/wake-stacks.txt" "$1/wake-syscalls.txt" "$1/wake-threads"
  }
  generator_done() {  # <generator> <dir> <log>: after the generator has ended
    local run
    if [[ "$1" == hyperfoil* ]]; then
      run="$(hyperfoil_run)"
      [[ -n "$run" ]] && cp "${run}all.json" "$2/hyperfoil-all.json" && rm -rf "$run" || die "Hyperfoil left no statistics, see $3"
      python3 tools/bench/lib/generator-health.py "$2" "$1" "$(getconf CLK_TCK)" "$3" "$CAPTURE" > "$2/generator.json" || die "Hyperfoil saw errors, see $3"
      rm -f "$2/hyperfoil-all.json"
    else
      ! grep -E "Socket errors|Non-2xx" "$3" || die "the load driver saw errors"
      [[ ! -f "$2/generator-stat-start" ]] || python3 tools/bench/lib/generator-health.py "$2" wrk2 "$(getconf CLK_TCK)" "$3" "$CAPTURE" > "$2/generator.json"
    fi
  }
  # wrk2 sends the request line, the Host header with the port, and nothing else; Hyperfoil a lower-case
  # host header, without the port from its wrk2 command and with it from a benchmark file.
  request_bytes() {
    if [[ "$1" == hyperfoil ]]; then printf 'GET %s HTTP/1.1\r\nhost: %s\r\n\r\n' "$URL_PATH" "$TARGET_ADDRESS" | wc -c
    else printf 'GET %s HTTP/1.1\r\nHost: %s:%s\r\n\r\n' "$URL_PATH" "$TARGET_ADDRESS" "$port" | wc -c; fi
  }
  local FIRST_GENERATOR="${GENERATORS[0]}" GENERATOR_PID="" gen
  if [[ "$JFR" == 1 ]]; then
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><configuration version="2.0">' \
      '<event name="jdk.Compilation"><setting name="enabled">true</setting><setting name="threshold">0 ms</setting></event>' \
      '<event name="jdk.Deoptimization"><setting name="enabled">true</setting><setting name="stackTrace">true</setting></event>' \
      $([[ -z "$JFR_OFF" ]] || sed -E '/^[[:alnum:]_.$]+$/!d; s|.*|<event name="&"><setting name="enabled">false</setting></event>|' "$JFR_OFF") \
      '</configuration>' > "$dir/jit.jfc"
    "$JDK25_HOME/bin/jcmd" "$PID" JFR.start name=jit "settings=$(realpath "$dir")/jit.jfc" > "$dir/jfr-start.log" || die "JFR did not start"
  fi
  drive "$WARMUP" > "$dir/wrk2-warmup.log" 2>&1 || die "the generator failed, see $dir/wrk2-warmup.log"
  [[ "$FIRST_GENERATOR" != hyperfoil* ]] || rm -rf "$(hyperfoil_run)"
  rm -f "$dir/hyperfoil.yaml" "$dir"/generator-*.log
  jq --arg errors "$(grep -E 'Socket errors|Non-2xx' "$dir/wrk2-warmup.log" | xargs || true)" '. + {warmup_errors: $errors}' \
    "$dir/trial.json" > "$dir/.trial" && mv "$dir/.trial" "$dir/trial.json"
  [[ -z "$PIN" ]] || pin_threads "$dir"
  gen="$FIRST_GENERATOR"
  local after=$((WINDOW + SYSCALL_WINDOW + 5 + (CPU_PROFILE > 0 ? CPU_PROFILE + 10 : 0) + (CAPTURE > 0 ? CAPTURE + 3 : 0) + (HANDOFFS > 0 ? HANDOFFS + 8 : 0) + (WAKE_STACKS > 0 ? WAKE_STACKS + 12 : 0))) load request_bytes i at one
  request_bytes="$(request_bytes "$gen")"
  if (( RECONNECT )); then
    for ((i = 1; i <= SAMPLES; i++)); do
      one="$(sample_dir "$dir" "$i")"
      gen="${GENERATORS[$(( (i - 1) % ${#GENERATORS[@]} ))]}"
      jq --arg g "$gen" '. + {generator: $g}' "$one/trial.json" > "$one/.trial" && mv "$one/.trial" "$one/trial.json"
      request_bytes "$gen" > "$one/request-bytes"
      drive "$(( ${LEAD[$gen]} + after ))" "$gen" "$one" > "$one/wrk2.log" 2>&1 &
      DRIVER_PID=$!
      sleep "${LEAD[$gen]}"
      generator_stat "$gen" "$one" start; snapshot "$one" start; sleep "$WINDOW"; snapshot "$one" end; generator_stat "$gen" "$one" end
      rm -f "$one/db-start.ss" "$one/db-end.ss"
      bench_count_syscalls "$PID" "$one" "$SYSCALL_WINDOW" "$EVENTS"
      capture "$gen" "$one"
      handoffs "$one"; wake_stacks "$one"
      wait "$DRIVER_PID" || die "the generator failed, see $one/wrk2.log"
      DRIVER_PID=""
      generator_done "$gen" "$one" "$one/wrk2.log"
      sleep 5
    done
    finish_series "$dir" "$request_bytes"
    return
  fi
  load=$(( ${LEAD[$gen]} + after ))
  (( SAMPLES == 0 )) || load=$(( ${LEAD[$gen]} + 30 * SAMPLES + 5 + (CAPTURE > 0 ? CAPTURE + 3 : 0) ))
  drive "$load" > "$dir/wrk2.log" 2>&1 &
  DRIVER_PID=$!
  sleep "${LEAD[$gen]}"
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
    capture "$gen" "$dir"
    wait "$DRIVER_PID" || die "the generator failed, see $dir/wrk2.log"
    DRIVER_PID=""
    generator_done "$gen" "$dir" "$dir/wrk2.log"
    finish_series "$dir" "$request_bytes"
    return
  fi
  watch_threads "$dir" & WATCH_PID=$!
  generator_stat "$gen" "$dir" start; snapshot "$dir" start; sleep "$WINDOW"; snapshot "$dir" end; generator_stat "$gen" "$dir" end
  kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; WATCH_PID=""
  # A sample every ms of CPU time spent outside the kernel; the thread's name is the first frame.
  [[ "$CPU_PROFILE" == 0 ]] || "$ASYNC_PROFILER/bin/asprof" -e cpu-clock --all-user -i 1ms -t -d "$CPU_PROFILE" -o collapsed \
    -f "$(realpath "$dir")/user.collapsed" "$PID" > "$dir/asprof.log" 2>&1 || die "no CPU profile, see $dir/asprof.log"
  bench_count_syscalls "$PID" "$dir" "$SYSCALL_WINDOW" "$EVENTS"
  capture "$gen" "$dir"
  handoffs "$dir"; wake_stacks "$dir"
  wait "$DRIVER_PID" || die "the generator failed, see $dir/wrk2.log"
  DRIVER_PID=""
  generator_done "$gen" "$dir" "$dir/wrk2.log"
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
# A window that failed the schedule-lag gate is kept and marked; the run then ends with status 1.
lag_gate() {
  local failed
  # grep ends with 2 when one of the two patterns names no file, which is every run.
  failed="$({ grep -l '"gate": "fail"' "$OUT"/*/diagnostic.json "$OUT"/*/samples/*/diagnostic.json 2>/dev/null || true; } | wc -l)"
  (( failed == 0 )) || die "the schedule-lag gate failed in $failed windows (schedule_lag in their diagnostic.json)"
}
if (( SAMPLES > 0 )) && [[ -n "$FUTEX_ABOVE" || "$TRIES" != 1 ]]; then
  for ((n = 1; n <= TRIES; n++)); do
    # Not "trial || ...": that would switch set -e off inside it.
    UNWANTED=0; trial exeris-0.13.2 "$n"
    [[ "$UNWANTED" == 1 ]] || break
  done
  [[ "$UNWANTED" == 0 ]] || die "no process of the wanted kind in $TRIES starts"
  cat "$OUT/$n-exeris-0.13.2/series.csv"; echo "output: $OUT"
  lag_gate
  exit 0
fi
for ((round = 1; round <= ROUNDS; round++)); do
  order=("${SERVER_LIST[@]}")
  (( round % 2 )) || { order=(); for s in "${SERVER_LIST[@]}"; do order=("$s" "${order[@]}"); done; }
  for server in "${order[@]}"; do n=$((n + 1)); trial "$server" "$n"; done
done
if (( SAMPLES > 0 )); then
  for d in "$OUT"/*/series.csv; do (( n == 1 )) || echo "-- ${d%/series.csv}"; cat "$d"; done
else
  python3 tools/bench/lib/transport-cost.py summary "$OUT"
  cat "$OUT/DIAGNOSTIC.md"
fi
echo "output: $OUT"
lag_gate
