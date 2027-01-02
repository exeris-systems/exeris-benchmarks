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
[[ "$(sed -n 2p "$T/series/series.csv" | tr -d '\r')" == "0,10.0,30.0,0,0,0,4.0,0.5,,,,,,,2,not_measured," ]] || fail "series: $(cat "$T/series/series.csv")"
v() { echo "# host-virtio-cpu v1 clk_tck=100 host=h"; for s in "$@"; do echo "sample $s"; done; }
v "500000 1 sut 100 4 0 0 ok" "1500000 1 sut 110 4 0 0 ok" "3500000 1 sut 120 4 0 0 ok" "6000000 1 sut 130 4 0 0 ok" \
  "8500000 1 sut 140 4 0 0 ok" "10500000 1 sut 150 4 0 0 ok" "11500000 1 sut 170 4 0 0 ok" > "$T/vhost"
$C vhost "$T" "$T/vhost"           # from 105 to 160 ticks
jq -e '.host_vhost_us_per_request == {sut: 550}' "$d/diagnostic.json" >/dev/null || fail "vhost time"
grep -q "vhost threads of the sut guest, us | 550" "$T/DIAGNOSTIC.md" || fail "the summary lacks the vhost time"
jq -e '.sut_clock.status == "not_recorded"' "$d/diagnostic.json" >/dev/null || fail "a clock without clock lines"
# The single guest: guest CPUs 0-1 are the target's, on host CPUs 10 and 1.
{ sed 's/ sut / all /' "$T/vhost"; echo "# layout 1 all 10,1,2"
  for t in 500000 1500000 3500000 6000000 8500000 10500000 11500000; do echo "clock $t 1:3000000 10:4000000 2:9000000"; echo "host $t 0 0 0 0 0 0 $((t / 50000)) 0 0 0"; done; } > "$T/clocked"
$C vhost "$T" "$T/clocked" > "$T/out"; grep -q "NOT RECORDED" "$T/out" && fail "clock not read: $(cat "$T/out")"
jq -e '.sut_clock.mean_mhz == 3500 and .sut_clock.per_cpu_mean_mhz == {"10": 4000, "1": 3000} and .host_interrupts.all.softirq_us_per_request == 2000' \
  "$d/diagnostic.json" >/dev/null || fail "clock of a window: $(jq -c '[.sut_clock, .host_interrupts]' "$d/diagnostic.json")"
grep -q "host cores, MHz (not per request) | 3500" "$T/DIAGNOSTIC.md" || fail "the summary lacks the clock"
[[ "$(head -1 "$T/series/series.csv")" == *,sut_clock_mhz && "$(sed -n 2p "$T/series/series.csv")" == *,3500.0* ]] || fail "the series lacks the clock"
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
  and .per_100us.empty_share > 0.85 and (.schedule_deviation_ms | . > 0.8 and . < 1.1)' "$P/a.json" >/dev/null || fail "arrivals: $(cat "$P/a.json")"
head -5 "$P/a.txt" > "$P/few.txt"
python3 tools/bench/lib/arrivals.py "$P/few.txt" "$P/a.log" 20000 >/dev/null 2>&1 && fail "arrivals accepted 5 packets"
bash $S --diagnostic-mode transport-cost --generator alternate >/dev/null 2>"$T/err" && fail "--generator alternate ran without --reconnect"
bash $S --diagnostic-mode transport-cost --generator other >/dev/null 2>"$T/err" && fail "an unknown generator was accepted"
bash $S --diagnostic-mode transport-cost --generator wrk2,hyperfoil-random >/dev/null 2>"$T/err" && fail "a list of generators ran without --reconnect"
bash $S --diagnostic-mode transport-cost --samples 2 --futex-above 1 --servers "exeris-0.13.2 quarkus-tuned" --rounds 2 >/dev/null 2>"$T/err" \
  && fail "--futex-above ran with two servers"
