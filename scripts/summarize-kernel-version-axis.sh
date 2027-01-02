#!/usr/bin/env bash
# Summarize a kernel-version-axis campaign: per-leg deltas, order balance, and eligibility.
#
# Reads only steps whose claim-status.json is comparison_eligible - a step that failed a precondition
# carries numbers that look fine and mean nothing, and run-comparative.sh can exit 0 on one.
#
# Three axes are reported, and on a DB-bound contract the last two are the ones that can answer a
# runtime question at all. Throughput is capped by whatever saturates first - when Postgres is the
# ceiling, every arm reports the database's number and the kernel is invisible. CPU per request is
# normalised by request, so it stays a property of the runtime even while throughput is externally
# pinned; RSS does not depend on throughput at all. A null on rps with a real delta on cpu/req is
# therefore not a contradiction - it is the expected shape of a DB-bound measurement.
#
# Every leg is reported with its A/B and B/A halves shown SEPARATELY as well as pooled. Order effect
# is not a footnote here: the two arms of a leg are measured one after the other on the same box, so
# a systematic drift between first-measured and second-measured shows up as a difference between the
# ab and ba deltas. If those two disagree in sign or differ by more than the effect being claimed,
# the pooled number is not a measurement of the kernel - it is a measurement of running order.
#
# One summary covers one hardware profile. Before anything is pooled, the profile is read from
# every step - its comparative-result.json and each target's result.json - and from the campaign's
# campaign-hardware-profile.json. If those name more than one profile the script prints which steps
# carry which profile and exits 3 without printing a single delta: two machines' trials of one leg
# are two results, and a pooled mean across them describes neither machine.
#
# The same isolation covers the topology, the execution path and the arm binaries: exit 3 as well
# when the set names two topologies, holds steps of both execution paths (comparative and
# exploratory-step.json), or holds one target_id with two staged_jar_sha256 values.
#
# EXPLORATORY CAMPAIGNS
# A campaign of execution path exploratory-role-hosts is headed "within-profile leg deltas,
# exploratory campaign, not a published claim". Per leg it prints the same quantities as above,
# pooled from comparison_eligible steps only and read from each trial's own result.json and
# resource-metrics.json, and no delta for a leg whose eligible steps cover one run order only or
# more than one benchmark commit. A step that cannot be read whole is unusable, not half pooled.
# Request errors are printed per arm and contract from every trial that has a result.json, by kind and
# whatever the step's status: a step that request errors keep out of the deltas still counts here.
# Each repeat's own values follow the pooled figures of a leg, one line per trial. Futex calls per request
# come from a trial's syscalls-per-request.json, voluntary context switches from its
# thread-counters.json; without the file the column reads "-". "1/3" and "3/3" are the first and the last
# third of the window, both divided by the window's mean rate because wrk reports no other.
# A trial with an erratum.json makes its step unusable.
# Usable leg steps that are not comparison_eligible are listed as excluded with their reasons.
# Usable debug-contract and single-arm steps are also printed as levels per arm. Unusable steps are
# listed with their reasons (a step directory without a readable exploratory-step.json is one), and so
# is every campaign-stop*.json. A campaign with neither campaign-end.json nor campaign-stop.json is
# said to be unfinished.
#
# Usage: scripts/summarize-kernel-version-axis.sh <campaign-dir> [--contract heavy|light]
# Exit:  0 summary printed, 2 usage, 3 the trial set is not one dataset (see above)

set -euo pipefail

CAMPAIGN_DIR="${1:-}"
[[ -n "$CAMPAIGN_DIR" && -d "$CAMPAIGN_DIR" ]] || { echo "usage: $0 <campaign-dir> [--contract <key>]" >&2; exit 2; }
CONTRACT_FILTER=""
[[ "${2:-}" == "--contract" ]] && CONTRACT_FILTER="${3:-}"

python3 - "$CAMPAIGN_DIR" "$CONTRACT_FILTER" <<'PY'
import json, os, re, sys, glob, math, statistics as st

campaign, contract_filter = sys.argv[1], sys.argv[2]

manifest_path = os.path.join(campaign, "kernel-version-axis-arms.json")
legs_meta = {}
arm_of_target = {}
if os.path.exists(manifest_path):
    m = json.load(open(manifest_path))
    for leg in m["legs"]:
        legs_meta[leg["leg"]] = leg
    for a in m["arms"]:
        arm_of_target[a["target_id"]] = a

def slug(leg):
    return leg.replace(" ", "").replace(">", "_").replace("-", "_")

