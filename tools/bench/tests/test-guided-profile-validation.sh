#!/usr/bin/env bash
# test-guided-profile-validation.sh — fixture tests for the guided-run-profile
# validator (runtime/drivers/validate-guided-profile.sh).
#
# Locks in the semantic rules the guided launcher depends on so they don't rot:
#   - network_impairment metadata required when enabled
#   - e2e-shop-order-saga requires a graph_track
#   - saga campaign allows 2-3 targets; other multi requires exactly 2
#   - H3 is Enterprise-only (community+h3 rejected)

set -u -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
VALIDATOR="$REPO_ROOT/runtime/drivers/validate-guided-profile.sh"

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

FAILURES=0

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available" >&2
  exit 0
fi

# The validator needs a JSON-schema validator to reach the semantic checks.
if ! command -v check-jsonschema >/dev/null 2>&1 \
   && ! command -v ajv >/dev/null 2>&1 \
   && ! python3 -c 'import jsonschema' >/dev/null 2>&1; then
  echo "SKIP: no JSON-schema validator (check-jsonschema/ajv/python3+jsonschema)" >&2
  exit 0
fi

# Emit a base valid local/single guided profile; callers pipe it through jq to
# mutate it per case.
base_profile() {
  jq -n '{
    schema_version: "1",
    benchmark_family: "runtime",
    benchmark_commit_sha: "unknown",
    jdk_version: "openjdk 21",
    tool_versions: { jq: "jq-1.7" },
    jvm_flags: [],
    hardware_profile: "dev-laptop",
    scenario_id: "plaintext",
    target_classification: "pure",
    protocol_mode: "h1",
    tier: "community",
    topology_mode: "localhost",
    connectivity: "local",
    run_type: "exploratory",
    target_mode: "single",
    claim_scope: "descriptive_only",
    targets: ["exeris-community"],
    launch_mode: "prebuild",
    runtime_mode: "jvm"
  }'
}

# assert_validator <expect:pass|fail> <name> <profile-json> [extra validator args...]
assert_validator() {
  local expect="$1" name="$2" profile_json="$3"
  shift 3
  local file="$TEST_DIR/${name// /_}.json"
  printf '%s\n' "$profile_json" > "$file"

  if "$VALIDATOR" --profile "$file" "$@" >/dev/null 2>&1; then
    local actual="pass"
  else
    local actual="fail"
  fi

  if [[ "$actual" == "$expect" ]]; then
    echo "  ok   [$name] expected=$expect"
  else
    echo "  FAIL [$name] expected=$expect actual=$actual"
    FAILURES=$((FAILURES + 1))
  fi
}

echo "Testing guided-run-profile validator semantics..."

# 1) Baseline valid profile passes.
assert_validator pass "valid-local-single" "$(base_profile)" --dispatch-compatible

# 2) Impairment enabled but missing required metadata -> fail.
assert_validator fail "impairment-missing-metadata" \
  "$(base_profile | jq '.network_impairment = { enabled: true }')"

# 3) Impairment enabled with full metadata -> pass.
assert_validator pass "impairment-complete" \
  "$(base_profile | jq '.network_impairment = {
        enabled: true, apply_requested: false, applied_to: "loopback",
        profile: "moderate", tool: "tc netem",
        delay_ms: 20, loss_pct: 1.0, jitter_ms: 5 }')"

# 4) Saga without graph_track -> fail.
assert_validator fail "saga-missing-graph-track" \
  "$(base_profile | jq '.scenario_id = "e2e-shop-order-saga" | .protocol_mode = "h2"')"

# 5) Saga single with graph_track -> pass.
assert_validator pass "saga-single-graph-track" \
  "$(base_profile | jq '.scenario_id = "e2e-shop-order-saga" | .protocol_mode = "h2" | .graph_track = "neo4j"')"

# 6) Saga campaign with 3 targets (dispatch-compatible) -> pass.
assert_validator pass "saga-multi-3-targets" \
  "$(base_profile | jq '.scenario_id = "e2e-shop-order-saga" | .protocol_mode = "h2"
        | .graph_track = "neo4j" | .target_mode = "multi"
        | .targets = ["exeris-community","quarkus-hibernate","spring-hibernate"]')" \
  --dispatch-compatible

# 7) Non-saga multi with 3 targets (dispatch-compatible) -> fail (exactly 2).
assert_validator fail "multi-3-targets-nonsaga" \
  "$(base_profile | jq '.target_mode = "multi"
        | .targets = ["exeris-community","spring-hibernate","quarkus-hibernate"]')" \
  --dispatch-compatible

# 8) Community + H3 -> fail (Enterprise-only).
assert_validator fail "community-h3" \
  "$(base_profile | jq '.protocol_mode = "h3"')"

# 9) Enterprise + H3 -> pass.
assert_validator pass "enterprise-h3" \
  "$(base_profile | jq '.protocol_mode = "h3" | .tier = "enterprise"')"

# 10) Constrained named-profile, local single -> pass.
assert_validator pass "constrained-named-profile" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id"
        | .execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .cgroup = { memory_limit_mb: 256, cpu_quota_pct: 100 }')"

# 11) Constrained with no profile and no cgroup limit -> fail.
assert_validator fail "constrained-missing-limits" \
  "$(base_profile | jq '.execution_class = "constrained"')"

