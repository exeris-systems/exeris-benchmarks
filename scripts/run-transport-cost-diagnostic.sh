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
set -euo pipefail
export LC_ALL=C
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO_ROOT="$PWD"
source tools/bench/lib/hardware-profile-policy.sh
source tools/bench/lib/target-arm.sh
die() { echo "ERROR: $*" >&2; exit 1; }

PROFILE=lab-pve-vm-amd64 TOPOLOGY=single-guest-loopback CONTRACT=fixed_contract_lab_loopback_h1_single_read_v1
MODE="" RATE=20000 ROUNDS=2 WARMUP=60 WINDOW=30 SYSCALL_WINDOW=20 SUT="" DB="" DRIVER="" OUT="" DB_HOST="" DRIVER_HOST="" SAMPLES=0
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "$1 needs a value"
  case "$1" in
    --diagnostic-mode) MODE="$2" ;; --rate) RATE="$2" ;; --rounds) ROUNDS="$2" ;;
    --warmup) WARMUP="$2" ;; --window) WINDOW="$2" ;; --syscall-window) SYSCALL_WINDOW="$2" ;;
    --sut-cpus) SUT="$2" ;; --db-cpus) DB="$2" ;; --driver-cpus) DRIVER="$2" ;; --output) OUT="$2" ;;
    --samples) SAMPLES="$2" ;; --db-host) DB_HOST="$2" ;; --driver-host) DRIVER_HOST="$2" ;;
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

declare -A PORT=([exeris-0.13.2]=9030 [quarkus-tuned]=9003)
declare -A ENV_FILE=([exeris-0.13.2]=runtime/drivers/env/exeris-k0132-j25.env [quarkus-tuned]=runtime/drivers/env/quarkus-tuned.env)
declare -A JAR=([exeris-0.13.2]=targets/_staging/exeris-community-app-k0.13.2-r25.jar
  [quarkus-tuned]=targets/quarkus-benchmark-app-tuned/target/quarkus-benchmark-app-tuned-1.0.0-SNAPSHOT-runner.jar)
for s in "${!JAR[@]}"; do [[ -f "${JAR[$s]}" ]] || die "missing jar ${JAR[$s]}"; done

EVENTS=raw_syscalls:sys_enter
for call in read write readv writev recvfrom sendto recvmsg sendmsg epoll_wait epoll_pwait epoll_pwait2 epoll_ctl \
  poll ppoll futex io_uring_enter sched_yield clock_nanosleep madvise mprotect; do
  sudo test -d "/sys/kernel/tracing/events/syscalls/sys_enter_${call}" && EVENTS+=",syscalls:sys_enter_${call}"
done

PID="" DRIVER_PID=""
stop_trial() {
  [[ -z "$DRIVER_PID" ]] || { kill "$DRIVER_PID" 2>/dev/null || true; wait "$DRIVER_PID" 2>/dev/null || true; }
  [[ -z "$DRIVER_HOST" ]] || on "$DRIVER_HOST" pkill -x wrk2 || true
  [[ -z "$PID" ]] || bench_arm_stop "$PID"
  PID="" DRIVER_PID=""
}
trap 'stop_trial; on "$DB_HOST" sudo -n systemctl stop postgresql@16-main' EXIT

count_syscalls() {  # <dir> <seconds>
  # The window is timed by the command perf waits for: with -p, perf adds its duration_time up over threads.
  sudo -n perf stat -x, -o "$1/perf.csv" -e "$EVENTS" -p "$PID" -- \
    bash -c 'echo "${EPOCHREALTIME//[!0-9]/}"; sleep "$1"; echo "${EPOCHREALTIME//[!0-9]/}"' _ "$2" > "$1/perf-window"
  sudo -n chown "$(id -u)" "$1/perf.csv"
}

