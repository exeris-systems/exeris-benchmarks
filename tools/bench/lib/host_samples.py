"""Logs of `pve-thread-layout.sh cpu-time`: which guest role comes from which host, and the clock and
interrupt time of a host over a measurement window. Used by attach-host-virtio-cpu.sh and transport-cost.py."""
import re
import sys

ROLES = ("sut", "db", "loadgen", "all")
MAX_GAP_US = 3_000_000


def parse(path):
    log = {"path": path, "clk_tck": None, "layout": {}, "samples": {}, "clock": [], "host": []}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            f = line.split()
            if line.startswith("# host-virtio-cpu v1"):
                log["clk_tck"] = int(re.search(r"clk_tck=(\d+)", line).group(1))
            elif line.startswith("# layout ") and len(f) == 5:
                log["layout"][f[3]] = [int(c) for c in f[4].split(",")]
            elif len(f) == 9 and f[0] == "sample":
                log["samples"].setdefault(f[3], []).append(f)
            elif len(f) > 2 and f[0] == "clock":
                # A line cut off when the sampler was stopped must not pass for a slow CPU.
                if line.endswith("\n"):
                    log["clock"].append((int(f[1]), {int(c): int(k) for c, k in (x.split(":") for x in f[2:])}))
            elif len(f) >= 10 and f[0] == "host" and line.endswith("\n"):
                log["host"].append((int(f[1]), [int(x) for x in f[2:]]))
    if not log["clk_tck"] or not log["samples"]:
        sys.exit("ERROR: no samples of `pve-thread-layout.sh cpu-time` in " + path)
    log["clock"].sort(key=lambda r: r[0])
    log["host"].sort(key=lambda r: r[0])
    return log


def by_role(specs):
    """{role: log}. A spec is a log, or <role>[,<role>...]=<log> to take only those roles from it: with the
    roles on three hosts, the log of one host may also hold idle guests of the same roles."""
    chosen = {}
    for spec in specs:
        named = re.fullmatch(r"((?:%s)(?:,(?:%s))*)=(.+)" % (("|".join(ROLES),) * 2), spec)
        log = parse(named.group(2) if named else spec)
        for role in (named.group(1).split(",") if named else log["samples"]):
            if role not in log["samples"]:
                sys.exit(f"ERROR: no samples of {role} in {log['path']}")
            if role in chosen:
                sys.exit(f"ERROR: samples of {role} in two logs: name the role's log as {role}=<file>")
            chosen[role] = log
    return chosen


def covering(rows, start, end):
    """The rows from the last at or before start to the first at or after end, or None when they do not cover it."""
    first = max((i for i, r in enumerate(rows) if r[0] <= start), default=None)
    last = min((i for i, r in enumerate(rows) if r[0] >= end), default=None)
    if first is None or last is None or last - first < 2:
        return None
    used = rows[first:last + 1]
    return None if max(b[0] - a[0] for a, b in zip(used, used[1:])) > MAX_GAP_US else used


def sut_cpus(logs, guest_cpus=None):
    """(log, host CPUs of the target's vCPUs). In the single guest they are a part of its vCPUs."""
    if "sut" in logs:
        return logs["sut"], logs["sut"]["layout"].get("sut")
    log = logs.get("all")
    layout = log and log["layout"].get("all")
    if not layout or not guest_cpus:
        return log, None
    wanted = []
    for part in guest_cpus.split(","):
        low, _, high = part.partition("-")
        wanted += range(int(low), int(high or low) + 1)
    return log, [layout[c] for c in wanted] if max(wanted) < len(layout) else None


def sut_clock(logs, start, end, guest_cpus=None):
    log, cpus = sut_cpus(logs, guest_cpus)
    used = covering(log["clock"], start, end) if log and cpus else None
    if not used or any(c not in row for _, row in used for c in cpus):
        return {"status": "not_recorded"}
    per_cpu = {c: sum(row[c] for _, row in used) / len(used) / 1000 for c in cpus}
    return {"status": "measured", "mean_mhz": round(sum(per_cpu.values()) / len(per_cpu), 1),
            "per_cpu_mean_mhz": {str(c): round(v, 1) for c, v in per_cpu.items()},
            "lowest_sample_mhz": round(min(row[c] for _, row in used for c in cpus) / 1000, 1), "samples": len(used),
            "source": "scaling_cur_freq of the host CPUs that run the target's vCPUs, read once a second"}


def host_interrupts(log, start, end, requests):
    """Interrupt time of the whole host; the guests see none of it."""
    used = covering(log["host"], start, end)
    if not used or not requests:
        return {"status": "not_recorded"}
    share = (end - start) / (used[-1][0] - used[0][0])
    us = lambda i: round((used[-1][1][i] - used[0][1][i]) * share / log["clk_tck"] * 1e6 / requests, 3)
    return {"status": "measured", "irq_us_per_request": us(5), "softirq_us_per_request": us(6),
            "scope": "whole host, from /proc/stat; includes other guests and is not part of the vhost figure"}
