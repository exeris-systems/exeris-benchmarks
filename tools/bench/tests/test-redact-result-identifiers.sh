#!/usr/bin/env bash
# test-redact-result-identifiers.sh — the redaction of network and machine identifiers in results.
set -euo pipefail
cd "$(dirname "$0")/../../.."
P="$(mktemp -d)"; trap 'rm -rf "$P"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
tool=tools/redact-result-identifiers.sh

mkdir -p "$P/run/trial/copy-off"
printf '{"address": "192.0.2.16", "host_name": "guest-a-x1", "machine_id": "aaaa1111"}\n' > "$P/run/roles.json"
printf 'GET http://192.0.2.16:8080/ 192.0.2.160\r\nboot bbbb-2222\r\n' > "$P/run/trial/driver.log"
printf 'untouched\n' > "$P/run/trial/metrics.csv"
before_metrics="$(sha256sum < "$P/run/trial/metrics.csv")"
( cd "$P/run" && sha256sum roles.json trial/driver.log trial/metrics.csv > trial/copy-off/leg.sha256 )
before_manifest="$(sha256sum < "$P/run/trial/copy-off/leg.sha256")"
printf '# identifiers of the test guests\nnetwork-address\t192.0.2.16\tguest-a.masked\nnetwork-address\t192.0.2.160\tguest-b.masked\nhost-name\tguest-a-x1\tguest-a\nmachine-id\taaaa1111\tmachine-id-guest-a\nboot-id\tbbbb-2222\tboot-id-guest-a\n' > "$P/rules"

bash "$tool" "$P/run" "$P/rules" >/dev/null || fail "redaction of a plain directory"
grep -rq -e '192\.0\.2\.' -e 'guest-a-x1' -e aaaa1111 -e bbbb-2222 "$P/run" && fail "an identifier is left"
# The longer address is replaced whole, and the wire format's line ends stay.
[[ "$(cat "$P/run/trial/driver.log")" == $'GET http://guest-a.masked:8080/ guest-b.masked\r\nboot boot-id-guest-a\r' ]] \
  || fail "driver log after redaction: $(od -c "$P/run/trial/driver.log" | head -3)"
[[ "$(sha256sum < "$P/run/trial/metrics.csv")" == "$before_metrics" ]] || fail "a file without identifiers changed"
[[ "$(sha256sum < "$P/run/trial/copy-off/leg.sha256")" == "$before_manifest" ]] || fail "the earlier checksum file changed"
( cd "$P/run" && sha256sum -c --quiet post-redaction.sha256 ) || fail "post-redaction checksums do not match the files"
[[ "$(wc -l < "$P/run/post-redaction.sha256")" -eq 5 ]] || fail "post-redaction checksums do not cover every file"
jq -e '.files_checked == 4 and .files_changed == 2
  and ([.classes[] | {(.class): [.files, .occurrences]}] | add)
      == {"network-address": [2, 3], "machine-id": [1, 1], "boot-id": [1, 1], "host-name": [1, 1]}
  and (.classes[0].replacements == ["guest-a.masked", "guest-b.masked"])' "$P/run/redaction-manifest.json" >/dev/null \
  || fail "manifest: $(cat "$P/run/redaction-manifest.json")"
grep -q -e '192\.0\.2' -e aaaa1111 "$P/run/redaction-manifest.json" && fail "the manifest holds an identifier"

# A second run finds nothing and leaves the checksums valid.
bash "$tool" "$P/run" "$P/rules" | grep -q "nothing matched" || fail "a second run changed something"
( cd "$P/run" && sha256sum -c --quiet post-redaction.sha256 ) || fail "checksums after a second run"

# Refusals: a compressed file with an identifier, a malformed rule, an unknown class, no rule.
mkdir "$P/gz"; printf 'at 192.0.2.16\n' | gzip > "$P/gz/smaps.txt.gz"; printf 'at 192.0.2.16\n' > "$P/gz/plain.txt"
bash "$tool" "$P/gz" "$P/rules" >/dev/null 2>&1 && fail "a compressed file with an identifier was accepted"
grep -q '192.0.2.16' "$P/gz/plain.txt" || fail "a refused run changed a file"
[[ ! -e "$P/gz/redaction-manifest.json" ]] || fail "a refused run wrote a manifest"
printf 'network-address 192.0.2.16 x\n' > "$P/bad"; bash "$tool" "$P/run" "$P/bad" >/dev/null 2>&1 && fail "a rule without tabs was accepted"
printf 'secret\ta\tb\n' > "$P/bad"; bash "$tool" "$P/run" "$P/bad" >/dev/null 2>&1 && fail "an unknown class was accepted"
printf '# nothing\n' > "$P/bad"; bash "$tool" "$P/run" "$P/bad" >/dev/null 2>&1 && fail "an empty rules file was accepted"
rc=0; bash "$tool" "$P/missing" "$P/rules" >/dev/null 2>&1 || rc=$?; [[ $rc -eq 2 ]] || fail "a missing directory is a usage error"

echo "PASS: redaction of result identifiers"