def recorded_profiles(node, found):
    """Collect every hardware_profile value recorded anywhere in a result document."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "hardware_profile" and isinstance(value, str) and value:
                found.add(value)
            else:
                recorded_profiles(value, found)
    elif isinstance(node, list):
        for value in node:
            recorded_profiles(value, found)
    return found

# --- hardware-profile isolation: decided before any number is read --------------------------------
# Every step counts here, eligible or not and whatever --contract selects: a directory holding two
# profiles is a mixed dataset even if today's filter happens to look at one of them.
steps_by_profile = {}      # profile -> [step dir relative to the campaign]
unrecorded_steps = []
for cs in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*", "claim-status.json"))):
    step = os.path.dirname(cs)
    profiles = set()
    for doc in ("comparative-result.json",
                os.path.join("target-a", "result.json"),
                os.path.join("target-b", "result.json")):
        path = os.path.join(step, doc)
        if os.path.exists(path):
            try:
                recorded_profiles(json.load(open(path)), profiles)
            except (OSError, ValueError):
                pass
    rel = os.path.relpath(step, campaign)
    if not profiles:
        unrecorded_steps.append(rel)
    for profile in profiles:
        steps_by_profile.setdefault(profile, []).append(rel)

marker = {}
marker_profile = None
marker_path = os.path.join(campaign, "campaign-hardware-profile.json")
if os.path.exists(marker_path):
    marker = json.load(open(marker_path))
    marker_profile = marker.get("hardware_profile") or None

# --- exploratory steps: their profile, topology and arm binaries join the same isolation scan -------
def load_optional(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None

exploratory_steps = []     # (step dir relative to the campaign, document)
for es in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*", "exploratory-step.json"))):
    document = load_optional(es)
    if document is None:
        continue
    rel = os.path.relpath(os.path.dirname(es), campaign)
    exploratory_steps.append((rel, document))
    profile = document.get("hardware_profile")
    if profile and rel not in steps_by_profile.get(profile, []):
        steps_by_profile.setdefault(profile, []).append(rel)
        if rel in unrecorded_steps:
            unrecorded_steps.remove(rel)

topologies = set()
orchestrators = set()      # role host the runner was on, exploratory campaigns only
jar_hashes = {}            # target_id -> {sha256}
if marker.get("topology"):
    topologies.add(marker["topology"])
if marker.get("orchestrator_role"):
    orchestrators.add(marker["orchestrator_role"])
for rel, document in exploratory_steps:
    if document.get("topology"):
        topologies.add(document["topology"])
    if document.get("orchestrator_role"):
        orchestrators.add(document["orchestrator_role"])
for leaf in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*", "target-*", "result.json"))):
    result = load_optional(leaf) or {}
    placement = result.get("role_topology") or {}
    if placement.get("topology"):
        topologies.add(placement["topology"])
    if placement.get("orchestrator_role"):
        orchestrators.add(placement["orchestrator_role"])
    arm = (result.get("target") or {}).get("arm") or {}
    if arm.get("target_id") and arm.get("staged_jar_sha256"):
        jar_hashes.setdefault(arm["target_id"], set()).add(arm["staged_jar_sha256"])

refusals = []
if len(topologies) > 1:
    refusals.append("this trial set spans more than one topology: " + ", ".join(sorted(topologies)))
if len(orchestrators) > 1:
    refusals.append("this trial set has runs with the orchestrator on different hosts ("
                    + ", ".join(sorted(orchestrators)) + "); on the SUT host it is part of the measured load")
exploratory_campaign = marker.get("execution_path") == "exploratory-role-hosts"
comparative_steps = []
for step in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*"))):
    if os.path.exists(os.path.join(step, "exploratory-step.json")):
        continue
    # In an exploratory campaign a claim-status.json without its step document is an exploratory
    # step that lost it, not a comparative one.
    if os.path.exists(os.path.join(step, "comparative-result.json")) \
            or (not exploratory_campaign and os.path.exists(os.path.join(step, "claim-status.json"))):
        comparative_steps.append(os.path.relpath(step, campaign))
if comparative_steps and (exploratory_steps or exploratory_campaign):
    refusals.append("steps of two execution paths (comparative and exploratory-role-hosts) in one directory, "
                    "comparative e.g. " + comparative_steps[0])
for target_id, hashes in sorted(jar_hashes.items()):
    if len(hashes) > 1:
        refusals.append(f"{target_id} ran two different staged jars (staged_jar_sha256): " + ", ".join(sorted(hashes)))

all_profiles = set(steps_by_profile)
if marker_profile:
    all_profiles.add(marker_profile)

if len(all_profiles) > 1:
    print("REFUSED: this trial set spans more than one hardware profile; nothing was summarised.",
          file=sys.stderr)
    if marker_profile:
        print(f"  campaign-hardware-profile.json declares: {marker_profile}", file=sys.stderr)
    for profile in sorted(steps_by_profile):
        steps = steps_by_profile[profile]
        print(f"  {profile}: {len(steps)} step(s), e.g. {steps[0]}", file=sys.stderr)
    print("Trials of one leg on two machines are two results. Summarise each profile's campaign "
          "directory on its own,\nand never place the two in one table.", file=sys.stderr)
    sys.exit(3)

if refusals:
    for refusal in refusals:
        print(f"REFUSED: {refusal}; nothing was summarised.", file=sys.stderr)
    sys.exit(3)

campaign_profile = next(iter(all_profiles), None)

def mean(xs):
    xs = [x for x in xs if x is not None]
    return st.mean(xs) if xs else None

def pct(a, b):
    """percent change from a to b"""
    if a in (None, 0) or b is None:
        return None
    return (b - a) / a * 100.0

def print_legs(rows, withhold=None, after_leg=None):
    """The per-leg section of both execution paths. withhold(contract, leg, a, b, samples) returns
    why a leg gets no delta, or None."""
    leg_by_slug = {slug(k): k for k in legs_meta}
    printed_any = False

    for (contract, leg_slug) in sorted(rows):
        samples = rows[(contract, leg_slug)]
        leg_name = leg_by_slug.get(leg_slug, leg_slug)
        meta = legs_meta.get(leg_name, {})
        arm_a_name, _, arm_b_name = leg_name.partition("->")
        ta = next((a["target_id"] for a in arm_of_target.values() if a["arm"] == arm_a_name), None)
        tb = next((a["target_id"] for a in arm_of_target.values() if a["arm"] == arm_b_name), None)
        if not ta or not tb:
            continue

        printed_any = True
        print(f"\n=== [{contract}] {leg_name}   n={len(samples)} eligible step(s)")
        if meta:
            print(f"    isolates      : {meta['isolates']}")
            print(f"    held constant : {meta['held_constant']}")
        print(f"    A = {ta}")
        print(f"    B = {tb}")

        why = withhold(contract, leg_slug, ta, tb, samples) if withhold else None
        if why:
            print(f"    {why}")
            if after_leg:
                after_leg(contract, leg_slug, ta, tb)
            continue

        def half(order):
            s = [x for x in samples if x["order"] == order]
            return (mean([x[ta]["rps"] for x in s if ta in x]),
                    mean([x[tb]["rps"] for x in s if tb in x]),
                    len(s))

        ab_a, ab_b, n_ab = half("ab")
        ba_a, ba_b, n_ba = half("ba")
        all_a = mean([x[ta]["rps"] for x in samples if ta in x])
        all_b = mean([x[tb]["rps"] for x in samples if tb in x])

        print(f"    {'':<10} {'A rps':>12} {'B rps':>12} {'B vs A':>10}")
        for label, a, b, n in (("ab", ab_a, ab_b, n_ab), ("ba", ba_a, ba_b, n_ba), ("pooled", all_a, all_b, len(samples))):
            if a is None or b is None:
                print(f"    {label:<10} {'-':>12} {'-':>12} {'-':>10}   (n={n})")
                continue
            print(f"    {label:<10} {a:>12,.0f} {b:>12,.0f} {pct(a,b):>+9.2f}%   (n={n})")

        d_ab, d_ba = pct(ab_a, ab_b), pct(ba_a, ba_b)
        if d_ab is not None and d_ba is not None:
            spread = abs(d_ab - d_ba)
            pooled = pct(all_a, all_b)
            verdict = "consistent" if (d_ab > 0) == (d_ba > 0) else "SIGN FLIP between orders"
            print(f"    order effect  : ab {d_ab:+.2f}% vs ba {d_ba:+.2f}%  -> spread {spread:.2f} pp, {verdict}")
            if pooled is not None and spread > abs(pooled):
                print(f"    WARNING: the order spread ({spread:.2f} pp) exceeds the pooled effect "
                      f"({abs(pooled):.2f}%). This leg measures running order, not the kernel.")

        # dispersion across repeats, per arm - the thing that decides whether a small delta is real
        for tid, lbl in ((ta, "A"), (tb, "B")):
            vals = [x[tid]["rps"] for x in samples if tid in x and x[tid]["rps"] is not None]
            if len(vals) > 1:
                cv = st.pstdev(vals) / st.mean(vals) * 100
                print(f"    {lbl} spread     : min {min(vals):,.0f}  max {max(vals):,.0f}  CV {cv:.2f}%")

        for metric, label, unit, better in (("cpu_us_per_req", "CPU/req", "us", "lower"),
                                            ("user_us_per_req", "  user", "us", "lower"),
                                            ("system_us_per_req", "  system", "us", "lower"),
                                            ("rss_mb", "RSS", "MB", "lower")):
            va = [x[ta][metric] for x in samples if ta in x and x[ta].get(metric) is not None]
            vb = [x[tb][metric] for x in samples if tb in x and x[tb].get(metric) is not None]
            if not va or not vb:
                if label.startswith(" "):
                    continue
                print(f"    {label:<13}: not captured in these leaves")
                continue
            ma, mb = st.mean(va), st.mean(vb)
            delta = pct(ma, mb)
            line = f"    {label:<13}: A {ma:>9,.1f} {unit}   B {mb:>9,.1f} {unit}   {delta:+.2f}%"
            # paired CI where both arms are present in the same step
            pairs = [x[tb][metric] - x[ta][metric] for x in samples
                     if ta in x and tb in x and x[ta].get(metric) is not None and x[tb].get(metric) is not None]
            if len(pairs) > 2:
                sd = st.stdev(pairs); se = sd / math.sqrt(len(pairs))
                tcrit = {3: 4.303, 4: 3.182, 5: 2.776, 6: 2.571}.get(len(pairs), 2.0)
                lo, hi = st.mean(pairs) - tcrit*se, st.mean(pairs) + tcrit*se
                zero = "crosses zero" if lo < 0 < hi else "EXCLUDES zero"
                line += f"   95% CI [{lo/ma*100:+.2f}%, {hi/ma*100:+.2f}%] {zero}"
            print(line)
            if len(va) > 1 and len(vb) > 1:
                print(f"    {'':<13}  CV: A {st.pstdev(va)/ma*100:.2f}%  B {st.pstdev(vb)/mb*100:.2f}%")

        errs = [x[t]["err_pct"] for x in samples for t in (ta, tb) if t in x and x[t]["err_pct"] is not None]
        if errs and max(errs) > 0:
            print(f"    NOTE: non-zero error rate observed, max {max(errs)}%")

        if after_leg:
            after_leg(contract, leg_slug, ta, tb)

    if not printed_any:
        print("no eligible steps found yet")

# User and system CPU time of the target per request, from the /proc/<pid>/stat ticks of
# resource-samples.csv. System time holds the network stack; user time the application and the kernel jar.
def cpu_split(trial, requests):
    try:
        with open(os.path.join(trial, "resource-samples.csv"), encoding="utf-8") as handle:
            rows = [line.strip().split(",") for line in handle if line[:1].isdigit()]
        clk_tck = 100
        user, system = (int(rows[-1][i]) - int(rows[0][i]) for i in (1, 2))
    except (OSError, ValueError, IndexError):
        return None, None
    if not requests or len(rows) < 2 or user < 0 or system < 0:
        return None, None
    return tuple(ticks / clk_tck / requests * 1e6 for ticks in (user, system))

def cpu_thirds(trial, rps):
    """{first|last: (user, system)} in us per request over that third of the window, or {}.

    wrk reports one rate for the whole window, so each third is divided by the mean rate.
    """
    try:
        with open(os.path.join(trial, "resource-samples.csv"), encoding="utf-8") as handle:
            rows = [tuple(int(x) for x in line.split(",")[:3]) for line in handle if line[:1].isdigit()]
        third = (rows[-1][0] - rows[0][0]) / 3
        first = max(i for i, r in enumerate(rows) if r[0] <= rows[0][0] + third)
        last = min(i for i, r in enumerate(rows) if r[0] >= rows[-1][0] - third)
        out = {}
        for name, a, b in (("first", rows[0], rows[first]), ("last", rows[last], rows[-1])):
            requests = rps * (b[0] - a[0]) / 1000
            out[name] = tuple((b[i] - a[i]) / 100 / requests * 1e6 for i in (1, 2))
        return out
    except (OSError, ValueError, IndexError, TypeError, ZeroDivisionError):
        return {}

# --- one exploratory trial, read from its own files -----------------------------------------------
def read_trial(trial, result, fallback_target, order):
    metrics = result.get("metrics", {})
    resources = load_optional(os.path.join(trial, "resource-metrics.json")) or {}
    gates = load_optional(os.path.join(trial, "role-gates.json")) or {}
    cost = load_optional(os.path.join(trial, "orchestrator-cost.json")) or {}
    virtio = load_optional(os.path.join(trial, "host-virtio-cpu.json")) or {}
    threads = load_optional(os.path.join(trial, "thread-counters.json")) or {}
    calls = load_optional(os.path.join(trial, "syscalls-per-request.json")) or {}
    loadgen = ((gates.get("host_cpu") or {}).get("roles") or {}).get("loadgen") or {}
    cpu, requests = resources.get("cpu_time_seconds"), metrics.get("total_requests")
    rss = resources.get("rss_kb_avg")
    user_us, system_us = cpu_split(trial, requests)
    cpu_us_per_req = cpu / requests * 1e6 if cpu and requests else None
    rss_mb = rss / 1024.0 if rss else None
    target_id = ((result.get("target") or {}).get("arm") or {}).get("target_id") or fallback_target
    entry = {"rps": metrics.get("throughput_rps"), "p50_us": metrics.get("latency_p50_us"),
             "p99_us": metrics.get("latency_p99_us"), "err_pct": metrics.get("error_rate_pct"),
             "cpu_us_per_req": cpu_us_per_req, "user_us_per_req": user_us, "system_us_per_req": system_us,
             "rss_mb": rss_mb}
    sample = {"order": order, "futex_per_req": (calls.get("by_name") or {}).get("futex"),
              **{f"{part}_{kind}": pair[i] for part, pair in cpu_thirds(trial, metrics.get("throughput_rps")).items()
                 for i, kind in enumerate(("user", "system"))},
              "switches_per_req": threads.get("voluntary_per_request"), "rps": entry["rps"], "p50_us": entry["p50_us"],
              "cpu_us_per_req": cpu_us_per_req, "user_us_per_req": user_us, "system_us_per_req": system_us,
              "rss_mb": rss_mb, "error_rate_pct": entry["err_pct"],
              "steal_pct": (gates.get("gates", {}).get("guest_steal") or {}).get("max_steal_pct"),
              "harness_share_pct": (cost.get("sut_side") or {} if cost.get("host_role") == "loadgen" else cost)
              .get("share_of_host_cpu_pct"),
              "loadgen_busy_pct": loadgen.get("busy_pct"), "loadgen_max_cpu_pct": loadgen.get("max_cpu_busy_pct"),
              "vhost_us_per_req": ((virtio.get("host_side") or {}).get("sut") or {}).get("vhost_cpu_us_per_request")
              if virtio.get("status") == "measured" else None,
              "sut_mhz": (virtio.get("sut_clock") or {}).get("mean_mhz")}
    return target_id, entry, sample

# --- request errors per arm: every trial counts, whatever became of its step ------------------------
ERROR_KINDS = ("non-2xx", "connect", "read", "write", "timeout")

def error_counts(result):
    """Counts by kind from the driver's own output, or None when it is not there."""
    raw = result.get("raw_output") or ""
    if "requests in" not in raw:
        return None
    counts = dict.fromkeys(ERROR_KINDS, 0)
    responses = re.search(r"Non-2xx or 3xx responses:\s*(\d+)", raw)
    if responses:
        counts["non-2xx"] = int(responses.group(1))
    line = re.search(r"Socket errors:(.*)", raw)
    for kind, value in re.findall(r"(connect|read|write|timeout) (\d+)", line.group(1) if line else ""):
        counts[kind] = int(value)
    return counts

