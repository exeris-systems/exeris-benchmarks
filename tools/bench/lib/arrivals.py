#!/usr/bin/env python3
"""arrivals.py <tcpdump -tt -q text> <tcpdump stderr> <requested rate>: arrival pattern of request packets.

Prints one JSON object: gaps between consecutive packets as a histogram, packets per 100 us and per
1 ms bin with their index of dispersion (variance / mean; 1 for Poisson arrivals, 0 for an even
stream), the share of gaps of 20 us or less, and how far the arrivals stray from an even schedule at the
requested rate (schedule_deviation_ms: latest minus earliest, against packet n due at n / rate).
Diagnostic only.
"""
import collections
import json
import re
import statistics
import sys

times, ports = [], collections.Counter()
for line in open(sys.argv[1]):
    m = re.match(r"(\d+\.\d+) .*?\.(\d+) > ", line)
    if m:
        times.append(float(m.group(1)))
        ports[m.group(2)] += 1
if len(times) < 1000:
    sys.exit(f"ERROR: {len(times)} packets")
log = open(sys.argv[2]).read()
dropped = re.search(r"(\d+) packets dropped by kernel", log)
times.sort()
span = times[-1] - times[0]
gaps = [(b - a) * 1e6 for a, b in zip(times, times[1:])]
edges = [0, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000]
gap_hist = collections.OrderedDict()
for low, high in zip(edges, edges[1:] + [None]):
    key = f"{low}-{high}us" if high else f"{low}us+"
    gap_hist[key] = round(sum(1 for g in gaps if g >= low and (high is None or g < high)) / len(gaps), 4)


def bins(width_us):
    count = collections.Counter(int((t - times[0]) * 1e6 // width_us) for t in times)
    total = int(span * 1e6 // width_us)
    values = [count.get(i, 0) for i in range(total)]
    mean = statistics.fmean(values)
    ordered = sorted(values)
    return {
        "mean": round(mean, 3), "dispersion": round(statistics.pvariance(values) / mean, 3),
        "empty_share": round(values.count(0) / total, 4), "p50": ordered[total // 2],
        "p99": ordered[int(total * 0.99)], "max": ordered[-1],
        "share_of_packets_in_bins_over_twice_mean": round(sum(v for v in values if v > 2 * mean) / len(times), 4),
    }


rate = float(sys.argv[3])
stray = [t - times[0] - n / rate for n, t in enumerate(times)]
gaps.sort()
print(json.dumps({
    "kind": "request-arrivals", "packets": len(times), "seconds": round(span, 3), "rate": round(len(times) / span, 1),
    "requested_rate": rate, "connections_seen": len(ports),
    "schedule_deviation_ms": round((max(stray) - min(stray)) * 1e3, 3),
    "dropped_by_kernel": int(dropped.group(1)) if dropped else None,
    "gap_us": {"p10": round(gaps[len(gaps) // 10], 1), "p50": round(gaps[len(gaps) // 2], 1),
               "p90": round(gaps[len(gaps) * 9 // 10], 1), "p99": round(gaps[len(gaps) * 99 // 100], 1),
               "max": round(gaps[-1], 1)},
    "gap_share": gap_hist, "share_of_gaps_up_to_20us": round(sum(1 for g in gaps if g <= 20) / len(gaps), 4),
    "per_100us": bins(100), "per_1ms": bins(1000),
}, indent=2))
