#!/usr/bin/env bash
# sut-agent.sh — the operations of a run that must happen on the SUT host, when the runner is on the
# load-generator host (BENCH_ORCHESTRATOR_ROLE=loadgen).
#
# Called over SSH by scripts/run-entity-read-by-id.sh, once per operation, outside the measurement
# window. During the window only the target and the sampler started here run on this host; the sampler
# writes to a local file that the runner collects afterwards.
#
#   check-arm <target_id>             prints "<java home>\t<pid file>"; fails when the arm cannot start here
#   start-arm <target_id>             starts it with the exported EXERIS_* and prints its pid
#   identity <target_id> <pid>        identity check on stderr, provenance JSON on stdout
#   sampler-start <pid> <dir>         resource sampler -> <dir>/resource-samples.csv
#   sampler-stop <dir>                stops it and writes <dir>/resource-sampler-cost.json
#   collect <pid> <dir>               resource-metrics.json and the footprint snapshot, target still alive
#   syscalls-check                    fails when system calls cannot be counted here (perf, passwordless sudo)
#   syscalls <pid> <dir> <seconds> <port>  counts them, under a load of its own after the measurement
#   alive <pid>
#   stop-arm <pid>
#   stop-all-arms                     every arm of the manifest, by its env file's EXTERNAL_STOP_CMD
#   boot-verify <dir> <selector>...   scripts/verify-kernel-version-axis-boot.sh -> <dir>/boot-verify.log
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck source=/dev/null
source tools/bench/lib/target-arm.sh
# shellcheck source=/dev/null
source tools/bench/lib/resource-sampler.sh
# shellcheck source=/dev/null
source tools/bench/lib/thread-counters.sh
set -e

ARMS=runtime/drivers/kernel-version-axis-arms.json
arm_json() {
  jq -ce --arg id "$1" '.arms[] | select(.target_id == $id)' "$ARMS" \
    || { echo "ERROR: '$1' is not a target_id in $ARMS" >&2; exit 1; }
}
epoch_ms() { local s n; read -r s n < <(date '+%s %N'); echo $(( s * 1000 + 10#$n / 1000000 )); }

command="${1:?operation}"; shift
case "$command" in
  check-arm)
    json="$(arm_json "$1")"
    bench_arm_resolve "$REPO_ROOT" "$json"
    printf '%s\t%s\n' "$ARM_JAVA_HOME" "$ARM_PID_FILE"
    ;;
  start-arm)
    json="$(arm_json "$1")"
    bench_arm_resolve "$REPO_ROOT" "$json"
    bench_arm_start "$ARM_ENV_FILE" "$(jq -r '.port' <<<"$json")" "$ARM_PID_FILE" </dev/null >&2
    cat "$ARM_PID_FILE"
    ;;
  identity)
    json="$(arm_json "$1")"
    tools/verify-kernel-version-axis-identity.sh "$1" "$(jq -r '.port' <<<"$json")" >&2
    bench_arm_provenance "$REPO_ROOT" "$json" "$2"
    ;;
  sampler-start)
    [[ -d "/proc/$1" ]] || { echo "ERROR: no process $1" >&2; exit 1; }
    mkdir -p "$2"
    bench_thread_counters "$1" "$2/thread-counters-start"
    echo "$1" > "$2/.target-pid"
    epoch_ms > "$2/.sampler-start"
    # exec, not a redirection of the call: bash would leave a copy of this stdout open in the
    # sampler, and the SSH command would not return.
    exec </dev/null >/dev/null 2>&1
    bench_start_resource_sampler "$1" "$2/resource-samples.csv"
    echo "$BENCH_RESOURCE_SAMPLER_PID" > "$2/.sampler-pid"
    ;;
  sampler-stop)
    pid="$(cat "$1/.sampler-pid" 2>/dev/null || true)"
    [[ -n "$pid" ]] || exit 0
    rm -f "$1/.sampler-pid"
    # The shell's own time and that of the short commands it has reaped.
    ticks="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{ print $12 + $14, $13 + $15 }' || true)"
    ended="$(epoch_ms)"
    kill "$pid" >/dev/null 2>&1 || true
    bench_thread_counters "$(cat "$1/.target-pid")" "$1/thread-counters-end"
    jq -n --arg ticks "$ticks" --argjson started "$(cat "$1/.sampler-start")" --argjson ended "$ended" \
      --argjson clk_tck "$(getconf CLK_TCK)" --argjson cpus "$(nproc)" --arg host "$(uname -n)" '
      {scope: "CPU time of the resource sampler on the SUT host (its shell and the commands it runs) from its start before the measurement window to its stop after it",
       host_name: $host, host_logical_cpus: $cpus, clk_tck: $clk_tck,
       lifetime_seconds: (($ended - $started) / 1000)} as $base
      | ($ticks | split(" ") | map(select(. != "") | tonumber)) as $t
      | if ($t | length) != 2 then $base + {status: "not_measured", reason: "the sampler was not running when it was stopped"}
        else (($t[0] + $t[1]) / $clk_tck) as $cpu
          | $base + {status: "measured", cpu_ticks: {user: $t[0], system: $t[1]}, cpu_seconds: $cpu,
              mean_cores: ($cpu / $base.lifetime_seconds),
              share_of_host_cpu_pct: ($cpu / ($base.lifetime_seconds * $cpus) * 100)}
        end' > "$1/resource-sampler-cost.json"
    ;;
  collect)
    bench_summarize_resource_samples "$2/resource-samples.csv" "$2/resource-metrics.json" || true
    if [[ -f "$2/resource-metrics.json" ]]; then
      bench_capture_footprint_snapshot "$1" "$2" "measurement-end" || true
      bench_augment_resource_metrics_with_jvm_breakdown "$1" "$2/resource-metrics.json" || true
    fi
    ;;
  syscalls-check)
    sudo -n perf stat -x, -e raw_syscalls:sys_enter -- true >/dev/null 2>&1 \
      || { echo "ERROR: perf cannot count system calls here: install linux-tools-$(uname -r); sudo must not ask for a password" >&2; exit 1; }
    ;;
  syscalls)
    mkdir -p "$2"
    bench_count_syscalls "$1" "$2" "$3" "$(bench_syscall_events)" "$4"
    ;;
  alive)    kill -0 "$1" 2>/dev/null ;;
  stop-arm) bench_arm_stop "$1" ;;
  stop-all-arms)
    while read -r target; do
      ( set +eu; set -a; source "runtime/drivers/env/${target}.env" >/dev/null 2>&1; set +a
        eval "${EXTERNAL_STOP_CMD:-true}" ) || true
    done < <(jq -r '.arms[].target_id' "$ARMS")
    ;;
  boot-verify)
    dir="$1"; shift
    mkdir -p "$dir"
    LOG_DIR="$dir/boot-logs" scripts/verify-kernel-version-axis-boot.sh "$@" > "$dir/boot-verify.log" 2>&1
    ;;
  *) echo "ERROR: unknown operation: $command" >&2; exit 2 ;;
esac
