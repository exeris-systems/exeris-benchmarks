# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-host-vm-bridge`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 2 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0001 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0001 |
| System calls | 15.9277 | 15.5511 |
| - `read` | 3.9985 | 3.9986 |
| - `epoll_ctl` | 2.7134 | 2.6819 |
| - `futex` | 2.6735 | 2.481 |
| - `epoll_wait` | 2.5376 | 2.3847 |
| - `write` | 2.0007 | 2.0007 |
| - `recvfrom` | 1.0003 | 1.0002 |
| - `sendto` | 1.0003 | 1.0002 |
| - `other` | 0.0031 | 0.0034 |
| - `poll` | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0001 | 0.0001 |
| - `madvise` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| User time, us | 28.48 | 29.53 |
| System time, us | 70.48 | 68.06 |
| Target CPUs, user, us | 27.47 | 26.57 |
| Target CPUs, system, us | 48.03 | 42.93 |
| Target CPUs, softirq, us | 30.4 | 27.39 |
| Target CPUs, steal % | 0.081 | 0.075 |
