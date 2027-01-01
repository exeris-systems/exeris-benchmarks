# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-guest-loopback`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; loopback, so a segment can carry up to 64 KB and no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 4 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0003 |
| - of these without data (pure ACK) to PostgreSQL | 0.0001 | 0.0001 |
| TCP segments received from PostgreSQL | 2.0001 | 2.0002 |
| System calls | 14.9008 | 17.8155 |
| - `read` | 3.9928 | 3.9951 |
| - `futex` | 2.0693 | 3.755 |
| - `epoll_wait` | 2.2721 | 3.1755 |
| - `epoll_ctl` | 2.563 | 2.886 |
| - `write` | 2.0009 | 2.0008 |
| - `sendto` | 1.0004 | 1.0003 |
| - `recvfrom` | 1.0004 | 1.0003 |
| - `other` | 0.0018 | 0.0022 |
| - `poll` | 0.0002 | 0.0002 |
| - `clock_nanosleep` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| User time, us | 23.27 | 28.1 |
| System time, us | 52.33 | 58.79 |

## quarkus-tuned, 20000 requests/s

| Per request | trial 2 | trial 3 |
|---|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 |
| Response bytes | 115.0 | 115.0 |
| TCP segments sent to PostgreSQL | 3.0125 | 3.0091 |
| - of these without data (pure ACK) to PostgreSQL | 1.0125 | 1.0091 |
| TCP segments received from PostgreSQL | 3.0 | 3.0001 |
| System calls | 13.925 | 14.2268 |
| - `read` | 4.0516 | 4.0561 |
| - `epoll_ctl` | 2.4656 | 2.512 |
| - `write` | 2.1098 | 2.1103 |
| - `futex` | 1.5752 | 1.7397 |
| - `epoll_wait` | 1.4598 | 1.5482 |
| - `sendto` | 1.0003 | 1.0004 |
| - `recvfrom` | 1.0003 | 1.0003 |
| - `epoll_pwait2` | 0.2579 | 0.2557 |
| - `other` | 0.004 | 0.0037 |
| - `poll` | 0.0002 | 0.0001 |
| - `clock_nanosleep` | 0.0001 | 0.0001 |
| - `madvise` | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 |
| User time, us | 49.58 | 51.49 |
| System time, us | 56.67 | 54.84 |
