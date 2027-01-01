# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-guest-loopback`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.11.0, 20000 requests/s

| Per request | trial 1 | trial 4 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0002 |
| System calls | 16.2582 | 17.5092 |
| - `read` | 3.994 | 3.9947 |
| - `futex` | 2.7926 | 3.5278 |
| - `epoll_wait` | 2.7425 | 3.1172 |
| - `epoll_ctl` | 2.7265 | 2.8657 |
| - `write` | 2.0008 | 2.0009 |
| - `recvfrom` | 1.0003 | 1.0003 |
| - `sendto` | 1.0003 | 1.0003 |
| - `other` | 0.0009 | 0.0021 |
| - `poll` | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| User time, us | 22.36 | 25.42 |
| System time, us | 55.94 | 59.19 |
| Target CPUs, user, us | 21.23 | 24.73 |
| Target CPUs, system, us | 32.43 | 35.66 |
| Target CPUs, softirq, us | 22.26 | 23.28 |
| Target CPUs, steal % | 0.19 | 0.213 |

## exeris-0.12.0, 20000 requests/s

| Per request | trial 2 | trial 3 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0002 |
| System calls | 17.5864 | 17.3337 |
| - `read` | 3.9947 | 3.9946 |
| - `futex` | 3.5942 | 3.4458 |
| - `epoll_wait` | 3.1252 | 3.057 |
| - `epoll_ctl` | 2.8688 | 2.8338 |
| - `write` | 2.0008 | 2.0009 |
| - `recvfrom` | 1.0003 | 1.0003 |
| - `sendto` | 1.0003 | 1.0003 |
| - `other` | 0.0018 | 0.001 |
| - `poll` | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| User time, us | 24.81 | 25.8 |
| System time, us | 59.49 | 59.5 |
| Target CPUs, user, us | 24.27 | 25.38 |
| Target CPUs, system, us | 36.06 | 36.08 |
| Target CPUs, softirq, us | 23.47 | 23.65 |
| Target CPUs, steal % | 0.199 | 0.204 |