def print_errors_per_arm():
    arms = {}              # (contract, target_id) -> accumulated trials
    for leaf in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*", "target-*", "result.json"))):
        contract = os.path.relpath(leaf, campaign).split(os.sep)[0]
        if contract_filter and contract != contract_filter:
            continue
        result = load_optional(leaf) or {}
        target_id = ((result.get("target") or {}).get("arm") or {}).get("target_id") or "arm not recorded"
        arm = arms.setdefault((contract, target_id), {"trials": 0, "affected": 0, "requests": 0, "unread": 0,
                                                     "counts": dict.fromkeys(ERROR_KINDS, 0)})
        arm["trials"] += 1
        requests, counts = (result.get("metrics") or {}).get("total_requests"), error_counts(result)
        if not requests or counts is None:
            arm["unread"] += 1
            continue
        arm["requests"] += requests
        arm["affected"] += any(counts.values())
        for kind in ERROR_KINDS:
            arm["counts"][kind] += counts[kind]
    if not arms:
        return
    print("\n--- request errors per arm: every trial with a result, excluded and unusable steps included ---")
    print("    timeout = a response slower than wrk's 2 s limit: completed, but missing from the latency histogram")
    for (contract, target_id) in sorted(arms):
        arm = arms[(contract, target_id)]
        letter = arm_of_target.get(target_id, {}).get("arm", "?")
        total = sum(arm["counts"].values())
        rate = f"{total / arm['requests'] * 100:.4f}%" if arm["requests"] else "not computable"
        print(f"    [{contract}] arm {letter}  {target_id}: {total:,} in {arm['requests']:,} requests ({rate}), "
              f"{arm['affected']} of {arm['trials']} trial(s) affected")
        print("        " + "  ".join(f"{kind} {arm['counts'][kind]:,}" for kind in ERROR_KINDS))
        if arm["unread"]:
            print(f"        {arm['unread']} trial(s) without readable driver output are not in these counts")

