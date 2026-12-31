#!/usr/bin/env bash
# run-transport-cost-diagnostic.sh: the arithmetic on known counters, its refusals, and that the
# explicit mode does not open the cross-runtime refusal of the claim-producing scripts.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
C="python3 tools/bench/lib/transport-cost.py"
[[ "$(command -v python3)" ]] || C="python tools/bench/lib/transport-cost.py"

mkdir -p "$T/1-x"; d="$T/1-x"
sock() { echo "ESTAB 0 0 127.0.0.1:$1 127.0.0.1:$2 cubic rto:204 bytes_sent:$3 bytes_acked:$3 bytes_received:$4 segs_out:$5 segs_in:$6 data_segs_out:$7 data_segs_in:$8 send 1Mbps"; }
{ echo "at 1000000"; sock 9030 1 1000 500 10 10 5 5; sock 9030 2 0 0 1 2 0 0; } > "$d/http-start.ss"
{ echo "at 11000000"; sock 9030 1 101000 50500 1510 1010 1005 505; sock 9030 2 100000 50000 1501 1002 1000 500; } > "$d/http-end.ss"
{ echo "at 1000000"; sock 50 5432 0 0 0 0 0 0; } > "$d/db-start.ss"
{ echo "at 11000000"; sock 50 5432 2000 3000 2000 1000 1000 1000; sock 51 5432 0 0 0 0 0 0; } > "$d/db-end.ss"
echo "7 (java (x) y) S 1 2 3 4 5 6 7 8 9 10 100 200 0" > "$d/stat-start"
echo "7 (java (x) y) S 1 2 3 4 5 6 7 8 9 10 101 203 0" > "$d/stat-end"
printf '%s\n' "cpu0 0 0 0 0 0 0 0 0 0 0" "cpu1 5 0 5 5 0 0 5 0 0 0" "cpu2 0 0 0 0 0 0 0 0 0 0" > "$d/cpus-start"
printf '%s\n' "cpu0 2 0 3 90 0 0 5 0 0 0" "cpu1 5 0 5 104 0 0 5 1 0 0" "cpu2 9 9 9 9 9 9 9 9 0 0" > "$d/cpus-end"
printf '%s\n' "# started" "2000,,raw_syscalls:sys_enter,1,100.00,," \
  "500,,syscalls:sys_enter_sendto,1,100.00,," "0,,syscalls:sys_enter_poll,1,100.00,," > "$d/perf.csv"
printf '%s\n' 20000000 25000000 > "$d/perf-window"
echo '{"server":"x","trial":1,"endpoint":"GET /","topology":"single-guest-loopback","guest_cpus":{"sut":"0-1"}}' > "$d/trial.json"
$C trial "$d" 100 100 100          # 1000 requests in 10 s; 500 in the 5 s system-call window
$C summary "$T"
jq -e '.requests == 1000 and .comparison_eligible == false and .kind == "diagnostic"
  and .client_side_per_request.segments_sent == 3 and .client_side_per_request.segments_without_data_sent == 1
  and .client_side_per_request.segments_received == 2 and .database_side_per_request.segments_sent == 2
  and .syscalls_per_request == {total: 4, by_name: {sendto: 1, other: 3}}
  and .cpu_us_per_request == {user: 10, system: 30} and .db_connections == [1, 2]
  and .target_cpus == {us_per_request: {user: 20, system: 30, irq: 0, softirq: 50}, busy_pct: 5.5, steal_pct: 0.5}' "$d/diagnostic.json" >/dev/null \
  || { cat "$d/diagnostic.json"; fail "arithmetic"; }
