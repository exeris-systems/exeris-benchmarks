#!/usr/bin/env bash
# Every fixed_contract_lab_* contract of entity-read-by-id keeps the workload of the contract it is
# derived from, carries the exploratory labels and the comparison policy of its kind (single-host
# real contracts: within-profile kernel-axis legs only; debug and LAN contracts: forbidden), and is
# not a required_contract of the pair manifest (so scripts/run-comparative.sh refuses it). Also: the runner counts wrk socket errors.
#
# Usage: tools/bench/tests/test-lab-contracts.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$REPO_ROOT"

PYTHON="$(command -v python3 || command -v python)"

"$PYTHON" - <<'PY'
import json, sys

base = "scenarios/entity-read-by-id/"
contracts = json.load(open(base + "scenario.json", encoding="utf-8"))["fixed_contracts"]
required = json.load(open(base + "comparative-pair-manifest.json", encoding="utf-8")).get("required_contracts", [])

SAME = ["tier", "protocol_mode", "benchmark_family", "mode", "endpoint", "threads", "connections",
        "warmup_seconds", "duration_seconds", "payload_profile", "seed_manifest_refs"]
LABELS = {"required_profile": "lab-pve-vm-amd64",
          "claim_scope": "exploratory", "execution_class": "exploratory"}

lab = {k: v for k, v in contracts.items() if k.startswith("fixed_contract_lab_")}
problems = []
if len(lab) != 10:
    problems.append(f"expected 10 lab contracts, found {len(lab)}")
for name, contract in lab.items():
    origin = contracts.get(contract.get("derived_from_contract"))
    if origin is None:
        problems.append(f"{name}: derived_from_contract names no contract")
        continue
    for field in SAME:
        if contract.get(field) != origin.get(field):
            problems.append(f"{name}: {field} differs from {contract['derived_from_contract']}")
    for field, value in LABELS.items():
        if contract.get(field) != value:
            problems.append(f"{name}: {field} must be {value}, is {contract.get(field)}")
    loopback = "_loopback_" in name
    if contract.get("transport_mode") != ("loopback-h1" if loopback else "network-h1"):
        problems.append(f"{name}: wrong transport_mode {contract.get('transport_mode')}")
    has_legs = "_pve_" in name and not name.endswith("_debug")
    policy = "within_profile_kernel_axis_legs_only" if has_legs else "forbidden"
    if contract.get("comparison_policy") != policy:
        problems.append(f"{name}: comparison_policy must be {policy}, is {contract.get('comparison_policy')}")
    topology = "three-host-lan-1g" if "_lan1g_" in name else "single-guest-loopback" if loopback else "single-host-vm-bridge"
    if contract.get("required_topology") != topology:
        problems.append(f"{name}: required_topology must be {topology}")
    if name in required:
        problems.append(f"{name}: listed in required_contracts of the pair manifest")

for problem in problems:
    print("FAIL: " + problem)
if problems:
    sys.exit(1)
print(f"PASS: {len(lab)} lab contracts match their origin contracts")
PY

# A real wrk 4.1.0 socket-error line.
# shellcheck source=/dev/null
source tools/bench/lib/wrk-output.sh
got="$(bench_wrk_socket_errors <<<'  Socket errors: connect 3, read 716, write 7, timeout 11')"
[[ "$got" == "737" ]] || { echo "FAIL: socket errors parsed as '${got}', expected 737"; exit 1; }
[[ -z "$(bench_wrk_socket_errors <<<'Requests/sec:   10.00')" ]] || { echo "FAIL: socket errors without a line"; exit 1; }
echo "PASS: wrk socket errors are counted"
