#!/usr/bin/env bash
# guest-window.sh — CPU use and steal time of a guest over one measurement window, per role CPU set.
#
# Sourced. For topology single-guest-loopback, where all three roles share one OS instance:
#   bench_guest_window_start <dir>
#   bench_guest_window_end   <dir> <sut cpus> <db cpus> <driver cpus>   writes <dir>/guest-window.json
#
# guest_steal passes at or under BENCH_GATE_GUEST_STEAL_MAX_PCT (default 0.5) of all guest CPUs.
# host_window_us lets the host log of scripts/pve-single-guest.sh be matched to the trial.

if [[ -n "${_BENCH_GUEST_WINDOW_SH_LOADED:-}" ]]; then
  return 0
fi
_BENCH_GUEST_WINDOW_SH_LOADED=1

_bench_guest_window_snapshot() {
  { echo "at ${EPOCHREALTIME//[!0-9]/}"; grep -E '^cpu[0-9]' /proc/stat; }
}

bench_guest_window_start() {
  _bench_guest_window_snapshot > "$1/.guest-window-start"
}

bench_guest_window_end() {
  local dir="$1"
  _bench_guest_window_snapshot > "$dir/.guest-window-end"
  python3 - "$dir" "$2" "$3" "$4" "${BENCH_GATE_GUEST_STEAL_MAX_PCT:-0.5}" <<'PY'
import json, os, sys

directory, sut, db, driver, limit = sys.argv[1:]


def cpus(text):
    out = []
    for part in filter(None, text.split(",")):
        low, _, high = part.partition("-")
        out += range(int(low), int(high or low) + 1)
    return out


def read(name):
    path = os.path.join(directory, name)
    rows, at = {}, None
    for line in open(path):
        key, *values = line.split()
        if key == "at":
            at = int(values[0])
        else:
            rows[int(key[3:])] = [int(v) for v in values[:8]]
    os.unlink(path)
    return at, rows


t0, before = read(".guest-window-start")
t1, after = read(".guest-window-end")
delta = {c: [b - a for a, b in zip(before[c], after[c])] for c in after}


def use(members):
    rows = [delta[c] for c in members]
    total = sum(map(sum, rows)) or 1
    user, nice, system, idle, iowait, irq, softirq, steal = (sum(r[i] for r in rows) for i in range(8))
    pct = lambda ticks: round(100 * ticks / total, 3)
    return {"cpus": members, "busy_pct": pct(total - idle - iowait), "user_pct": pct(user + nice),
            "system_pct": pct(system), "softirq_pct": pct(irq + softirq), "steal_pct": pct(steal)}


sets = {"sut": cpus(sut), "db": cpus(db), "loadgen": cpus(driver)}
sets["unassigned"] = sorted(set(delta) - set(sum(sets.values(), [])))
overlap = len(sum(sets.values(), [])) != len(delta)
guest = use(sorted(delta))
status = "pass" if guest["steal_pct"] <= float(limit) else "fail"
json.dump({
    "schema_version": "1", "topology": "single-guest-loopback",
    "host_window_us": [t0, t1], "guest": guest,
    "roles": {k: use(v) for k, v in sets.items() if v},
    "role_sets_overlap": overlap,
    "gates": {"guest_steal": {"status": status, "steal_pct": guest["steal_pct"], "max_pct": float(limit)}},
    "note": "softirq work of loopback traffic is charged to the CPU that sends, so it falls in both the sender's and the receiver's set",
}, open(os.path.join(directory, "guest-window.json"), "w"), indent=2)
print(f"[step 7/9] guest window: steal {guest['steal_pct']} % ({status}), "
      + ", ".join(f"{k} {use(v)['busy_pct']} % busy" for k, v in sets.items() if v))
PY
}
