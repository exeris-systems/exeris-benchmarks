#!/usr/bin/env bash
# guest-cpu-parity.sh — CPU-only throughput of the target's four CPUs, to compare two guests.
#
# Usage: scripts/guest-cpu-parity.sh [guest cpus]     default 0-3; about 60 s
# Prints one JSON object. No network, disk or database: OpenSSL SHA-256 (ALU) and AES-256-GCM (vector
# units) on 16 KiB blocks, on one CPU and on all of them, 5 runs of 3 s each. Compare only outputs with the same
# openssl version, and run it when nothing else runs in the guest.
set -euo pipefail
CPUS="${1:-0-3}"
exec python3 - "$CPUS" <<'PY'
import json, os, platform, re, statistics, subprocess, sys

spec = sys.argv[1]
cpus = []
for part in spec.split(","):
    low, _, high = part.partition("-")
    cpus += range(int(low), int(high or low) + 1)


def stat():
    rows = [l.split() for l in open("/proc/stat") if re.match(r"cpu\d", l)]
    rows = [[int(v) for v in r[1:9]] for r in rows if int(r[0][3:]) in cpus]
    return sum(map(sum, rows)), sum(r[7] for r in rows)


def run(cipher, members):
    os.sched_setaffinity(0, members)
    command = ["openssl", "speed", "-seconds", "3", "-bytes", "16384", "-mr"]
    if len(members) > 1:
        command += ["-multi", str(len(members))]
    out = subprocess.run(command + ["-evp", cipher], capture_output=True, text=True, check=True).stdout
    # The last +F line is the total: bytes per second.
    return float([l for l in out.splitlines() if l.startswith("+F")][-1].split(":")[3])


t0, s0 = stat()
results = {}
for cipher in ("sha256", "aes-256-gcm"):
    for label, members in (("one_cpu", cpus[:1]), ("all_cpus", cpus)):
        runs = [run(cipher, members) / 1e6 for _ in range(5)]
        results[f"{cipher}/{label}"] = {"median_mb_s": round(statistics.median(runs), 1),
                                        "min": round(min(runs), 1), "max": round(max(runs), 1)}
t1, s1 = stat()
model = next(l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name"))
print(json.dumps({"kind": "guest-cpu-parity", "host_name": platform.node(), "kernel": platform.release(),
                  "cpu_model": model, "guest_cpus": spec,
                  "openssl": subprocess.run(["openssl", "version"], capture_output=True, text=True).stdout.strip(),
                  "steal_pct": round(100 * (s1 - s0) / max(1, t1 - t0), 3), "results": results}, indent=2))
PY
