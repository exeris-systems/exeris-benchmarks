#!/usr/bin/env bash
# test-status-classification.sh — the ten rows of the classification table in
# docs/status-and-claim-eligibility.md ("Classification Test Cases"), plus the
# final_reason codes that the table does not reach.
#
# runner_status, reproducibility_status and final_reason come from
# classify_bench_status; claim_scope comes from normalize-result.sh, fed with that status.

set -u

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOC="$BENCH_DIR/../../docs/status-and-claim-eligibility.md"
source "$BENCH_DIR/lib/status.sh"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
FAILURES=0
CHECKS=0

ROW='{"benchmark":"T","mode":"thrpt","forks":3,"primaryMetric":{"score":1000.0}}'

# check <name> <bench_rc> <pp_rc> <json content> <metadata y|n> <jfr y|n> <metrics y|n> \
#       <runner> <repro> <reason> <claim_scope> [expected cases] [forks]
check() {
  local name="$1" rc="$2" pp="$3" json="$4" meta="$5" jfr="$6" metrics="$7"
  local want="$8 $9 ${10} ${11}" cases="${12:-0}" forks="${13:-3}"
  local d="$TEST_DIR/$name" status got scope
  mkdir -p "$d"
  echo "run finished" > "$d/c.log"
  printf '%s' "$json" > "$d/c-jmh.json"
  [[ "$jfr" == y ]] && echo data > "$d/c.jfr"
  [[ "$metrics" == y ]] && echo '{"cpu":1.0}' > "$d/c-metrics.json"
  local -a md=("" "" "" "" "" "" "")
  [[ "$meta" == y ]] && md=(abc123 abc123 25.0.4 perf-box-amd64 1.0.0 tls-b3 baseline)
  status=$(classify_bench_status "$rc" "$pp" "$d/c-jmh.json" "$d/c.jfr" "$d/c-metrics.json" "$d/c.log" "$cases" "${md[@]}")
  printf '%s\n' "$status" > "$d/c.status.json"
  echo '{}' > "$d/repro.json"
  # normalize-result.sh reads the rows, so it gets an empty array where the JSON is unreadable
  jq empty "$d/c-jmh.json" 2>/dev/null && cp "$d/c-jmh.json" "$d/n.json" || echo '[]' > "$d/n.json"
  bash "$BENCH_DIR/normalize-result.sh" --jmh-json "$d/n.json" --status-json "$d/c.status.json" \
    --repro-json "$d/repro.json" --output "$d/out.json" --forks "$forks" >/dev/null 2>"$d/err" || cat "$d/err"
  scope=$(jq -r '.claim_scope' "$d/out.json" 2>/dev/null)
  got="$(jq -r '[.runner_status, .reproducibility_status, .final_reason] | join(" ")' <<<"$status") $scope"
  CHECKS=$((CHECKS + 1))
  if [[ "$got" == "$want" ]]; then
    echo "PASS: $name: $got"
  else
    echo "FAIL: $name: expected [$want], got [$got]"
    FAILURES=$((FAILURES + 1))
  fi
}

# doc_row <n>: the four expected values of row n, read from the documentation
doc_row() {
  awk -F'|' -v n="$1" '/^### Classification Test Cases/ {t=1; next} /^### / {t=0}
    t && $2+0 == n && $2 ~ /^ *[0-9]+ *$/ {gsub(/ /,"",$7); gsub(/ /,"",$8); gsub(/ /,"",$9); gsub(/ /,"",$10); print $7, $8, $9, $10}' "$DOC"
}

# row <n> <bench_rc> <pp_rc> <json> <metadata> <jfr> <metrics> <runner> <repro> <reason> <scope>
row() {
  local n="$1"; shift
  if [[ "$(doc_row "$n")" != "$7 $8 $9 ${10}" ]]; then
    echo "FAIL: row $n of the documentation reads [$(doc_row "$n")], this test expects [$7 $8 $9 ${10}]"
    FAILURES=$((FAILURES + 1))
  fi
  check "row$n" "$@"
}

#   n  rc pp json      meta jfr metrics
row 1  0  0 "[$ROW]"   y y y  success complete             ok                       comparison_eligible
row 2  0  0 "[$ROW]"   y n y  success incomplete_artifacts missing_jfr              descriptive_only
row 3  0  0 "[$ROW]"   n y y  success incomplete_metadata  missing_metadata         descriptive_only
row 4  0  0 "[$ROW]"   n n n  success incomplete_metadata  missing_metadata         descriptive_only
row 5  0  0 "[]"       y y y  failed  not_assessable       empty_json               none
row 6  0  0 "[]"       y n n  failed  not_assessable       empty_json               none
row 7  1  0 "[$ROW]"   y y y  partial complete             partial_json             descriptive_partial
row 8  1  0 "[$ROW]"   y n n  partial incomplete_artifacts partial_json             descriptive_partial
row 9  1  0 "[]"       y y y  failed  not_assessable       benchmark_exit_nonzero   none
row 10 0  1 "[$ROW]"   y y y  partial complete             postprocess_exit_nonzero descriptive_partial

# Outside the table
check missing-metrics    0 0 "[$ROW]" y y n success incomplete_artifacts missing_metrics descriptive_only
check invalid-json       0 0 "[{"     y y y failed  not_assessable       invalid_json    none
check missing-cases      0 0 "[$ROW]" y y y partial complete             partial_json    descriptive_partial 3
check fewer-than-3-forks 0 0 "[$ROW]" y y y success complete             ok              descriptive_only 0 1

echo ""
if [[ $FAILURES -gt 0 ]]; then
  echo "FAILED: $FAILURES failure(s) in $CHECKS checks"
  exit 1
fi
echo "All status classification tests passed ($CHECKS checks)"