# 11b) Constrained CUSTOM spec (ad-hoc execution_profile_id + explicit cgroup limit,
# entity-read-by-id, local/single) -> pass. The id need not be a canonical named
# profile; run-guided synthesizes an ad-hoc exploratory profile for custom limits.
assert_validator pass "constrained-custom-cgroup" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id"
        | .execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-custom-160m-75pct-v1"
        | .cgroup = { memory_limit_mb: 160, cpu_quota_pct: 75 }')" \
  --dispatch-compatible

# 11c) Constrained with operator JVM overrides (gc/heap) recorded -> pass.
assert_validator pass "constrained-jvm-overrides" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id"
        | .execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .cgroup = { memory_limit_mb: 256, cpu_quota_pct: 100 }
        | .constrained_jvm_overrides = { gc: "g1", xms_mb: 96, xmx_mb: 160 }')" \
  --dispatch-compatible

# 11d) Unknown GC in the recorded overrides -> fail (schema enum).
assert_validator fail "constrained-jvm-overrides-bad-gc" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id"
        | .execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .cgroup = { memory_limit_mb: 256, cpu_quota_pct: 100 }
        | .constrained_jvm_overrides = { gc: "cms" }')" \
  --dispatch-compatible

# 12) Constrained + multi target -> fail (comparative forbidden).
assert_validator fail "constrained-multi" \
  "$(base_profile | jq '.execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .target_mode = "multi"
        | .targets = ["exeris-community","spring-hibernate"]')" \
  --dispatch-compatible

# 13) Constrained + WAN (network) -> fail (local-only).
assert_validator fail "constrained-network" \
  "$(base_profile | jq '.execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .topology_mode = "network" | .connectivity = "wan-remote"
        | .app_endpoint = "http://10.0.0.10:8080"
        | .db_endpoint = "postgresql://10.0.0.10:5432/benchmark"
        | del(.launch_mode) | del(.runtime_mode)')"

# 14) env_file on a generic-dispatch profile (json-1kb + wrk, single) -> pass.
assert_validator pass "env-file-generic" \
  "$(base_profile | jq '.scenario_id = "json-1kb" | .driver = "wrk" | .env_file = "exeris-community-runtime.env"')"

# 15) env_file on a constrained profile -> fail (managed DB/target).
assert_validator fail "env-file-constrained" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id"
        | .execution_class = "constrained"
        | .execution_profile_id = "runtime-constrained-256m-1vcpu-v1"
        | .env_file = "exeris-community-runtime.env"')"

# 16) env_file on the saga scenario -> fail (managed DB/target).
assert_validator fail "env-file-saga" \
  "$(base_profile | jq '.scenario_id = "e2e-shop-order-saga" | .protocol_mode = "h2"
        | .graph_track = "neo4j" | .env_file = "exeris-community-runtime.env"')"

# 17) env_file on local entity-read-by-id -> fail (managed DB/target).
assert_validator fail "env-file-entity-local" \
  "$(base_profile | jq '.scenario_id = "entity-read-by-id" | .driver = "wrk"
        | .env_file = "exeris-community-runtime.env"')"

# 18) protocol_selection (auto, no override) -> pass.
assert_validator pass "protocol-selection-auto" \
  "$(base_profile | jq '.protocol_selection = {
        mode: "auto", resolved: "h1", scenario_implied: "h1", overrides_scenario: false }')"

# 19) protocol_selection forcing h2 with override flag -> pass.
assert_validator pass "protocol-selection-h2-override" \
  "$(base_profile | jq '.protocol_mode = "h2" | .driver = "h2load"
        | .protocol_selection = {
            mode: "h2", resolved: "h2", scenario_implied: "h1", overrides_scenario: true }')"

# 20) protocol_selection missing a required sub-field -> fail (schema).
assert_validator fail "protocol-selection-incomplete" \
  "$(base_profile | jq '.protocol_selection = { mode: "h1", resolved: "h1" }')"

# 21) protocol_selection.mode = h3 -> fail (toggle is auto/h1/h2 only).
assert_validator fail "protocol-selection-bad-mode" \
  "$(base_profile | jq '.protocol_selection = {
        mode: "h3", resolved: "h1", scenario_implied: "h1", overrides_scenario: false }')"

# A comparison-eligible multi-target profile that satisfies every confirmation check.
comparison_eligible_profile() {
  base_profile | jq '.run_type = "regression" | .claim_scope = "comparison_eligible"
        | .scenario_id = "entity-read-by-id"
        | .target_mode = "multi" | .targets = ["exeris-community","spring-hibernate"]
        | .fairness_attestations = {
            payload_equivalent: true, concurrency_equivalent: true,
            protocol_mode_equivalent: true, target_scope_equivalent: true }'
}

# 22) Exploratory execution_class hardware profile with a non-comparative claim scope -> pass.
assert_validator pass "lab-pve-vm-exploratory" \
  "$(base_profile | jq '.hardware_profile = "lab-pve-vm-amd64"')" --dispatch-compatible

# 23) Control for 24: the comparison-eligible profile passes on dev-laptop.
assert_validator pass "comparison-eligible-control" \
  "$(comparison_eligible_profile)" --dispatch-compatible --confirm-comparison-eligibility

# 24) Same profile under the exploratory execution_class hardware profile -> fail.
assert_validator fail "lab-pve-vm-comparison-eligible" \
  "$(comparison_eligible_profile | jq '.hardware_profile = "lab-pve-vm-amd64"')" \
  --dispatch-compatible --confirm-comparison-eligibility

echo ""
if [[ "$FAILURES" -eq 0 ]]; then
  echo "PASS: all guided-profile validator fixtures behaved as expected"
  exit 0
fi
echo "FAIL: $FAILURES guided-profile validator fixture(s) misbehaved"
exit 1
