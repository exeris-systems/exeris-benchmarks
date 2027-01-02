# Extract behind the findings report

**DIAGNOSTIC AND EXPLORATORY.** Small tables derived on 2 January 2027 from raw files that are not in the
repository (`resource-samples.csv` and `*.jfr` are in `.gitignore`). They support
`../2027-01-01-lab-pve-transport-cost-findings.md` and nothing else. All runs are under `lab-pve-vm-amd64`;
each run's own directory holds its commit, JVM flags and environment.

| File | Derived from | Used in |
|---|---|---|
| `cpu-split-per-window.csv` | `resource-samples.csv` of each trial. Ticks (10 ms) of the target process between its first and last sample, divided by `total_requests`. The thirds are divided by the window's mean request rate, because `wrk` reports no other | §2.1, §3, §7 |
| `deoptimisations.csv` | `jdk.Deoptimization` in the JFR recording of `20261231-long-jfr`: every event after the first sample, and every `ForkJoinPool.runWorker` event of the recording | §7 |
| `c2-compilations.csv` | `jdk.Compilation` at level 4 in the same recording, after the first sample | §7 |
| `host-cpu-parity.json` | Output of `scripts/guest-cpu-parity.sh` on `pve3` (`exb-sut`) and `pve2` (loopback guest), host names left out | §3 |
| `steal-before-and-after-thread-layout.csv` | `role-gates.json` of the debug trials of 30 December, which are not published: `20261230-debug` and `20261230-debug-steal-open` before the helper threads were moved, `20261230-debug-pinned` after | §8 |

Times in the two JFR tables are seconds from the start of the first sample window.
