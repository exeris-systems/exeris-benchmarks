# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-guest-loopback`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.11.0, 20000 requests/s

| Per request | trial 1 | trial 4 | trial 5 | trial 8 |
|---|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 | 0.0001 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0002 | 2.0001 | 2.0002 |
| System calls | 17.9493 | 18.0407 | 18.1208 | 17.7713 |
| - `read` | 3.9944 | 3.9948 | 3.995 | 3.995 |
| - `futex` | 3.81 | 3.8917 | 3.9446 | 3.7278 |
| - `epoll_wait` | 3.228 | 3.2379 | 3.2567 | 3.154 |
| - `epoll_ctl` | 2.9143 | 2.9132 | 2.9215 | 2.8922 |
| - `write` | 2.0006 | 2.0006 | 2.0006 | 2.0006 |
| - `recvfrom` | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `sendto` | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `other` | 0.0014 | 0.002 | 0.0018 | 0.0012 |
| - `poll` | 0.0002 | 0.0002 | 0.0001 | 0.0002 |
| - `recvmsg` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 26.29 | 24.63 | 25.64 | 27.77 |
| System time, us | 58.65 | 59.13 | 59.48 | 59.23 |
| Target CPUs, user, us | 25.5 | 23.85 | 24.91 | 27.32 |
| Target CPUs, system, us | 35.37 | 35.42 | 35.62 | 35.79 |
| Target CPUs, softirq, us | 22.92 | 23.25 | 23.55 | 23.66 |
| Target CPUs, steal % | 0.203 | 0.207 | 0.196 | 0.203 |

## exeris-0.12.0, 20000 requests/s

| Per request | trial 2 | trial 3 | trial 6 | trial 7 |
|---|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0002 | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0001 | 0.0001 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0001 | 2.0001 | 2.0002 |
| System calls | 16.2657 | 17.9165 | 17.489 | 17.6469 |
| - `read` | 3.9935 | 3.9947 | 3.9943 | 3.9941 |
| - `futex` | 2.7801 | 3.8303 | 3.5276 | 3.6262 |
| - `epoll_wait` | 2.759 | 3.1937 | 3.103 | 3.1501 |
| - `epoll_ctl` | 2.7302 | 2.8955 | 2.8614 | 2.8741 |
| - `write` | 2.0006 | 2.0006 | 2.0006 | 2.0006 |
| - `recvfrom` | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `sendto` | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `other` | 0.0016 | 0.0012 | 0.0015 | 0.0013 |
| - `poll` | 0.0002 | 0.0001 | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 23.96 | 24.75 | 28.37 | 25.82 |
| System time, us | 55.83 | 59.24 | 59.65 | 59.45 |
| Target CPUs, user, us | 22.55 | 24.33 | 27.73 | 25.31 |
| Target CPUs, system, us | 31.84 | 35.93 | 36.07 | 35.97 |
| Target CPUs, softirq, us | 22.21 | 23.38 | 23.54 | 23.56 |
| Target CPUs, steal % | 0.203 | 0.21 | 0.215 | 0.21 |
