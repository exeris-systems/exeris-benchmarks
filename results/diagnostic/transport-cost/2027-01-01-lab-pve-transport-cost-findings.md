# Lab PVE campaign, 30 Dec 2026 – 1 Jan 2027: what the runs showed

> **DIAGNOSTIC AND EXPLORATORY. Not a benchmark result, not a comparison, not a `CLAIMS.md` source.**
>
> Everything here was measured under hardware profile `lab-pve-vm-amd64`, whose `execution_class` is
> `exploratory`. Two kinds of material are mixed and labelled at the point of use:
>
> - **Exploratory leg deltas** of the kernel-version axis (§2). They compare one Exeris kernel version
>   with another inside one campaign on one profile. Nothing else may be read from them.
> - **Diagnostics** (`non_eligible`, §3–§7). They describe how one server behaves. Where two servers
>   appear, each has its own table. The tables rank nothing and carry no ratio between servers, and no
>   statement in this note says that one runtime is cheaper or faster than another.
>
> Under the rule in `docs/status-and-claim-eligibility.md`, evidence of this class may narrow,
> qualify or refute a claim and may never establish one. §9 lists the places where it qualifies
> earlier material.

**Provenance of the figures.** On 2 January 2027 the result tables and the figures quoted from
them were re-derived from the artefacts in this repository: §2 with `scripts/summarize-kernel-version-axis.sh`, the rest from each run's
`result.json`, `resource-metrics.json`, `diagnostic.json` and the files beside them, and §8 from
`gate-re-evaluation.csv`. Figures whose raw files are too large for the repository (the user/system split
of the campaigns, the JFR recording of §7) were re-derived from the originals, and a small extract is in
`20270102-report-extract/`. §14 lists every statement that changed.

Not re-derived: the wire capture on kernel 0.10.1 and the local capture of the heavy contract (§5), the
14 % steal figure (§8) and the `iperf3` figure (§3.1), for which the repository holds no data; the
attribution of profile frames to source changes (§2.3); the garbage-collection statements (§4.2, §8); the
steps of single threads in `20261230-long` (§7); and the repository search of §11. The clock and softirq
figures of §3.1 were read from `host-clock.json`, not recomputed from the host log.

---

## 1. Summary

Status words used below: **measured** (a number with its conditions), **hypothesis** (an
explanation that fits and is not established), **withdrawn** (a reading made during the session that
later data contradicted).

1. **Kernel version, light contract (exploratory).** 0.12.0 costs +1.76 % CPU per request over
   0.11.0 (95 % CI +1.14 to +2.38). 0.13.2 is not distinguishable from 0.12.0. The direct leg
   0.11.0 → 0.13.2 reads +3.64 % (CI +2.15 to +5.14), which is more than the two steps add up to.
   The legs are not transitive on this contract, so the size of the change from 0.11.0 to 0.13.2 is
   known only as from about 1 % (sum of the steps) to 5 % (upper bound of the direct leg).
   *Measured; the disagreement is unexplained.*
2. **Kernel version, heavy contract (exploratory).** The three legs agree: about +0.9 % CPU per
   request from 0.11.0 to 0.13.2, and arm levels repeat across campaigns within 0.1 %. *Measured.*
3. **Where the 0.12.0 step comes from.** A CPU profile attributes about 1 µs of user time per
   request to four places: a column-type lookup on the first `getString` of a column
   in each result, two new clock reads, more
   `ScopedValue` lookups, and an LRU-cache borrow in statement preparation. *Measured at one rate,
   two starts per version.*
4. **A virtual NIC between the roles costs more than the runtime's own code.** For Exeris 0.13.2 at
   saturation on the light contract, moving database and load generator out of the guest raises
   CPU per request in the guest from about 63 to about 88 µs, and the host spends a further 25 µs in
   the guest's vhost threads. *Measured on one host; heap size and host differences were checked and
   do not explain it.* That figure is not the price of a network as such: with the database and the
   load generator on two other hosts, the same server on the same contract needs 82 µs in the guest
   where it needs 92 µs when all three guests share one host (§3.1). Just under half of that
   difference is the processor's clock, which falls when the neighbouring guests are busy.
   *Measured with a forcing test; the other half is not attributed.*
5. **At a fixed rate, CPU per request is not a property of the server alone.** With the same Exeris
   build and the same 20,000 requests/s, the figure ranged from about 64 to about 107 µs across
   separate processes, load generators and generator settings. Inside one process the widest range was
   63.6–76.0 µs (`wrk2` with two threads). `wrk2` fixes the spacing of its requests when it starts, so
   the figure changed between `wrk2` starts: by 9–15 % with four threads and 128 connections, by 20 %
   with two threads. *Measured, with a control.*
6. **For Exeris, a request that arrives alone costs a chain of thread hand-offs.** With evenly
   spaced arrivals there are about 2.6 wake-ups of a sleeping carrier thread per request and about
   7 `futex` calls. Few of those wake-ups find no work. *Measured by two methods that disagree on
   the absolute count.*
7. **`jdk.pollerMode=1` is a trade at saturation on the light contract: about 6 % less throughput for a
   much shorter tail.** Requests/s fall by 6.3 %, CPU per request rises by 6.2 % and p50 rises from 2.5 to
   3.1 ms, while `wrk` reports p99 falling from 21 to 5.8 ms and the longest response from 83 to 35 ms
   (means of six runs). `wrk` back-fills samples after slow responses, which inflates the p90 and p99 of
   the default mode; the maximum is a real response (§6.3). At a fixed rate mode 1 removes 3.7 system
   calls per request and about 4 % of CPU. *Measured.*
8. **Warm-up at a fixed rate takes about three and a half to seven minutes**, and the user-time steps
   coincide with one deoptimisation of `ForkJoinPool.runWorker` per worker thread. *Duration measured in four runs,
   the coincidence in one; the causal link is a hypothesis.*

Twelve readings and predictions made during the session were withdrawn; they are listed in §10 so that
nobody re-derives them from the chat history.

---

## 2. Kernel-version axis: 0.11.0, 0.12.0, 0.13.2 on JDK 25

**Status: exploratory leg deltas.** Topology `single-host-vm-bridge` on `pve3`, three guests, `wrk`
in a closed loop with 128 connections, orchestrated from the load-generator guest. Ten eligible
steps per leg and contract, five in each run order. Arms: C = 0.11.0, G = 0.12.0, H = 0.13.2. The
application bytecode, JDK, JVM flags and the application's dependency pins are held constant; a leg
also carries the transitive versions of the kernel's POM (`bcprov-jdk18on`, `jctools-core`,
`slf4j-api`). No request errors in about 2.5 billion requests across the three campaigns.

CPU per request is guest CPU only. The host's vhost work for the SUT guest is reported separately
and does not differ between arms (24.9–25.1 µs light, 62.6–62.8 µs heavy).

### 2.1 Light contract (`GET /api/v1/user?id=1`)

| Leg | Campaign | Throughput, B vs A | CPU per request, A → B | 95 % CI | Order halves (ab / ba) |
|---|---|---:|---:|---|---|
| C → G | `20261230-gen-full-CG` | −1.75 % | 88.4 → 89.9 µs, +1.76 % | +1.14 to +2.38, excludes zero | −1.76 % / −1.74 % |
| G → H | `20261230-gen-full-GH` | +0.65 % | 90.4 → 89.8 µs, −0.68 % | −1.86 to +0.50, crosses zero | +0.61 % / +0.68 % |
| C → H | `20261231-gen-full-CH` | −3.49 % | 87.8 → 91.0 µs, +3.64 % | +2.15 to +5.14, excludes zero | −4.34 % / −2.64 % |

**The legs do not add up.** The two steps sum to about +1.1 %; the direct leg reads +3.6 %. The
same arm does not repeat across campaigns on this contract:

| Arm | CPU per request in each campaign it appears in |
|---|---|
| C (0.11.0) | 88.4 µs (C→G), 87.8 µs (C→H) |
| G (0.12.0) | 89.9 µs (C→G), 90.4 µs (G→H) |
| H (0.13.2) | 89.8 µs (G→H), 91.0 µs (C→H) |