bash $S --diagnostic-mode transport-cost --topology three-host-lan-1g >/dev/null 2>"$T/err" && fail "--topology ran without separate guests"
grep -q "needs --db-host and --driver-host" "$T/err" || fail "--topology without separate guests: $(cat "$T/err")"
bash $S --diagnostic-mode transport-cost --db-host a --driver-host b --topology other >/dev/null 2>"$T/err" && fail "an unknown topology was accepted"
grep -q -- "--topology is" "$T/err" || fail "an unknown topology: $(cat "$T/err")"
# Schedule-lag gate: the bursts above stray about 1 ms from an even schedule, and no connection carried no request.
w="$T/series/samples/001"
cp "$P/a.json" "$w/arrivals.json"
# The gate says whether CPU cost is valid (rate error, generator health); latency also needs deviation and blocked time.
lag() { $C trial "$w" 100 100 100; jq -c '.schedule_lag | [.gate, .failed, .latency.valid, .latency.failed]' "$w/diagnostic.json"; }
[[ "$(lag)" == '["pass",[],true,[]]' ]] || fail "schedule lag: $(jq .schedule_lag "$w/diagnostic.json")"
jq -e '.schedule_lag | .thresholds == {rate_error_max_pct: 0.05, deviation_max_ms: 8, blocked_max_ms_per_s: 1}
  and .thresholds_basis.in_force_since == "2027-01-01" and .thresholds_basis.interim == ["deviation_max_ms"]
  and .thresholds_basis.before.deviation_max_ms == 5 and .generator_health == "ok"' "$w/diagnostic.json" >/dev/null \
  || fail "thresholds and their basis: $(jq -c .schedule_lag "$w/diagnostic.json")"
jq -e '.client_connections_used == 2 and .arrivals.connections_seen == 128' "$w/diagnostic.json" >/dev/null || fail "connections used"
[[ "$(BENCH_SCHEDULE_DEVIATION_MAX_MS=0.5 lag)" == '["pass",[],false,["deviation_ms"]]' ]] || fail "a deviation over the threshold left latency valid, or failed the CPU-cost gate"
[[ "$(BENCH_SCHEDULE_RATE_ERROR_MAX_PCT=0 lag)" == '["fail",["rate_error_pct"],false,["rate_error_pct"]]' ]] || fail "a rate error over the threshold passed: $(jq -c .schedule_lag "$w/diagnostic.json")"
jq '. + {generator: "hyperfoil-random"}' "$w/trial.json" > "$T/t" && cp "$T/t" "$w/trial.json"
# Hyperfoil's report is the evidence of its errors: without it the window is not known to be sound.
[[ "$(BENCH_SCHEDULE_DEVIATION_MAX_MS=0.5 lag)" == '["fail",["generator_health"],false,["generator_health"]]' ]] || fail "a Hyperfoil window without its report passed"
echo '{"generator":"hyperfoil-random","blocked_time_ms":0,"measured_seconds":10,"connection_errors":3,"connection_errors_allowed":2}' > "$w/generator.json"
[[ "$(lag)" == '["fail",["generator_health"],false,["generator_health"]]' ]] || fail "more connection errors than allowed passed"
echo '{"generator":"hyperfoil-random","blocked_time_ms":0,"measured_seconds":10,"connection_errors":2,"connection_errors_allowed":2}' > "$w/generator.json"
[[ "$(BENCH_SCHEDULE_DEVIATION_MAX_MS=0.5 lag)" == '["pass",[],true,[]]' ]] || fail "random starts were held to an even schedule"
# The tolerance of even starts does not reach random ones.
[[ "$(BENCH_SCHEDULE_RATE_ERROR_MAX_PCT=0 lag)" == '["pass",[],true,[]]' ]] || fail "random starts were held to the rate tolerance of even ones"
jq -e '.schedule_lag.thresholds.rate_error_max_pct == 2' "$w/diagnostic.json" >/dev/null || fail "the rate tolerance of random starts: $(jq -c .schedule_lag "$w/diagnostic.json")"
echo '{"generator":"hyperfoil-random","blocked_time_ms":50,"measured_seconds":10}' > "$w/generator.json"
[[ "$(lag)" == '["pass",[],false,["blocked_ms_per_s"]]' ]] || fail "5 ms of blocked time a second left latency valid, or failed the CPU-cost gate"
jq -e '.schedule_lag.blocked_ms_per_s == 5' "$w/diagnostic.json" >/dev/null || fail "blocked time is not reported for the window"
$C series "$T/series"
[[ "$(sed -n 2p "$T/series/series.csv" | tr -d '\r' | cut -d, -f12,15,16,17)" == "hyperfoil-random,2,pass,no" ]] || fail "series: $(cat "$T/series/series.csv")"
rm "$w/arrivals.json" "$w/generator.json"
# Under Hyperfoil an idle connection may be closed and another opened: the new one counts in full.
cp "$w/http-end.ss" "$T/keep-w"; sed -i 's/127.0.0.1:2 /127.0.0.1:3 /' "$w/http-end.ss"
$C trial "$w" 100 100 100 2>/dev/null && fail "accepted replaced connections without the generator's count"
# The closed connection took 5 of its requests with it: 995 are counted, the generator's rate gives 1000.
sed -i 's/127.0.0.1:3 cubic rto:204 bytes_sent:100000 bytes_acked:100000 bytes_received:50000 /127.0.0.1:3 cubic rto:204 bytes_sent:100000 bytes_acked:100000 bytes_received:49500 /' "$w/http-end.ss"
echo '{"generator":"hyperfoil-random","requests":6000,"measured_seconds":60,"blocked_time_ms":0}' > "$w/generator.json"
$C trial "$w" 100 100 100
jq -e '.client_connections_replaced == 1 and .requests == 1000 and .client_connections_used == 2 and (.requests_from | test("generator"))
  and .cpu_us_per_request == {user: 10, system: 30} and .client_side_per_request.bytes_received == 100' "$w/diagnostic.json" >/dev/null \
  || fail "a replaced connection: $(jq -c . "$w/diagnostic.json" | cut -c1-400)"
