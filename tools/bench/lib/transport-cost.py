#!/usr/bin/env python3
"""Arithmetic of scripts/run-transport-cost-diagnostic.sh.

transport-cost.py trial <trial-dir> <request-bytes> <rate> <clk-tck>   writes <trial-dir>/diagnostic.json
transport-cost.py syscalls <dir> <requests per second>                 writes <dir>/syscalls-per-request.json
transport-cost.py series <trial-dir>                                   writes <trial-dir>/series.csv from samples/*
transport-cost.py summary <run-dir>                                    writes <run-dir>/DIAGNOSTIC.md
transport-cost.py vhost <run-dir> [role=]<samples>...                  adds the host's vhost time per request
                                                                       and the clock of the SUT's host cores
    <samples> is the output of `pve-thread-layout.sh cpu-time`, taken on the host over the whole run

Inputs of a trial, all read on the target's host:
  http-start.ss, http-end.ss   `ss -tinHO` of the target's client connections, first line "at <epoch us>"
  db-start.ss, db-end.ss       the same for the target's connections to PostgreSQL; absent in a sample
  stat-start, stat-end         /proc/<pid>/stat at the same two moments
  cpus-start, cpus-end         per-CPU lines of /proc/stat at the same two moments
  threads-start, threads-end   /proc/<pid>/task/*/stat, kept for reading by hand
  perf.csv                     `perf stat -x,` of the later system-call window
  perf-window                  epoch us at the start and the end of that window
"""
import glob
import json
import math
import os
import re
import subprocess
import sys

LABEL = "DIAGNOSTIC ONLY - not a benchmark result, not a comparison"
COUNTERS = ("segs_out", "segs_in", "data_segs_out", "data_segs_in", "bytes_received", "bytes_sent")


def sockets(path):
    lines = open(path).read().splitlines()
    at = int(lines[0].split()[1])
    out = {}
    for line in lines[1:]:
        fields = line.split()
        # A counter that is still zero is left out by ss.
        out[(fields[3], fields[4])] = {
            k: int(m.group(1)) if (m := re.search(rf"(?<!\S){k}:(\d+)", line)) else 0 for k in COUNTERS}
    return at, out


def delta(directory, name, fixed, replaced=False):
    """replaced: connections may close and others open inside the window. A new one is counted from its
    first byte; what a closed one carried between the start of the window and its end is not counted,
    so the totals are then a lower bound and the caller counts requests another way."""
    t0, before = sockets(os.path.join(directory, name + "-start.ss"))
    t1, after = sockets(os.path.join(directory, name + "-end.ss"))
    if not replaced and (set(before) - set(after) or (fixed and set(after) - set(before))):
        sys.exit(f"ERROR: {name} connections changed inside the window; the counters do not cover it")
    if replaced and len(before) != len(after):
        sys.exit(f"ERROR: {name} connections went from {len(before)} to {len(after)} inside the window")
    zero = dict.fromkeys(COUNTERS, 0)
    total = {k: sum(row[k] - before.get(c, zero)[k] for c, row in after.items()) for k in COUNTERS}
    return (t1 - t0) / 1e6, total, before, after


# The thresholds below are in force since this date. Their basis is the calibration against an endpoint
# without database access (32 windows at 20,000 and 12,000 requests a second, both runtimes): no blocked
# time in any window, a rate error of at most 0.001 % for even starts, a deviation of up to 5.5 ms.
GATE_BASIS = {"in_force_since": "2027-01-01",
              "calibration": ["20270101-floor-20000", "20270101-floor-12000"],
              "interim": ["deviation_max_ms"],
              "before": {"rate_error_max_pct": 0.5, "deviation_max_ms": 5, "blocked_max_ms_per_s": 1,
                         "rule": "one gate: every threshold required"}}


