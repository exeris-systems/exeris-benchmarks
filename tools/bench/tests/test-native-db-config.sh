#!/usr/bin/env bash
# The packaged PostgreSQL runs with the settings of the compose file.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."

compose="$(awk '$1 == "-" && $2 ~ /^[a-z_]+=/ { print $2 }' runtime/compose/entity-read-by-id-db.yml | tr -d '\r' | sort)"
native="$(sed -nE "s/^([a-z_]+) *= *'?([^']*)'?\r?$/\1=\2/p" runtime/db/native/entity-read-by-id.conf \
  | grep -vE '^(listen_addresses|ssl)=' | sort)"
[[ -n "$compose" ]] || { echo "FAIL: no settings read from the compose file" >&2; exit 1; }
[[ "$compose" == "$native" ]] || { echo "FAIL: settings differ"; diff <(echo "$compose") <(echo "$native"); exit 1; }
echo "PASS: native PostgreSQL settings match the compose file"
