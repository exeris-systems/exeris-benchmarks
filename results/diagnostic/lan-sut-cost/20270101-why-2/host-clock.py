#!/usr/bin/env python3
"""host-clock.py <run directory> [<column-order check log>] — clock of the SUT's host cores and host interrupt time per window.

host-logs/pve3-procstat2.txt.gz holds, every second, the "cpu" lines of /proc/stat and one row of
scaling_cur_freq values without CPU numbers, in the order in which the host's shell listed
/sys/devices/system/cpu/cpu*/cpufreq. That order depends on the locale; COLUMN_ORDER is the one that applied.
With a check log (one CPU loaded for 30 s, the same unlabelled rows, and the host's own listing of the names) the
script first tests COLUMN_ORDER against it. Writes host-clock.json into the run directory.
"""
import bisect, glob, gzip, json, os, re, statistics, sys

SUT_CPUS = (2, 3, 18, 19)
# cpu0, cpu10, cpu11, ..., cpu19, cpu1, cpu20, ...: the "/" after the number is ignored in sorting.
COLUMN_ORDER = sorted(range(32), key=lambda c: f"cpu{c}cpufreq")
OTHER_ORDER = sorted(range(32), key=lambda c: f"cpu{c}/")


def opened(path):
    return gzip.open(path, "rt", errors="replace") if path.endswith(".gz") else open(path, errors="replace")


def read(path):
    times, cpus, freqs = [], [], []
    for line in opened(path):
        if line.startswith("at "):
            times.append(int(line[3:]) / 1e9); cpus.append({}); freqs.append(None)
        elif line.startswith("cpu") and times:
            f = line.split(); cpus[-1][f[0]] = [int(x) for x in f[1:]]
        elif times and re.match(r"^\d{6,7} \d{6,7} ", line):
            freqs[-1] = [int(x) for x in line.split()]
    return times, cpus, freqs


def main():
    run = sys.argv[1]
    times, cpus, freqs = read(glob.glob(os.path.join(run, "host-logs", "pve3-procstat2.txt*"))[0])
    request_bytes = int(open(os.path.join(run, "request-bytes")).read())
    windows, groups, busy, clock = [], {}, [], []
    for d in sorted((p[:-len("plain-start")] for p in glob.glob(os.path.join(run, "*", "plain-start"))), key=lambda d: open(d + "plain-start").readline()):
        s, e = (open(d + "plain-" + x).read().splitlines() for x in ("start", "end"))
        start, end = float(s[0]), float(e[0])
        requests = (int(e[3].split()[0]) - int(s[3].split()[0])) / request_bytes
        ticks = lambda rows: sum(int(x) for x in rows[1].rsplit(")", 1)[1].split()[11:13])
        i, j = bisect.bisect_left(times, start), bisect.bisect_right(times, end) - 1
        if i == len(times) or times[i] - start > 3 or end - times[j] > 3:
            sys.exit(f"{d}: not covered by the host log")
        rows = [f for f in freqs[i:j + 1] if f]
        mean = {c: statistics.mean(r[q] for r in rows) / 1e6 for q, c in enumerate(COLUMN_ORDER)}
        part = requests * (times[j] - times[i]) / (end - start)
        host = [(b - a) / 100 / part * 1e6 for a, b in zip(cpus[i]["cpu"], cpus[j]["cpu"])]
        for c in range(32):
            delta = [b - a for a, b in zip(cpus[i][f"cpu{c}"], cpus[j][f"cpu{c}"])][:8]
            busy.append(1 - (delta[3] + delta[4]) / sum(delta))
        clock += [statistics.mean(r[q] for r in rows) for q in range(32)]
        name = os.path.basename(d.rstrip("/\\"))
        w = {"window": name, "rps": round(requests / (end - start)), "process_cpu_us_per_request": round((ticks(e) - ticks(s)) / 100 / requests * 1e6, 2),
             "sut_cores_ghz": round(statistics.mean(mean[c] for c in SUT_CPUS), 3),
             "host_softirq_us_per_request": round(host[6], 3), "host_irq_us_per_request": round(host[5], 3)}
        windows.append(w); groups.setdefault("bridge" if name.startswith("bridge") else "lan, neighbours " + {"off": "idle", "on": "loaded"}[name.rsplit("-", 1)[1]], []).append(w)
    fit = lambda order: round(statistics.correlation([busy[n * 32 + c] for n in range(len(windows)) for c in order], clock), 3)
    out = {"label": "DIAGNOSTIC ONLY - non_eligible", "sut_host_cpus": SUT_CPUS, "column_order": COLUMN_ORDER,
           "busy_to_clock_correlation": {"column_order": fit(COLUMN_ORDER), "numbers_sorted_with_slash": fit(OTHER_ORDER)}, "windows": windows,
           "conditions": {k: {"windows": len(v), **{m: {"mean": round(statistics.mean(w[m] for w in v), 3), "min": min(w[m] for w in v), "max": max(w[m] for w in v)}
                                                   for m in v[0] if m != "window"}} for k, v in groups.items()}}
    if len(sys.argv) > 2:
        for line in opened(sys.argv[2]):
            if line.startswith("names "):
                names = [int(x) for x in line.split()[1:]]
                if names != COLUMN_ORDER:
                    sys.exit(f"the host lists the CPUs as {names}, not as COLUMN_ORDER")
        loaded = check_load(sys.argv[2])
        out["column_order_check"] = {"host_listing_equals_column_order": True, **loaded}
    with open(os.path.join(run, "host-clock.json"), "w", newline="\n") as handle:
        json.dump(out, handle, indent=2); handle.write("\n")
    print(json.dumps({k: out[k] for k in ("busy_to_clock_correlation", "conditions")}, indent=1))
    print(json.dumps(out.get("column_order_check")))


def check_load(path):
    """Which column of the unlabelled rows moved when one CPU was loaded."""
    phase, rows, cpu = "idle", {"idle": [], "load": []}, None
    for line in opened(path):
        if line.startswith("load start cpu="):
            phase, cpu = "load", int(line.split("=")[1])
        elif line.startswith("load end"):
            phase = "after"
        elif phase in rows and re.match(r"^\d{6,7} \d{6,7} ", line):
            rows[phase].append([int(x) for x in line.split()])
    rise = [statistics.median(r[q] for r in rows["load"][2:]) - statistics.median(r[q] for r in rows["idle"]) for q in range(32)]
    top = sorted(range(32), key=lambda q: -rise[q])[:2]
    siblings = {cpu, (cpu + 16) % 32}
    if COLUMN_ORDER[top[0]] != cpu:
        sys.exit(f"loaded CPU {cpu}, but the column that rose most is that of CPU {COLUMN_ORDER[top[0]]}")
    return {"loaded_cpu": cpu, "columns_that_rose_most": top, "their_cpus": [COLUMN_ORDER[q] for q in top], "core_of_loaded_cpu": sorted(siblings),
            "rise_mhz": [round(rise[q] / 1000) for q in top], "idle_rows": len(rows["idle"]), "load_rows": len(rows["load"])}


main()
