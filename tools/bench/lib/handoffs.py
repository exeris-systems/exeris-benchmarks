#!/usr/bin/env python3
"""handoffs.py <futex csv> <its seconds> <wake-ups> <their seconds> <thread counters> <pid> <rate>: who wakes whom.

<futex csv>       `perf stat --per-thread -x,` of syscalls:sys_enter_futex three times: all, waits, wakes
<wake-ups>        `perf script -F comm,pid,tid,trace` of sched:sched_waking recorded in the whole guest
<thread counters> bench_thread_counters of the server, for the names of its threads
Prints one JSON object, everything per request at <rate>: futex calls per named thread, and wake-ups
between named threads of the server and tasks outside it. Thread names lose their numbers, so the
threads of one pool are one row. A wake-up made from an interrupt is counted for the task it interrupted.
Diagnostic only.
"""
import collections
import json
import re
import sys

futex_csv, futex_seconds, wakeups, wake_seconds, counters, pid, rate = sys.argv[1:8]
futex_requests, wake_requests = float(rate) * float(futex_seconds), float(rate) * float(wake_seconds)
group = lambda name: re.sub(r"\d+", "#", name)

names = {}
for line in open(counters, encoding="utf-8", errors="replace"):
    m = re.match(r"/proc/\d+/task/(\d+)/status:Name:\s*(.*)", line)
    if m:
        names[int(m[1])] = m[2].strip()

# Rows are "<comm>-<tid>,<count>,,<event>,..."; the three events come in the order they were asked for.
seen, futex = collections.Counter(), collections.defaultdict(lambda: [0, 0, 0])
for line in open(futex_csv):
    cell = line.strip().split(",")
    m = re.match(r"(.*)-(\d+)$", cell[0]) if len(cell) > 3 and "sys_enter_futex" in cell[3] else None
    if m:
        tid = int(m[2])
        futex[group(names.get(tid, m[1]))][seen[tid]] += int(cell[1]) if cell[1].isdigit() else 0
        seen[tid] += 1
if not futex or set(seen.values()) != {3}:
    sys.exit("ERROR: the futex counts per thread are not three rows a thread")
threads = [{"thread": k, "futex": round(a / futex_requests, 4), "futex_wait": round(w / futex_requests, 4),
            "futex_wake": round(k2 / futex_requests, 4)} for k, (a, w, k2) in futex.items()]
threads.sort(key=lambda r: -r["futex"])

wakes = collections.Counter()
for line in open(wakeups, encoding="utf-8", errors="replace"):
    m = re.match(r"\s*(.*?)\s+(\d+)/(\d+)\s+comm=(.*) pid=(\d+) prio=", line)
    if not m:
        continue
    waker_comm, waker_pid, waker_tid, wakee_comm, wakee_tid = m[1], int(m[2]), int(m[3]), m[4], int(m[5])
    inside = (waker_pid == int(pid), wakee_tid in names)
    if any(inside):
        wakes[(group(names.get(waker_tid, waker_comm)) if inside[0] else "outside: " + group(waker_comm),
               group(names[wakee_tid]) if inside[1] else "outside: " + group(wakee_comm))] += 1
if not wakes:
    sys.exit("ERROR: no wake-up of or by the server was recorded")
rows = [{"from": a, "to": b, "per_request": round(n / wake_requests, 4)} for (a, b), n in wakes.most_common()]
print(json.dumps({
    "kind": "thread-handoffs", "futex_seconds": float(futex_seconds), "wakeup_seconds": float(wake_seconds),
    "futex_per_request": {"all": round(sum(r["futex"] for r in threads), 4), "wait": round(sum(r["futex_wait"] for r in threads), 4),
                          "wake": round(sum(r["futex_wake"] for r in threads), 4)},
    "threads": [r for r in threads if r["futex"] >= 0.0005],
    "wakeups_per_request": {"all": round(sum(wakes.values()) / wake_requests, 4),
                            "inside_server": round(sum(n for (a, b), n in wakes.items() if "outside: " not in a + b) / wake_requests, 4)},
    "wakeups": [r for r in rows if r["per_request"] >= 0.0005],
}, indent=2))
