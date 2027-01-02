# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-host-vm-bridge`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 4 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0002 |
| System calls | 15.5634 | 16.4518 |
| - `read` | 3.9978 | 3.9982 |
| - `futex` | 2.4322 | 2.9452 |
| - `epoll_ctl` | 2.6892 | 2.7762 |
| - `epoll_wait` | 2.4423 | 2.7302 |
| - `write` | 2.0002 | 2.0002 |
| - `sendto` | 1.0 | 1.0 |
| - `recvfrom` | 1.0 | 1.0 |
| - `other` | 0.0015 | 0.0016 |
| - `poll` | 0.0002 | 0.0002 |
| - `madvise` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| - `clock_nanosleep` | 0.0 | 0.0 |
| User time, us | 26.68 | 28.16 |
| System time, us | 66.09 | 67.7 |
| Target CPUs, user, us | 26.31 | 26.52 |
| Target CPUs, system, us | 45.5 | 45.58 |
| Target CPUs, softirq, us | 27.67 | 28.56 |
| Target CPUs, steal % | 0.152 | 0.169 |
| Host vhost threads of the sut guest, us | 24.39 | 24.36 |
| Host vhost threads of the db guest, us | 21.08 | 21.06 |
| Host vhost threads of the loadgen guest, us | 8.13 | 8.21 |

## quarkus-tuned, 20000 requests/s

| Per request | trial 2 | trial 3 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 115.0 | 115.0 |
| TCP segments sent to PostgreSQL | 3.0113 | 3.0121 |
| - of these without data (pure ACK) to PostgreSQL | 1.0113 | 1.012 |
| TCP segments received from PostgreSQL | 3.0001 | 3.0002 |
| System calls | 13.9641 | 13.9426 |
| - `read` | 4.0643 | 4.0603 |
| - `epoll_ctl` | 2.5274 | 2.516 |
| - `write` | 2.0941 | 2.0844 |
| - `epoll_wait` | 1.5813 | 1.5766 |
| - `futex` | 1.5206 | 1.5426 |
| - `sendto` | 1.0001 | 1.0 |
| - `recvfrom` | 1.0001 | 1.0 |
| - `epoll_pwait2` | 0.1716 | 0.1575 |
| - `other` | 0.0044 | 0.005 |
| - `sched_yield` | 0.0001 | 0.0001 |
| - `clock_nanosleep` | 0.0001 | 0.0001 |
| - `mprotect` | 0.0 | 0.0 |
| - `poll` | 0.0 | 0.0 |
| User time, us | 52.38 | 58.1 |
| System time, us | 80.19 | 76.64 |
| Target CPUs, user, us | 50.82 | 57.76 |
| Target CPUs, system, us | 48.52 | 46.98 |
| Target CPUs, softirq, us | 33.01 | 33.37 |
| Target CPUs, steal % | 0.177 | 0.173 |
| Host vhost threads of the sut guest, us | 31.5 | 31.6 |
| Host vhost threads of the db guest, us | 31.0 | 31.07 |
| Host vhost threads of the loadgen guest, us | 8.48 | 8.52 |