Arm H moves by 1.3 % between two campaigns run a day apart. That between-campaign movement is as
large as the effect being measured, and the per-leg confidence intervals, which are computed inside
one campaign, do not include it. In the direct leg the order halves also differ by 1.7 points: H
is slower when it runs second. What the three campaigns support together is that 0.12.0 is more
expensive than 0.11.0 on this contract, that 0.13.2 is not distinguishable from 0.12.0 (the interval
of −1.86 to +0.50 % does not exclude that it is cheaper), and that the size of the whole change is
pinned down only to the range from about 1 % (sum of the steps) to 5 % (upper bound of the direct leg).

Two later campaigns with the same arm and layout read 90.8 µs (`20261231-pm-*`, default mode) and
91.7 µs (§3.1). Arm H has therefore been measured at 89.8, 90.8, 91.0 and 91.7 µs, a span of 2.1 %
between campaigns. On this contract and layout, differences of about 2 % between separate campaigns
carry no information.

User time carries most of the C → G difference (19.5 → 20.4 µs, +4.7 %), and it is the same in the
first and the last third of the measurement window (+0.9 and +1.1 µs), so unfinished warm-up does
not explain it. The thirds are divided by the window's mean rate, because `wrk` reports no other. The
split per window is in `20270102-report-extract/cpu-split-per-window.csv`.

### 2.2 Heavy contract (`GET /api/v1/users`)

| Leg | Throughput, B vs A | CPU per request, A → B | 95 % CI |
|---|---:|---:|---|
| C → G | −0.78 % | 300.2 → 302.0 µs, +0.62 % | −0.06 to +1.30, crosses zero |
| G → H | +0.15 % (order halves flip sign) | 301.7 → 303.1 µs, +0.49 % | +0.04 to +0.93, excludes zero |
| C → H | −0.72 % | 300.3 → 302.9 µs, +0.87 % | +0.32 to +1.41, excludes zero |

Here the legs agree with each other and the arm levels repeat across campaigns within 0.1 %
(C 300.2 and 300.3; G 302.0 and 301.7; H 303.1 and 302.9). The change from 0.11.0 to 0.13.2 is
about +0.9 % CPU per request. This contract is bound by the database in this layout, so throughput
says little about the kernel.

With the vhost time added, the G → H interval on heavy includes zero (+0.4 %, −0.03 to +0.8).

RSS is not a footprint figure in these campaigns: no heap size is set, so it records what the
collector chose to commit in a 4 GB guest.

### 2.3 What the 0.12.0 step is made of

**Status: diagnostic.** Loopback guest on `pve2`, `wrk2` at 20,000 requests/s, ten minutes of
warm-up, 240 s CPU profile, two starts per version. Totals do not separate the versions at this
rate (0.11.0: 22.36 and 25.42 µs user; 0.12.0: 24.81 and 25.80 µs), because the arrival pattern
moves them more than the version does (§4). The frames below differ in both starts whatever the
pattern. Values are µs per request on the profile's scale, which reads about 20 % above `/proc`.

| Frame | 0.11.0 | 0.12.0 | Change in 0.12.0 that touches it |
|---|---:|---:|---|
| `JdbcRowCursor.columnPolicy` → `declaredTypeName` → `PgResultSetMetaData.getColumnTypeName` | 0 / 0 | 0.40 / 0.37 | New column-type check on `getString` in `JdbcQueryResult` |
| Clock read (`os::javaTimeNanos`) | 0.33 / 0.35 | 0.53 / 0.55 | `lastActivityNanos` on the write paths of `NativeTcpStream`; a new read in `PersistenceSessionBox.getOrAcquireInternal` |
| `ScopedValue.findBinding` | 0.14 / 0.17 | 0.32 / 0.40 | Mostly `isBound` in the `CommunityHttpExchange` constructor; the dispatcher binds more values per request |
| `LruCache.borrow` in `JdbcPersistenceConnection.prepare` | 0.19 / 0.19 | 0.38 / 0.42 | File changed (SQL translation cache among others); the line is not identified |
| Minor: `CanonicalHeaderNames.tailMatches`, `HashMap.newNode`, Jackson `CharTypes.altEscapesFor` | about 0 | 0.05–0.09 each | New header-name comparison; the others are not attributed |

Together about 1.0 µs on the profile's scale, about 0.85 µs on the `/proc` scale, against +0.9 µs
of user time in the C → G campaign. The first row is paid once per text
column of each result, not per cell: the verdict is kept for the life of the cursor, and the light
request reads one text column of one row. It grows with the number of queries and of text columns,
not with the number of rows.

---

## 3. Where a request's CPU goes, by topology (Exeris 0.13.2, saturation)

**Status: diagnostic.** Arm H, `wrk` closed loop, 128 connections.

| Layout | Host | Contract | Throughput | CPU per request in the guest | of which user / system |
|---|---|---|---:|---:|---|
| One guest, loopback (n=2) | `pve2` | light | 64,179 / 62,606 | 62.2 / 63.7 µs | 14.9 / 47.2 and 15.6 / 48.1 |
| Three guests (n=4) | `pve2` | light | 44,450–44,970 | 87.9–89.0 µs | 19.6–20.6 / 68.2–68.4 |
| Three guests (n=2) | `pve3` | light | 43,205 / 43,773 | 91.1 / 90.1 µs | 21.5 / 69.5 and 20.4 / 69.7 |
| One guest, loopback (n=3) | `pve2` | heavy | 12,497–12,603 | 225.7–226.2 µs | 117.0–118.3 / 107.7–108.7 |
| Three guests (n=2) | `pve3` | heavy | 10,710 / 10,895 | 301.4 / 302.8 µs | 134.7 / 166.7 and 136.9 / 165.9 |

Source of both CPU columns: `cpu_time_seconds` in each run's `resource-metrics.json`, divided by
`total_requests` in its `result.json`. The user and system parts are the same ticks, from
`resource-samples.csv`. That file is beside the runs on `pve2`; for the runs on `pve3` it is not in the
repository, and their split is in `20270102-report-extract/cpu-split-per-window.csv`. The samples of the heavy loopback rows span 119.2–119.3 s of a 120 s
window, so those rows read up to about 0.7 % low; in the other rows the gap is at most 0.1 %.

- On one host, separating the roles raises the light contract's guest CPU per request from about
  63 µs to about 88 µs. The host adds about 25 µs of vhost time for the SUT guest, which no counter
  inside the guest shows.
- Even on loopback about three quarters of the application's CPU on the light contract is system
  time. On loopback that includes softirq work for the receiving side (about 22 µs light, 41 µs
  heavy).
- The heavy loopback rows are bound by the database (its CPUs at 99.5 %, the application's at about
  73 %), so 12,500 requests/s is not the application's limit.

**Two alternative explanations were checked and ruled out.**

- *Heap size.* The runner sets no heap flags, so the JVM sized the heap from guest memory: 980 MB
  maximum in the 4 GB guest on `pve3`, 3,998 MB in the 16 GB loopback guest. Four runs on `pve2`
  with three guests, alternating a 980 MB heap and the default, differ by 0.2 % in throughput and
  0.4 % in CPU per request, which is less than two identical runs differ (1.2 %). Only RSS moves,
  by about 90 MB.
- *Host.* A CPU-only test gives the two hosts within 0.3 % on four CPUs; on one CPU `pve3` is 1.4–
  2.4 % faster (`20270102-report-extract/host-cpu-parity.json`). In the three-guest runs `pve2` came out about 3 % ahead. vCPUs are pinned one to one
  on `pve2` and float inside a set on `pve3`, and the neighbouring guests differ; these were not
  separated.

**A profile limitation found on the way.** Guest CPUs 0 and 2 share a physical core, and so do 1
and 3, but the guest sees four independent cores. The guest's scheduler therefore cannot avoid
placing two busy threads on SMT siblings. This applies equally to every arm and is recorded in
`docs/hardware-profiles.md`.

### 3.1 The same server with the other roles on other hosts

