# DIAGNOSTIC ONLY - not a benchmark result, not a comparison

Transport cost of each server at a fixed rate, one section per server. The rows describe how a server uses TCP and system calls; they rank nothing, carry no ratio and stay out of comparative tables and CLAIMS.md.

Light contract request `GET /api/v1/user?id=1`, 128 connections, topology `single-guest-loopback`.

Segments: per-connection kernel counters (`ss -ti`) at both ends of a window, on the server's side of each connection; loopback, so a segment can carry up to 64 KB and no wire packet is counted. System calls: `perf stat` on the entry tracepoints of the server process, in a later window. User and system time: `/proc/<pid>/stat` over the segment window, with no tracepoint enabled.

## exeris-0.13.2, 20000 requests/s

| Per request | trial 1 | trial 12 | trial 13 | trial 16 | trial 4 | trial 5 | trial 8 | trial 9 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 | 125.0 |
| TCP segments sent to PostgreSQL | 2.0002 | 2.0001 | 2.0002 | 2.0002 | 2.0002 | 2.0001 | 2.0002 | 2.0001 |
| - of these without data (pure ACK) to PostgreSQL | 0.0 | 0.0 | 0.0001 | 0.0 | 0.0 | 0.0 | 0.0001 | 0.0 |
| TCP segments received from PostgreSQL | 2.0002 | 2.0001 | 2.0001 | 2.0002 | 2.0002 | 2.0001 | 2.0001 | 2.0001 |
| System calls | 18.1918 | 17.6102 | 16.4616 | 18.0277 | 17.4096 | 17.8372 | 17.9667 | 16.2683 |
| - `read` | 3.9945 | 3.9933 | 3.9949 | 3.9943 | 3.9936 | 3.994 | 3.9941 | 3.9947 |
| - `futex` | 3.9538 | 3.5935 | 2.9484 | 3.9315 | 3.5215 | 3.7535 | 3.8684 | 2.8379 |
| - `epoll_wait` | 3.299 | 3.1494 | 2.7546 | 3.2019 | 3.0562 | 3.1934 | 3.2038 | 2.6968 |
| - `epoll_ctl` | 2.9424 | 2.8719 | 2.7617 | 2.8977 | 2.8361 | 2.8941 | 2.8984 | 2.7369 |
| - `write` | 2.0003 | 2.0003 | 2.0003 | 2.0003 | 2.0003 | 2.0003 | 2.0003 | 2.0003 |
| - `sendto` | 1.0001 | 1.0001 | 1.0001 | 1.0 | 1.0001 | 1.0001 | 1.0 | 1.0 |
| - `recvfrom` | 1.0001 | 1.0001 | 1.0001 | 1.0 | 1.0001 | 1.0001 | 1.0 | 1.0 |
| - `other` | 0.0015 | 0.0015 | 0.0015 | 0.0016 | 0.0016 | 0.0016 | 0.0015 | 0.0015 |
| - `poll` | 0.0002 | 0.0002 | 0.0001 | 0.0002 | 0.0002 | 0.0001 | 0.0001 | 0.0001 |
| - `madvise` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `clock_nanosleep` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `recvmsg` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 27.2 | 27.12 | 23.45 | 24.87 | 27.11 | 26.28 | 27.05 | 22.73 |
| System time, us | 58.87 | 59.61 | 54.97 | 59.07 | 59.65 | 59.3 | 59.05 | 54.51 |

## quarkus-tuned, 20000 requests/s

| Per request | trial 10 | trial 11 | trial 14 | trial 15 | trial 2 | trial 3 | trial 6 | trial 7 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| TCP segments sent to the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| - of these without data (pure ACK) | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| TCP segments received from the client | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| Response bytes | 115.0 | 115.0 | 115.0 | 115.0 | 115.0 | 115.0 | 115.0 | 115.0 |
| TCP segments sent to PostgreSQL | 3.0099 | 3.01 | 3.0107 | 3.0127 | 3.0118 | 3.012 | 3.0099 | 3.0103 |
| - of these without data (pure ACK) to PostgreSQL | 1.0099 | 1.01 | 1.0107 | 1.0127 | 1.0118 | 1.012 | 1.0099 | 1.0103 |
| TCP segments received from PostgreSQL | 3.0001 | 3.0001 | 3.0001 | 3.0001 | 3.0001 | 3.0001 | 3.0001 | 3.0001 |
| System calls | 14.3522 | 14.2999 | 14.2656 | 14.0232 | 13.9679 | 14.4708 | 14.3051 | 14.2418 |
| - `read` | 4.0578 | 4.0576 | 4.0552 | 4.0565 | 4.0534 | 4.0629 | 4.0614 | 4.0566 |
| - `epoll_ctl` | 2.5282 | 2.5196 | 2.5152 | 2.4973 | 2.4781 | 2.5489 | 2.5354 | 2.5135 |
| - `write` | 2.1131 | 2.111 | 2.1066 | 2.1066 | 2.0987 | 2.1164 | 2.1092 | 2.1107 |
| - `futex` | 1.7958 | 1.7774 | 1.7794 | 1.6453 | 1.6354 | 1.8326 | 1.777 | 1.7501 |
| - `epoll_wait` | 1.5876 | 1.5687 | 1.5527 | 1.4514 | 1.4503 | 1.6283 | 1.5595 | 1.5472 |
| - `sendto` | 1.0001 | 1.0001 | 1.0001 | 1.0001 | 1.0001 | 1.0 | 1.0001 | 1.0001 |
| - `recvfrom` | 1.0001 | 1.0001 | 1.0001 | 1.0001 | 1.0001 | 1.0 | 1.0001 | 1.0001 |
| - `epoll_pwait2` | 0.2659 | 0.2618 | 0.2524 | 0.2622 | 0.2478 | 0.2777 | 0.2585 | 0.2595 |
| - `other` | 0.0036 | 0.0035 | 0.0039 | 0.0036 | 0.004 | 0.0037 | 0.0039 | 0.0039 |
| - `clock_nanosleep` | 0.0001 | 0.0001 | 0.0001 | 0.0001 | 0.0001 | 0.0001 | 0.0001 | 0.0001 |
| - `madvise` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `mprotect` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `poll` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| - `sched_yield` | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 | 0.0 |
| User time, us | 48.96 | 48.85 | 48.71 | 49.3 | 46.74 | 50.54 | 49.46 | 51.33 |
| System time, us | 55.06 | 55.4 | 55.24 | 55.67 | 56.11 | 56.8 | 55.22 | 54.94 |
