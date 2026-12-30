#!/usr/bin/env bash
# The runner on the load-generator host: which roles it reaches over SSH, the sampler that runs alone
# on the SUT host during the window, the CPU records of both hosts, and the refusal to summarise runs
# of the two placements together. Linux only; opens no connection.
#
# Usage: tools/bench/tests/test-orchestrator-placement.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."

T="$(mktemp -d)"
trap 'kill "${BUSY:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
eq() { [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"; }

HERE="$(hostname -I | awk '{ print $1 }')"
printf 'BENCH_SUT_HOST=u@192.0.2.1\nBENCH_DB_HOST=u@192.0.2.2\nBENCH_LOADGEN_HOST=u@%s\nBENCH_ORCHESTRATOR_ROLE=loadgen\n' "$HERE" > "$T/roles"
placement() { # placement <roles file>: "<return code> <here> <roles over SSH> <all roles> <sut dest>|<loadgen dest>"
  bash -c 'source tools/bench/lib/role-hosts.sh; BENCH_ROLES_FILE="$1" bench_roles_configure "$PWD" 2>/dev/null; rc=$?
    echo "$rc $(bench_roles_here) $(bench_roles_remote | paste -sd, -) $(bench_roles_all | paste -sd, -) $BENCH_ROLE_SUT_DEST|$BENCH_ROLE_LOADGEN_DEST"' _ "$1"
}
eq "runner on loadgen" "$(placement "$T/roles")" "0 loadgen sut,db sut,db,loadgen u@192.0.2.1|"
: > "$T/none"
eq "no role host" "$(placement "$T/none")" "0 sut  sut |"
sed "s/^BENCH_SUT_HOST=.*/BENCH_SUT_HOST=$HERE/; s/^BENCH_LOADGEN_HOST=.*/BENCH_LOADGEN_HOST=u@192.0.2.3/; /ORCHESTRATOR/d" "$T/roles" > "$T/old"
eq "default placement" "$(placement "$T/old")" "0 sut db,loadgen sut,db,loadgen |u@192.0.2.3"
sed '/^BENCH_DB_HOST/d' "$T/roles" > "$T/two"
[[ "$(placement "$T/two")" == 1* ]] || fail "loadgen placement without a database host was accepted"
sed 's/^BENCH_LOADGEN_HOST=.*/BENCH_LOADGEN_HOST=u@192.0.2.3/' "$T/roles" > "$T/elsewhere"
[[ "$(placement "$T/elsewhere")" == 1* ]] || fail "a runner that is not on the load-generator host was accepted"

# The sampler returns at once, samples on its own and reports its cost.
sh -c 'while :; do :; done' & BUSY=$!
SECONDS=0
tools/bench/sut-agent.sh sampler-start "$BUSY" "$T/trial" | cat
(( SECONDS < 3 )) || fail "sampler-start keeps the caller's connection open"
sampler="$(cat "$T/trial/.sampler-pid")"
sleep 3.5
tools/bench/sut-agent.sh sampler-stop "$T/trial"
sleep 0.2
! kill -0 "$sampler" 2>/dev/null || fail "the sampler outlives sampler-stop"
(( $(grep -c '^[0-9]' "$T/trial/resource-samples.csv") >= 3 )) || fail "fewer than 3 samples"
jq -e '.status == "measured" and .cpu_seconds > 0 and .share_of_host_cpu_pct > 0 and .lifetime_seconds > 3' \
  "$T/trial/resource-sampler-cost.json" >/dev/null || fail "sampler cost: $(cat "$T/trial/resource-sampler-cost.json")"
python3 tools/bench/lib/thread-counters.py summary "$T/trial/thread-counters-start" "$T/trial/thread-counters-end" 1 \
  | jq -e '.status == "measured"' >/dev/null || fail "the sampler left no thread counters"
tools/bench/sut-agent.sh collect "$BUSY" "$T/trial" >/dev/null
jq -e '.cpu_time_seconds > 1' "$T/trial/resource-metrics.json" >/dev/null || fail "resource-metrics.json holds no CPU time"
tools/bench/sut-agent.sh alive "$BUSY" || fail "alive: a running process is reported dead"

# Load-generator CPU from two /proc/stat readings: 75 % of the host, busiest CPU 100 %.
bash -c '
  source tools/bench/lib/role-hosts.sh; BENCH_ROLES_FILE="$1" bench_roles_configure "$PWD"
  BENCH_ROLE_CPU_SNAP["loadgen:start"]="$(printf "cpu 0 0 0 0 0 0 0 0\ncpu0 0 0 0 0 0 0 0 0\ncpu1 0 0 0 0 0 0 0 0\n" | _bench_role_parse_cpu_busy)"
  BENCH_ROLE_CPU_SNAP["loadgen:end"]="$(printf "cpu 100 0 40 40 10 0 5 5\ncpu0 60 0 30 0 0 0 5 5\ncpu1 40 0 10 40 10 0 0 0\n" | _bench_role_parse_cpu_busy)"
  _bench_role_host_cpu_json' _ "$T/roles" > "$T/cpu.json"
jq -e '.loadgen == {busy_pct: 75, max_cpu_busy_pct: 100, logical_cpus: 2} and .sut.busy_pct == null' "$T/cpu.json" >/dev/null \
  || fail "loadgen CPU: $(cat "$T/cpu.json")"

# Trials of the two placements in one directory are refused; one placement alone is not.
for side in sut loadgen; do
  d="$T/campaign/light/arm-H/run0$([[ $side == sut ]] && echo 1 || echo 2)/solo"
  mkdir -p "$d/target-a"
  jq -n --arg o "$side" '{hardware_profile: "p", role_topology: {topology: "t", orchestrator_role: $o}}' > "$d/target-a/result.json"
  jq -n '{hardware_profile: "p", topology: "t", mode: "single-arm", step_status: "unusable", arms: {}}' > "$d/exploratory-step.json"
done
rc=0; scripts/summarize-kernel-version-axis.sh "$T/campaign" >/dev/null 2>"$T/err" || rc=$?
[[ "$rc" == 3 ]] && grep -q 'orchestrator on different hosts' "$T/err" || fail "mixed placements: exit $rc, $(cat "$T/err")"
rm -r "$T/campaign/light/arm-H/run02"
scripts/summarize-kernel-version-axis.sh "$T/campaign" > "$T/out" || fail "one placement was refused"
grep -q 'OLD LAYOUT' "$T/out" || fail "runs with the orchestrator on the SUT host are not marked"

echo "PASS: orchestrator placement"