**Status: exploratory levels inside one profile, side by side; not a published claim.** Arm H, light
contract, `wrk` closed loop, 128 connections, n = 5 per topology, run on 1 January 2027. *Bridge*:
all three guests on `pve3`. *LAN*: the same SUT guest on `pve3`, the database on `pve2`, the load
generator on `pve1`, over the laboratory's 1 Gb/s network. All ten steps passed every gate with
no request errors.

| Measure | Bridge | LAN | LAN against bridge |
|---|---:|---:|---:|
| Requests/s | 42,965 (42,244–43,380) | 48,197 (47,824–49,305) | +12.2 % |
| CPU per request, SUT guest | 91.7 µs (90.8–93.4) | 81.9 µs (80.0–82.5) | −10.7 % |
| Host vhost, SUT guest | 25.0 µs (24.5–25.2) | 21.7 µs (21.5–21.7) | −13 % |
| Host vhost, database guest | 21.9 µs (21.9–22.0) | 22.3 µs (22.2–22.3) | +2 % |
| Host vhost, load-generator guest | 11.0 µs | 14.5 µs (14.4–14.5) | other CPU model |
| System calls per request | 10.69 | 10.72 | same |
| `futex` per request | 0.016 | 0.019 | |
| Voluntary / involuntary switches | 0.573 / 0.519 | 0.528 / 0.473 | |
| CPU busy, SUT / database guest | 99.7 % / 48 % | 99.6 % / 51 % | |
| Busiest link direction | 172 Mbit/s | 193 Mbit/s | +12.2 % |
| Steal, maximum | 0.08 % | 0.08 % | |

The ranges of throughput and of CPU per request do not touch. What the table supports:

- **The server does the same work and pays less for it.** System calls per request are equal, and so
  is the traffic: both link figures come to 500 bytes per request on the busiest direction. The extra
  12 % of traffic is the extra 12 % of requests.
- **The host does extra work on the LAN side that the guest does not see.** Softirq time of the whole
  host is 0.04 µs per request on the bridge and 6.5 µs (6.1–6.7) on the LAN, most probably the
  physical network card. That is more than the 3.3 µs by which the SUT guest's vhost time falls, so
  the host's side is not cheaper on the LAN. The host reports 0 for hardware interrupts in both
  layouts, which means that the kernel accounts none there, not that there were none.
- **Latency is not evidence about the network here.** `wrk` reports p50 falling from 2.54 to 2.24 ms
  and p99 from 21.8 to 17.4 ms, but in a closed loop with 128 connections the mean response time is 128
  divided by the throughput (2.98 and 2.66 ms). Faster responses are the same fact as more requests.
- **`wrk`'s own latency figures are higher than that, by construction.** Its reported means are 3.99 and
  3.43 ms. `wrk` 4.1.0 corrects for coordinated omission (`stats_correct`): for every response longer than
  twice the mean interval it adds made-up samples, one interval apart, below that response. They raise
  the mean, p90 and p99, so the p99 figures above are not the 99th percentile of the responses that
  were received. The maximum is not affected.

**What the difference is made of.** *Status: diagnostic, `non_eligible`.* The LAN layout was run
again with the idle database and load-generator guests on `pve3` either left idle or given a
CPU-only load that matches their bridge utilisation (47–49 % and 13–15 %). The load was switched
inside one server process; the cost rose and fell with it each time. Same arm, contract and
saturation, windows without `perf`:

| Condition | Windows | Clock of the SUT's cores | Requests/s | Process CPU per request |
|---|---:|---:|---:|---:|
| LAN, neighbours idle | 3 | 4.62 GHz | 47,744 | 83.2 µs (83.0–83.5) |
| LAN, neighbours loaded | 2 | 4.42 GHz | 45,598 | 87.1 µs (86.7–87.5) |
| Bridge | 6 | 4.42 GHz | 43,252 | 91.8 µs (89.7–94.8) |

- **83.2 → 87.1 µs is the clock.** Boost is on, and busy neighbours lower the frequency of the SUT's
  cores by 4.3 %, which predicts a cost of 87.0 µs. This is 45 % of the whole difference.
- **87.1 → 91.8 µs is something else.** At the same clock the bridge still costs 5.4 % more. Shared
  L3 cache and memory, the neighbours' vhost threads on cores 5 and 6, and the different network path
  are all candidates. The guest's `cache-misses` counter reads practically zero and is unusable, so
  the cache is unchecked.
- Hardware counters point the same way: cycles and instructions per request are within about 1 %
  across the three conditions (304,200–307,600 and 139,600–140,100), and the cycle rate is 4.3 % lower
  on the bridge and 5.2 % lower with loaded neighbours than with idle ones. `perf` lowers throughput by about 40 %, so
  the equality of cycles cannot be carried over to undisturbed runs.
- The order of the columns in the frequency log was checked directly on `pve3`: with host CPU 1
  loaded for 30 s, the column assigned to CPU 1 rose most (by 2.85 GHz), and the host's own listing
  of the files gives the same order for all 32 CPUs. The check is stored with the clock test.

**With the clock and the softirq counted, little of the saving is left.** Guest, vhost and softirq
together are 116.7 µs on the bridge and 110.1 µs on the LAN. Scaled to the bridge's 4.42 GHz the LAN
figure is about 115 µs, 1–2 % below the bridge. *Derived, not measured:* it combines campaign and
diagnostic windows and applies the clock of the SUT's cores to the helper cores as well.

**Consequence for the rows above.** The step from loopback to three guests on one host (63 → 88 µs)
mixes the cost of the virtual network with the cost of sharing the processor. Both layouts share it,
but not equally: three guests add vhost threads that loopback does not have. The clock was not
recorded in those runs. Neither that step nor the difference between bridge and LAN may be read as
the price of the network alone.

**The heavy contract was not run on three hosts, on purpose.** At 10,774 requests/s it moves
927 Mbit/s into the SUT guest (range 918–938 over six bridge trials of arm H), 93 % of a 1 Gb/s link
against a gate of 60 %; `iperf3` measured 940 Mbit/s between the hosts. The link would be the limit
and the result would describe the switch. The figure is a lower bound. Scaled to the 12,557
requests/s of the loopback guest (§3), the same contract would need about 1.08 Gbit/s: a one-host
run of this contract reports a throughput that this network could not carry. *Extrapolated, not
measured.*

---

## 4. Fixed rate: the arrival pattern sets the cost

**Status: diagnostic.** One guest with loopback on `pve2`, light contract, 128 connections.

### 4.1 Two "groups" of starts under `wrk2`

Sixteen starts at 20,000 requests/s (`20261230-starts8`), eight per server, 60 s warm-up and 120 s
windows.

*exeris-0.13.2.* CPU per request 77.2–86.8 µs (mean 83.9), user 22.7–27.2, system 54.5–59.7,
`futex` 2.84–3.95 per request. The starts fell into two clusters: two cheaper ones (`futex` 2.84–
2.95, 77–78 µs) and six dearer ones (3.52–3.95, 84–87 µs). `read`, `write`, `sendto` and `recvfrom`
are identical in both; `futex` and `epoll_wait` differ.

*quarkus-tuned.* CPU per request 102.9–107.3 µs (mean 104.8), user 46.7–51.3, system 54.9–56.8,
`futex` 1.64–1.83 per request. No clustering.

The 60 s warm-up of this series was too short (§7), so its user-time figures are a little high.

### 4.2 The cluster belongs to the load generator's run, not to the server process

- One warmed Exeris process, eight windows, a fresh `wrk2` for each (`20261230-reconnect`): six
  windows dear, two cheap. Connections per reactor were 43 / 42 / 43 in every window.
- Two long runs with one `wrk2` each stayed in one cluster for all 40 samples over 20 minutes, one
  cheap and one dear.
- Softirq time does not move between roles. Over 28 starts it is 57 % application CPUs, 33 %
  database CPUs and 10 % load-generator CPUs in both clusters; in the dear one it rises on the
  application and database CPUs together (+1.3 and +1.2 µs per request) and stays flat on the
  load generator's.
- Garbage collection is the same in both clusters.

