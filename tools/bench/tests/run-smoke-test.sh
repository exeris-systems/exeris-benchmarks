#!/usr/bin/env bash
# run-smoke-test.sh — run B3 baseline once through run-primary-tls-matrix.sh with one
# short iteration and one fork, and check that the case is reported as a success.
# The numbers mean nothing; only the runner is under test.
#
# Exit code 77: skipped, a prerequisite is missing. Not a pass.

set -u -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MANIFEST="$REPO_ROOT/tools/matrix/manifests/primary-tls-matrix.json"

echo "Checking runner files..."
MISSING=0
for FILE in tools/bench/lib/{certs,paths,jmh,status}.sh tools/bench/run-jmh-case.sh \
            tools/matrix/manifests/primary-tls-matrix.json \
            env/community-sysprops.env .gitignore; do
  if [[ -f "$REPO_ROOT/$FILE" ]]; then
    echo "PASS: found $FILE"
  else
    echo "FAIL: missing $FILE"
    MISSING=1
  fi
done
[[ $MISSING -eq 0 ]] || exit 1

# The environment file must give run-jmh-case.sh both class names.
if ! ( set -e; unset EXERIS_COMMUNITY_CRYPTO_PROVIDER_CLASS EXERIS_COMMUNITY_MEMORY_PROVIDER_CLASS
       source "$REPO_ROOT/env/community-sysprops.env"
       [[ -n "${EXERIS_COMMUNITY_CRYPTO_PROVIDER_CLASS:-}" && -n "${EXERIS_COMMUNITY_MEMORY_PROVIDER_CLASS:-}" ]] ); then
  echo "FAIL: env/community-sysprops.env does not set both provider classes"
  exit 1
fi
echo "PASS: env/community-sysprops.env sets both provider classes"

skip() { echo "SKIP: $1; the B3 run was not made"; exit 77; }
for TOOL in java openssl jq; do
  command -v "$TOOL" >/dev/null 2>&1 || skip "$TOOL not found"
done
[[ -f "$REPO_ROOT/micro/jmh/target/benchmarks.jar" ]] || skip "micro/jmh/target/benchmarks.jar not built"
compgen -G "$HOME/.m2/repository/eu/exeris/exeris-kernel-community/*/exeris-kernel-community-*.jar" >/dev/null \
  || skip "no exeris-kernel-community jar in ~/.m2"

TEST_DIR=$(mktemp -d)
OUT=""
cleanup() {
  rm -rf "$TEST_DIR"
  # Only the directory that this run reported as its own output
  [[ "$OUT" == "$REPO_ROOT/results/raw/tls-matrix/"?* && -d "$OUT" ]] && rm -rf "$OUT"
}
trap cleanup EXIT

jq '(.benchmarks[] | select(.id == "B3") | .phases.baseline.jmh_opts) =
      ["-wi", "1", "-i", "1", "-w", "1s", "-r", "1s", "-f", "1"]' "$MANIFEST" > "$TEST_DIR/manifest.json" || exit 1

echo "Running B3 baseline, one iteration..."
MANIFEST_FILE="$TEST_DIR/manifest.json" BENCH_FILTER='^B3$' MODE=baseline HEADLESS=1 FAIL_FAST=1 AUTO_BUILD_JMH=0 \
  "$REPO_ROOT/scripts/run-primary-tls-matrix.sh" > "$TEST_DIR/run.log" 2>&1
RESULT=$?
OUT=$(sed -n 's/^Output root: //p' "$TEST_DIR/run.log" | tail -1)

if [[ $RESULT -ne 0 ]]; then
  tail -40 "$TEST_DIR/run.log"
  echo "FAIL: run-primary-tls-matrix.sh exited $RESULT"
  exit 1
fi
STATUS=$(jq -r '.runner_status' "$OUT/baseline/B3_baseline.status.json" 2>/dev/null)
if [[ "$STATUS" != "success" ]]; then
  tail -40 "$TEST_DIR/run.log"
  echo "FAIL: B3 baseline runner_status is '${STATUS:-missing}', expected success"
  exit 1
fi
echo "PASS: B3 baseline ran, runner_status=success"