[[ "$(head -1 "$T/DIAGNOSTIC.md")" == "# DIAGNOSTIC ONLY"* ]] || fail "the summary is not labelled"
s="$T/series/samples/001"; mkdir -p "$s"; cp "$d"/* "$s/"; rm "$s"/db-*.ss "$s/diagnostic.json"
$C trial "$s" 100 100 100 2>/dev/null && fail "accepted a trial without the PostgreSQL connections"
jq '. + {sample: 1}' "$d/trial.json" > "$s/trial.json"
$C trial "$s" 100 100 100
$C series "$T/series"
[[ "$(sed -n 2p "$T/series/series.csv" | tr -d '\r')" == "0,10.0,30.0,0,0,0,4.0,0.5,,,,,," ]] || fail "series: $(cat "$T/series/series.csv")"
v() { echo "# host-virtio-cpu v1 clk_tck=100 host=h"; for s in "$@"; do echo "sample $s"; done; }
v "500000 1 sut 100 4 0 0 ok" "1500000 1 sut 110 4 0 0 ok" "3500000 1 sut 120 4 0 0 ok" "6000000 1 sut 130 4 0 0 ok" \
  "8500000 1 sut 140 4 0 0 ok" "10500000 1 sut 150 4 0 0 ok" "11500000 1 sut 170 4 0 0 ok" > "$T/vhost"
$C vhost "$T" "$T/vhost"           # from 105 to 160 ticks
jq -e '.host_vhost_us_per_request == {sut: 550}' "$d/diagnostic.json" >/dev/null || fail "vhost time"
grep -q "vhost threads of the sut guest, us | 550" "$T/DIAGNOSTIC.md" || fail "the summary lacks the vhost time"
sed 's/ 4 0 0 ok$/ 3 0 0 ok/;3s/ 3 0/ 4 0/' "$T/vhost" > "$T/vhost2"
$C vhost "$T" "$T/vhost2" 2>/dev/null && fail "accepted vhost threads that changed"
grep -v "11500000" "$T/vhost" > "$T/vhost2"
$C vhost "$T" "$T/vhost2" 2>/dev/null && fail "accepted samples that end inside the window"
$C trial "$d" 100 110 100 2>/dev/null && fail "accepted a rate that was not held"
$C trial "$d" 300 100 100 2>/dev/null && fail "accepted a wrong request size"
printf '%s\n' 20000000 205000000 > "$d/perf-window"
$C trial "$d" 100 100 100 2>/dev/null && fail "accepted a system-call window that cannot be right"
printf '%s\n' 20000000 25000000 > "$d/perf-window"
cp "$d/http-end.ss" "$T/keep"; sed -i '$d' "$d/http-end.ss"
$C trial "$d" 100 100 100 2>/dev/null && fail "accepted a lost client connection"
cp "$T/keep" "$d/http-end.ss"; sed -i 's/^500,/<not counted>,/' "$d/perf.csv"
$C trial "$d" 100 100 100 2>/dev/null && fail "accepted an event perf did not count"

S=scripts/run-transport-cost-diagnostic.sh
bash $S >/dev/null 2>"$T/err" && fail "ran without an explicit mode"
grep -q "not a registered diagnostic mode" "$T/err" || fail "refused for another reason: $(cat "$T/err")"
bash $S --diagnostic-mode transport-cost --output results/raw/x >/dev/null 2>"$T/err" && fail "wrote outside results/diagnostic"
grep -q "belongs under results/diagnostic" "$T/err" || fail "refused for another reason: $(cat "$T/err")"
source tools/bench/lib/hardware-profile-policy.sh
assert_cross_runtime_comparison_allowed_for_profile lab-pve-vm-amd64 2>/dev/null && fail "the cross-runtime refusal is gone"
users="$(grep -rl assert_cross_runtime_diagnostic_allowed_for_profile scripts | sort)"
[[ "$users" == "$S" ]] || fail "the diagnostic mode is used by: $users"
grep -n "result\.json" $S | grep -v '^[0-9]*:#' && fail "the diagnostic writes a result.json"
[[ -f README.md ]] || fail "not in the repository root"
grep -qs "results/diagnostic\|transport-cost" CLAIMS.md results/CLAIMS.md docs/CLAIMS.md && fail "CLAIMS.md cites a diagnostic"
# CPU profile: 1000 requests/s for 2 s, so 2 samples are 1 us per request
P="$(mktemp -d)"
profile() {
  mkdir "$P/$1-$2"
  printf '%s\n' "[w-1 tid=7];A.run;A.x $3" "[w-2 tid=8];A.run;A.y_[j] $4" > "$P/$1-$2/user.collapsed"
  jq -n --argjson t "$1" --arg s "$2" '{trial: $t, server: $s, requests: 3000, window_seconds: 3,
    cpu_us_per_request: {user: 5}, syscalls_per_request: {by_name: {futex: 1}}}' > "$P/$1-$2/diagnostic.json"
}
profile 1 a 4 10; profile 2 b 8 10; profile 3 b 10 8; profile 4 a 4 10
out="$(python3 tools/bench/lib/cpu-profile.py "$P" a b 2)"
for want in '+2.00 7.00 7.00 9.00 9.00 apart w' '+2.50 2.00 2.00 4.00 5.00 apart A.x' '-0.50 5.00 5.00 5.00 4.00 A.y'; do
  tr -s ' ' <<<"$out" | grep -qF -- "$want" || { echo "FAIL: CPU profile lacks: $want" >&2; echo "$out" >&2; exit 1; }
done
rm -rf "$P"
# Arrivals: bursts of 20 packets 2 us apart every 1 ms are bursty per 100 us and near even per 1 ms.
P="$(mktemp -d)"
awk 'BEGIN { t = 1000; for (i = 0; i < 40000; i++) { t += (i % 20 == 0) ? 0.000962 : 0.000002
  printf "%.6f lo In IP 127.0.0.1.%d > 127.0.0.1.9030: tcp 62\n", t, 40000 + i % 128 } }' > "$P/a.txt"
echo "0 packets dropped by kernel" > "$P/a.log"
python3 tools/bench/lib/arrivals.py "$P/a.txt" "$P/a.log" 20000 > "$P/a.json"
jq -e '.connections_seen == 128 and .dropped_by_kernel == 0 and (.rate | . > 19900 and . < 20100)
  and .per_100us.dispersion > 10 and .per_1ms.dispersion < 0.1 and .share_of_gaps_up_to_20us > 0.9
  and .per_100us.empty_share > 0.85' "$P/a.json" >/dev/null || fail "arrivals: $(cat "$P/a.json")"
head -5 "$P/a.txt" > "$P/few.txt"
python3 tools/bench/lib/arrivals.py "$P/few.txt" "$P/a.log" 20000 >/dev/null 2>&1 && fail "arrivals accepted 5 packets"
bash $S --diagnostic-mode transport-cost --generator alternate >/dev/null 2>"$T/err" && fail "--generator alternate ran without --reconnect"
bash $S --diagnostic-mode transport-cost --generator other >/dev/null 2>"$T/err" && fail "an unknown generator was accepted"
# Generator health: 3000 ticks of CPU over a 30 s window on 100 ticks a second is one core; two safepoints inside it.
mkdir "$P/g"
printf 'at 1000000000\n%s\n' "7 (java) S 1 1 1 0 -1 0 0 0 0 0 1000 500 0 0 20 0 30 0 1 1 1" > "$P/g/generator-stat-start"
printf 'at 1030000000\n%s\n' "7 (java) S 1 1 1 0 -1 0 0 0 0 0 3000 1500 0 0 20 0 30 0 1 1 1" > "$P/g/generator-stat-end"
printf '%s\n' '[999000ms] Safepoint "G1CollectForAllocation", Time since last: 1 ns, Reaching safepoint: 1 ns, At safepoint: 1 ns, Leaving safepoint: 1 ns, Total: 9000000 ns, Threads: 0 runnable, 10 total' \
  '[1001000ms] Safepoint "G1CollectForAllocation", Time since last: 1 ns, Reaching safepoint: 1 ns, At safepoint: 1 ns, Leaving safepoint: 1 ns, Total: 2000000 ns, Threads: 0 runnable, 10 total' \
  '[1002000ms] Safepoint "ICBufferFull", Time since last: 1 ns, Reaching safepoint: 1 ns, At safepoint: 1 ns, Leaving safepoint: 1 ns, Total: 500000 ns, Threads: 0 runnable, 10 total' > "$P/g/generator-safepoint.log"
echo '[998000ms] Using G1' > "$P/g/generator-gc.log"
printf '%s\n' '1000,,syscalls:sys_enter_epoll_wait,1,100' '0,,syscalls:sys_enter_epoll_pwait,1,100' '9000,,syscalls:sys_enter_epoll_pwait2,1,100' > "$P/g/generator-epoll.csv"
printf '%s\n' '7:' 'OpenJDK 64-Bit Server VM version 25.0.4+7-LTS' 'JDK 25.0.4' '7:' '-XX:+UseG1GC -XX:MaxHeapSize=1073741824' > "$P/g/generator-jvm.txt"
report() { printf '<html><script>window.__DATA__ = {"info":{"id":"0001","errors":[]},"$schema":"s","version":"0.30.0","commit":"abc","failures":[{"phase":"calibration","metric":"request","message":"blocked"},{"phase":"calibration","metric":"request","message":"blocked"}],"stats":[{"name":"calibration","total":{"summary":{"requestCount":6,"responseCount":6,"blockedTime":0,"connectionErrors":0,"requestTimeouts":0,"internalErrors":0,"invalid":0,"extensions":{"http":{"status_2xx":6,"status_3xx":0,"status_4xx":0,"status_5xx":0,"status_other":0}}}}},{"name":"test","total":{"summary":{"requestCount":60,"responseCount":60,"blockedTime":%s,"connectionErrors":0,"requestTimeouts":0,"internalErrors":0,"invalid":0,"extensions":{"http":{"status_2xx":%s,"status_3xx":0,"status_4xx":0,"status_5xx":%s,"status_other":0}}}}}]};</script></html>' "$@" > "$P/g/hyperfoil-report.html"; }
report 3000000 60 0
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 > "$P/g/generator.json" || fail "generator health refused a clean report"
jq -e '.generator == "hyperfoil" and .version == "0.30.0" and .commit == "abc" and .collector == "G1" and .cpu_cores == 1
  and .safepoints.count == 2 and .safepoints.total_ms == 2.5 and .safepoints.max_ms == 2 and .blocked_time_ms == 3
  and .epoll.used == "epoll_pwait2" and .epoll.calls_per_second.epoll_pwait2 == 900 and .epoll.calls_per_second.epoll_wait == 100 and (.jvm_flags | test("UseG1GC"))
  and .requests == 60 and .failures == ["calibration: blocked"]' "$P/g/generator.json" >/dev/null || fail "generator health: $(cat "$P/g/generator.json")"
report 0 59 1
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 >/dev/null 2>&1 && fail "generator health accepted a 5xx response"
rm -rf "$P"
echo "PASS: transport-cost diagnostic"
