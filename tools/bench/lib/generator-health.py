#!/usr/bin/env python3
"""generator-health.py <dir> <wrk2|hyperfoil> <clock ticks per second> <generator output> [seconds of the epoll count]: the load generator's own figures.

Reads what the diagnostic left in <dir> for one window: generator-stat-start/end (/proc/<pid>/stat with
a time line), generator-epoll.csv (perf stat), and for Hyperfoil the statistics of its run (all.json), JVM logs and jcmd output.
Prints one JSON object. Exits 1 when Hyperfoil's report shows an error or a response that is not 2xx.
Connection errors alone are allowed up to BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX a run (0 by default): a
server that closes idle connections can close one as Hyperfoil takes it from its pool.
Hyperfoil's own failures (a phase in which sessions waited for a free connection) are recorded per
phase, not refused: they are the schedule lag this file reports. Diagnostic only.
"""
import json
import os
import re
import sys

directory, generator, tick = sys.argv[1], sys.argv[2], int(sys.argv[3])
path = lambda name: os.path.join(directory, name)


def stat(name):
    at, row = open(path(name)).read().split("\n")[:2]
    fields = row.rsplit(") ", 1)[1].split()
    return int(at.split()[1]), int(fields[11]) + int(fields[12])


out = {"generator": generator}
(t0, c0), (t1, c1) = stat("generator-stat-start"), stat("generator-stat-end")
out["window_us"] = [t0, t1]
out["cpu_seconds"] = round((c1 - c0) / tick, 2)
out["cpu_cores"] = round((c1 - c0) / tick / ((t1 - t0) / 1e6), 3)

if os.path.exists(path("generator-epoll.csv")):
    calls, seconds = {}, float(sys.argv[5]) if len(sys.argv) > 5 and float(sys.argv[5]) else None
    for line in open(path("generator-epoll.csv")):
        cell = line.strip().split(",")
        if len(cell) > 2 and cell[2].startswith("syscalls:sys_enter_"):
            calls[cell[2].split("sys_enter_")[1]] = int(cell[0]) if cell[0].isdigit() else 0
    busiest = max(calls, key=calls.get) if calls and max(calls.values()) else None
    out["epoll"] = {"calls_per_second": {k: round(v / seconds) if seconds else v for k, v in calls.items()}, "used": busiest}

if generator.startswith("hyperfoil"):
    report = json.load(open(path("hyperfoil-all.json")))
    # Hyperfoil's own remarks on the run, such as a CPU of the machine busier than its threshold.
    out["remarks"] = sorted({re.sub(r"^[\d:.]+ \| ", "", e["msg"]) for e in report["info"].get("errors", [])})[:8]
    out["version"], out["commit"] = report["version"], report.get("commit")
    tests = [s["total"]["summary"] for s in report["stats"] if s["name"] != "calibration"]
    http = lambda s: s["extensions"]["http"]
    out["connection_errors"] = sum(s["connectionErrors"] for s in tests)
    out["connection_errors_allowed"] = int(os.environ.get("BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX", 0))
    # Hyperfoil counts the request of a connection that was reset under it as invalid too.
    invalid = max(0, sum(s["invalid"] for s in tests) - out["connection_errors"])
    bad = max(0, out["connection_errors"] - out["connection_errors_allowed"]) + invalid + sum(s["requestTimeouts"] + s["internalErrors"]
              + sum(http(s)[k] for k in ("status_3xx", "status_4xx", "status_5xx", "status_other")) for s in tests)
    out["requests"] = sum(s["requestCount"] for s in tests)
    out["measured_seconds"] = round(sum(s["endTime"] - s["startTime"] for s in tests) / 1e3, 3)
    # Time sessions waited for a free connection: the generator was behind its own schedule.
    out["blocked_time_ms"] = round(sum(s["blockedTime"] for s in tests) / 1e6, 3)
    out["failures"] = sorted({f"{f['phase']}: {f['message']}" for f in report["failures"]})
    pauses = []
    for line in open(path("generator-safepoint.log")):
        m = re.match(r"\[(\d+)ms\] Safepoint \"(\w+)\".* Total: (\d+) ns", line)
        if m and t0 <= int(m.group(1)) * 1000 <= t1:
            pauses.append((int(m.group(3)) / 1e6, m.group(2)))
    out["safepoints"] = {"count": len(pauses), "total_ms": round(sum(p for p, _ in pauses), 3),
                         "max_ms": round(max((p for p, _ in pauses), default=0), 3),
                         "gc_count": sum(1 for _, why in pauses if why.startswith("G1") or "GC" in why or "Collect" in why)}
    using = re.search(r"Using (?:The )?(.+)", open(path("generator-gc.log")).read())
    out["collector"] = using.group(1).strip() if using else None
    if os.path.exists(path("generator-jvm.txt")):
        rows = [r for r in open(path("generator-jvm.txt")).read().split("\n") if r and not re.fullmatch(r"\d+:", r)]
        out["jvm_version"] = next((r for r in rows if "version" in r), None)
        out["jvm_flags"] = next((r for r in rows if r.startswith("-XX")), None)
    if bad or not tests:
        print(json.dumps(out, indent=2))
        sys.exit(f"ERROR: Hyperfoil reported {bad} errors or non-2xx responses in {len(tests)} measured phases")
print(json.dumps(out, indent=2))