### 4.3 It is the spacing of requests

Ten seconds of request-packet arrival times were captured in each of eight windows with a fresh
`wrk2` (`20261231-arrivals`). "Dispersion" is the variance of the number of requests per 1 ms
divided by its mean: 1 for random arrivals, more for bursts, 0 for an even stream.

| Window | `futex` per request | User µs | System µs | Dispersion per 1 ms |
|---|---:|---:|---:|---:|
| 3 | 2.12 | 20.6 | 52.1 | 14.6 |
| 5 | 3.06 | 23.7 | 56.6 | 6.4 |
| the other six | 3.54–3.80 | 24.6–25.0 | 58.1–58.8 | 2.2–3.3 |

The tendency is that burstier arrivals come with fewer `futex` calls and a cheaper request. It is not a
rule: among the six similar windows the order does not hold, and in the control below the dearest window
with two threads (76.0 µs) is one of the burstier ones (dispersion 10.0). Nor does dispersion compare
across generator settings. It is a scale, not two states; the two clusters of §4.1 were the two ends most
often hit.

**Control** (`20261231-ctl-*`), one warmed Exeris process per configuration, eight windows each:

| `wrk2` | Windows at least twice as bursty as typical | `futex` per request, bursty / typical | Dispersion, bursty / typical |
|---|---:|---|---|
| 1 thread, 128 connections | 4 of 8 | 0.51–0.84 / 1.23 | 38–55 / 14–19 |
| 2 threads, 128 connections | 4 of 8 | 0.63–1.78 / 1.79–1.87 | 10–65 / 3.3–6.6 |
| 4 threads, 128 connections | 1 of 8 | 2.94 / 3.70–4.01 | 7.4 / 1.9–3.3 |
| 8 threads, 128 connections | 0 of 8 | – / 4.73–5.23 | – / 1.4–2.5 |
| 4 threads, 64 connections | 0 of 8 | – / 3.82–4.43 | – / 2.4–3.9 |
| 4 threads, 256 connections | 4 of 8 | 2.73–2.97 / 3.56–3.69 | 10–12 / 2.7–3.4 |

From one to eight `wrk2` threads the cost of a request rises by about 10 µs of user and 17 µs of
system time, with the same server and the same rate.

**Hypothesis, not established:** each `wrk2` thread sends about once per millisecond, and the
offset between the threads is fixed when `wrk2` starts. When the threads coincide the server
receives one large burst per millisecond and its threads stay awake between requests.

### 4.4 Three arrival patterns

Hyperfoil 0.30.0 (its `wrk2` command for even spacing, a constant-rate phase with exponential gaps
for random arrivals), run with ZGC, against `wrk2` with four threads. Eight windows of 60 s per
pattern and server, from two processes, in the order Exeris, Quarkus, Quarkus, Exeris. Hyperfoil
uses `epoll_pwait2` in this guest.

Spread of CPU per request between windows (highest over lowest, minus one). "Inside" is the four windows
of one server process, given for each of the two processes; "across" is all eight windows:

| Rate | Pattern | Exeris, inside | Exeris, across | Quarkus, inside | Quarkus, across |
|---|---|---:|---:|---:|---:|
| 20,000 | even | 0.4 / 0.6 % | 1.8 % | 0.1 / 0.1 % | 0.2 % |
| 20,000 | random | 0.5 / 0.7 % | 1.4 % | 0.3 / 0.1 % | 0.3 % |
| 20,000 | `wrk2`, 4 threads | 9.5 / 0.7 % | 9.5 % | 1.1 / 1.7 % | 1.7 % |
| 12,000 | even | 3.6 / 3.0 % | 4.0 % | 1.8 / 3.1 % | 3.2 % |
| 12,000 | random | 1.2 / 0.9 % | 1.7 % | 0.4 / 1.9 % | 1.9 % |
| 12,000 | `wrk2`, 4 threads | 8.4 / 1.3 % | 8.4 % | 6.6 / 7.6 % | 8.1 % |

**† The user/system split is not interpretable with even arrivals, and neither is the CPU time of the
whole guest.** The kernel assigns both by sampling at the timer tick, and evenly spaced requests can run
in step with the tick. At 12,000 requests/s the total of the Exeris process stays within 122–127 µs while
its user part ranges from 34 to 64 µs between windows and the whole-guest figure from 52 to 223 µs; for
Quarkus the ranges are 185–191, 76–106 and 87–239 µs. At 20,000 the user part moves less (31–36 and
66–69 µs); it is marked as a precaution. Process totals stand. That the tick is the cause is an inference
from this pattern, not a measurement.

**20,000 requests/s** (`20261231-patterns`). Idle timeouts were at their defaults in this run
(Exeris 30 s, Quarkus 30 min), so only the Exeris server replaced idle connections inside a window.

*exeris-0.13.2*

| Pattern | Dispersion | CPU per request (range) | User / system | `futex` | Voluntary switches | Connections used |
|---|---:|---:|---|---:|---:|---|
| even | 0.05 | 106.9 µs (105.8–107.7) | 34.0 / 72.8 † | 6.91 | 4.76 | 39–100 |
| random | 1.06 | 100.4 µs (99.6–101.0) | 32.1 / 68.3 | 6.32 | 4.18 | 48–119 |
| `wrk2`, 4 threads | 3.02 | 82.5 µs (76.6–83.9) | 24.2 / 58.3 | 3.81 | 2.45 | 128 |

*quarkus-tuned*

| Pattern | Dispersion | CPU per request (range) | User / system | `futex` | Voluntary switches | Connections used |
|---|---:|---:|---|---:|---:|---|
| even | 0.05 | 146.1 µs (145.9–146.2) | 68.3 / 77.7 † | 3.97 | 3.28 | 128 |
| random | 1.05 | 137.3 µs (137.1–137.6) | 63.9 / 73.3 | 4.03 | 2.93 | 128 |
| `wrk2`, 4 threads | 8.40 | 104.0 µs (103.0–104.8) | 48.1 / 55.8 | 1.79 | 1.00 | 128 |

In this run the process of `quarkus-tuned` used 2.75–2.92 of the guest's four CPUs under Hyperfoil
and every one of its sixteen Hyperfoil windows recorded blocked time (1.1–16.6 ms per second), so
its latency figures in those windows are not valid. Its rate error stayed at or below 0.5 %, so the
CPU-cost gate passes (§8). Its single Vert.x event loop ran at 0.54–0.59 of one core.

**12,000 requests/s** (`20261231-idle-patterns-12000`), idle timeout 30 min for both servers, no
connection replaced, no connection errors.

*exeris-0.13.2*

| Pattern | CPU per request (range) | User / system | `futex` | Voluntary switches | Connections used | Latency-valid windows |
|---|---:|---|---:|---:|---|---:|
| even | 125.1 µs (122.3–127.2) | 46.7 / 78.3 † | 12.14 | 6.67 | 20–55 | 8 of 8 |
| random | 115.6 µs (114.5–116.5) | 40.9 / 74.7 | 10.20 | 5.75 | 22–77 | 8 of 8 |
| `wrk2`, 4 threads | 97.1 µs (91.8–99.5) | 31.8 / 65.3 | 6.48 | 3.64 | 128 | 8 of 8 |

*quarkus-tuned*

| Pattern | CPU per request (range) | User / system | `futex` | Voluntary switches | Connections used | Latency-valid windows |
|---|---:|---|---:|---:|---|---:|
| even | 189.1 µs (185.2–191.2) | 87.6 / 101.5 † | 11.24 | 6.99 | 74–88 | 6 of 8 |
| random | 166.3 µs (163.9–166.9) | 78.7 / 87.6 | 8.96 | 5.32 | 80–101 | 7 of 8 |
| `wrk2`, 4 threads | 132.2 µs (125.7–135.9) | 63.3 / 68.9 | 4.77 | 2.82 | 128 | 8 of 8 |

Three things hold inside each server's own table:

- The order of the patterns is the same at both rates: even spacing is the dearest, `wrk2` the
  cheapest.
- **CPU per request rises when the rate falls.** Each request more often finds the server's threads
  asleep. A single rate therefore does not describe a server; the cost as a function of rate does.
