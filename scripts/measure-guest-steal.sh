#!/usr/bin/env bash
# measure-guest-steal.sh — steal on each role guest under CPU load, packet load and both.
#
# Run on the SUT host with no campaign running; needs iperf3 on every role host.
#   scripts/measure-guest-steal.sh --roles-file <file> [--seconds 7]
#
# The packets are 100-byte UDP, 4 streams of 60 Mbit/s, sent to the measured guest from another one.
# Prints one TSV row per measurement. Exit: 0 every row at or under 0.5 % steal, 1 otherwise, 2 usage.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=/dev/null
source tools/bench/lib/role-hosts.sh

SECONDS_EACH=7 LIMIT=0.5
while [[ $# -gt 0 ]]; do
  case "$1" in
    --roles-file) export BENCH_ROLES_FILE="${2:?}"; shift 2 ;;
    --seconds)    SECONDS_EACH="${2:?}"; shift 2 ;;
    *) echo "usage: $0 --roles-file <file> [--seconds n]" >&2; exit 2 ;;
  esac
done
[[ "$SECONDS_EACH" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: --seconds must be a positive integer" >&2; exit 2; }
bench_roles_configure "$PWD" || exit 2
[[ "$BENCH_ROLE_DB_REMOTE$BENCH_ROLE_LOADGEN_REMOTE" == 11 ]] || { echo "ERROR: the roles file must name three hosts" >&2; exit 2; }

on() { # on <role> <command>
  if [[ "$1" == sut ]]; then bash -c "$2"; else bench_role_ssh "$(_bench_role_dest "$1")" "$2"; fi
}
address() { _bench_role_address "$1"; }

# Prints: steal% softirq% idle%
sampler() {
  printf 'n=%s; burn=%s\n' "$SECONDS_EACH" "$1"
  cat <<'SH'
[ "$burn" = all ] && for i in $(seq "$(nproc)"); do timeout "$n" sh -c 'while :; do :; done' >/dev/null 2>&1 & done
a=$(head -n 1 /proc/stat); sleep "$n"; b=$(head -n 1 /proc/stat)
printf '%s\n%s\n' "$a" "$b" | awk '{ for (i = 2; i <= 9; i++) v[NR, i] = $i }
  END { for (i = 2; i <= 9; i++) t += v[2, i] - v[1, i]
        printf "%.2f\t%.2f\t%.1f\n", (v[2, 9] - v[1, 9]) / t * 100, (v[2, 8] - v[1, 8]) / t * 100, (v[2, 5] - v[1, 5]) / t * 100 }'
SH
}

trap bench_roles_cleanup EXIT
bench_roles_ssh_init

failed=0
printf 'role\tload\tsteal_pct\tsoftirq_pct\tidle_pct\tstate\n'
for role in sut db loadgen; do
  sender=loadgen; [[ "$role" == loadgen ]] && sender=db
  for load in cpu packets cpu+packets; do
    burn=none; [[ "$load" == packets ]] || burn=all
    client=""
    if [[ "$load" != cpu ]]; then
      on "$role" "iperf3 -s -1 -D"; sleep 0.5
      on "$sender" "iperf3 -c $(address "$role") -u -l 100 -b 60M -P 4 -t $((SECONDS_EACH + 2))" >/dev/null 2>&1 & client=$!
      sleep 1
    fi
    row="$(on "$role" "$(sampler "$burn")")"
    state=ok
    if [[ -n "$client" ]] && ! wait "$client"; then state=NO_TRAFFIC; failed=1; fi
    if [[ "$state" == ok ]] && ! awk -v s="${row%%$'\t'*}" -v l="$LIMIT" 'BEGIN { exit !(s != "" && s + 0 <= l) }'; then state=ABOVE_LIMIT; failed=1; fi
    printf '%s\t%s\t%s\t%s\n' "$role" "$load" "$row" "$state"
  done
done
exit "$failed"
