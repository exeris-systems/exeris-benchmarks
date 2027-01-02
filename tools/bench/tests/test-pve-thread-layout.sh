#!/usr/bin/env bash
# pve-thread-layout.sh against a stand-in QEMU process with real threads: verify, apply, check-file,
# cpu-time, and attach-host-virtio-cpu.sh on its samples. Needs Linux with at least 4 CPUs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
[[ "$(uname -s)" == Linux && "$(nproc)" -ge 4 ]] || { echo "SKIP: needs Linux with 4 CPUs"; exit 0; }

T="$(mktemp -d)"
cat > "$T/guest.py" <<'PY'
import ctypes, threading, time
libc = ctypes.CDLL(None)
def name(n): libc.prctl(15, n.encode(), 0, 0, 0)
def idle(n): name(n); time.sleep(600)
def busy(n):
    name(n)
    while True: sum(range(2000))
def flicker(n):   # alternates between running and sleeping, as a loaded vhost thread does
    name(n)
    while True: sum(range(200)); time.sleep(0.0002)
name("kvm")
for i in range(3): threading.Thread(target=flicker, args=("vhost-1",), daemon=True).start()
for i in range(2): threading.Thread(target=idle, args=(f"CPU {i}/KVM",), daemon=True).start()
threading.Thread(target=busy, args=("vhost-1",), daemon=True).start()
threading.Thread(target=idle, args=("IO iothread",), daemon=True).start()
time.sleep(600)
PY
taskset -c 0,1 python3 "$T/guest.py" -id 990 -name fake-sut,debug-threads=on & guest=$!
trap 'kill "$guest" 2>/dev/null; rm -rf "$T"' EXIT
sleep 1
echo "$guest" > "$T/990.pid"
export PVE_RUN_DIR="$T" PVE_THREAD_LAYOUT='990|fake-sut|sut|2|0-1|2,3' PVE_SAMPLER_CPUS=0
fail() { echo "FAIL: $*" >&2; exit 1; }
L=scripts/pve-thread-layout.sh

bash $L verify > "$T/before" && fail "verify passed before apply"
[[ "$(grep -c DIFFERS "$T/before")" == 7 ]] || fail "expected 6 differing threads and the result line"
bash $L check-file "$T/before" 0 >/dev/null && fail "check-file accepted the unpinned layout"
bash -s -- apply < $L > "$T/after" || fail "apply"
bash -s -- apply < $L >/dev/null || fail "apply twice"
[[ "$(grep -c ' vcpu 0,1 0,1 ok ' "$T/after")" == 2 ]] || fail "vCPU threads were moved"
for _ in {1..20}; do
  [[ "$(bash $L verify | grep -c ' vhost ')" == 4 ]] || fail "verify loses vhost threads"
done
bash $L check-file "$T/after" 0 || fail "check-file refused the expected layout"
bash $L check-file "$T/after" "$(( $(date +%s) + 60 ))" >/dev/null && fail "check-file accepted an output older than the guest"
grep -v ' vhost ' "$T/after" > "$T/no-vhost"
bash $L check-file "$T/no-vhost" 0 >/dev/null && fail "check-file accepted an output without vhost threads"
sed 's/ 2,3 2,3 ok / 0,1 0,1 ok /' "$T/after" > "$T/edited"
bash $L check-file "$T/edited" 0 >/dev/null && fail "check-file trusted the file's own expectation"
PVE_THREAD_LAYOUT='990|other-guest|sut|2|0-1|2,3' bash $L apply >/dev/null 2>&1 && fail "applied to a guest of another name"

# One host CPU per vCPU: guest CPU 0 on host CPU 1, guest CPU 1 on host CPU 0.
one='990|fake-sut|sut|2|=1,0|2,3'
PVE_THREAD_LAYOUT="$one" bash $L verify >/dev/null && fail "one-to-one verify passed before apply"
PVE_THREAD_LAYOUT="$one" bash $L apply > "$T/one" || fail "one-to-one apply"
grep -q ' vcpu 1 1 ok CPU 0/KVM' "$T/one" && grep -q ' vcpu 0 0 ok CPU 1/KVM' "$T/one" || fail "vCPU threads are not one to one"
PVE_THREAD_LAYOUT="$one" bash $L check-file "$T/one" 0 || fail "check-file refused the one-to-one layout"
PVE_THREAD_LAYOUT='990|fake-sut|sut|2|=0,1|2,3' bash $L check-file "$T/one" 0 >/dev/null && fail "check-file accepted swapped CPUs"
PVE_THREAD_LAYOUT="$one" timeout 2 bash $L cpu-time > "$T/one-samples" || true
grep -q ^sample "$T/one-samples" || fail "no one-to-one samples"
grep -q DIFFERS "$T/one-samples" && fail "samples report a wrong one-to-one layout"
timeout 2 bash $L guests > "$T/guests" || true
grep -q '^guests [0-9]* 990:fake-sut:[0-9]*$' "$T/guests" || fail "guests does not name the running guest"
mkdir -p "$T/loop/a" "$T/loop/b"
{ head -1 "$T/guests"; echo "guests 1000000 990:fake-sut:100,991:private-name:0"; echo "guests 11000000 990:fake-sut:1100,991:private-name:50,ct5:-:-"; } > "$T/guest-log"
echo '{"host_window_us": [3000000, 9000000]}' > "$T/loop/a/guest-window.json"
scripts/attach-host-guests.sh "$T/loop" "$T/guest-log" 990 >/dev/null || fail "attach-host-guests"
python3 - "$T/loop/a/host-guests.json" <<'PY' || fail "host guests of the trial"
import json, sys
text = open(sys.argv[1]).read(); d = json.loads(text)
sys.exit(not ("private-name" not in text and [g["id"] for g in d["other_running_guests"]] == ["991", "ct5"]
              and d["other_running_guests"][0]["mean_cores"] == 0.05 and d["measured_guest"]["id"] == "990"))
