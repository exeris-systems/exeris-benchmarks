# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-host-vm-bridge`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 2 | trial 3 |
|---|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0001 | 2.0002 | 2.0003 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 | 0.0001 |
| TCP segments received from PostgreSQL | 2.0001 | 2.0002 | 2.0002 |
| System calls | 16.071 | 15.9941 | 16.05 |
| - `read` | 3.9986 | 3.9985 | 3.9991 |
| - `futex` | 2.7492 | 2.7383 | 2.7586 |
| - `epoll_ctl` | 2.733 | 2.7163 | 2.7257 |
| - `epoll_wait` | 2.5854 | 2.5364 | 2.5612 |
| - `write` | 2.0006 | 2.0007 | 2.0009 |
| - `sendto` | 1.0002 | 1.0002 | 1.0003 |
| - `recvfrom` | 1.0003 | 1.0002 | 1.0003 |
| - `other` | 0.0034 | 0.0032 | 0.0038 |
| - `poll` | 0.0002 | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0001 |
| - `madvise` | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 |
| User time, us | 28.64 | 28.51 | 27.98 |
| System time, us | 69.79 | 69.97 | 71.13 |
| Target CPUs, user, us | 26.97 | 25.14 | 26.26 |
| Target CPUs, system, us | 46.2 | 44.21 | 45.61 |
| Target CPUs, softirq, us | 29.4 | 27.38 | 34.78 |
| Target CPUs, steal % | 0.069 | 0.067 | 0.06 |
