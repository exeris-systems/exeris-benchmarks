# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-guest-loopback`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; a segment can carry up to 64 KB, no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled. Target CPUs: `/proc/stat` over the same window, everything that ran on them.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 2 | trial 3 | trial 4 | trial 5 | trial 6 | trial 7 | trial 8 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0001 | 2.0002 | 2.0002 | 2.0002 | 2.0002 | 2.0002 | 2.0002 | 2.0002 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 | 0.0 | 0.0001 | 0.0001 | 0.0 | 0.0 | 0.0 |
| TCP segments received from PostgreSQL | 2.0001 | 2.0002 | 2.0002 | 2.0001 | 2.0001 | 2.0002 | 2.0002 | 2.0002 |
| System calls | 17.5892 | 16.4086 | 16.3356 | 17.8706 | 18.2107 | 17.4067 | 16.2887 | 17.455 |
| - `futex` | 3.5997 | 2.9232 | 2.8378 | 3.7592 | 4.0455 | 3.4742 | 2.8723 | 3.4867 |
| - `read` | 3.9941 | 3.995 | 3.9938 | 3.9946 | 3.9948 | 3.9939 | 3.9945 | 3.9937 |
| - `epoll_wait` | 3.1268 | 2.7416 | 2.7627 | 3.2125 | 3.2535 | 3.0846 | 2.6953 | 3.1104 |
| - `epoll_ctl` | 2.8663 | 2.7457 | 2.7384 | 2.9016 | 2.9148 | 2.8517 | 2.7243 | 2.8621 |
| - `write` | 2.0006 | 2.0005 | 2.0006 | 2.0006 | 2.0006 | 2.0006 | 2.0006 | 2.0006 |
| - `sendto` | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `recvfrom` | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 | 1.0002 |
| - `other` | 0.001 | 0.0019 | 0.0017 | 0.0015 | 0.0008 | 0.0012 | 0.0012 | 0.0009 |
| - `poll` | 0.0002 | 0.0002 | 0.0002 | 0.0002 | 0.0001 | 0.0002 | 0.0002 | 0.0002 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `recvmsg` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `madvise` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 27.21 | 26.53 | 24.85 | 27.65 | 24.18 | 25.47 | 22.9 | 27.72 |
| System time, us | 59.88 | 55.97 | 56.39 | 60.03 | 58.94 | 58.56 | 54.76 | 59.42 |
| Target CPUs, user, us | 26.57 | 25.23 | 23.53 | 27.21 | 23.48 | 24.63 | 21.38 | 27.09 |
| Target CPUs, system, us | 35.94 | 32.35 | 32.75 | 36.43 | 35.54 | 34.94 | 31.21 | 35.76 |
| Target CPUs, softirq, us | 23.89 | 22.48 | 22.13 | 23.94 | 23.09 | 23.17 | 21.78 | 23.56 |
| Target CPUs, steal % | 0.2 | 0.19 | 0.193 | 0.214 | 0.19 | 0.209 | 0.197 | 0.217 |
