#!/usr/bin/env bash
# Per-thread counters and placement: a live process, then known numbers; the separate system-call window.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
T="$(mktemp -d)"; trap 'kill "${BUSY:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
source tools/bench/lib/thread-counters.sh
P="python3 tools/bench/lib/thread-counters.py"

sh -c 'while :; do sleep 0.05; done' & BUSY=$!
bench_thread_counters "$BUSY" "$T/a"; sleep 1; bench_thread_counters "$BUSY" "$T/b"
$P summary "$T/a" "$T/b" 10 > "$T/live.json"
jq -e '.status == "measured" and .voluntary_per_request > 0.5 and (.cpus_allowed | length) == 1
  and .threads[0].name == "sh"' "$T/live.json" >/dev/null || fail "live process: $(cat "$T/live.json")"
bench_thread_counters 999999999 "$T/none" || fail "a missing process must not stop a run"
$P summary "$T/none" "$T/none" 10 | jq -e '.status == "not_measured"' >/dev/null || fail "no counters, but a figure"

line() { printf '/proc/7/task/%s/status:Name:\t%s\n/proc/7/task/%s/status:Cpus_allowed_list:\t0-3\n/proc/7/task/%s/status:voluntary_ctxt_switches:\t%s\n/proc/7/task/%s/sched:se.nr_migrations                              :      %s\n' "$1" "$2" "$1" "$1" "$3" "$1" "$4"; }
{ echo "at 1"; line 8 w 100 1; line 9 w 0 0; } > "$T/a"
{ echo "at 2"; line 8 w 300 6; line 9 w 50 0; } > "$T/b"
$P summary "$T/a" "$T/b" 100 | jq -e '.voluntary_per_request == 2.5 and .migrations_per_request == 0.05
  and [.threads[].voluntary_per_request] == [2, 0.5] and .cpus_allowed == ["0-3"]' >/dev/null || fail "arithmetic"

stat() { echo "$1 ($2) S 1 2 3 4 5 6 7 8 9 10 $3 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 $4 0"; }
mkdir "$T/p"
{ echo "at 1"; stat 8 w 0 0; stat 9 w 0 1; stat 10 idle 0 0
  echo "at 2"; stat 8 w 50 0; stat 9 w 50 2; stat 10 idle 0 0
  echo "at 3"; stat 8 w 100 0; stat 9 w 100 0; stat 10 idle 0 0
  echo "at 4"; stat 8 w 150 0; stat 9 w 150 3; stat 10 idle 0 0; } > "$T/p/threads-watch"
$P placement "$T/p" 0=2,1=3,2=2,3=3
jq -e '.samples == 4 and (.threads | keys) == ["w#1", "w#2"] and .same_core["w#1 w#2"] == 0.5 and .same_cpu["w#1 w#2"] == 0.25
  and .threads["w#1"].moves_between_samples == 0 and .threads["w#2"].moves_between_samples == 3' "$T/p/thread-placement.json" >/dev/null \
  || fail "placement: $(cat "$T/p/thread-placement.json")"

python3 - "$P" <<'PY' || fail "selectors"
import json, select, socket, subprocess, os, sys
srv = socket.create_server(("127.0.0.1", 0)); port = srv.getsockname()[1]
ends = [socket.create_connection(("127.0.0.1", port)) for _ in range(3)]
got = [srv.accept()[0] for _ in range(3)]
a, b = select.epoll(), select.epoll()
a.register(got[0]); a.register(got[1]); b.register(got[2]); b.register(srv)
r = json.loads(subprocess.check_output([*sys.argv[1].split(), "selectors", str(os.getpid()), str(port)]))
assert sorted((e["client_connections"], e["other"]) for e in r["epolls"]) == [(1, 1), (2, 0)], r
PY

mkdir "$T/s"; printf '%s\n' "1000,,raw_syscalls:sys_enter,1,100.00,," "300,,syscalls:sys_enter_futex,1,100.00,," > "$T/s/perf.csv"
printf '%s\n' 1000000 3000000 > "$T/s/perf-window"
# 8 connections, 100 requests of 71 bytes in 2 s, while the driver's mean over its whole load is 60/s
for end in start:0:1000000 end:1:3000000; do IFS=: read -r name late at <<<"$end"
  { echo "at $at"; for c in 1 2 3 4 5 6 7 8; do
      echo "ESTAB 0 0 10.0.0.1:80 10.0.0.2:$c cubic bytes_received:$((71 * (c + 10 + late * (c < 5 ? 12 : 13))))"; done; } > "$T/s/http-$name.ss"; done
python3 tools/bench/lib/transport-cost.py syscalls "$T/s" 60
jq -e '.total == 10 and .by_name == {futex: 3, other: 7} and .window_seconds == 2 and .requests_per_second == 50 and .request_bytes == 71' "$T/s/syscalls-per-request.json" >/dev/null || fail "system calls"
line() { grep -nE "$1" scripts/run-entity-read-by-id.sh | tail -1 | cut -d: -f1; }
count="$(line '^  count_syscalls_after_measurement')"
for before in 'sampler-stop "\$SUT_TRIAL_DIR" \|\| true$' 'bench_role_pull sut "\$SUT_TRIAL_DIR"' 'pg_stat_statements_snapshot "\$PG_STAT_STATEMENTS_POST_FILE"'; do
  at="$(line "$before")"
  [[ -n "$at" && -n "$count" && "$at" -lt "$count" ]] || fail "system calls are not counted after: $before"
done
echo "PASS: thread counters"
