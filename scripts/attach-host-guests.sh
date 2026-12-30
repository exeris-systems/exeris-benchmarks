#!/usr/bin/env bash
# attach-host-guests.sh — store beside each trial what ran on the hypervisor host during it.
#
# Usage: scripts/attach-host-guests.sh <results-dir> <host log> <vmid of the measured guest>
#   <host log>  output of `pve-thread-layout.sh guests`, taken on the host for the whole session.
#
# Writes host-guests.json beside every guest-window.json. Other guests are recorded by id and CPU use
# only: their names stay in the host log. Exit: 0 every trial covered, 1 at least one not, 2 usage.
set -euo pipefail
[[ $# -eq 3 && -d "$1" && -r "$2" ]] || { echo "usage: $0 <results-dir> <host log> <vmid>" >&2; exit 2; }
"$(command -v python3 || command -v python)" - "$@" <<'PY'
import glob, json, os, sys

root, log, own = sys.argv[1:]
facts, samples = {}, []
for line in open(log, encoding="utf-8"):
    f = line.split()
    if line.startswith("# host-guests v1"):
        facts = dict(p.split("=", 1) for p in f[3:])
    elif len(f) == 3 and f[0] == "guests":
        rows = [g.split(":") for g in f[2].split(",")]
        samples.append((int(f[1]), {r[0]: None if r[-1] == "-" else int(r[-1]) for r in rows}))
if not facts or not samples:
    sys.exit("ERROR: no `pve-thread-layout.sh guests` output in " + log)
tick = int(facts.pop("clk_tck"))
missing = 0
windows = sorted(glob.glob(os.path.join(root, "**", "guest-window.json"), recursive=True))
for path in windows:
    start, end = json.load(open(path))["host_window_us"]
    before = [s for s in samples if s[0] <= start]
    after = [s for s in samples if s[0] >= end]
    used = [s for s in samples if before and after and before[-1][0] <= s[0] <= after[0][0]]
    # A gap means the log stopped and started again.
    if not used or max(b[0] - a[0] for a, b in zip(used, used[1:])) > 30e6:
        print("not covered by the host log: " + os.path.dirname(path)); missing += 1
        continue
    seconds = (used[-1][0] - used[0][0]) / 1e6

    def guest(i):
        ticks = [s[1][i] for s in used if s[1].get(i) is not None]
        whole = len(ticks) == len(used)
        return {"id": i, "running_for_whole_window": all(i in s[1] for s in used),
                "mean_cores": round((ticks[-1] - ticks[0]) / tick / seconds, 3) if whole else None}
    ids = sorted({i for s in used for i in s[1]})
    json.dump({"schema_version": "1", "hypervisor_host": facts, "samples": len(used),
               "covered_seconds": round(seconds, 1), "measured_guest": guest(own) if own in ids else None,
               "other_running_guests": [guest(i) for i in ids if i != own]},
              open(os.path.join(os.path.dirname(path), "host-guests.json"), "w"), indent=2)
print(f"{len(windows) - missing} of {len(windows)} trials covered")
sys.exit(1 if missing or not windows else 0)
PY
