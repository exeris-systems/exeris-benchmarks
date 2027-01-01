#!/usr/bin/env python3
"""User CPU time per request by frame, two servers of one run-transport-cost-diagnostic.sh --profile run.

cpu-profile.py <run-dir> <server A> <server B> <profile seconds> [rows] [frame to open up]

self  = time in the frame itself; total = in it or in what it calls (once per stack).
Every start is listed: a difference counts only where the starts of A and B do not overlap ("apart").
With a frame named, the callers of that frame are listed instead.
"""
import collections
import glob
import json
import os
import re
import sys

LABEL = "DIAGNOSTIC ONLY - not a benchmark result, not a comparison"


def frames(stack):
    # Hidden classes and lambdas carry an address or a number that differs between processes.
    return [re.sub(r"(\$\$Lambda|LambdaForm\$\w+|\$\$Hidden|\$Proxy)[.$/+\w]*", r"\1", re.sub(r"_\[\w\]$", "", f)) for f in stack.split(";")]


def read(path, requests, opened):
    own, total, threads, samples = (collections.Counter() for _ in range(4))
    for line in open(path, encoding="utf8", errors="replace"):
        stack, _, n = line.rstrip("\n").rpartition(" ")
        thread, *stack = frames(stack)
        n = int(n)
        samples["all"] += n
        # "[reactor-1 tid=77]" -> "reactor"
        threads[re.sub(r"[-#/]?\d+$", "", re.sub(r"^\[|\s*tid=\d+|\]$", "", thread)) or thread] += n
        if not stack:
            continue
        if opened:
            for i, f in enumerate(stack):
                if f == opened:
                    own[stack[i - 1] if i else "(top)"] += n
                    break
            continue
        own[stack[-1]] += n
        for f in set(stack):
            total[f] += n
    us = lambda c: {k: v * 1000 / requests for k, v in c.items()}  # one sample = 1 ms
    return us(own), us(total), us(threads), us(samples)


def main():
    run, a, b, seconds = sys.argv[1:4] + [int(sys.argv[4])]
    rows, opened = int(sys.argv[5]) if len(sys.argv) > 5 else 30, sys.argv[6] if len(sys.argv) > 6 else ""
    starts = {a: [], b: []}
    for path in sorted(glob.glob(os.path.join(run, "*", "diagnostic.json")), key=lambda p: int(re.match(r"\d+", os.path.basename(os.path.dirname(p)))[0])):
        d = json.load(open(path))
        if d["server"] in starts:
            rate = d["requests"] / d["window_seconds"]
            starts[d["server"]].append((d, read(os.path.join(os.path.dirname(path), "user.collapsed"), rate * seconds, opened)))
    if not starts[a] or not starts[b]:
        sys.exit("ERROR: a server has no profiled start")
    print(LABEL, f"\nA = {a}, B = {b}; us of user CPU time per request, one value per start")
    for name in (a, b):
        for d, p in starts[name]:
            print(f"  {name} start {d['trial']}: /proc user {d['cpu_us_per_request']['user']}, profile {p[3]['all']:.1f},"
                  f" futex {d['syscalls_per_request']['by_name'].get('futex', 0)}")
    for title, i in (("callers of " + opened, 0),) if opened else (("thread", 2), ("self", 0), ("total", 1)):
        out = []
        for k in {k for n in starts for _, p in starts[n] for k in p[i]}:
            x, y = ([p[i].get(k, 0) for _, p in starts[n]] for n in (a, b))
            apart = "apart" if max(x) < min(y) or max(y) < min(x) else ""
            out.append((sum(y) / len(y) - sum(x) / len(x), k, x, y, apart))
        print(f"\n== {title}\n{'B-A':>7}  {'A':<24} {'B':<24} {'':<5} frame")
        for d, k, x, y, apart in sorted(out, key=lambda r: -abs(r[0]))[:rows]:
            print(f"{d:+7.2f}  {' '.join('%.2f' % v for v in x):<24} {' '.join('%.2f' % v for v in y):<24} {apart:<5} {k}")


main()