snapshot() {  # <dir> <start|end>
  { echo "at ${EPOCHREALTIME//[!0-9]/}"; ss -tinHO state established "sport = :$port" | sed 's/^/ESTAB /'; } > "$1/http-$2.ss"
  cat "/proc/$PID/stat" > "$1/stat-$2"
  grep '^cpu[0-9]' /proc/stat > "$1/cpus-$2"; cat "/proc/$PID"/task/*/stat > "$1/threads-$2" 2>/dev/null || true
  { echo "at ${EPOCHREALTIME//[!0-9]/}"; ss -tinHO state established "dport = :5432" | sed 's/^/ESTAB /'; } > "$1/db-$2.ss"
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
    --arg cmdline "$(tr '\0' ' ' < "/proc/$PID/cmdline")" \
    '{server: $server, trial: $trial, endpoint: $endpoint, hardware_profile: $profile, topology: $topology,
      workload_contract: $contract, guest_cpus: {sut: $sut, db: $db, loadgen: $driver},
      body_sha256: $body, jar_sha256: $jar, command_line: $cmdline}' > "$dir/trial.json"

  drive() { on "$DRIVER_HOST" taskset -c "$DRIVER" "$WRK2" -t "$THREADS" -c "$CONNECTIONS" -R "$RATE" -d "$1s" "$url"; }
  drive "$WARMUP" > "$dir/wrk2-warmup.log" 2>&1 || die "wrk2 failed, see $dir/wrk2-warmup.log"
  jq --arg errors "$(grep -E 'Socket errors|Non-2xx' "$dir/wrk2-warmup.log" | xargs || true)" '. + {warmup_errors: $errors}' \
    "$dir/trial.json" > "$dir/.trial" && mv "$dir/.trial" "$dir/trial.json"
  # wrk2 calibrates for its first 10 s.
  local load=$((12 + WINDOW + SYSCALL_WINDOW + 5)) request_bytes i at one
  (( SAMPLES == 0 )) || load=$((12 + 30 * SAMPLES + 5))
  # wrk2 sends the request line, the Host header with the port, and nothing else.
  request_bytes="$(printf 'GET %s HTTP/1.1\r\nHost: %s:%s\r\n\r\n' "$URL_PATH" "$TARGET_ADDRESS" "$port" | wc -c)"
  drive "$load" > "$dir/wrk2.log" 2>&1 &
  DRIVER_PID=$!
  sleep 12
  if (( SAMPLES > 0 )); then
    at=$SECONDS
    for ((i = 1; i <= SAMPLES; i++)); do
      one="$dir/samples/$(printf '%03d' "$i")"; mkdir -p "$one"
      jq --argjson i "$i" '. + {sample: $i}' "$dir/trial.json" > "$one/trial.json"
      snapshot "$one" start; sleep 18; snapshot "$one" end
      # The pool closes and opens connections over a long run, so segments to PostgreSQL are left out.
      rm -f "$one/db-start.ss" "$one/db-end.ss"
      count_syscalls "$one" 9
      at=$((at + 30)); (( at <= SECONDS )) || sleep $((at - SECONDS))
    done
    wait "$DRIVER_PID" || die "wrk2 failed, see $dir/wrk2.log"
    DRIVER_PID=""
    ! grep -E "Socket errors|Non-2xx" "$dir/wrk2.log" || die "the load driver saw errors"
    for one in "$dir"/samples/*; do
      python3 tools/bench/lib/transport-cost.py trial "$one" "$request_bytes" "$RATE" "$(getconf CLK_TCK)"
    done
    python3 tools/bench/lib/transport-cost.py series "$dir"
    stop_trial
    return
  fi
  snapshot "$dir" start; sleep "$WINDOW"; snapshot "$dir" end
  count_syscalls "$dir" "$SYSCALL_WINDOW"
  wait "$DRIVER_PID" || die "wrk2 failed, see $dir/wrk2.log"
  DRIVER_PID=""
  ! grep -E "Socket errors|Non-2xx" "$dir/wrk2.log" || die "the load driver saw errors"
  jq -n --argjson from "$(sed -n '1s/at //p' "$dir/http-start.ss")" --argjson to "${EPOCHREALTIME//[!0-9]/}" \
    '{host_window_us: [$from, $to]}' > "$dir/guest-window.json"
  python3 tools/bench/lib/transport-cost.py trial "$dir" "$request_bytes" "$RATE" "$(getconf CLK_TCK)"
  stop_trial
}

[[ -r "${BENCH_HOST_FACTS_FILE:-}" ]] || die "BENCH_HOST_FACTS_FILE names no host-facts file (runtime/env/lab-pve-vm-amd64.loopback.host-facts.example.json)"
mkdir -p "$OUT"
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
  trial exeris-0.13.2 1
  cat "$OUT/1-exeris-0.13.2/series.csv"; echo "output: $OUT"
  exit 0
fi
for ((round = 1; round <= ROUNDS; round++)); do
  order=(exeris-0.13.2 quarkus-tuned)
  (( round % 2 )) || order=(quarkus-tuned exeris-0.13.2)
  for server in "${order[@]}"; do n=$((n + 1)); trial "$server" "$n"; done
done
python3 tools/bench/lib/transport-cost.py summary "$OUT"
cat "$OUT/DIAGNOSTIC.md"
echo "output: $OUT"