def schedule_lag(generator, arrivals, health):
    """The gate on the generator's schedule; the thresholds are the script's (see its header).

    gate and failed say whether the window's CPU cost is valid: the rate error and the generator's
    health. latency says whether its latency is: the same, and the deviation and the blocked time.
    """
    if not arrivals:
        return {"gate": "not_measured", "reason": "no capture of arrivals"}
    random = generator.endswith("-random")
    env = lambda name, default: float(os.environ.get("BENCH_SCHEDULE_" + name, default))
    limit = {"rate_error_max_pct": env("RANDOM_RATE_ERROR_MAX_PCT", 0.5) if random else env("RATE_ERROR_MAX_PCT", 0.05),
             "deviation_max_ms": env("DEVIATION_MAX_MS", 8), "blocked_max_ms_per_s": env("BLOCKED_MAX_MS_PER_S", 1)}
    if random:
        # Three standard errors of the count of random starts.
        limit["rate_error_max_pct"] = round(limit["rate_error_max_pct"] + 300 / arrivals["packets"] ** 0.5, 3)
    out = {"rate_error_pct": round(abs(arrivals["rate"] / arrivals["requested_rate"] - 1) * 100, 3),
           # Random starts wander from an even schedule by design, so their deviation is no lag.
           "deviation_ms": None if random else arrivals.get("schedule_deviation_ms"),
           "blocked_ms_per_s": None, "thresholds": limit, "thresholds_basis": GATE_BASIS}
    if health and health.get("measured_seconds"):
        out["blocked_ms_per_s"] = round(health["blocked_time_ms"] / health["measured_seconds"], 4)
    # Hyperfoil's report is the only evidence of its errors; a window without it is not known to be sound.
    if generator.startswith("hyperfoil") and not health:
        out["generator_health"] = "missing"
    elif health and health.get("connection_errors", 0) > health.get("connection_errors_allowed", 0):
        out["generator_health"] = "connection_errors"
    else:
        out["generator_health"] = "ok"
    over = lambda value, threshold: [value] if out[value] is not None and out[value] > limit[threshold] else []
    failed = over("rate_error_pct", "rate_error_max_pct") + ([] if out["generator_health"] == "ok" else ["generator_health"])
    late = failed + over("deviation_ms", "deviation_max_ms") + over("blocked_ms_per_s", "blocked_max_ms_per_s")
    return {**out, "failed": failed, "gate": "fail" if failed else "pass",
            "latency": {"valid": not late, "failed": late}}


def per_request(total, requests):
    r = {k: round(v / requests, 4) for k, v in total.items()}
    return {"segments_sent": r["segs_out"], "segments_received": r["segs_in"],
            "segments_with_data_sent": r["data_segs_out"], "segments_with_data_received": r["data_segs_in"],
            "segments_without_data_sent": round(r["segs_out"] - r["data_segs_out"], 4),
            "bytes_sent": round(r["bytes_sent"], 1), "bytes_received": round(r["bytes_received"], 1)}


def cpu_list(text):
    parts = [p.split("-") for p in text.split(",")]
    return [c for p in parts for c in range(int(p[0]), int(p[-1]) + 1)]


def target_cpus(directory, requests, clk_tck):
    """Everything that ran on the target's CPUs, interrupt work included, per request."""
    names = ("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal")
    sut = json.load(open(os.path.join(directory, "trial.json")))["guest_cpus"]["sut"]
    def read(name):
        rows = {l.split()[0]: list(map(int, l.split()[1:9])) for l in open(os.path.join(directory, name))}
        return [sum(rows[f"cpu{c}"][i] for c in cpu_list(sut)) for i in range(8)]
    d = dict(zip(names, (b - a for a, b in zip(read("cpus-start"), read("cpus-end")))))
    return {"us_per_request": {k: round(d[k] / clk_tck * 1e6 / requests, 2)
                               for k in ("user", "system", "irq", "softirq")},
            "busy_pct": round(100 * (1 - (d["idle"] + d["iowait"]) / sum(d.values())), 2),
            "steal_pct": round(100 * d["steal"] / sum(d.values()), 3)}


