#!/usr/bin/env bash
# Pull a running kernel-version axis campaign off the system-under-test guest, on the operator's
# machine (Git Bash is enough: ssh, tar, sha256sum; no rsync, no jq).
#
# The campaign writes copy-off/<name>.sha256 after every leg, after a stop and at the end, and waits
# for copy-off/<name>.copied holding that manifest's SHA-256. For every manifest without a matching
# acknowledgement this script copies the listed files (ssh ... tar -cf - | tar -x), checks them with
# sha256sum -c, and only then writes the acknowledgement. Nothing is deleted on the remote side.
#
# It ends once campaign-end.json or campaign-stop.json has been pulled and every manifest is
# acknowledged.
#
# Usage: scripts/pull-axis-campaign.sh --from <ssh alias> --campaign <remote campaign dir> --to <local dir>
#                                      [--interval 30] [--once]
#   --to    must contain the campaign's hardware profile id as a path component
#   --once  one pass, then exit (0 = nothing failed)
# BENCH_PULL_SSH_OPTS: extra ssh options, space separated (e.g. "-F /path/config").
# Exit: 0 done, 1 a copy or a checksum failed (--once), 2 usage

set -euo pipefail

FROM="" CAMPAIGN="" TO="" INTERVAL=30 ONCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from)     FROM="${2:?--from needs a value}"; shift 2 ;;
    --campaign) CAMPAIGN="${2:?--campaign needs a value}"; shift 2 ;;
    --to)       TO="${2:?--to needs a value}"; shift 2 ;;
    --interval) INTERVAL="${2:?--interval needs a value}"; shift 2 ;;
    --once)     ONCE=1; shift ;;
    -h|--help)  sed -n '2,/^$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$FROM" && -n "$CAMPAIGN" && -n "$TO" ]] || { echo "ERROR: --from, --campaign and --to are required" >&2; exit 2; }
[[ "$INTERVAL" =~ ^[0-9]+$ && "$INTERVAL" -gt 0 ]] || { echo "ERROR: --interval must be a positive integer" >&2; exit 2; }
[[ "$CAMPAIGN" != *"'"* ]] || { echo "ERROR: --campaign must not contain a quote" >&2; exit 2; }

SSH_OPTS=()
if [[ -n "${BENCH_PULL_SSH_OPTS:-}" ]]; then
  read -r -a SSH_OPTS <<<"$BENCH_PULL_SSH_OPTS"
fi

# remote <command>: run inside the remote campaign directory.
remote() { ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 "${SSH_OPTS[@]}" "$FROM" "cd '${CAMPAIGN}' && $1"; }

log() { echo "[pull] $*"; }

sha_of() { sha256sum "$1" | awk '{print $1}'; }

marker="$(remote 'cat campaign-hardware-profile.json' </dev/null)" \
  || { echo "ERROR: cannot read campaign-hardware-profile.json in ${FROM}:${CAMPAIGN}" >&2; exit 2; }
profile="$(sed -n 's/.*"hardware_profile"[[:space:]]*:[[:space:]]*"\([a-z0-9-]*\)".*/\1/p' <<<"$marker" | head -n 1)"
[[ -n "$profile" ]] || { echo "ERROR: the remote campaign records no hardware profile" >&2; exit 2; }
normalized_to="${TO//\\//}"
if [[ "/${normalized_to%/}/" != *"/${profile}/"* ]]; then
  echo "ERROR: --to '${TO}' must contain the hardware profile '${profile}' as a path component" >&2
  exit 2
fi
mkdir -p "$TO/copy-off"

# One manifest: copy what it lists, verify, acknowledge.
pull_manifest() {
  local name="$1" ack
  if ! remote "{ cut -c67- 'copy-off/${name}.sha256'; echo 'copy-off/${name}.sha256'; } | tar -cf - -T -" </dev/null \
       | tar -xf - -C "$TO"; then
    log "ERROR: ${name}: copy failed"
    return 1
  fi
  if ! (cd "$TO" && sha256sum --quiet -c "copy-off/${name}.sha256"); then
    log "ERROR: ${name}: checksum verification failed; not acknowledged"
    return 1
  fi
  ack="$(sha_of "$TO/copy-off/${name}.sha256")"
  echo "$ack" > "$TO/copy-off/${name}.copied"
  if ! remote "echo '${ack}' > 'copy-off/${name}.copied.tmp' && mv 'copy-off/${name}.copied.tmp' 'copy-off/${name}.copied'" </dev/null; then
    log "ERROR: ${name}: verified, but the acknowledgement could not be written"
    return 1
  fi
  log "${name}: pulled, verified, acknowledged"
}

# One pass. Returns 0 when nothing failed; sets DONE=1 when the campaign is over and fully pulled.
DONE=0
pass() {
  local listing line name want got failed=0 marker_file finished="" all_pulled=1
  DONE=0
  # "<manifest name> <manifest sha> <ack or ->" per manifest, then "end <file> <sha>".
  if ! listing="$(remote 'for m in copy-off/*.sha256; do
        [ -f "$m" ] || continue
        n=${m#copy-off/}; n=${n%.sha256}
        a=$(cat "copy-off/$n.copied" 2>/dev/null); echo "manifest $n $(sha256sum "$m" | cut -c1-64) ${a:--}"
      done
      for f in campaign-end.json campaign-stop.json; do
        [ -f "$f" ] && echo "end $f $(sha256sum "$f" | cut -c1-64)"
      done; true' </dev/null)"; then
    log "ERROR: cannot list ${FROM}:${CAMPAIGN}"
    return 1
  fi
  while read -r line name want got; do
    case "$line" in
      manifest)
        if [[ "$got" != "$want" ]]; then
          pull_manifest "$name" || failed=1
        fi
        ;;
      end)
        marker_file="$TO/$name"
        finished="$name"
        [[ -f "$marker_file" && "$(sha_of "$marker_file")" == "$want" ]] || all_pulled=0
        ;;
    esac
  done <<<"${listing//$'\r'/}"
  if [[ "$failed" == "0" && -n "$finished" && "$all_pulled" == "1" ]]; then
    DONE=1
    log "${finished} pulled and every manifest acknowledged"
  fi
  return "$failed"
}

while :; do
  rc=0
  pass || rc=1
  [[ "$ONCE" != "1" ]] || exit "$rc"
  [[ "$DONE" != "1" ]] || exit 0
  sleep "$INTERVAL"
done
