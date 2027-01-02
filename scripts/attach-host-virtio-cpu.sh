#!/usr/bin/env bash
# attach-host-virtio-cpu.sh — store the host-side virtio CPU time and the SUT cores' clock beside each trial's guest-side figure.
#
# Usage: scripts/attach-host-virtio-cpu.sh <campaign-dir> <samples file>...
#   <samples file>  output of `pve-thread-layout.sh cpu-time`, recorded on the operator's machine for
#                   the whole campaign. With the roles on three hosts give one file a host, each with the
#                   role to take from it: sut=<file> db=<file> loadgen=<file>.
#
# Writes host-virtio-cpu.json into every trial directory that has an orchestrator-cost.json (which
# holds the measurement window), on the copied-off campaign. The guest's own cpu_time_seconds and
# resource-metrics.json are not changed: guest CPU excludes this work, and the two are not summed.
# sut_clock is the mean frequency of the SUT's host cores in the window; a log without clock lines leaves
# it "not_recorded", which is printed. CPU per request of two runs compares work only at equal clocks.
# Exit: 0 every trial measured, 1 at least one trial not covered by the samples, 2 usage.
set -euo pipefail
usage() { echo "usage: $0 <campaign-dir> [role=]<samples file>..." >&2; exit 2; }
[[ $# -ge 2 && -d "$1" ]] || usage
for spec in "${@:2}"; do [[ -r "$spec" || -r "${spec#*=}" ]] || usage; done
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../tools/bench/lib" && pwd)"

"$(command -v python3 || command -v python)" - "$LIB" "$@" <<'PY'
import bisect, glob, json, os, sys

sys.path.insert(0, sys.argv[1])
import host_samples

campaign = sys.argv[2]
MAX_GAP_SECONDS = 3.0
logs = host_samples.by_role(sys.argv[3:])
series = {role: [{"t": int(f[1]) / 1e6, "vmid": int(f[2]), "vhost": int(f[4]), "threads": int(f[5]),
                  "other": int(f[6]), "vcpu": int(f[7]), "ok": f[8] == "ok"} for f in log["samples"][role]]
          for role, log in logs.items()}
for rows in series.values():
    rows.sort(key=lambda r: r["t"])

def at(rows, times, moment, key):
    i = bisect.bisect_left(times, moment)
    if i == 0 or i == len(rows):
        return None
    a, b = rows[i - 1], rows[i]
    return a[key] + (b[key] - a[key]) * (moment - a["t"]) / (b["t"] - a["t"])

def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}

trials = missing = unclocked = 0
for cost_path in sorted(glob.glob(os.path.join(campaign, "**", "orchestrator-cost.json"), recursive=True)):
    trial = os.path.dirname(cost_path)
    window = load(cost_path).get("window") or {}
    start, end = window.get("start_epoch_ms"), window.get("end_epoch_ms")
    requests = (load(os.path.join(trial, "result.json")).get("metrics") or {}).get("total_requests")
    guest_cpu = load(os.path.join(trial, "resource-metrics.json")).get("cpu_time_seconds")
    trials += 1
    roles, problems = {}, []
    for role in ("sut", "db", "loadgen"):
        rows = series.get(role) or []
        times = [r["t"] for r in rows]
        if not start or not end:
            problems.append("the trial records no measurement window")
            break
        s, e = start / 1000, end / 1000
        lo, hi = bisect.bisect_left(times, s) - 1, bisect.bisect_left(times, e)
        if lo < 0 or hi >= len(rows):
            problems.append(f"{role}: the samples do not cover the window")
            continue
        used = rows[lo:hi + 1]
        gap = max(b["t"] - a["t"] for a, b in zip(used, used[1:]))
        clk_tck = logs[role]["clk_tck"]
        delta = {k: (at(rows, times, e, k) - at(rows, times, s, k)) / clk_tck for k in ("vhost", "other", "vcpu")}
        if gap > MAX_GAP_SECONDS:
            problems.append(f"{role}: {gap:.1f} s without a sample inside the window")
            continue
        if any(b["vhost"] < a["vhost"] or b["threads"] != a["threads"] for a, b in zip(used, used[1:])) \
                or not used[0]["threads"]:
            problems.append(f"{role}: the vhost threads changed inside the window")
            continue
        roles[role] = {
            "vmid": used[0]["vmid"],
            "vhost_cpu_seconds": round(delta["vhost"], 3),
            "vhost_threads": used[0]["threads"],
            "vhost_mean_cores": round(delta["vhost"] / (e - s), 4),
            "vhost_cpu_us_per_request": round(delta["vhost"] / requests * 1e6, 3) if requests else None,
            "other_helper_cpu_seconds": round(delta["other"], 3),
            "vcpu_threads_cpu_seconds": round(delta["vcpu"], 3),
            "thread_layout_ok": all(r["ok"] for r in used),
        }
    missing += bool(problems)
    clock = host_samples.sut_clock(logs, start * 1000, end * 1000) if start and end else {"status": "not_recorded"}
    unclocked += clock["status"] != "measured"
    document = {
        "schema_version": "1",
        "status": "not_measured" if problems else "measured",
        "problems": problems,
        "scope": "CPU time of each guest's vhost threads on the hypervisor host over the trial's measurement window, "
                 "interpolated between 1 s samples on the host clock. The guest does not see this work: "
                 "guest cpu_time_seconds and CPU per request exclude it.",
        "window": {"start_epoch_ms": start, "end_epoch_ms": end},
        "guest_side": {"target_cpu_time_seconds": guest_cpu,
                       "target_cpu_us_per_request": round(guest_cpu / requests * 1e6, 3) if guest_cpu and requests else None},
        "host_side": roles,
        "sut_clock": clock,
        "host_interrupts": {role: host_samples.host_interrupts(logs[role], start * 1000, end * 1000, requests)
                            for role in logs} if start and end else {},
    }
    with open(os.path.join(trial, "host-virtio-cpu.json"), "w", encoding="utf-8", newline="\n") as handle:
        json.dump(document, handle, indent=2)
        handle.write("\n")
    if problems:
        print(f"NOT MEASURED {os.path.relpath(trial, campaign)}: {'; '.join(problems)}")
print(f"{trials - missing} of {trials} trial(s) measured")
if unclocked:
    print(f"CLOCK NOT RECORDED in {unclocked} of {trials} trial(s): the samples hold no clock of the SUT's cores")
sys.exit(1 if missing or not trials else 0)
PY