- Hyperfoil takes the most recently used free connection and cannot be told to spread requests
  over all 128, so it uses fewer connections than `wrk2`. That is a difference in the shape of the
  load and is recorded per window.

**What these tables cannot be used for.** They come from one guest with loopback, on an exploratory
profile, with a server configuration (`quarkus.vertx.event-loops-pool-size=1`) whose rationale is
not yet recorded in the repository, and with gates whose thresholds were set during the same
session. They are two descriptions. They are not a comparison of the two runtimes.

---

## 5. Transport per request

**Status: diagnostic.** Light contract, `wrk2` at 20,000 requests/s.

*exeris-0.13.2.* One TCP segment from the client and one to it per request, none without data. Two
segments to PostgreSQL and two from it. The first exchange carries `BEGIN` together with the
`SELECT`; the second is a `ROLLBACK`, sent after the HTTP response. 106 bytes to the database and
95 from it. The pool runs with `autoCommit=false`, `query()` does not commit, and
`JdbcPersistenceConnection.close()` rolls back when the connection is returned after the response.
On kernel 0.10.1 (rebuilt from the July sources) the wire looks the same; there HikariCP issues the
rollback on return. That capture is not in the repository, so this sentence cannot be checked from it.

*quarkus-tuned.* One segment from the client and one to it. Three segments to PostgreSQL, one of
them a pure ACK, and three from it: `BEGIN` goes as a separate simple query and is answered in its
own segment. The second exchange is a `COMMIT`, sent before the HTTP response. 91 bytes to the
database and 94 from it.

Both servers therefore end the transaction at different points relative to the response. §9 says
what that qualifies.

On the heavy contract Exeris 0.13.2 runs three reads one after another on one connection inside
`inReadSession(READ_COMMITTED)`, then answers, then rolls back about 0.07 ms later: four exchanges,
three before the response (four requests captured locally; the times show order, not performance).

After more than 500 ms without use a pooled connection is validated with an empty query before the
next statement; that is HikariCP's standard behaviour and does not occur under continuous load.

### 5.1 Separate guests: what the host adds

Three guests on `pve2`, `wrk2` at 20,000 requests/s, five starts per server. Added cost is against
the mean of the eight loopback starts of §4.1. These runs predate the arrival-pattern findings, so
the generator's pattern was not controlled.

*exeris-0.13.2.* Process CPU per request 92.8–96.6 µs (+11.1 against 83.9: user +2.2, system +9.0);
all CPUs of the guest +14.1 µs. Host vhost time per request: 24.4 µs for the SUT guest, 21.1 µs for
the database guest, 8.2 µs for the load-generator guest. All five starts have `futex` 2.43–2.95
per request. Dividing by the segments that pass each NIC gives about 4.1 µs per segment at the SUT
guest (6 segments) and 5.3 µs at the database guest (4 segments).

*quarkus-tuned.* Process CPU per request 132.6–134.7 µs (+28.8 against 104.8: user +6.2, system
+22.6); all CPUs of the guest +38.0 µs. Host vhost time per request: 31.6 µs for the SUT guest,
31.0 µs for the database guest, 8.5 µs for the load-generator guest. Per segment that is about
4.0 µs at the SUT guest (8 segments) and 5.2 µs at the database guest (6 segments).

In each server's own figures the average cost per segment is about 4 µs at the SUT guest and 5 µs at the
database guest. From these averages it can be inferred that a segment without data costs the host about
as much as one with data; that was not measured separately. The change inside the database and load-generator
guests was not measured.

**The same rate with the other roles on other hosts.** `exeris-0.13.2` only, SUT guest on `pve3`,
bridge and LAN as in §3.1, `wrk2` with four threads and 128 connections at 20,000 requests/s, n = 5
starts per topology (bridge 3, LAN 5, bridge 2, in that order), 120 s warm-up, 60 s window. Every
window passed the rate gate and is latency-valid. Mean (range):

| Per request | Bridge | LAN |
|---|---:|---:|
| Process CPU | 98.5 µs (97.6–99.1) | 96.2 µs (94.1–98.5) |
| of which user | 28.6 (28.0–29.5) | 28.8 (27.4–29.7) |
| of which system | 69.9 (68.1–71.1) | 67.4 (66.4–70.0) |
| System calls | 15.9 (15.6–16.1) | 17.4 (16.5–18.1) |
| `futex` | 2.68 (2.48–2.76) | 3.58 (3.07–3.95) |
| Voluntary switches | 2.00 (1.70–2.08) | 2.14 (2.00–2.26) |
| Arrival pattern: dispersion per 1 ms (not per request) | 6.4 (2.0–8.3) | 5.6 (2.4–10.9) |

- **The means differ by 2.3 µs (2.4 %) in favour of the LAN, and this is not interpreted.** The ranges
  overlap; an exact permutation test over the ten starts gives p of about 0.03. The generator's arrival
  pattern was not controlled and varied between starts as in §4, which alone can move the figure by more.
- **The clock of the SUT's cores was not recorded** in these runs, so it is not known whether the two
  layouts ran at the same one. The host's vhost time was not recorded either.
- **The 11 % of §3.1 is a saturation figure** and does not carry over to this rate.
- The server makes more `futex` calls on the LAN: about 3.9 per request in three starts and about
  3.07 in two. The cause is not known.

---

## 6. The wake-up chain in Exeris 0.13.2

**Status: diagnostic.** Loopback guest, evenly spaced arrivals (Hyperfoil), 20,000 requests/s,
default poller mode. On JDK 25 the default on Linux is mode 2; only modes 1 and 2 exist in JDK 25.

### 6.1 Hand-offs per request

Scheduler tracepoints over the whole guest, five seconds per thread:

| | per request |
|---|---:|
| `futex` calls, all threads (wait / wake) | 7.87 (2.63 / 5.25) |
| … on `ForkJoinPool` carrier threads | 6.33 (2.62 / 3.71) |
| … on `MasterPoller` (a JDK thread; wake only) | 1.15 |
| … on `carrier/native` reactors (wake only) | 0.39 |
| `MasterPoller` wakes a carrier | 1.15 |
| A carrier wakes a carrier | 1.10 |
| A `carrier/native` reactor wakes a carrier | 0.38 |
| PostgreSQL wakes `MasterPoller` | 0.82 |
| The load generator wakes a reactor | 0.82 |

The three `carrier/native` reactors are the kernel's own; their number is CPUs minus one. A fourth
thread of that name only accepts connections.

A request that arrives alone therefore wakes a sleeping carrier about 2.6 times: once when the
request is handed from the reactor (in 0.4 of requests; otherwise the carrier is already running),
once when the database's answer reaches the poller, and once more from carrier to carrier. Under
`wrk2` with four threads the same hand-offs happen about half as often.

### 6.2 Where "carrier wakes carrier" comes from

Wake-up stacks, five seconds, with `-XX:+PreserveFramePointer` (so not a cost measurement). The
stack capture sees fewer wake-ups than the whole-guest tracepoints (0.69 against 1.03–1.07 per
request), so the shares are from a sample.

| Stack | Share |
|---|---:|
| `ForkJoinPool.runWorker` → `Unsafe.unpark` (a worker that took a task wakes another) | 53 % |
| `Poller.subPollerLoop` → `VirtualThread.unpark` → `ForkJoinPool.signalWork` | 41 % |
| `VirtualThread.afterYield` → `ForkJoinPool.execute` → `signalWork` | 6 % |

`MasterPoller` → carrier is `Poller.pollerLoop` → `VirtualThread.unpark` in every sample: it wakes
the sub-poller's virtual thread, which then unparks the blocked thread. The reactor → carrier
hand-off is `NativeTcpReactor.runLoop` → `NativeTcpStream.offerIngress`.

### 6.3 Poller mode 1

Four Exeris processes in the order default, mode 1, mode 1, default, four windows each, even
arrivals at 20,000 requests/s. These ran with Exeris's default 30 s idle timeout.