def perf_counts(directory):
    """(seconds, calls of any kind, calls by name) of bench_count_syscalls."""
    began, ended = map(int, open(os.path.join(directory, "perf-window")).read().split())
    calls = {}
    for line in open(os.path.join(directory, "perf.csv")):
        f = line.strip().split(",")
        if line.startswith("#") or len(f) < 5:
            continue
        if not f[0].isdigit():
            sys.exit(f"ERROR: perf counted nothing for {f[2]}: {f[0]}")
        if float(f[4]) < 99.9:
            sys.exit(f"ERROR: perf counted {f[2]} for only {f[4]} % of the window")
        calls[f[2].split(":")[1].replace("sys_enter_", "")] = int(f[0])
    if "sys_enter" not in calls:
        sys.exit("ERROR: perf.csv lacks raw_syscalls:sys_enter")
    return (ended - began) / 1e6, calls.pop("sys_enter"), calls


def calls_per_request(total, calls, requests):
    by_name = {k: round(v / requests, 4) for k, v in sorted(calls.items(), key=lambda i: -i[1]) if v}
    by_name["other"] = round((total - sum(calls.values())) / requests, 4)
    return {"total": round(total / requests, 4), "by_name": by_name}


def syscalls(directory, rate):
    """The window after a measurement of run-entity-read-by-id.sh.

    Tracing slows a saturated server down, so the driver's mean rate over its whole load is not the
    rate inside the window. The driver sends one request over and over: the bytes each connection has
    received are whole multiples of its size, and their greatest common divisor is that size.
    """
    seconds, total, calls = perf_counts(directory)
    span, http, before, after = delta(directory, "http", True)
    size = math.gcd(*(row["bytes_received"] for row in (*before.values(), *after.values())))
    if len(after) < 8 or size < 16:
        sys.exit(f"ERROR: the size of a request cannot be told from {len(after)} connections ({size} bytes)")
    inside = http["bytes_received"] / size / span
    if not 0.5 < inside / rate < 1.2:
        sys.exit(f"ERROR: {inside:.0f} requests/s in the window, {rate:.0f} over the whole load")
    json.dump({"status": "measured", "window_seconds": round(seconds, 3), "requests_per_second": round(inside, 1),
               "requests_per_second_whole_load": rate, "request_bytes": size,
               "note": "separate load after the measurement window; requests counted from the bytes the server received in the window",
               **calls_per_request(total, calls, inside * seconds)},
              open(os.path.join(directory, "syscalls-per-request.json"), "w"), indent=2)