PY
echo '{"host_window_us": [3000000, 99000000]}' > "$T/loop/b/guest-window.json"
scripts/attach-host-guests.sh "$T/loop" "$T/guest-log" 990 >/dev/null 2>&1 && fail "accepted a trial the host log does not cover"
for t in /proc/"$guest"/task/*; do [[ "$(<"$t/comm")" != CPU* ]] || taskset -cp 0-1 "${t##*/}" >/dev/null; done

mkdir -p "$T/campaign/t"
timeout 7 bash -s -- cpu-time < $L > "$T/samples" || true
[[ "$(awk '$1 == "sample" { print $6 }' "$T/samples" | sort -u)" == 4 ]] || fail "samples lose vhost threads"
grep -q DIFFERS "$T/samples" && fail "samples report a wrong layout"
python3 - "$T" <<'PY'
import json, sys
t = sys.argv[1]
rows = [l.split() for l in open(t + "/samples") if l.startswith("sample")]
a, b = int(rows[1][1]) // 1000 + 100, int(rows[-2][1]) // 1000 + 100
json.dump({"window": {"start_epoch_ms": a, "end_epoch_ms": b}}, open(t + "/campaign/t/orchestrator-cost.json", "w"))
json.dump({"metrics": {"total_requests": 1000}}, open(t + "/campaign/t/result.json", "w"))
json.dump({"cpu_time_seconds": 1.0}, open(t + "/campaign/t/resource-metrics.json", "w"))
with open(t + "/samples", "a") as f:   # the stand-in is one guest; the other two roles get idle rows
    for r in rows:
        for vmid, role in (("991", "db"), ("992", "loadgen")):
            f.write(" ".join(["sample", r[1], vmid, role, "5", "1", "0", "0", "ok"]) + "\n")
PY
scripts/attach-host-virtio-cpu.sh "$T/campaign" "$T/samples" >/dev/null || fail "attach"
python3 - "$T/campaign/t/host-virtio-cpu.json" <<'PY' || fail "vhost CPU time is not the busy thread's"
import json, sys
d = json.load(open(sys.argv[1])); s = d["host_side"]["sut"]
sys.exit(not (d["status"] == "measured" and 0.7 < s["vhost_mean_cores"] < 1.1 and s["thread_layout_ok"]))
PY
# The clock carries its CPU number: cpu1, cpu10 and cpu2 are listed in an order that depends on the locale.
for c in 0 1 2 3 10; do mkdir -p "$T/cpu/cpu$c/cpufreq"; echo "$((c + 1))000000" > "$T/cpu/cpu$c/cpufreq/scaling_cur_freq"; done
PVE_CPU_DIR="$T/cpu" timeout 7 bash $L cpu-time > "$T/clocked" || true
grep -q '^# layout 990 sut 0,1$' "$T/clocked" || fail "no CPU list of the layout: $(head -2 "$T/clocked")"
for c in 0 1 2 3 10; do grep -qE "^clock [0-9]+ .*\b$c:$((c + 1))000000( |$)" "$T/clocked" || fail "CPU $c has another CPU's clock"; done
grep -qE '^host [0-9]+( [0-9]+){8,}$' "$T/clocked" || fail "no host CPU line"
python3 - "$T" <<'PY'
import json, sys
t = sys.argv[1]
text = open(t + "/clocked").read()
rows = [l.split() for l in text.splitlines() if l.startswith("sample")]
json.dump({"window": {"start_epoch_ms": int(rows[1][1]) // 1000 + 100, "end_epoch_ms": int(rows[-2][1]) // 1000 + 100}},
          open(t + "/campaign/t/orchestrator-cost.json", "w"))
for name, roles in (("other-host", ("sut", "db", "loadgen")),):   # a second host with idle guests of every role
    with open(f"{t}/{name}", "w") as f:
        f.write("# host-virtio-cpu v1 clk_tck=100 host=x\n")
        for r in rows:
            for role in roles:
                f.write(" ".join(["sample", r[1], "1", role, "5", "1", "0", "0", "ok"]) + "\n")
PY
scripts/attach-host-virtio-cpu.sh "$T/campaign" "$T/clocked" "$T/other-host" >/dev/null 2>"$T/err" && fail "took one role from two logs"
grep -q "samples of sut in two logs" "$T/err" || fail "two logs of one role: $(cat "$T/err")"
scripts/attach-host-virtio-cpu.sh "$T/campaign" "sut=$T/clocked" "db,loadgen=$T/other-host" > "$T/out" || fail "attach from two hosts: $(cat "$T/out")"
grep -q "CLOCK NOT RECORDED" "$T/out" && fail "the clock was not attached"
python3 - "$T/campaign/t/host-virtio-cpu.json" <<'PY' || fail "clock of the SUT's cores"
import json, sys
d = json.load(open(sys.argv[1])); c = d["sut_clock"]
sys.exit(not (d["status"] == "measured" and c["mean_mhz"] == 1500 and c["per_cpu_mean_mhz"] == {"0": 1000, "1": 2000}
              and d["host_interrupts"]["sut"]["status"] == "measured"))
PY
scripts/attach-host-virtio-cpu.sh "$T/campaign" "sut,db,loadgen=$T/other-host" > "$T/out" || fail "attach without a clock"
grep -q "CLOCK NOT RECORDED in 1 of 1" "$T/out" || fail "a missing clock goes unnoticed"
echo "PASS: thread layout, gate and host CPU samples"
