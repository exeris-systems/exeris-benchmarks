#!/usr/bin/env bash
# thread-counters.sh — scheduler counters of a process, per thread, and its system-call counts.
# Read by tools/bench/lib/thread-counters.py and transport-cost.py.

# bench_thread_counters <pid> <file>: one read of /proc, no tracing. Never fails.
bench_thread_counters() {
  {
    echo "at ${EPOCHREALTIME//[!0-9]/}"
    grep -HE '^(Name|Cpus_allowed_list|voluntary_ctxt_switches|nonvoluntary_ctxt_switches|se\.nr_migrations)' \
      /proc/"$1"/task/*/{status,sched}
  } > "$2" 2>/dev/null || true
}

# bench_syscall_events: the perf events of a system-call window (needs passwordless sudo).
bench_syscall_events() {
  local call events=raw_syscalls:sys_enter
  for call in read write readv writev recvfrom sendto recvmsg sendmsg epoll_wait epoll_pwait epoll_pwait2 epoll_ctl \
    poll ppoll futex io_uring_enter sched_yield clock_nanosleep madvise mprotect; do
    ! sudo -n test -d "/sys/kernel/tracing/events/syscalls/sys_enter_${call}" || events+=",syscalls:sys_enter_${call}"
  done
  echo "$events"
}

# bench_count_syscalls <pid> <dir> <seconds> <events> [port]: writes <dir>/perf.csv and <dir>/perf-window;
# with a port also http-start.ss and http-end.ss, the server's client connections at the ends of the window
bench_count_syscalls() {
  # The window is timed by the command perf waits for: with -p, perf adds its duration_time up over threads.
  sudo -n perf stat -x, -o "$2/perf.csv" -e "$4" -p "$1" -- \
    bash -c 'now() { echo "${EPOCHREALTIME//[!0-9]/}"; }
      sockets() { [[ -z "$2" ]] || { echo "at $(now)"; ss -tinHO state established "sport = :$2" | sed "s/^/ESTAB /"; } > "$3/http-$1.ss"; }
      now; sockets start "$2" "$3"; sleep "$1"; sockets end "$2" "$3"; now' _ "$3" "${5:-}" "$2" > "$2/perf-window" \
    && sudo -n chown "$(id -u)" "$2/perf.csv"
}
