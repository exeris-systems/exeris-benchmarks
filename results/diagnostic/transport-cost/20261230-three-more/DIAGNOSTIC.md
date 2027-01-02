# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-host-vm-bridge`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 4 | trial 5 |
|---|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0002 | 2.0002 |
| System calls | 16.3287 | 15.755 | 16.4588 |
| - `read` | 3.998 | 3.9982 | 3.998 |
| - `futex` | 2.8789 | 2.5789 | 2.9428 |
| - `epoll_ctl` | 2.7577 | 2.7094 | 2.7781 |
| - `epoll_wait` | 2.692 | 2.4664 | 2.7378 |
| - `write` | 2.0003 | 2.0003 | 2.0003 |
| - `sendto` | 1.0 | 1.0001 | 1.0 |
| - `recvfrom` | 1.0 | 1.0 | 1.0 |
| - `other` | 0.0015 | 0.0015 | 0.0016 |
| - `poll` | 0.0002 | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 |
| User time, us | 28.37 | 28.35 | 27.97 |
| System time, us | 68.1 | 64.89 | 68.66 |
| Target CPUs, user, us | 25.85 | 24.75 | 24.87 |
| Target CPUs, system, us | 44.78 | 40.08 | 43.0 |
| Target CPUs, softirq, us | 27.63 | 26.93 | 27.06 |
| Target CPUs, steal % | 0.165 | 0.176 | 0.197 |
| Host vhost threads of the sut guest, us | 24.35 | 24.41 | 24.45 |
| Host vhost threads of the db guest, us | 21.07 | 21.11 | 21.1 |
| Host vhost threads of the loadgen guest, us | 8.22 | 8.14 | 8.14 |

## quarkus-tuned, 20000 requests/s

| Per request | trial 2 | trial 3 | trial 6 |
|---|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 |
| Response bytes | 115.0 | 115.0 | 115.0 |
| TCP segments sent to PostgreSQL | 3.0111 | 3.0118 | 3.0113 |
| - of these without data (pure ACK) to PostgreSQL | 1.011 | 1.0118 | 1.0113 |
| TCP segments received from PostgreSQL | 3.0002 | 3.0001 | 3.0 |
| System calls | 14.0153 | 13.6124 | 13.9462 |
| - `read` | 4.0662 | 4.0614 | 4.0639 |
| - `epoll_ctl` | 2.535 | 2.4847 | 2.5234 |
| - `write` | 2.0854 | 2.0794 | 2.0881 |
| - `epoll_wait` | 1.5936 | 1.4667 | 1.5718 |
| - `futex` | 1.5747 | 1.3651 | 1.5352 |
| - `sendto` | 1.0 | 1.0 | 1.0001 |
| - `recvfrom` | 1.0 | 1.0 | 1.0001 |
| - `epoll_pwait2` | 0.1561 | 0.1505 | 0.1591 |
| - `other` | 0.0039 | 0.0043 | 0.0042 |
| - `clock_nanosleep` | 0.0001 | 0.0001 | 0.0001 |
| - `sched_yield` | 0.0001 | 0.0001 | 0.0001 |
| - `poll` | 0.0 | 0.0 | 0.0 |
| User time, us | 55.39 | 51.87 | 59.44 |
| System time, us | 77.98 | 82.25 | 73.6 |
| Target CPUs, user, us | 58.7 | 52.84 | 61.1 |
| Target CPUs, system, us | 49.99 | 52.05 | 47.73 |
| Target CPUs, softirq, us | 35.46 | 35.06 | 31.36 |
| Target CPUs, steal % | 0.193 | 0.208 | 0.17 |
| Host vhost threads of the sut guest, us | 31.56 | 31.91 | 31.55 |
| Host vhost threads of the db guest, us | 31.1 | 31.0 | 31.04 |
| Host vhost threads of the loadgen guest, us | 8.49 | 8.49 | 8.53 |
