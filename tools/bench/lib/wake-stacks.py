#!/usr/bin/env python3
"""wake-stacks.py <stacks> <thread counters> <seconds> <rate> [system calls]: where the server's threads wake other threads from.

<stacks>          `perf script -F comm,tid,time,trace,ip,sym` of sched:sched_waking recorded with call graphs on the server
<thread counters> bench_thread_counters of the server, for the names of its threads
<system calls>    `perf script -F tid,time,trace` of raw_syscalls:sys_enter of the server over the same seconds. With it,
                  "woken_threads" says for every woken thread of the server what it did between the futex wait a
                  wake-up ended and its next futex wait: a wake-up is "without_work" when the thread made no system
                  call other than futex in between. On this workload every task makes one, so that is a thread woken
                  and parked again without running a task; it is a count of system calls, not of tasks.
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
syscalls = sys.argv[5] if len(sys.argv) > 5 else None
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


# The frames between the wake-up and the code that asked for it.
PLUMBING = {"pthread_cond_signal", "Unsafe_Unpark", "jdk.internal.misc.Unsafe.unpark", "java.util.concurrent.locks.LockSupport.unpark",
            "java.util.concurrent.ForkJoinPool.signalWork", "java.util.concurrent.ForkJoinPool.execute",
            "java.util.concurrent.ForkJoinPool.externalPush", "java.util.concurrent.ForkJoinPool.poolSubmit",
            "java.lang.VirtualThread.unpark", "java.lang.VirtualThread.submitRunContinuation",
            "java.lang.VirtualThread.externalSubmitRunContinuationOrThrow", "java.lang.VirtualThread.lazySubmitRunContinuation"}
pairs = collections.defaultdict(collections.Counter)
woken = collections.defaultdict(list)  # thread id -> (time, the waking thread, the code that asked)
head, frames, at, to = None, [], None, None


def close():
    if head:
        pairs[head][tuple(frames[:DEPTH])] += 1
        if at is not None and to in names:
            woken[to].append((at, head[0], next((f for f in frames if f not in PLUMBING), "no frame")))


for line in open(stacks, encoding="utf-8", errors="replace"):
    m = re.match(r"(\S.*?)\s+(\d+)\s+(?:(\d+\.\d+):\s+)?comm=(.*) pid=(\d+) prio=", line)
    if m:
        close()
        to, at = int(m[5]), float(m[3]) if m[3] else None
        head = (group(names.get(int(m[2]), m[1])), group(names[to]) if to in names else "outside: " + group(m[4]))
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
out = {"kind": "wake-stacks", "seconds": float(seconds), "pairs": [r for r in rows if r["per_request"] >= 0.0005]}

if syscalls:
    FUTEX, WAITS = 202, {0, 9}  # x86-64; FUTEX_WAIT and FUTEX_WAIT_BITSET without the private and clock bits
    calls = collections.defaultdict(list)  # thread id -> (time, is a futex wait, is another futex call)
    for line in open(syscalls, encoding="utf-8", errors="replace"):
        m = re.match(r"\s*(\d+)\s+(\d+\.\d+):\s+NR (\d+) \(([0-9a-f]+), ([0-9a-f]+)", line)
        if m and int(m[1]) in names:
            futex = int(m[3]) == FUTEX
            calls[int(m[1])].append((float(m[2]), futex and (int(m[5], 16) & 0x7f) in WAITS, futex))
    if not calls or not woken:
        sys.exit("ERROR: no system call or no timed wake-up of the server was recorded")
    start = max(min(c[0][0] for c in calls.values()), min(w[0][0] for w in woken.values()))
    end = min(max(c[-1][0] for c in calls.values()), max(w[-1][0] for w in woken.values()))
    covered = float(rate) * (end - start)
    if covered <= 0:
        sys.exit("ERROR: the two recordings do not overlap")
    tally = collections.defaultdict(lambda: [0, 0])  # (woken, waker, asked by) -> wake-ups, without work
    unwoken = collections.Counter()
    for tid, events in calls.items():
        waits = [i for i, e in enumerate(events) if e[1] and start <= e[0] <= end]
        wakes, w = sorted(woken.get(tid, ())), 0
        for i, j in zip(waits, waits[1:]):
            t0, t1 = events[i][0], events[j][0]
            while w < len(wakes) and wakes[w][0] <= t0:
                w += 1
            if w < len(wakes) and wakes[w][0] < t1:
                key = (group(names[tid]), wakes[w][1], wakes[w][2])
                tally[key][0] += 1
                tally[key][1] += not any(not e[2] for e in events[i + 1:j])
            else:
                unwoken[group(names[tid])] += 1
    by_thread = collections.defaultdict(lambda: [0, 0])
    for (thread, _, _), (n, empty) in tally.items():
        by_thread[thread][0] += n
        by_thread[thread][1] += empty
    out["woken_threads"] = {
        "seconds": round(end - start, 3),
        "threads": [{"thread": t, "wakeups_per_request": round(n / covered, 4), "without_work_per_request": round(e / covered, 4),
                     "waits_ended_without_a_wakeup_per_request": round(unwoken[t] / covered, 4)}
                    for t, (n, e) in sorted(by_thread.items(), key=lambda kv: -kv[1][0]) if n / covered >= 0.0005],
        "by_cause": [{"thread": t, "woken_by": a, "asked_by": b, "wakeups_per_request": round(n / covered, 4),
                      "without_work_per_request": round(e / covered, 4)}
                     for (t, a, b), (n, e) in sorted(tally.items(), key=lambda kv: -kv[1][0]) if n / covered >= 0.0005],
    }
print(json.dumps(out, indent=2))