echo '{"generator":"hyperfoil-random","requests":5400,"measured_seconds":60,"blocked_time_ms":0}' > "$w/generator.json"
$C trial "$w" 100 100 100 2>/dev/null && fail "accepted more requests on the connections than the generator sent"
rm "$w/generator.json"
jq 'del(.generator)' "$w/trial.json" > "$T/t" && cp "$T/t" "$w/trial.json"
$C trial "$w" 100 100 100 2>/dev/null && fail "accepted a replaced connection under wrk2"
cp "$T/keep-w" "$w/http-end.ss"
# Hand-offs at 100 requests/s: 2 s of futex counts and 2 s of wake-ups are 200 requests each.
printf '%s\n' "/proc/7/task/7/status:Name: java" "/proc/7/task/8/status:Name: worker-1" "/proc/7/task/9/status:Name: worker-2" "/proc/7/task/10/status:Name: selector" > "$P/names"
printf '%s\n' "# started" "worker-1-8,300,,syscalls:sys_enter_futex,1,100.00,," "worker-2-9,100,,syscalls:sys_enter_futex,1,100.00,," "selector-10,200,,syscalls:sys_enter_futex,1,100.00,," \
  "java-7,0,,syscalls:sys_enter_futex,1,100.00,," "worker-1-8,200,,syscalls:sys_enter_futex,1,100.00,," "worker-2-9,0,,syscalls:sys_enter_futex,1,100.00,," "selector-10,0,,syscalls:sys_enter_futex,1,100.00,," \
  "java-7,0,,syscalls:sys_enter_futex,1,100.00,," "worker-1-8,100,,syscalls:sys_enter_futex,1,100.00,," "worker-2-9,100,,syscalls:sys_enter_futex,1,100.00,," "selector-10,200,,syscalls:sys_enter_futex,1,100.00,," \
  "java-7,0,,syscalls:sys_enter_futex,1,100.00,," > "$P/futex.csv"
{ for i in $(seq 200); do echo "        selector       7/10      comm=worker-1 pid=8 prio=120 target_cpu=001"; done
  for i in $(seq 100); do echo "            wrk2      55/56      comm=selector pid=10 prio=120 target_cpu=000"; done
  for i in $(seq 50); do echo "        worker-2       7/9       comm=postgres pid=70 prio=120 target_cpu=004"; done
  for i in $(seq 30); do echo "            wrk2      55/56      comm=wrk2 pid=57 prio=120 target_cpu=012"; done; } > "$P/wakeups"