def print_exploratory():
    print("within-profile leg deltas, exploratory campaign, not a published claim")
    print(f"hardware profile: {campaign_profile or 'not recorded in this campaign'}")
    print(f"topology        : {next(iter(topologies), 'not recorded')}")
    orchestrator = next(iter(orchestrators), "not recorded")
    print(f"orchestrator    : {orchestrator}" + (
        " (OLD LAYOUT: the runner shared the target's CPUs; not merged with runs made from the loadgen host)"
        if orchestrator == "sut" else ""))

    print("RSS             : no heap size is set on these arms, so RSS records what the collector "
          "committed; not a footprint figure")
    print("CPU/req         : guest CPU only; the host's virtio work for the guest is the separate vhost figure")

    ended = load_optional(os.path.join(campaign, "campaign-end.json"))
    if not os.path.exists(os.path.join(campaign, "campaign-end.json")) \
            and not os.path.exists(os.path.join(campaign, "campaign-stop.json")):
        print("NOTE: neither campaign-end.json nor campaign-stop.json exists: the campaign is still "
              "running or was interrupted; this is not its complete set of steps")
    elif ended and ended.get("failure"):
        print(f"NOTE: the campaign ended on a failure: {ended.get('detail') or ended['failure']}")

    groups = {}            # (contract, leg_dir) -> {target_id: [sample]}, levels per arm
    rows = {}              # (contract, leg_dir) -> [entry], comparison_eligible leg steps
    cost_of = {}           # (contract, leg_dir) -> {target_id: [sample]}, of those steps
    commits_of = {}        # (contract, leg_dir) -> {benchmark commit}, of those steps
    skipped = []
    unusable = []
    read_steps = {rel for rel, _ in exploratory_steps}
    for step in sorted(glob.glob(os.path.join(campaign, "*", "*", "run*", "*"))):
        rel = os.path.relpath(step, campaign)
        if not os.path.isdir(step) or rel in read_steps:
            continue
        if contract_filter and rel.split(os.sep)[0] != contract_filter:
            continue
        unusable.append((rel, "no readable exploratory-step.json (step interrupted before it was written)"))
    for rel, document in exploratory_steps:
        contract, leg_dir = rel.split(os.sep)[0], rel.split(os.sep)[1]
        if contract_filter and contract != contract_filter:
            continue
        if document.get("step_status") != "usable":
            unusable.append((rel, "; ".join(document.get("reasons") or ["no reason recorded"])))
            continue
        status = load_optional(os.path.join(campaign, rel, "claim-status.json")) or {}
        eligible = document.get("mode") == "leg" and status.get("claim_status") == "comparison_eligible"
        debug = str(document.get("contract_key") or "").endswith("-debug") \
            or str(document.get("contract_id") or "").endswith("_debug")
        if document.get("mode") == "leg" and not eligible:
            why = "; ".join(document.get("eligibility_reasons") or []) or "no claim-status.json"
            codes = ",".join(status.get("rejection_codes") or []) or "not recorded"
            skipped.append((rel.replace(os.sep, "/"), f"{codes}: {why}"))
        levels = document.get("mode") != "leg" or (debug and not eligible)
        if not eligible and not levels:
            continue
        entry = {"order": document.get("order")}
        samples = []
        commits = set()
        broken = []            # why the step cannot be read whole; a partial one would skew a delta
        for side, arm in sorted(document.get("arms", {}).items()):
            trial = os.path.join(campaign, rel, side)
            result = load_optional(os.path.join(trial, "result.json"))
            if result is None:
                broken.append(f"{side}: result.json is unreadable")
                continue
            if os.path.exists(os.path.join(trial, "erratum.json")):
                broken.append(f"{side}: the trial has an erratum.json")
            target_id, values_of_arm, sample = read_trial(trial, result, arm["target_id"], document.get("order"))
            if eligible:
                commit = (load_optional(os.path.join(trial, "reproducibility-metadata.json")) or {}) \
                    .get("benchmark_commit_sha")
                missing = [n for n in ("rps", "cpu_us_per_req", "rss_mb") if values_of_arm[n] is None]
                if not commit:
                    missing.append("benchmark_commit_sha")
                if missing:
                    broken.append(f"{side}: unreadable or missing: {' '.join(missing)}")
                commits.add(commit)
            entry[target_id] = values_of_arm
            samples.append((target_id, sample))
        if eligible and len(samples) != 2 and not broken:
            broken.append("fewer than two trials are recorded")
        if broken:
            unusable.append((rel, "; ".join(broken)))
            continue
        store = cost_of if eligible else groups
        for position, (target_id, sample) in enumerate(samples, 1):
            sample.update(run=rel.split(os.sep)[2], position=position)
            store.setdefault((contract, leg_dir), {}).setdefault(target_id, []).append(sample)
        if eligible:
            rows.setdefault((contract, leg_dir), []).append(entry)
            commits_of.setdefault((contract, leg_dir), set()).update(commits)

    def values(samples, key):
        return [s[key] for s in samples if s.get(key) is not None]

    def level(samples, key, digits):
        xs = values(samples, key)
        if not xs:
            return "not recorded"
        return (f"n={len(xs)}  mean {st.mean(xs):,.{digits}f}  min {min(xs):,.{digits}f}"
                f"  max {max(xs):,.{digits}f}")

    def highest(samples, key, digits):
        xs = values(samples, key)
        return f"{max(xs):.{digits}f}" if xs else "not recorded"

    def guest_lines(contract, leg_dir, ta, tb):
        for target_id, label in ((ta, "A"), (tb, "B")):
            samples = cost_of.get((contract, leg_dir), {}).get(target_id, [])
            print(f"    {label} max steal %  : {highest(samples, 'steal_pct', 3)}")
            print(f"    {label} max harness share of SUT CPU %   : {highest(samples, 'harness_share_pct', 3)}")
            print(f"    {label} max loadgen CPU %, busiest CPU % : {highest(samples, 'loadgen_busy_pct', 1)}, "
                  f"{highest(samples, 'loadgen_max_cpu_pct', 1)}")
            print(f"    {label} host vhost CPU/req us, SUT guest : {level(samples, 'vhost_us_per_req', 1)}")
            print(f"    {label} clock of the SUT's host cores, MHz : {level(samples, 'sut_mhz', 0)}")
        repeat_lines(cost_of.get((contract, leg_dir), {}))

    def repeat_lines(by_target):
        columns = (("rps", "rps", 0), ("p50 us", "p50_us", 0), ("CPU/req", "cpu_us_per_req", 1),
                   ("user", "user_us_per_req", 1), ("system", "system_us_per_req", 1),
                   ("vhost", "vhost_us_per_req", 1), ("SUT MHz", "sut_mhz", 0), ("futex/req", "futex_per_req", 2), ("vol.sw/req", "switches_per_req", 2), ("RSS MB", "rss_mb", 1), ("user 1/3", "first_user", 1), ("user 3/3", "last_user", 1),
                   ("sys 1/3", "first_system", 1), ("sys 3/3", "last_system", 1))
        print("    each repeat (us per request; # = position in the step):")
        print(f"      {'run':<7}{'order':<7}{'#':<3}{'arm':<5}" + "".join(f"{name:>11}" for name, _, _ in columns))
        lines = [(arm_of_target.get(t, {}).get("arm", "?"), s) for t, group in by_target.items() for s in group]
        for arm, s in sorted(lines, key=lambda x: (x[0], x[1]["run"], x[1]["order"] or "")):
            print(f"      {s['run']:<7}{s['order'] or '-':<7}{s['position']:<3}{arm:<5}" + "".join(
                f"{'-' if s.get(key) is None else format(s[key], f',.{digits}f'):>11}" for _, key, digits in columns))

    def withhold(contract, leg_dir, ta, tb, samples):
        commits = sorted(commits_of.get((contract, leg_dir), ()))
        if len(commits) > 1:
            return (f"eligible steps ran {len(commits)} benchmark commits ({', '.join(c[:12] for c in commits)}): "
                    f"no delta is computed for this leg; one commit is required")
        orders = [o for o in ("ab", "ba") if any(x["order"] == o and ta in x and tb in x for x in samples)]
        if len(orders) < 2:
            return (f"only order {', '.join(orders) or 'none'} has eligible steps: no delta is computed for "
                    f"this leg; both ab and ba are required")
        return None

    print_legs(rows, withhold=withhold, after_leg=guest_lines)

    leg_names = {slug(k): k for k in legs_meta}
    if groups:
        print("\n--- levels per arm: usable debug-contract and single-arm steps, not comparison_eligible ---")
    for (contract, leg_dir) in sorted(groups):
        title = leg_names.get(leg_dir, leg_dir)
        print(f"\n=== [{contract}] {title}")
        for target_id in sorted(groups[(contract, leg_dir)]):
            samples = groups[(contract, leg_dir)][target_id]
            arm_letter = arm_of_target.get(target_id, {}).get("arm", "?")
            print(f"  arm {arm_letter}  {target_id}")
            for order in ("ab", "ba", "solo"):
                half = [s for s in samples if s["order"] == order]
                if not half:
                    continue
                print(f"    {order:<5} rps     : {level(half, 'rps', 0)}")
                print(f"    {order:<5} p50 us  : {level(half, 'p50_us', 0)}")
            print(f"    CPU/req us    : {level(samples, 'cpu_us_per_req', 1)}")
            print(f"      user        : {level(samples, 'user_us_per_req', 1)}")
            print(f"      system      : {level(samples, 'system_us_per_req', 1)}")
            print(f"    host vhost us : {level(samples, 'vhost_us_per_req', 1)}  (per request, SUT guest)")
            print(f"    SUT core MHz  : {level(samples, 'sut_mhz', 0)}  (host clock in the window)")
            print(f"    RSS MB        : {level(samples, 'rss_mb', 1)}")
            print(f"    error rate %  : {level(samples, 'error_rate_pct', 4)}")
            print(f"    max steal %   : {highest(samples, 'steal_pct', 3)}")
            print(f"    max harness share of SUT CPU % : {highest(samples, 'harness_share_pct', 3)}")
            print(f"    max loadgen CPU %, busiest CPU % : {highest(samples, 'loadgen_busy_pct', 1)}, "
                  f"{highest(samples, 'loadgen_max_cpu_pct', 1)}")
        repeat_lines(groups[(contract, leg_dir)])

    print_errors_per_arm()

    if skipped:
        print(f"\n--- {len(skipped)} step(s) EXCLUDED as non-eligible ---")
        for rel, reason in skipped:
            print(f"    {rel} -> {reason}")
    if unusable:
        print(f"\n--- {len(unusable)} unusable step(s) ---")
        for rel, reason in unusable:
            print(f"    {rel.replace(os.sep, '/')} -> {reason}")
    for stop_path in sorted(glob.glob(os.path.join(campaign, "campaign-stop*.json"))):
        print(f"\n--- {os.path.basename(stop_path)} ---")
        print(json.dumps(load_optional(stop_path), indent=2))