def trial(directory, request_bytes, rate, clk_tck):
    meta = json.load(open(os.path.join(directory, "trial.json")))
    # Hyperfoil reuses its most recently used connection, so the others stay idle; a server with an idle
    # timeout closes those, Hyperfoil opens new ones, and the busy ones go idle in turn. wrk2 keeps every
    # connection busy: there a change is an error.
    seconds, http, before, after = delta(directory, "http", True, meta.get("generator", "").startswith("hyperfoil"))
    window0 = sockets(os.path.join(directory, "http-start.ss"))[0]
    # Every request of the driver is the same bytes, so received bytes count requests exactly.
    for row in list(before.values()) + list(after.values()):
        if row["bytes_received"] % request_bytes:
            sys.exit(f"ERROR: a connection received {row['bytes_received']} bytes, not a multiple of {request_bytes}")
    requests = counted = http["bytes_received"] // request_bytes
    replaced, source = len(set(before) - set(after)), "bytes received by the server's connections"
    if replaced:
        # The closed connections took their counters with them. Hyperfoil's own count over its whole test
        # phase gives the rate; the schedule-lag gate is what holds it even inside the phase.
        health = os.path.join(directory, "generator.json")
        health = json.load(open(health)) if os.path.exists(health) and os.path.getsize(health) else {}
        if not health.get("requests") or not health.get("measured_seconds"):
            sys.exit(f"ERROR: {replaced} http connections were replaced inside the window and the generator reported no count")
        requests = round(health["requests"] / health["measured_seconds"] * seconds)
        source = "the generator's count over its test phase, as a rate; connections were replaced inside the window"
        if counted > requests * 1.002:
            sys.exit(f"ERROR: the server's connections received {counted} requests, the generator's rate gives {requests}")
    achieved = requests / seconds
    if not requests or abs(achieved / rate - 1) > 0.02:
        sys.exit(f"ERROR: {achieved:.0f} requests/s in the window, {rate} asked for; the rate was not held")
    db, db_before, db_after = None, (), ()
    if "sample" not in json.load(open(os.path.join(directory, "trial.json"))):
        _, db, db_before, db_after = delta(directory, "db", False)

    def cpu(name):
        fields = open(os.path.join(directory, name)).read().rsplit(")", 1)[1].split()
        return int(fields[11]), int(fields[12])
    (u0, s0), (u1, s1) = cpu("stat-start"), cpu("stat-end")
    micros = lambda ticks: round(ticks / clk_tck * 1e6 / requests, 2)

    whole = target_cpus(directory, requests, clk_tck)
    elapsed, total, calls = perf_counts(directory)
    traced = achieved * elapsed
    # Each segment with data leaves through a call of its own unless calls are batched in io_uring.
    if "io_uring_enter" not in {k for k, v in calls.items() if v} and \
            total / traced < 0.98 * (http["data_segs_out"] + (db["data_segs_out"] if db else 0)) / requests:
        sys.exit("ERROR: fewer system calls than segments sent; the two windows do not describe the same load")
    counters = {}
    ends = [os.path.join(directory, "thread-counters-" + n) for n in ("start", "end")]
    if all(map(os.path.exists, ends)):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "thread-counters.py")
        counters = {"thread_counters": json.loads(subprocess.check_output([sys.executable, script, "summary", *ends, str(requests)]))}
    selectors = os.path.join(directory, "selectors.json")
    if os.path.exists(selectors) and os.path.getsize(selectors):
        counters["connections_per_selector"] = "/".join(
            str(e["client_connections"]) for e in json.load(open(selectors))["epolls"] if e["client_connections"])
    # The arrival pattern of the requests and the generator's own figures, when the run recorded them.
    for name, key in (("arrivals.json", "arrivals"), ("generator.json", "generator_health")):
        path = os.path.join(directory, name)
        if os.path.exists(path) and os.path.getsize(path):
            counters[key] = json.load(open(path))
    counters["schedule_lag"] = schedule_lag(meta.get("generator", "wrk2"), counters.get("arrivals"), counters.get("generator_health"))
    handoffs = os.path.join(directory, "handoffs.json")
    if os.path.exists(handoffs) and os.path.getsize(handoffs):
        counters["handoffs"] = json.load(open(handoffs))
    if "arrivals" in counters:
        a = counters["arrivals"]
        counters["arrivals"] = {
            "seconds": a["seconds"], "rate": a["rate"], "dropped_by_kernel": a["dropped_by_kernel"],
            "connections_seen": a["connections_seen"], "schedule_deviation_ms": a.get("schedule_deviation_ms"),
            "dispersion_per_1ms": a["per_1ms"]["dispersion"], "dispersion_per_100us": a["per_100us"]["dispersion"],
            "share_of_gaps_up_to_20us": a["share_of_gaps_up_to_20us"], "gap_us": a["gap_us"], "gap_share": a["gap_share"],
            "p99_per_1ms": a["per_1ms"]["p99"], "empty_100us_share": a["per_100us"]["empty_share"]}
    json.dump({
        "kind": "diagnostic", "label": LABEL, "diagnostic_mode": "transport-cost",
        "comparison_eligible": False, **meta,
        "window_us": [window0, window0 + round(seconds * 1e6)], "requested_rate": rate, "achieved_rate": round(achieved, 1),
        "window_seconds": round(seconds, 3), "requests": requests, "requests_from": source,
        "syscall_window_seconds": round(elapsed, 3),
        "client_connections": len(after),
        # Connections that carried at least one request in the CPU window.
        "client_connections_used": sum(1 for c, row in after.items() if row["bytes_received"] > before.get(c, {}).get("bytes_received", 0)),
        "client_connections_replaced": replaced,
        "db_connections": [len(db_before), len(db_after)] if db else None,
        # Segments and bytes of the connections that lasted, over the requests those carried.
        "client_side_per_request": per_request(http, counted),
        "database_side_per_request": per_request(db, requests) if db else None,
        "syscalls_per_request": calls_per_request(total, calls, traced),
        "cpu_us_per_request": {"user": micros(u1 - u0), "system": micros(s1 - s0)},
        "target_cpus": whole, **counters,
    }, open(os.path.join(directory, "diagnostic.json"), "w"), indent=2)