python3 tools/bench/lib/handoffs.py "$P/futex.csv" 2 "$P/wakeups" 2 "$P/names" 7 100 > "$P/h.json" || fail "hand-offs refused"
jq -e '.futex_per_request == {all: 3, wait: 1, wake: 2} and .threads[0] == {thread: "worker-#", futex: 2, futex_wait: 1, futex_wake: 1}
  and .threads[1] == {thread: "selector", futex: 1, futex_wait: 0, futex_wake: 1}
  and .wakeups_per_request == {all: 1.75, inside_server: 1} and .wakeups[0] == {from: "selector", to: "worker-#", per_request: 1}
  and .wakeups[1] == {from: "outside: wrk#", to: "selector", per_request: 0.5}
  and .wakeups[2] == {from: "worker-#", to: "outside: postgres", per_request: 0.25} and (.wakeups | length) == 3' "$P/h.json" >/dev/null \
  || fail "hand-offs: $(cat "$P/h.json")"
sed -i '$d' "$P/futex.csv"
python3 tools/bench/lib/handoffs.py "$P/futex.csv" 2 "$P/wakeups" 2 "$P/names" 7 100 >/dev/null 2>&1 && fail "hand-offs accepted a thread with two of three counts"
# Wake-up stacks: 300 wake-ups in 2 s at 100 requests a second, kernel frames left out, Java names shortened.
{ for i in $(seq 200); do printf '%s\n' "worker-1  8 comm=worker-2 pid=9 prio=120 target_cpu=001" "    ffffffff8112ab30 try_to_wake_up" "        7f00aa001234 __futex_wake+0x12" \
    "        7f00bb000010 void sun.nio.ch.Poller.wakeup(int)" "        7f00bb000020 [unknown]" ""; done
  for i in $(seq 100); do printf '%s\n' "selector  10 comm=postgres pid=70 prio=120 target_cpu=004" "    ffffffff8112ab30 try_to_wake_up" ""; done; } > "$P/stacks"
python3 tools/bench/lib/wake-stacks.py "$P/stacks" "$P/names" 2 100 > "$P/w.json" || fail "wake-up stacks refused"
jq -e '.pairs[0] == {from: "worker-#", to: "worker-#", per_request: 1, wakeups: 200, with_java_or_native_frames: 1,
    stacks: [{share: 1, frames: ["__futex_wake", "sun.nio.ch.Poller.wakeup"]}]}
  and (.pairs[1] | .from == "selector" and .to == "outside: postgres" and .per_request == 0.5 and .with_java_or_native_frames == 0)' "$P/w.json" >/dev/null \
  || fail "wake-up stacks: $(cat "$P/w.json")"
# With times and the server's system calls: worker-2 (9) is woken twice in 1 s at 100 requests a second; after the
# first wake-up it writes before it waits again, after the second it only waits.
printf '%s\n' "worker-2  9 9.900000000: comm=worker-1 pid=8 prio=120 target_cpu=001" "" "worker-1  8 10.100000000: comm=worker-2 pid=9 prio=120 target_cpu=001" "        7f00bb000010 void sun.nio.ch.Poller.wakeup(int)" "" \
  "worker-1  8 10.500000000: comm=worker-2 pid=9 prio=120 target_cpu=001" "        7f00aa001234 pthread_cond_signal+0x12" \
  "        7f00bb000030 void java.util.concurrent.ForkJoinPool.runWorker(java.util.concurrent.ForkJoinPool\$WorkQueue)" "" \
  "worker-1  8 11.000000000: comm=worker-2 pid=9 prio=120 target_cpu=001" "" > "$P/stacks"
printf '%s\n' "  9 10.000000000: NR 202 (7f00, 89, 0, 0, 0, 0)" "  9 10.200000000: NR 1 (5, 7f00, 10, 0, 0, 0)" "  9 10.300000000: NR 202 (7f00, 81, 1, 0, 0, 0)" \
  "  9 10.400000000: NR 202 (7f00, 89, 0, 0, 0, 0)" "  9 10.600000000: NR 202 (7f00, 81, 1, 0, 0, 0)" "  9 10.700000000: NR 202 (7f00, 89, 0, 0, 0, 0)" \
  "  9 10.800000000: NR 202 (7f00, 89, 0, 0, 0, 0)" "  9 11.000000000: NR 1 (5, 7f00, 10, 0, 0, 0)" "  8 10.000000000: NR 1 (5, 7f00, 10, 0, 0, 0)" > "$P/calls"
