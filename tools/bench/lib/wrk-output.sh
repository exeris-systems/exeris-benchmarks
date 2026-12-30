#!/usr/bin/env bash
# wrk-output.sh — parsers for wrk/wrk2 text output. Source this file.

# bench_wrk_socket_errors  (wrk output on stdin)
# Prints connect + read + write + timeout of the first "Socket errors:" line,
# nothing when there is none. The line is indented, so the counts are found by
# their names, not by field position.
bench_wrk_socket_errors() {
  awk -F'[:, ]+' '/Socket errors:/ {
    total = 0
    for (i = 1; i < NF; i++)
      if ($i == "connect" || $i == "read" || $i == "write" || $i == "timeout") total += $(i + 1)
    print total
    exit
  }'
}