| Per request | default (two processes) | mode 1 (two processes) |
|---|---|---|
| CPU, µs | 107.3 / 107.1 | 102.6 / 103.4 |
| `futex` (60 s window) | 6.92 / 6.83 | 7.08 / 7.02 |
| System calls | 22.8 / 22.7 | 19.1 / 19.0 |
| Voluntary switches | 4.79 / 4.68 | 4.91 / 4.89 |

The hand-off moves and does not disappear: `Read-Poller` → carrier 1.41–1.47 per request in place
of `MasterPoller` → carrier 1.12–1.18, and carrier → carrier falls from 1.07–1.13 to 0.71–0.77. The
saving is 3.7 system calls per request, because the sub-poller no longer registers with the master
poller.

At saturation on the light contract the sign of the CPU difference reverses. Arm H on `pve3`, three guests, four campaigns in the same order,
n = 6 per mode and contract:

| Contract | Measure | default | mode 1 | Difference |
|---|---|---:|---:|---:|
| light | requests/s | 43,468 (42,988–44,081) | 40,726 (40,355–41,073) | −6.3 % |
| light | CPU per request | 90.8 µs (89.5–91.8) | 96.4 µs (95.5–97.3) | +6.2 % |
| light | p50, ms | 2.51 (2.47–2.53) | 3.10 (3.07–3.13) | +24 % |
| light | p90, ms (back-filled) | 9.23 (9.05–9.38) | 3.52 (3.50–3.54) | −62 % |
| light | p99, ms (back-filled) | 21.3 (20.7–21.8) | 5.84 (5.61–6.43) | −73 % |
| light | max, ms | 83 (73–95) | 35 (21–71) | −58 % |
| heavy | requests/s | 10,774 (10,670–10,907) | 10,728 (10,668–10,788) | −0.4 % |
| heavy | CPU per request | 303.8 µs (301.1–305.9) | 299.8 µs (296.9–303.7) | −1.3 % |
| heavy | p50, ms | 11.4 (11.2–11.4) | 11.5 (11.4–11.6) | +1 % |
| heavy | p90, ms | 15.2 (15.0–15.4) | 15.4 (15.3–15.5) | +2 % |
| heavy | p99, ms | 18.6 (18.3–18.7) | 18.5 (18.3–18.8) | 0 % |
| heavy | max, ms | 147 (95–186) | 105 (89–114) | −29 % |

The light ranges do not touch on any measure; for the maximum they come close (71 against 73 ms).
On light, mode 1 is a trade: about 6 % less throughput and a higher p50 for a much shorter tail.

**How to read the latency rows.** `wrk` back-fills samples after slow responses (§3.1), which inflates p90
and p99 of the default mode. Its reported mean shows how much: 3.92 ms against the 2.94 ms that 128
connections and the throughput imply, but 3.15 against 3.14 ms in mode 1, where hardly any response is
slow enough to trigger it. The size of the p90 and p99 differences is therefore overstated. Their
direction is not an artefact: the back-fill itself needs slow responses, and the maximum is a real
response. These are closed-loop figures at saturation, not latency at a service load.

**Heavy contract.** Throughput differs by less than two campaigns of the same mode do. CPU per request is
lower in both mode 1 campaigns (299.4 and 300.2 µs) than in both default ones (302.2 and 305.3 µs), and
the difference of 3.9 µs is larger than the 3.1 µs between the two default campaigns. With two campaigns
per mode that is suggestive only.

At saturation on three guests the light contract makes 0.017 `futex` calls per
request in the default mode: the carriers do not sleep there at all.

### 6.4 Wake-ups that find no work

Six windows plus three earlier ones, even arrivals, default mode. "No work" means that between the
end of a wait and the next park the thread made no system call other than `futex`; a task that
makes none counts as empty, so these are upper bounds.

| Who asked for the carrier to be woken | Wake-ups per request | Of these without work |
|---|---:|---:|
| `Poller.pollerLoop` (`MasterPoller`) | 0.71–0.76 | 0.064–0.072 |
| Reactor: `NativeTcpCarrier.readIngress` or `NativeTcpReactor.dispatchSelectedKey` | 0.28–0.30 | 0.043–0.048 |
| `Poller.subPollerLoop` | 0.18–0.26 | 0.050–0.057 |
| `ForkJoinPool.runWorker` (propagation) | 0.19–0.22 | 0.020–0.024 |
| All carriers | 1.46–1.51 | 0.196–0.204 (about 13.5 %) |

**The two methods disagree on the absolute number** of carrier wake-ups per request: about 2.6 from
the whole-guest tracepoints of §6.1, about 1.5 here. The difference has not been resolved, so
shares should be read inside one method. What both support is that most wake-ups hand over real
work; the cost of a lone request lies in the number of hand-offs, not in wasted ones.

---

## 7. Warm-up at a fixed rate

**Status: diagnostic.** Four 20-minute runs at 20,000 requests/s (`wrk2`), two of them with JFR.

- `20261230-long`: user time per request fell from about 25.7 to
  about 23.4 µs over seven minutes while system time stayed at about 54.8 µs. The fall came in
  steps on single threads: two of the four `ForkJoinPool` workers went from 6.2 to 5.2 µs, one
  after about five minutes and one after about seven.
- `20261230-long-expensive`: user time per request fell from about 26.8 to about 24.7 µs over the first
  three and a half minutes and was flat after that.
- `20261230-long-jfr`, with JFR: from about 30.6 to about 28.1 µs over four and a half minutes.
- `20261231-long-jfr`, with JFR (2,835 compilations, 411 deoptimisations, one minute of warm-up before the
  first sample): user time fell from 30.1 to about 26.5 µs over the first 240 s and was flat after
  that. During the fall C2 compiled only small or rarely used methods, such as `Parser.parseJdbcSql` at
  19 s; methods of the request path were compiled later (`PGStream.send` at 353 s, the socket write path
  at 827 s) without a step. The only deoptimisations in
  that period were three of `ForkJoinPool.runWorker` (`unstable_if`), at 47.5 s, 150.5 s and
  227.8 s, each coinciding with a step (30.4 → 29.5, 29.3 → 28.1, 27.9 → 26.1 µs). A fourth
  happened during warm-up: four in all, as many as there are workers. The timestamps are in
  `20270102-report-extract/deoptimisations.csv` and `c2-compilations.csv`.

**Hypothesis:** each worker leaves, in turn, the version of the `runWorker` loop compiled at
start-up. This is a coincidence in time in one run.

At saturation the effect is not visible: in arm H on `pve3` the first third of the
window costs 0.4 µs more user time than the last on light in the endurance run, and −0.2 to +0.9 µs more
in the means of the later bridge campaigns.

---

## 8. Changes to the method that came out of this

| Change | Reason |
|---|---|
| Every fixed-rate window records the arrival pattern (dispersion per 1 ms, share of gaps of 20 µs or less) and the connections actually used | §4 |
| Three generators: `wrk2`, `hyperfoil` (even), `hyperfoil-random` | §4.4 |
| Hyperfoil 0.30.0 with ZGC | With G1 the generator paused for about 30 ms several times a minute |
| One HTTP idle timeout for every server of a run (30 min), recorded | Defaults differ (Exeris 30 s, Quarkus 30 min); under Hyperfoil the shorter one replaces connections inside a window |
| The schedule gate is split: CPU-cost validity rests on rate error and generator health; latency validity additionally needs deviation and blocked time within limits | Blocked time is zero against an endpoint without a database (32 windows, both servers), so a non-zero value comes from the server and is a result, not a defect of the window |
| Thresholds from the noise floor: rate error 0.05 % for even starts; deviation 8 ms, interim; blocked time 1 ms per second | Calibration runs `20270101-floor-*`; the deviation figure depends on a single packet and should become a percentile |
| The clock of the SUT's cores is recorded per window | With boost on, a microsecond of CPU time is not a constant unit between layouts (§3.1) |
| Orchestrator on the load-generator guest | Two endurance runs that differ only in this: 91.1 against 90.1 µs, inside the noise |
| Helper threads of each guest moved off the vCPUs' host CPUs | Steal on the SUT guest was 15–16 % (heavy) and 21–22 % (light) in the debug trials before this and at most 0.24 % after (`20270102-report-extract/steal-before-and-after-thread-layout.csv`). The 14 % first quoted for a small-packet test has no record in the repository |
| Redaction of network and machine identifiers with a manifest and a post-redaction checksum file | The `results/raw` contract |

