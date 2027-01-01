#!/usr/bin/env python3
"""Per-thread scheduler counters of a target.

thread-counters.py summary <start> <end> <requests>   prints JSON; inputs of bench_thread_counters
thread-counters.py selectors <pid> <port>              prints, per epoll instance of the process, how many
    connections of that listening port, and how many other descriptors, are registered with it
thread-counters.py placement <trial-dir> <cores>      writes <trial-dir>/thread-placement.json
    <cores> maps the target's guest CPUs to physical cores, e.g. 0=2,1=3,2=2,3=3
    reads threads-watch: blocks of "at <epoch us>" and the lines of /proc/<pid>/task/*/stat
"""
import collections
import itertools
import json
import os
import re
import sys


def read(path):
    at, threads = None, collections.defaultdict(dict)
    for line in open(path, encoding="utf-8", errors="replace"):
        if line.startswith("at "):
            at = int(line.split()[1])
            continue
        m = re.match(r"/proc/\d+/task/(\d+)/(?:status|sched):([\w.]+)\s*:\s*(.*)", line)
        if m:
            threads[int(m[1])][m[2]] = m[3].strip()
    return at, threads


def summary(start, end, requests):
    t0, before = read(start)
    t1, after = read(end)
    if not before or not after or requests <= 0:
        return {"status": "not_measured", "reason": "no thread counters or no requests"}
    rows, total = [], collections.Counter()
    names = {"voluntary": "voluntary_ctxt_switches", "nonvoluntary": "nonvoluntary_ctxt_switches",
             "migrations": "se.nr_migrations"}
    for tid, row in sorted(after.items()):
        d = {k: int(row[f]) - int(before.get(tid, {}).get(f, 0)) for k, f in names.items() if f in row}
        total.update(d)
        if any(v / requests >= 0.0001 for v in d.values()):
            rows.append({"tid": tid, "name": row.get("Name"), "cpus_allowed": row.get("Cpus_allowed_list"),
                         **{f"{k}_per_request": round(v / requests, 4) for k, v in d.items()}})
    return {"status": "measured", "window_us": [t0, t1], "requests": requests,
            "note": "read from /proc before and after the window; threads that ended inside it are not counted",
            **{f"{k}_per_request": round(v / requests, 4) for k, v in total.items()},
            "cpus_allowed": sorted({r.get("Cpus_allowed_list") for r in after.values() if r.get("Cpus_allowed_list")}),
            "threads": rows}


def placement(directory, cores):
    core = dict(map(int, p.split("=")) for p in cores.split(","))
    samples, now = [], None
    for line in open(os.path.join(directory, "threads-watch"), encoding="utf-8", errors="replace"):
        if line.startswith("at "):
            now = {}
            samples.append(now)
            continue
        m = re.match(r"(\d+) \((.*)\) (.*)", line)
        if m and now is not None:
            f = m[3].split()
            now[int(m[1])] = (m[2], int(f[11]) + int(f[12]), int(f[36]))
    if len(samples) < 3:
        sys.exit("ERROR: fewer than three samples in threads-watch")
    first, last = samples[0], samples[-1]
    used = {t: last[t][1] - first[t][1] for t in last if t in first}
    hot = sorted(t for t, v in used.items() if v >= 0.01 * sum(used.values()))
    count, label = collections.Counter(), {}
    for t in hot:                                   # "<name>#<n>", n in order of thread id
        name = last[t][0]
        count[name] += 1
        label[t] = f"{name}#{count[name]}"
    whole = [s for s in samples if all(t in s for t in hot)]
    out = {"samples": len(whole), "cores": {str(k): v for k, v in core.items()}, "threads": {}, "same_core": {}, "same_cpu": {}}
    for t in hot:
        seen = [s[t][2] for s in whole]
        out["threads"][label[t]] = {
            "share_of_cpu_time": round(used[t] / sum(used.values()), 4),
            "cpu_share": {str(c): round(seen.count(c) / len(seen), 3) for c in sorted(core)},
            "moves_between_samples": sum(a != b for a, b in zip(seen, seen[1:]))}
    for a, b in itertools.combinations(hot, 2):
        pair = f"{label[a]} {label[b]}"
        out["same_core"][pair] = round(sum(core.get(s[a][2], -1) == core.get(s[b][2], -2) for s in whole) / len(whole), 3)
        out["same_cpu"][pair] = round(sum(s[a][2] == s[b][2] for s in whole) / len(whole), 3)
    json.dump(out, open(os.path.join(directory, "thread-placement.json"), "w"), indent=2)


def selectors(pid, port):
    client = set()
    for table in ("tcp", "tcp6"):
        for line in list(open(f"/proc/{pid}/net/{table}"))[1:]:
            f = line.split()
            if f[3] == "01" and int(f[1].rsplit(":", 1)[1], 16) == port:
                client.add(f"socket:[{f[9]}]")
    base, links, out = f"/proc/{pid}/fd", {}, []
    for fd in os.listdir(base):
        try:
            links[fd] = os.readlink(f"{base}/{fd}")
        except OSError:
            continue
    for fd in sorted((f for f, l in links.items() if l == "anon_inode:[eventpoll]"), key=int):
        registered = re.findall(r"^tfd:\s*(\d+)", open(f"/proc/{pid}/fdinfo/{fd}").read(), re.M)
        n = sum(links.get(t) in client for t in registered)
        out.append({"epoll_fd": int(fd), "client_connections": n, "other": len(registered) - n})
    return {"client_connections": len(client), "epolls": out}


if sys.argv[1] == "selectors":
    print(json.dumps(selectors(int(sys.argv[2]), int(sys.argv[3]))))
elif sys.argv[1] == "summary":
    print(json.dumps(summary(sys.argv[2], sys.argv[3], int(sys.argv[4])), indent=2))
else:
    placement(sys.argv[2], sys.argv[3])
