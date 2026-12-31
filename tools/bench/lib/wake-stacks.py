#!/usr/bin/env python3
"""wake-stacks.py <stacks> <thread counters> <seconds> <rate>: where the server's threads wake other threads from.

<stacks>          `perf script -F comm,tid,trace,ip,sym` of sched:sched_waking recorded with call graphs on the server
<thread counters> bench_thread_counters of the server, for the names of its threads
Prints one JSON object: for every pair of waking and woken thread (names lose their numbers), wake-ups per
request at <rate> and its most frequent stacks, innermost frame first, kernel frames left out. A Java frame
is the method a compilation started from: methods inlined into it have no frame of their own.
Diagnostic only.
"""
import collections
import json
import re
import sys

stacks, counters, seconds, rate = sys.argv[1:5]
requests = float(rate) * float(seconds)
group = lambda name: re.sub(r"\d+", "#", name)
TOP, DEPTH = 6, 24

names = {}
for line in open(counters, encoding="utf-8", errors="replace"):
    m = re.match(r"/proc/\d+/task/(\d+)/status:Name:\s*(.*)", line)
    if m:
        names[int(m[1])] = m[2].strip()


def frame(ip, sym):
    if int(ip, 16) >= 0xffff800000000000 or sym.startswith("[unknown]"):
        return None
    sym = re.sub(r"\+0x[0-9a-f]+$", "", sym)
    m = re.match(r"(?:\S+ )?([\w.$<>]+)\(.*\)$", sym)  # "void a.b.C.m(int)" of the JVM's perf map
    return m[1] if m else sym


pairs = collections.defaultdict(collections.Counter)
head, frames = None, []


def close():
    if head:
        pairs[head][tuple(frames[:DEPTH])] += 1


for line in open(stacks, encoding="utf-8", errors="replace"):
    m = re.match(r"(\S.*?)\s+(\d+)\s+comm=(.*) pid=(\d+) prio=", line)
    if m:
        close()
        head = (group(names.get(int(m[2]), m[1])), group(names[int(m[4])]) if int(m[4]) in names else "outside: " + group(m[3]))
        frames = []
        continue
    m = re.match(r"\s+([0-9a-f]+)\s+(.*\S)\s*$", line)
    if m and head:
        f = frame(m[1], m[2])
        if f:
            frames.append(f)
close()
if not pairs:
    sys.exit("ERROR: no wake-up with a stack was recorded")
rows = []
for (a, b), found in sorted(pairs.items(), key=lambda kv: -sum(kv[1].values())):
    n = sum(found.values())
    rows.append({"from": a, "to": b, "per_request": round(n / requests, 4), "wakeups": n,
                 "with_java_or_native_frames": round(sum(c for s, c in found.items() if s) / n, 4),
                 "stacks": [{"share": round(c / n, 4), "frames": list(s)} for s, c in found.most_common(TOP)]})
print(json.dumps({"kind": "wake-stacks", "seconds": float(seconds), "pairs": [r for r in rows if r["per_request"] >= 0.0005]}, indent=2))