**The threshold change is after the fact and is recorded as such.** `gate-re-evaluation.csv` gives
186 windows of 17 runs under the earlier single gate and under the split one; `20261231-gc-zgc` and the
20,000 requests/s runs of §5.1 are not in it. Under the split gate no window
fails on CPU cost, in any run, for either server. Latency is invalid in:

- all sixteen Hyperfoil windows of `quarkus-tuned` at 20,000 requests/s and three of its sixteen at
  12,000 (`20261231-idle-patterns-12000`), and one of its six at 16,000 (`20261231-idle-rate-16000`);
- every Hyperfoil window of `exeris-0.13.2` in the early runs `20261231-bridge`, `20261231-hf8` and
  `20261231-gc-xmn` (blocked time up to 58.7 ms per second; these predate ZGC for the generator and
  the common idle timeout);
- seven of the 29 Exeris windows of the poller, stack and empty-wake runs. The poller and stack runs
  used the 30 s idle timeout; in the empty-wake runs the recording itself loads the generator's
  cores.

With the common idle timeout (`20261231-idle-patterns-12000`, `20270101-floor-*`) no Exeris window
records blocked time.

---

## 9. What this qualifies in earlier material

These are qualifications of the kind the eligibility rule admits. None of them establishes a new
claim.

1. **Latency tables that set Exeris beside Quarkus on `entity-read-by-id`.** On the light contract
   Quarkus commits before it answers and Exeris rolls back after it answers (§5). The response time
   a client measures includes the second database exchange for one server and not for the other.
   CPU per request counts both.
2. **The pool-size observations of July 2026.** For the same reason an Exeris connection is held
   beyond the end of the response, which counts as an open transaction in `pg_stat_activity`, while
   the Quarkus target has released it. This is a candidate explanation for the difference in idle
   backends between the two arms at pool 128 that the wait-profile summary leaves untraced. The
   July JAR was rebuilt from source for the wire capture, so it is not the binary that ran then.
3. **Any fixed-rate result driven by `wrk2` that did not record the arrival pattern.** At
   20,000 requests/s the pattern alone moved Exeris's CPU per request by about 30 % between patterns
   and by 9–15 % between starts of the same `wrk2` configuration (four threads, 128 connections: 9.0 % in
   `20261230-reconnect`, 9.5 % in `20261231-patterns`, 12.3 % in `20261230-starts8`, 12.9 % in
   `20261230-place8`, 15.2 % in `20261231-arrivals`). Differences of a few per cent between
   arms in such campaigns cannot be separated from the generator's start without repeats over
   several generator starts.
4. **Every earlier per-PostgreSQL rollback count for the Exeris arm.** A read through `query()`
   ends in a rollback, so the database's rollback counter rises with every read.
5. **Absolute CPU per request from any run with all roles on one host.** In this laboratory the same
   server needed 11 % less in the guest when the other roles moved away, 4–5 points of it because of
   the clock (§3.1). Comparisons between arms measured in one layout, such as §2, are not affected by
   this effect; absolute figures, and figures carried from one layout to another, are.
   `perf-box-amd64` runs with turbo off, so the clock part should not arise there; the roles still
   share the processor.

---

## 10. Readings withdrawn during the session

| Reading | What replaced it |
|---|---|
| "A process lands in one of two regimes at start and keeps it." | The regime follows the load generator's run and changes within one process (§4.2). |
| "The regimes are a `ForkJoinPool` behaviour worth reporting to `loom-dev` as such." | The differences in parking are a consequence of the arrival pattern (§4.3). What remains relevant to the scheduler is the number of hand-offs per lone request (§6). |
| "Loopback accounting moves softirq between roles." | The softirq share per role is the same in both clusters (§4.2). |
| "A smaller heap explains the higher user time in the 4 GB guest." | Four controlled runs show no effect (§3). |
| "Poller mode 1 removes one hand-off per request." | The hand-off moves; the gain is in system calls, and the sign reverses at saturation (§6.3). |
| "Poller mode 1 is not worth using." | At saturation on light it trades about 6 % of throughput for a much shorter tail (§6.3). |
| "`ForkJoinPool` propagation wakes a second carrier for nothing about 0.75 times per request." | About 0.02 per request, as an upper bound (§6.4). |
| "The first fixed-rate figures (20,000 requests/s under `wrk2`) give each server's cost at that rate." | They give it for one arrival pattern among several; §4.4 shows how far each server's figure moves with the pattern. |
| "The neighbours on the host cost the server about 10 %." | Loading the neighbours reproduces 3.9 of 8.6 µs, through the clock; the rest is unattributed (§3.1). |
| "The LAN is cheaper on the host's side too, because the vhost time falls." | The physical card adds 6.5 µs of softirq per request, more than vhost saves (§3.1). |
| "On three hosts the cost in the guest stays at 90–95 µs, throughput does not change and latency rises." (prediction) | All three were wrong: 81.9 µs, +12 % requests/s, lower p50 and p99 (§3.1). |
| "HikariCP is in neither arm of the July pool sweep." | The Exeris arm used HikariCP 6.2.1 as pinned by the application's POM; the Quarkus arm used Agroal. Run notes that say "quarkus HikariCP" are mislabelled. |

---

## 11. Found in the kernel on the way

This is reported in `exeris-kernel`; it is listed here only because the benchmark work found it.