python3 tools/bench/lib/wake-stacks.py "$P/stacks" "$P/names" 1 100 "$P/calls" > "$P/w.json" || fail "woken threads refused"
jq -e '.woken_threads.seconds == 1 and .woken_threads.threads == [{thread: "worker-#", wakeups_per_request: 0.02, without_work_per_request: 0.01,
    waits_ended_without_a_wakeup_per_request: 0.01}]
  and .woken_threads.by_cause[0] == {thread: "worker-#", woken_by: "worker-#", asked_by: "sun.nio.ch.Poller.wakeup", wakeups_per_request: 0.01, without_work_per_request: 0}
  and .woken_threads.by_cause[1] == {thread: "worker-#", woken_by: "worker-#", asked_by: "java.util.concurrent.ForkJoinPool.runWorker", wakeups_per_request: 0.01,
    without_work_per_request: 0.01}' "$P/w.json" >/dev/null || fail "woken threads: $(cat "$P/w.json")"
: > "$P/stacks"
python3 tools/bench/lib/wake-stacks.py "$P/stacks" "$P/names" 2 100 >/dev/null 2>&1 && fail "wake-up stacks accepted an empty recording"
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
report() { printf '{"info":{"id":"0001","errors":[{"agent":"in-vm","msg":"16:52:41.569 | CPU 0 was busy"}]},"$schema":"s","version":"0.30.0","commit":"abc","failures":[{"phase":"calibration","metric":"request","message":"blocked"},{"phase":"calibration","metric":"request","message":"blocked"}],"stats":[{"name":"calibration","total":{"summary":{"startTime":1000,"endTime":7000,"requestCount":6,"responseCount":6,"blockedTime":0,"connectionErrors":0,"requestTimeouts":0,"internalErrors":0,"invalid":0,"extensions":{"http":{"status_2xx":6,"status_3xx":0,"status_4xx":0,"status_5xx":0,"status_other":0}}}}},{"name":"test","total":{"summary":{"startTime":7000,"endTime":17000,"requestCount":60,"responseCount":60,"blockedTime":%s,"connectionErrors":%s,"requestTimeouts":0,"internalErrors":0,"invalid":%s,"extensions":{"http":{"status_2xx":%s,"status_3xx":0,"status_4xx":0,"status_5xx":%s,"status_other":0}}}}}]}' "$@" > "$P/g/hyperfoil-all.json"; }
report 3000000 0 0 60 0
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 > "$P/g/generator.json" || fail "generator health refused a clean report"
jq -e '.generator == "hyperfoil" and .version == "0.30.0" and .commit == "abc" and .collector == "G1" and .cpu_cores == 1
  and .safepoints.count == 2 and .safepoints.total_ms == 2.5 and .safepoints.max_ms == 2 and .blocked_time_ms == 3
  and .epoll.used == "epoll_pwait2" and .epoll.calls_per_second.epoll_pwait2 == 900 and .epoll.calls_per_second.epoll_wait == 100 and (.jvm_flags | test("UseG1GC"))
  and .requests == 60 and .measured_seconds == 10 and .remarks == ["CPU 0 was busy"] and .failures == ["calibration: blocked"]' "$P/g/generator.json" >/dev/null || fail "generator health: $(cat "$P/g/generator.json")"
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil-random 100 /dev/null 10 | jq -e '.generator == "hyperfoil-random" and .blocked_time_ms == 3' >/dev/null \
  || fail "generator health of random starts"
report 0 0 0 59 1
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 >/dev/null 2>&1 && fail "generator health accepted a 5xx response"
report 0 2 2 58 0
python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 >/dev/null 2>&1 && fail "generator health accepted connection errors"
BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX=2 python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 \
  | jq -e '.connection_errors == 2 and .connection_errors_allowed == 2' >/dev/null || fail "the stated allowance of connection errors"
BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX=1 python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 >/dev/null 2>&1 \
  && fail "generator health accepted more connection errors than allowed"
report 0 2 3 57 0
BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX=2 python3 tools/bench/lib/generator-health.py "$P/g" hyperfoil 100 /dev/null 10 >/dev/null 2>&1 \
  && fail "generator health accepted an invalid response beyond the connection errors"
rm -rf "$P"
echo "PASS: transport-cost diagnostic"