if exploratory_campaign or exploratory_steps:
    print_exploratory()
    sys.exit(0)

print(f"hardware profile: {campaign_profile or 'not recorded in this campaign'}")
if unrecorded_steps and campaign_profile:
    print(f"NOTE: {len(unrecorded_steps)} step(s) record no hardware profile (e.g. {unrecorded_steps[0]}); "
          f"they are read as {campaign_profile} on the strength of the other steps only.")

rows = {}          # (contract, leg_slug) -> list of dicts
skipped = []

for cs in glob.glob(os.path.join(campaign, "*", "*", "run*", "*", "claim-status.json")):
    d = os.path.dirname(cs)
    parts = d.split(os.sep)
    order, leg_slug, contract = parts[-1], parts[-3], parts[-4]
    if contract_filter and contract != contract_filter:
        continue
    status = json.load(open(cs))
    if status.get("claim_status") != "comparison_eligible":
        skipped.append((contract, leg_slug, parts[-2], order,
                        status.get("final_reason") or ",".join(status.get("rejection_codes", []))))
        continue
    if glob.glob(os.path.join(d, "**", "erratum.json"), recursive=True):
        skipped.append((contract, leg_slug, parts[-2], order, "a trial has an erratum.json"))
        continue
    res_path = os.path.join(d, "comparative-result.json")
    if not os.path.exists(res_path):
        continue
    res = json.load(open(res_path))
    entry = {"order": order}
    for t in res["targets"]:
        met = t.get("metrics", t)
        entry[t["target_id"]] = {
            "rps": met.get("throughput_rps"),
            "p50_us": met.get("latency_p50_us"),
            "p99_us": met.get("latency_p99_us"),
            "err_pct": met.get("error_rate_pct"),
            "cpu_us_per_req": None,
            "rss_mb": None,
        }
    # cpu/req and RSS live in each target's own result.json, not in the comparative roll-up.
    # target-a / target-b are POSITIONAL: in a ba step, target-a is the leg's second arm. Bind them
    # by the target_id the leaf itself records, never by directory name, or every ba row is swapped.
    for side in ("target-a", "target-b"):
        leaf = os.path.join(d, side, "result.json")
        if not os.path.exists(leaf):
            continue
        lj = json.load(open(leaf))
        tid = (lj.get("target", {}).get("repo")
               or os.path.basename(lj.get("env_ref", "")).replace(".env", ""))
        if tid not in entry:
            continue
        rm = lj.get("run_config", {}).get("resource_metrics", {})
        reqs = lj.get("metrics", {}).get("total_requests")
        cpu_s = rm.get("cpu_time_seconds")
        if cpu_s and reqs:
            entry[tid]["cpu_us_per_req"] = cpu_s / reqs * 1e6
        if rm.get("rss_kb_avg"):
            entry[tid]["rss_mb"] = rm["rss_kb_avg"] / 1024.0
    rows.setdefault((contract, leg_slug), []).append(entry)

print_legs(rows)

if skipped:
    print(f"\n--- {len(skipped)} step(s) EXCLUDED as non-eligible ---")
    for s in skipped[:12]:
        print("   ", "/".join(s[:4]), "->", s[4])
PY