- **A write with `RETURNING` sent through `query()` outside an explicit transaction is lost**
  ([exeris-kernel#887](https://github.com/exeris-systems/exeris-kernel/issues/887)). The
  caller gets the generated key and no error; the row is rolled back when the connection is
  returned. Reproduced on 0.13.2 and on the 1.0.0 line by
  `CommunityPersistenceStandaloneReturningWriteIT`. A search of the generators and of eighteen
  capability repositories found no call site that does this; the benchmark application writes
  through `executeUpdate` and `executeManaged`.

---

## 12. Not shown, and open

- Whether the two runtimes differ in cost, in any layout or at any rate. Nothing here can say.
- Why the direct C → H leg on light exceeds the sum of its steps (§2.1).
- What the cost curve looks like: CPU per request against rate, with random arrivals, for each
  server. Two rates are not a curve.
- The cause of the extra in-guest cost on separate guests beyond the segment count (§5.1), and the
  change inside the database and load-generator guests.
- Which of the two counts of carrier wake-ups per request is right (§6.4).
- Whether poller modes that poll on the carrier reduce the hand-offs. They do not exist in JDK 25.
- Bare metal. Every diagnostic here ran inside a KVM guest; none has been repeated without one.
- What makes the bridge about 5 % dearer than the LAN at the same clock (§3.1).
- Whether the clock explains the movement of one arm between campaigns (§2.1). It was not recorded
  there.
- The rationale for one Vert.x event loop in the `quarkus-tuned` target is not written down in the
  repository.
- The guests' flat SMT topology (§3) is still in place.

---

## 13. Data

The directories for §3, §3.1 and §5.1 were matched to this report by value: throughput, CPU per
request and vhost time computed from each directory agree with the figures quoted. They were not
recorded in the text when it was written.

| Section | Directories |
|---|---|
| §2.1–2.2 | `results/raw/kernel-version-axis/lab-pve-vm-amd64/20261230-gen-full-CG`, `20261230-gen-full-GH`, `20261231-gen-full-CH` |
| §2.3 | `results/diagnostic/transport-cost/20261230-armsCG`, `20261231-profile-CG` |
| §3 | `results/raw/kernel-version-axis/lab-pve-vm-amd64/20261230-endurance`, `20261230-gen-endurance`; loopback: `results/diagnostic/transport-cost/20261230-armH-loopback` (`light-1`, `light-2`, `heavy-1` … `heavy-3`); three guests on `pve2` and heap control: `results/diagnostic/transport-cost/20261230-heap-control` (`1-heap980m`, `2-heap-default`, `3-heap-default`, `4-heap980m`) |
| §3.1 | `results/raw/kernel-version-axis/lab-pve-vm-amd64/20270101-bridge-H`, `20270101-lan-H` (host sampler logs in `host-logs/` of each); clock test, host frequency log and column check: `results/diagnostic/lan-sut-cost/20270101-why-2` |
| §4.1–4.2 | `results/diagnostic/transport-cost/20261230-r20000`, `20261230-starts8`, `20261230-reconnect`, `20261230-long`, `20261230-long-expensive`, `20261230-place8` |
| §4.3 | `20261231-arrivals`, `20261231-ctl-t1`, `-t2`, `-t4`, `-t8`, `-c64`, `-c256` |
| §4.4 | `20261231-bridge`, `20261231-hf8`, `20261231-patterns`, `20261231-idle-rate-16000`, `20261231-idle-rate-12000`, `20261231-idle-patterns-12000` |
| §5.1 | `results/diagnostic/transport-cost/20261230-three-r20000`, `20261230-three-more` (host vhost log in `20261230-three-r20000/host-logs/`, covering both); bridge and LAN: `20270101-bridge-r20000-1`, `20270101-lan-r20000`, `20270101-bridge-r20000-2` |
| §6 | `20261231-stacks-default`, `20261231-stacks-mode1`, `20261231-poller-1-default` … `-4-default`, `20261231-empty-wakes`, `20270101-empty-wakes-2`; saturation: `results/raw/kernel-version-axis/lab-pve-vm-amd64/20261231-pm-1-default` … `-pm-4-default` |
| §7 | `20261230-long`, `20261230-long-jfr`, `20261231-long-jfr` |
| §8 | `20270101-floor-12000`, `20270101-floor-20000`, `gate-re-evaluation.csv`, `20261231-gc-xmn`, `20261231-gc-zgc` |
| §2.1, §3, §7, §8 | `20270102-report-extract`: tables derived from raw files that are not in the repository |

**Script commit that produced each run added with this report**

| Runs | Commit of `exeris-benchmarks` |
|---|---|
| `20270101-bridge-H`, `20270101-lan-H` | `7ca17521` |
| `20270101-bridge-r20000-1`, `-2`, `20270101-lan-r20000` | `2a0ac39f`, squashed into `2e3f0df4` (#51) |
| `lan-sut-cost/20270101-why-2` | its own `why2.sh`, stored beside the results, on a checkout of `2a0ac39f` |
| `20261230-armH-loopback` | `5b25d7bf` |
| `20261230-heap-control`, `20261230-three-r20000` | `a3202d6c` |
| `20261230-three-more` | `753bd123` |

The last three are commits of the working branch that was squashed into `ca9cb531` (#45). Neither they
nor `2a0ac39f` are in the history of `main`.

---

## 14. Revisions

**2 January 2027.** The figures were re-derived from the raw artefacts. Statements that changed:

| Section | Before | Now |
|---|---|---|
| §1.1, §2.1 | The change from 0.11.0 to 0.13.2 on light is "between roughly 1 % and 4 %". | From about 1 % (sum of the steps) to 5 % (upper bound of the direct leg). |
| §2.1 | "0.13.2 is no cheaper than 0.12.0." | 0.13.2 is not distinguishable from 0.12.0; the interval does not exclude that it is cheaper. |
| §1.5 | "With the same Exeris process" the figure ranged from 64 to 107 µs. | Same build, separate processes, generators and settings. Widest range inside one process: 63.6–76.0 µs. |
| §1.5, §9.3 | The figure changed between `wrk2` starts "by up to 9 %" / "by 9 %". | By 9–15 % with four threads and 128 connections; 20 % with two threads. |
| §1.7, §6.3 | Poller mode 1 "is not a free improvement"; throughput and CPU only. | A trade: about 6 % less throughput, much shorter tail. p50, p90, p99 and maximum added, with the `wrk` back-fill caveat. |
| §6.3 | Hand-offs: 1.41–1.46, 1.15–1.18, and from 1.07 to 0.73–0.77 per request. | Ranges over all eight windows per mode: 1.41–1.47, 1.12–1.18, and from 1.07–1.13 to 0.71–0.77. |
| §6.3 | "At saturation the sign reverses." | It reverses for CPU on the light contract. |
| §6.3 | "The heavy differences are inside the spread between two campaigns of the same mode." | True for throughput. CPU per request is lower in both mode 1 campaigns; suggestive only. |
| §1.8, §7 | Warm-up takes "four to seven minutes"; "one run each", two runs described. | Three and a half to seven minutes; four runs described. |
| §7 | "No C2 compilation of a request-path method happened under load." | Some did, after the fall in user time and without a step. |
| §7 | Deoptimisations at 47.6, 150.5 and 227.9 s. | 47.5, 150.5 and 227.8 s, with the extract. |
| §7 | First and last thirds differ by 0.4 µs at saturation. | 0.4 µs in one run; −0.2 to +0.9 µs in campaign means. |
| §2.3 | `LruCache.borrow` in 0.11.0: 0.20 / 0.27. | 0.19 / 0.19. |
| §3 | User/system split taken from `resource-samples.csv` beside each run. | For the runs on `pve3` that file is not in the repository; the split is in the extract. Values unchanged. |
| §3.1 | SUT guest busy 99.6 % on the bridge. | 99.7 %. |
| §3.1 | Mean response time given as 128 over throughput only. | Kept; added why `wrk`'s own mean, p90 and p99 are higher. |
| §3.1 | Cycle rate "about 3.5 % lower" on the bridge and with loaded neighbours. | 4.3 % and 5.2 % lower. |
| §4.3 | "The order holds throughout: the burstier the arrivals, … the cheaper the request." | A tendency, not a rule. |
| §4.3 | Two threads: 3 of 8 windows bursty (`futex` 0.63–1.50 / 1.78–1.87, dispersion 19–65 / 3–10). | 4 of 8 (0.63–1.78 / 1.79–1.87, 10–65 / 3.3–6.6). |
| §4.3 | From one to eight threads, 16 µs more system time. | 17 µs. |
| §4.4 | Under Hyperfoil the start-to-start spread is "below 1 %", under `wrk2` 9 %. | Table of spreads inside one process and across two, at both rates. For Exeris at 20,000: 0.4–0.7 % inside, 1.8 % (even) and 1.4 % (random) across. |
| §4.4 | User/system split with even arrivals given without a caveat. | Marked as not interpretable, with the whole-guest CPU, at 12,000 and as a precaution at 20,000. Process totals unchanged. |
| §5 | Wire capture on 0.10.1 stated without a source. | Stated that the capture is not in the repository. |
| §5.1 | "A segment without data costs the host as much as one with data." | An inference from averages per segment. |
| §5.1 | "No difference in CPU per request is shown" between bridge and LAN at 20,000 requests/s. | 2.3 µs in favour of the LAN, p about 0.03, arrival pattern uncontrolled, not interpreted. |
| §6.2 | `VirtualThread.afterYield` share 4 %. | 6 %. |
| §6.4 | Ranges by cause from three windows; `subPollerLoop` 0.20–0.22. | Ranges over all nine windows; `subPollerLoop` 0.18–0.26. The reactor row names both frames. |
| §8 | "Steal reached 14 % under small-packet load." | No record of that test; recorded debug trials show 15–16 % (heavy) and 21–22 % (light) before the change. |
| §8 | `gate-re-evaluation.csv` "gives every window"; list of latency-invalid windows. | 186 windows of 17 runs, two exceptions named. One `quarkus-tuned` window at 16,000 requests/s added to the list. |
| §10 | — | Added: "Poller mode 1 is not worth using." |
| §13 | `2a0ac39f` given as #51; only three commits said to be outside the public history. | #51 is `2e3f0df4` on `main`; `2a0ac39f` is a commit squashed into it and not in the history of `main`. |
| Provenance | Most figures transcribed from run summaries and not re-derived. | States what was re-derived on 2 January 2027 and what could not be. |
