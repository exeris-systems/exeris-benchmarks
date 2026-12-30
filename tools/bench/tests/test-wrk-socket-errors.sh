#!/usr/bin/env bash
# wrk socket errors reach the error count, and erratum.json reaches the summaries.
# The wrk output under test is the one recorded in two committed runs.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck source=/dev/null
source tools/bench/lib/wrk-output.sh

BASE="results/constrained/entity-read-by-id"
TLS_RUN="${BASE}/20260722T174709Z-tls-tax/mode-tls/exeris-community/repeat-3/result.json"
HEAVY_RUN="${BASE}/20260723T045841Z-memory-cpu-matrix/point-1024m-2vcpu/exeris-community/repeat-1/result.json"
CLEAN_RUN="${BASE}/20260722T174709Z-tls-tax/mode-tls/exeris-community/repeat-1/result.json"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { [[ "$2" == "$3" ]] || fail "$1: expected '$2', got '$3'"; }

parsed() { jq -r '.raw_output' "$1" | tr -d '\r' | bench_wrk_socket_errors; }
expect "read errors" 214 "$(parsed "$TLS_RUN")"
expect "timeouts" 3881 "$(parsed "$HEAVY_RUN")"
expect "run without socket errors" "" "$(parsed "$CLEAN_RUN")"
expect "all four kinds" 10 "$(bench_wrk_socket_errors <<<'  Socket errors: connect 1, read 2, write 3, timeout 4')"

# No runner may go back to reading the counts by field position.
if grep -nE 'Socket errors:.*\$4 \+ \$6' scripts/*.sh; then fail "positional parser in scripts/"; fi

mkdir -p "$TMP"/campaign/repeat-{1,2}
cp "$CLEAN_RUN" "$TMP/campaign/repeat-1/result.json"
cp "$TLS_RUN" "$TMP/campaign/repeat-2/result.json"
scripts/summarize-entity-read-by-id-campaign.sh "$TMP/campaign" >/dev/null
expect "gate without erratum" pass "$(jq -r .gate.result "$TMP/campaign/repeatability-summary.json" | tr -d '\r')"

cat > "$TMP/campaign/repeat-2/erratum.json" <<'JSON'
{"disposition": "excluded", "erratum_pr": 39, "corrected": {"total_errors": 214}}
JSON
scripts/summarize-entity-read-by-id-campaign.sh "$TMP/campaign" >/dev/null 2>&1
expect "gate with erratum" fail "$(jq -r .gate.result "$TMP/campaign/repeatability-summary.json" | tr -d '\r')"
grep -q 'Runs with an erratum: repeat-2 (excluded, PR #39)' "$TMP/campaign/repeatability-summary.md" \
  || fail "the summary does not name the run with an erratum"

if out="$(tools/compute-fairness-index.sh --result-a "$TMP/campaign/repeat-1/result.json" \
    --result-b "$TMP/campaign/repeat-2/result.json" --output "$TMP/fairness.json" 2>&1)"; then
  fail "a fairness index was computed from a run with an erratum"
fi
grep -q 'has an erratum' <<<"$out" || fail "unexpected refusal: $out"

mkdir -p "$TMP"/pairs/run0{1,2}/target-a
echo '{}' | tee "$TMP/pairs/run01/comparative-result.json" > "$TMP/pairs/run02/comparative-result.json"
cp "$TMP/campaign/repeat-2/erratum.json" "$TMP/pairs/run02/target-a/"
if out="$(scripts/aggregate-comparative-results.sh --input-pattern "$TMP/pairs/run*" --scenario-id entity-read-by-id --output-dir "$TMP/agg" 2>&1)"; then
  fail "a pair with an erratum was aggregated"
fi
grep -q 'has an erratum' <<<"$out" || fail "unexpected refusal: $out"

echo "PASS: wrk socket errors are counted and errata are honoured"