def vhost(directory, *samples):
    """CPU time of each guest's vhost threads, which the guest does not see, over the CPU window; and the
    clock of the target's host cores. With the roles on three hosts: sut=<log> db=<log> loadgen=<log>."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import host_samples
    logs = host_samples.by_role(samples)
    rows_of = {role: [(int(f[1]), int(f[4]), int(f[5]), f[8]) for f in log["samples"][role]] for role, log in logs.items()}
    trials = sorted(glob.glob(os.path.join(directory, "*", "diagnostic.json")))
    of_series = sorted(glob.glob(os.path.join(directory, "*", "samples", "*", "diagnostic.json")))
    if not trials and not of_series:
        sys.exit("ERROR: no trial")
    unclocked = 0
    for path in trials + of_series:
        t = json.load(open(path))
        start, end = t["window_us"]
        out = {}
        for role, rows in rows_of.items():
            clk_tck = logs[role]["clk_tck"]
            first = max((i for i, r in enumerate(rows) if r[0] <= start), default=None)
            last = min((i for i, r in enumerate(rows) if r[0] >= end), default=None)
            used = rows[first:last + 1] if first is not None and last is not None else []
            if len(used) < 3 or max(b[0] - a[0] for a, b in zip(used, used[1:])) > 3e6:
                sys.exit(f"ERROR: {path}: the samples do not cover the window of {role}")
            if len({r[2] for r in used}) != 1 or any(r[3] != "ok" for r in used):
                sys.exit(f"ERROR: {path}: threads or pinning of {role} changed inside the window")
            def at(moment, a, b):
                return a[1] + (b[1] - a[1]) * (moment - a[0]) / (b[0] - a[0])
            ticks = at(end, used[-2], used[-1]) - at(start, used[0], used[1])
            out[role] = round(ticks / clk_tck * 1e6 / t["requests"], 2)
        t["host_vhost_us_per_request"] = out
        t["sut_clock"] = host_samples.sut_clock(logs, start, end, (t.get("guest_cpus") or {}).get("sut"))
        t["host_interrupts"] = {role: host_samples.host_interrupts(log, start, end, t["requests"]) for role, log in logs.items()}
        unclocked += t["sut_clock"]["status"] != "measured"
        json.dump(t, open(path, "w"), indent=2)
    if unclocked:
        print(f"CLOCK NOT RECORDED in {unclocked} of {len(trials + of_series)} window(s)")
    for one in sorted({os.path.dirname(os.path.dirname(os.path.dirname(p))) for p in of_series}):
        series(one)
    if trials:
        summary(directory)


def series(directory):
    out = ["start_s,user_us,system_us,futex,epoll_wait,epoll_ctl,syscalls,steal_pct,voluntary_switches,migrations,connections_per_selector,generator,dispersion_per_1ms,share_of_gaps_up_to_20us,connections_used,schedule_lag_gate,latency_valid"]
    samples = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(directory, "samples", "*", "diagnostic.json")))]
    if not samples:
        sys.exit("ERROR: no sample")
    clocked = any("sut_clock" in t for t in samples)
    out[0] += ",sut_clock_mhz" if clocked else ""
    for t in samples:
        calls = t["syscalls_per_request"]
        out.append(",".join(str(x) for x in (
            round((t["window_us"][0] - samples[0]["window_us"][0]) / 1e6), t["cpu_us_per_request"]["user"],
            t["cpu_us_per_request"]["system"], *(calls["by_name"].get(n, 0) for n in ("futex", "epoll_wait", "epoll_ctl")),
            calls["total"], t["target_cpus"]["steal_pct"], *(t.get("thread_counters", {}).get(n + "_per_request", "")
                                                            for n in ("voluntary", "migrations")), t.get("connections_per_selector", ""),
            t.get("generator", ""), *(t.get("arrivals", {}).get(n, "") for n in ("dispersion_per_1ms", "share_of_gaps_up_to_20us")),
            t.get("client_connections_used", ""), t.get("schedule_lag", {}).get("gate", ""),
            {True: "yes", False: "no"}.get(t.get("schedule_lag", {}).get("latency", {}).get("valid"), ""),
            *([t.get("sut_clock", {}).get("mean_mhz", "")] if clocked else []))))
    open(os.path.join(directory, "series.csv"), "w").write("\n".join(out) + "\n")


def summary(directory):
    trials = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(directory, "*", "diagnostic.json")))]
    if not trials:
        sys.exit("ERROR: no trial")
    out = [f"# {LABEL}", "",
           "Transport cost of each server at a fixed rate, one section per server. The rows describe how a "
           "server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative "
           "tables and CLAIMS.md.", "",
           f"Light contract request `{trials[0]['endpoint']}`, {trials[0]['client_connections']} connections, "
           f"topology `{trials[0]['topology']}`.", "",
           "Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side "
           "of each connection; a segment can carry up to 64 KB, no wire packet is counted. "
           "System calls: `perf stat` on the entry tracepoints of the server process, in a later window. "
           "User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. "
           "Target CPUs: `/proc/stat` over the same window, everything that ran on them.", ""]
    rows = [("TCP segments sent to the client", lambda t: t["client_side_per_request"]["segments_sent"]),
            ("- of these without data (pure ACK)", lambda t: t["client_side_per_request"]["segments_without_data_sent"]),
            ("TCP segments received from the client", lambda t: t["client_side_per_request"]["segments_received"]),
            ("Response bytes", lambda t: t["client_side_per_request"]["bytes_sent"]),
            ("TCP segments sent to PostgreSQL", lambda t: t["database_side_per_request"]["segments_sent"]),
            ("- of these without data (pure ACK) to PostgreSQL", lambda t: t["database_side_per_request"]["segments_without_data_sent"]),
            ("TCP segments received from PostgreSQL", lambda t: t["database_side_per_request"]["segments_received"]),
            ("System calls", lambda t: t["syscalls_per_request"]["total"])]
    for server in sorted({t["server"] for t in trials}):
        for rate in sorted({t["requested_rate"] for t in trials}):
            own = [t for t in trials if t["server"] == server and t["requested_rate"] == rate]
            if not own:
                continue
            names = sorted({n for t in own for n in t["syscalls_per_request"]["by_name"]},
                           key=lambda n: -max(t["syscalls_per_request"]["by_name"].get(n, 0) for t in own))
            table = rows + [(f"- `{n}`", lambda t, n=n: t["syscalls_per_request"]["by_name"].get(n, 0.0)) for n in names]
            table += [("User time, us", lambda t: t["cpu_us_per_request"]["user"]),
                      ("System time, us", lambda t: t["cpu_us_per_request"]["system"])]
            table += [(f"Target CPUs, {k}, us", lambda t, k=k: t["target_cpus"]["us_per_request"][k])
                      for k in ("user", "system", "softirq")]
            table += [("Target CPUs, steal %", lambda t: t["target_cpus"]["steal_pct"])]
            if all("host_vhost_us_per_request" in t for t in own):
                table += [(f"Host vhost threads of the {r} guest, us", lambda t, r=r: t["host_vhost_us_per_request"][r])
                          for r in own[0]["host_vhost_us_per_request"]]
            if any(t.get("sut_clock", {}).get("status") == "measured" for t in own):
                table += [("Clock of the target's host cores, MHz (not per request)", lambda t: t.get("sut_clock", {}).get("mean_mhz", "-"))]
            out += [f"## {server}, {rate} requests/s", "",
                    "| Per request | " + " | ".join(f"trial {t['trial']}" for t in own) + " |",
                    "|---|" + "---:|" * len(own)]
            out += [f"| {name} | " + " | ".join(str(get(t)) for t in own) + " |" for name, get in table] + [""]
    open(os.path.join(directory, "DIAGNOSTIC.md"), "w").write("\n".join(out))


if sys.argv[1] == "trial":
    trial(sys.argv[2], *map(int, sys.argv[3:6]))
elif sys.argv[1] == "syscalls":
    syscalls(sys.argv[2], float(sys.argv[3]))
elif sys.argv[1] == "series":
    series(sys.argv[2])
elif sys.argv[1] == "vhost":
    vhost(*sys.argv[2:])
else:
    summary(sys.argv[2])
