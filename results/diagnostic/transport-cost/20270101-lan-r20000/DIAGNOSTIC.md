# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `three-host-lan-1g`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 2 | trial 3 | trial 4 | trial 5 |
|---|---:|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0001 | 2.0002 | 2.0002 | 2.0001 |
| - of these without data (pure ACK) to PostgreSQL | 0.0001 | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0001 | 2.0001 | 2.0002 | 2.0002 | 2.0001 |
| System calls | 18.0525 | 17.9819 | 16.5433 | 17.9865 | 16.5445 |
| - `read` | 4.0011 | 4.0011 | 4.0011 | 4.0007 | 4.0009 |
| - `futex` | 3.9536 | 3.9128 | 3.0704 | 3.9128 | 3.0747 |
| - `epoll_wait` | 3.1611 | 3.1414 | 2.6804 | 3.1442 | 2.6824 |
| - `epoll_ctl` | 2.9322 | 2.9211 | 2.7871 | 2.9239 | 2.7819 |
| - `write` | 2.0007 | 2.0007 | 2.0007 | 2.0006 | 2.0007 |
| - `recvfrom` | 1.0003 | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `sendto` | 1.0003 | 1.0002 | 1.0003 | 1.0002 | 1.0002 |
| - `other` | 0.003 | 0.004 | 0.0029 | 0.0035 | 0.0031 |
| - `poll` | 0.0002 | 0.0002 | 0.0002 | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0001 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 29.74 | 29.3 | 29.05 | 28.51 | 27.44 |
| System time, us | 66.4 | 67.47 | 66.4 | 70.0 | 66.62 |
| Target CPUs, user, us | 24.44 | 28.37 | 27.97 | 33.91 | 27.68 |
| Target CPUs, system, us | 38.28 | 47.42 | 46.54 | 54.52 | 46.8 |
| Target CPUs, softirq, us | 26.08 | 27.33 | 26.32 | 38.56 | 28.45 |
| Target CPUs, steal % | 0.064 | 0.056 | 0.06 | 0.05 | 0.05 |
