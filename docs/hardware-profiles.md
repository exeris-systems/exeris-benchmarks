# Hardware Profiles

Canonical hardware classes used to qualify benchmark results.
Each result JSON must reference one of these profile identifiers.

---

## dev-laptop

A developer machine. Results in this class are useful for detecting regressions
between two runs on the same machine, but **must not** be published as performance
claims.

| Field | Example value |
|---|---|
| `profile_id` | `dev-laptop` |
| CPU | Any modern x86-64 mobile CPU |
| Cores | 4–16 physical / 8–32 logical |
| RAM | 16–64 GB |
| Storage | NVMe SSD |
| Network | loopback (benchmarks run locally) |
| OS | Linux (any recent kernel), macOS |
| Notes | Turbo Boost likely enabled; background processes possible |

---

## dev-isolated

A developer-controlled Linux machine prepared for low-noise benchmarking.
Used for exploratory and pre-publication runs when a dedicated bare-metal perf box
is not available.

| Field | Example value |
|---|---|
| `profile_id` | `dev-isolated` |
| CPU | Modern x86-64 desktop/workstation CPU |
| Cores | Recorded exactly |
| RAM | Recorded exactly |
| Storage | Local NVMe SSD |
| Network | loopback |
| OS | Linux ≥ 5.15 |
| GUI | Disabled during benchmark run |
| CPU governor | `performance` preferred |
| Background processes | Minimized; browser/IDE/desktop session closed |
| Notes | Lower noise than `dev-laptop`, but still not equivalent to `perf-box-amd64`. Absolute publication claims require explicit caveat unless later confirmed on dedicated hardware. |

### Target-bound local measurement (CPU pinning)

On a loopback box the driver (wrk/h2load), the target JVM, and Postgres all share the same
cores, so a CPU-efficiency improvement in the target does **not** show up as throughput — the
driver just steals back the freed cycles, and run-to-run variance swamps the signal. To make a
local run **target-bound** (target = the bottleneck, so rps tracks target efficiency), pin the
target and the driver to **disjoint** cpusets:

- `run-entity-read-by-id.sh --cpu-affinity <target-cpuset> --client-cpu-affinity <driver-cpuset>`
  (or answer the two affinity prompts in `run-guided.sh`, LOCAL + unconstrained).
- Recommended split on a 12-core box: **target `0-2`** (3 cores — the bottleneck), **driver `3-9`**
  (7 cores — enough to saturate the target), leaving `10-11` for the OS and Postgres. Give the
  target the *smaller* budget so it saturates first.
- Both pins are recorded in the run (`cpuAffinity` / `clientCpuAffinity` in `result.json` notes
  and the guided profile). Keep the two cpusets disjoint — overlapping them reintroduces the
  contention this is meant to remove.

Even target-bound, treat a single run as noisy: take 2–3 repetitions before concluding, and
prefer the JFR CPU-profile share (per-method) as the primary signal for transport/allocation
efficiency work.

---

## ci-runner

GitHub Actions or similar hosted runner. Used only for smoke / regression-detection
runs, never for absolute-number baselines. Hardware is not guaranteed stable between
runs.

| Field | Example value |
|---|---|
| `profile_id` | `ci-runner` |
| CPU | 2–8 vCPU (shared, no pinning) |
| RAM | 7–16 GB |
| Storage | SSD or ephemeral |
| Network | loopback |
| OS | ubuntu-latest |
| Notes | High variance expected; compare only relative to same runner class |

---

## perf-box-amd64

Dedicated bare-metal performance machine, x86-64. Baseline results published
for Community and Enterprise use this profile.

| Field | Required |
|---|---|
| `profile_id` | `perf-box-amd64` |
| CPU model | Recorded exactly (e.g., `AMD EPYC 7763 64-Core`) |
| Physical cores | Recorded |
| Logical threads | Recorded |
| RAM | Recorded (e.g., `128 GB DDR4-3200`) |
| Storage | NVMe SSD (local, not SAN) |
| Network | **Direct L2/VLAN, bare-metal / SR-IOV passthrough** (see network decisions below) |
| OS | Linux ≥ 5.15, `performance` CPU governor |
| Kernel version | **Recorded exactly** (`uname -r`) — the profile id does NOT pin the kernel |
| OS scheduler | **Recorded** (`cfs` / `eevdf`) — see scheduler note below |
| Turbo / Boost | **Disabled** for latency baselines |
| Kernel args | `isolcpus`, `nohz_full` if used — recorded |
| Notes | No other workloads during measurement |

### Network decisions (explicit constraints, not omissions)

`perf-box-amd64` fixes the network shape so packet-processing noise does not leak
into runtime numbers. These are recorded as part of the profile so a reader knows
exactly what was traded away:

- **Direct L2 / VLAN** — no VPN, no VM overlay between load generator and target.
- **`nftables` bypass** — host firewall chains are bypassed on the benchmark path.
  **This is temporary**: it removes `nft_do_chain` cost from the hot path but is
  not a production-representative configuration. Treat any absolute number gathered
  with the bypass as an upper bound, not a production figure.
- **Bare-metal / SR-IOV passthrough** — NIC is passed through directly; no bridge,
  no `docker-proxy` on the target↔client path.

**Trade-off (state it, do not hide it):** this configuration removes virtualization
and packet-processing variance, which is what makes the numbers reproducible — but
it moves *away* from a production-shaped network. Cross-environment claims ("X req/s
in production") are out of scope for this profile. What we trust here: relative
within-profile comparisons. What we do not trust here: absolute production capacity,
and anything involving the bypassed firewall path.

### Kernel and scheduler are not pinned by the profile id

Two runs both labelled `perf-box-amd64` can differ materially with **no code change**
if the kernel or CPU scheduler differs — the CFS→EEVDF switch (kernel default since
6.6) alone can move worst-case throughput by tens of percent. Therefore
`kernel_version` and `os_scheduler` are captured per run (`scripts/capture-env.sh`
into `env.json`; also surfaced in `reproducibility-metadata`). **Never** compare
across differing `kernel_version` / `os_scheduler` without calling out the difference.

### Backend container network mode

When a scenario uses containerized stateful backends (Postgres / Neo4j / Axon),
record `backend_network_mode` (`host` vs `bridge`). Bridge/NAT adds an asymmetric
tax across stacks of differing DB-chattiness — a fairness hazard, not hygiene. See
`docs/methodology.md` → "Backend container networking is a fairness gate".

### Single-box loopback topology (recorded, not a violation)

A dedicated bare-metal box that runs the driver, target, and backends **on one
machine** (loopback) still qualifies as `perf-box-amd64` for CPU/memory
determinism — loopback is a *more* deterministic path than the direct-L2 network
above (no wire), fully consistent with "what we trust: relative within-profile
comparisons". It is recorded, not hidden: the setup writes `perf-box-state.json`
with `topology: single-box-loopback` and `capture-env.sh` fills `turbo_boost` +
`isolated_cpus`. Provisioning + tuning: `tools/perf-box/`. Do NOT present
single-box loopback numbers as network-path capacity, and keep driver/target
cpusets disjoint (pinning discipline in `tools/perf-box/README.md`).

---

## perf-box-arm64

Dedicated bare-metal performance machine, ARM64 (AArch64). Used for
cross-architecture comparison runs.

| Field | Required |
|---|---|
| `profile_id` | `perf-box-arm64` |
| CPU model | Recorded exactly (e.g., `AWS Graviton3`, `Ampere Altra`) |
| Physical cores | Recorded |
| RAM | Recorded |
| Storage | NVMe SSD |
| Network | loopback or dedicated NIC |
| OS | Linux ≥ 5.15 |

---

## cloud-vm-do-cpu-optimized

DigitalOcean CPU-Optimized droplet (dedicated vCPUs) used as a **single-box campaign
runner**: target JVM, databases, and load driver co-located on one droplet, separated
by **disjoint taskset cpusets** exactly as described under `dev-isolated` →
"Target-bound local measurement". Used for exploratory and cross-runtime campaign
runs when a dedicated bare-metal perf box is not available. Provisioning tooling:
`tools/cloud/do/`.

| Field | Value |
|---|---|
| `profile_id` | `cloud-vm-do-cpu-optimized` |
| CPU | Dedicated cloud vCPU (Intel 2.6 GHz+); model string **recorded exactly per run** |
| Cores | Recorded exactly (e.g., 8 vCPU) |
| RAM | Recorded exactly (e.g., 16 GB) |
| Storage | Virtualized SSD/NVMe |
| Network | loopback (driver and target co-located) |
| CPU pinning | **Required** — disjoint `--cpu-affinity` / `--client-cpu-affinity` cpusets, both recorded per run |
| OS | Ubuntu 24.04 LTS; kernel version recorded exactly (`uname -r`) |
| CPU governor | Not controllable (hypervisor-managed) — recorded as such |
| Notes | See trade-offs below |

Example split on an 8 vCPU droplet (target gets the *smaller* budget so it saturates
first): target `0-1`, driver `2-5`, OS + containers `6-7`.

### Trade-offs (state them, do not hide them)

- **Hypervisor present**: no turbo/governor control, no `isolcpus`, and residual
  neighbor noise is possible despite dedicated vCPUs. Two droplets on the same slug
  can land on different physical CPU models — record the CPU model per run and never
  compare across differing models without calling it out.
- **Loopback, same box** — all `dev-isolated` local-measurement caveats apply
  (pinning removes core-stealing, not cache/memory-bandwidth sharing).
- Running two campaigns in parallel on **two separate droplets** is fine (they share
  nothing); running two campaigns on **one** droplet concurrently is not.
- A driver-split variant over the VPC private network (low-level drivers with
  `*_BASE_URL_OVERRIDE` against a target on a second droplet) is a **different
  measurement class** — different network model, no local PID access for
  resource/JFR sampling. Do not mix its numbers with single-box runs of this
  profile without an explicit caveat.
- What we trust here: **relative within-profile comparisons** (same droplet, same
  pinning split, same run window). What we do not trust: absolute production
  capacity claims, or promotion of numbers to `perf-box-amd64`-grade baselines.
  Absolute publication claims require an explicit caveat.

---

## cloud-vm-do-shared

DigitalOcean Basic (shared vCPU) droplet — the fallback class when CPU-Optimized
sizes are not unlocked on the account. Same tooling and topology options as
`cloud-vm-do-cpu-optimized`, but vCPUs are **shared with neighbors**: steal time
is possible and unmeasurable in advance. **Exploratory-only**: soak/drift runs and
relative trends within a single run window. Never comparison-eligible, never a
baseline source.

| Field | Value |
|---|---|
| `profile_id` | `cloud-vm-do-shared` |
| CPU | Shared cloud vCPU (e.g. `s-4vcpu-8gb-intel`); model + steal-time recorded per run |
| Cores | Recorded exactly |
| RAM | Recorded exactly |
| Network | loopback or VPC private subnet (recorded; axes as in `cloud-vm-do-cpu-optimized`) |
| OS | Ubuntu 24.04 LTS; kernel recorded exactly |
| Notes | `vmstat` steal sample captured by `capture-env.sh`; claims limited to descriptive/trend statements |

---

## lab-pve-vm-amd64

Three KVM guests on one Proxmox VE host, one guest per role: system under test,
database, load generator. The host, `pve3`, is shared laboratory equipment. Used for exploratory runs in
which the three roles are separated by a (virtual) network instead of sharing one OS
instance. **`execution_class` is `exploratory`**: never a baseline source, never a
`CLAIMS.md` source, never a cross-runtime comparison. The rule for what evidence of this
kind may do is in
[status-and-claim-eligibility.md](status-and-claim-eligibility.md#document-level-claim_scope-for-published-reports--the-claims-based-rule):
"Weaker evidence may narrow, qualify or refute a claim, but never establish one."

Topology: `single-host-vm-bridge`; `three-host-lan-1g` keeps the same system-under-test
guest and moves the database and the load generator to guests on two other hosts (see
[Topology ids](#topology-ids)). Campaign procedure:
[lab-pve-campaign-runbook.md](lab-pve-campaign-runbook.md).

| Field | Value |
|---|---|
| `profile_id` | `lab-pve-vm-amd64` |
| Hypervisor | Proxmox VE 9.1 (KVM/QEMU), host kernel `6.17.4-2-pve` |
| Host CPU | AMD Ryzen 9 5950X, 16 cores / 32 threads; the SMT sibling of core n is CPU n+16; L3 groups: cores 0–7 and cores 8–15 |
| Host RAM | 64 GB |
| Host CPU frequency | `amd-pstate-epp`, governor `performance`, boost on |
| Guest OS | Ubuntu 24.04 cloud image; guest kernel recorded exactly per run (`uname -r`) |
| Guest CPU | CPU type `host`; vCPU count per guest in the table below; the guest sees flat cores with no SMT topology |
| Guest RAM | Per guest in the table below; ballooning off |
| Storage | virtio-scsi with an I/O thread, LVM-thin on the host's local disk |
| Network | virtio NIC with 4 queues per guest, all three on one Linux bridge on the host |
| CPU pinning | Per guest: Proxmox `affinity` confines the QEMU process to the guest's host-CPU set. `scripts/pve-thread-layout.sh` then leaves only the vCPU threads there and moves every other QEMU thread to helper CPUs (table below). Guest CPU k is not a fixed host CPU |
| Claim scope | `exploratory` for every trial. A leg step of the kernel-version axis campaign may be `comparison_eligible` (see below). Direct runs, baseline seeding and every cross-runtime pair are refused |
| Notes | See trade-offs below |

| Role | Guest | VM id | Host CPUs (pinned set) | vCPU | RAM | Disk | SSH alias |
|---|---|---|---|---|---|---|---|
| System under test | `exb-sut` | 7801 | 2,3,18,19 | 4 | 4 GB | 16 GB | `exb-sut` |
| Database | `exb-db` | 7802 | 8–11,24–27 | 8 | 8 GB | 24 GB | `exb-db` |
| Load generator | `exb-loadgen` | 7803 | 12–15,28–31 | 8 | 4 GB | 16 GB | `exb-gen` |

Helper CPUs, for the vhost, I/O and main-loop threads of each guest: 7801 on 4,20; 7802 on
5,21; 7803 on 6,22. The layout holds for running threads only and is lost when a guest is
stopped and started. A campaign refuses to start without the output of
`pve-thread-layout.sh verify` showing this layout, taken after the guests started.

Guest addresses come from DHCP and may change after a long shutdown, so no address is
part of this profile: the guests are reached through the SSH aliases, and a run records
the addresses it actually used. The role hosts of a run are named in one roles
file (`runtime/env/role-hosts.example.env`, passed with `--roles-file`).

### Single guest on one host (`single-guest-loopback`)

A second placement of the same profile, on another hypervisor host with the same CPU model:
all three roles in one guest, over loopback. Set beside the three-guest placement it shows what
the virtual NICs and the bridge cost. It is a different topology, so its figures share no table
with the others as if they were one series.

| Field | Value |
|---|---|
| Host | `pve2`, AMD Ryzen 9 5950X; kernel, frequency driver, governor, EPP and boost are recorded per trial |
| Guest | `exb-loop`, VM id 7811, 20 vCPU, CPU type `host`, 16 GB RAM, ballooning off, 32 GB disk |
| Created by | `scripts/pve-create-loopback-guest.sh` |
| CPU pinning | Each vCPU thread on one host CPU (map below), set by `PVE_THREAD_LAYOUT=loopback scripts/pve-thread-layout.sh apply`; lost when the guest is stopped |
| Helper threads | vhost, I/O and main-loop threads on host CPUs 4–6,20–22 |
| Database | Packaged PostgreSQL 16 in the guest (`BENCH_DB_RUNTIME=native`), held to its CPUs with systemd `AllowedCPUs` |

| Role | Guest CPUs | Host CPUs, in the same order |
|---|---|---|
| System under test | 0,1,2,3 | 2,3,18,19 |
| Database | 4,5,6,7,8,9,10,11 | 8,9,10,11,24,25,26,27 |
| Load driver, runner, samplers | 12,13,14,15,16,17,18,19 | 12,13,14,15,28,29,30,31 |

These are the host CPU numbers the three guests use, so each role has the same physical
cores, SMT siblings and L3 group in both placements. The guest sees 20 flat cores: guest CPUs 0
and 2 are SMT siblings on the host, and neither the guest scheduler nor the JVM knows it. This is
CPU placement and not core isolation: the host may run other work on the same CPUs, which shows up
as steal.

A trial records `guest-window.json`: busy, user, system, softirq and steal time per role CPU set over
the measurement window, with the `guest_steal` verdict (limit 0.5 %). Softirq work of loopback
traffic runs on the CPU that sends. Which guests ran on the host comes from a log taken on the host
(`pve-thread-layout.sh guests`), attached afterwards with `scripts/attach-host-guests.sh`.

`scripts/guest-cpu-parity.sh` measures CPU-only throughput on guest CPUs 0–3. Run on both hosts, it
shows how far the two machines differ before any network or database is involved.

### What may be compared

| Path | Under this profile |
|---|---|
| Kernel-version axis campaign, leg step | `claim-status.json` is `comparison_eligible` when every gate in the step's `stage7-gate-report.csv` passes, `guest_steal`, `role_commits_equal` and `clocks_close` among them, each judged against a limit no looser than its default, and both trials ran one benchmark commit. It licenses within-profile leg deltas inside that campaign only: never a published claim, a baseline or a cross-runtime statement |
| Debug-contract and single-arm steps | Descriptive levels; never `comparison_eligible` |
| `run-comparative.sh`, the triad scripts, `run-iso-budget-sweep-ab-ba.sh`, `run-entity-read-by-id-campaign.sh --mode pairwise-runtime`, the memory/CPU matrix, TLS-tax and connection-pool sweeps, the `run-*-n3.sh` pairs, the promotion triad and the saga campaign | Refused before any target starts, for every pair |
| `run-transport-cost-diagnostic.sh --diagnostic-mode transport-cost` | Allowed. It observes two runtimes one after the other and describes how each uses TCP and system calls. Diagnostic only: `claim-status.json` is always `non_eligible`, there is no `result.json`, and the output stays in `results/diagnostic/`, out of comparative tables and `CLAIMS.md` |
| Any run under `single-guest-loopback` | Descriptive levels; never `comparison_eligible` |
| `--claim-scope comparison-eligible` on a single-target run; baseline seeding | Refused |

### Idle baseline (2026-12-29, no other guest running on the host)

| Measurement | Load generator → SUT | SUT → database |
|---|---|---|
| `ping`, 50 samples, mean / max | 0.305 ms / 0.460 ms | 0.328 ms / 0.475 ms |
| `iperf3`, 4 streams, 10 s | 63.1 Gbit/s | 53.0 Gbit/s |

Steal time was 0 % on all three guests at idle. Under five minutes of full load on all
20 pinned threads, guest load averages were 3.94 / 7.88 / 7.89 (SUT / database / load
generator) and steal stayed at 0 %. That load had no network traffic. With the helper threads
still on the vCPU sets, network traffic alone produced steal far above the 0.5 % gate, which is
why the thread layout above is required.

These figures describe the bridge and the pinning at the time they were taken. They
are not a result of any scenario and are not a bound for one.

### What a run records

`scripts/capture-env.sh --profile lab-pve-vm-amd64` is run once on every role guest and
refuses to produce a capture unless all of the following are present:

- `--topology` with a topology id of this profile (or `BENCH_TOPOLOGY`);
- a detected KVM hypervisor — the capture must be taken on the guest itself;
- `--host-facts <file>` (or `BENCH_HOST_FACTS_FILE`): an operator-supplied JSON file
  with the facts a guest cannot read — pinned host-CPU sets, host kernel, governor,
  boost, other running guests — carrying its own `recorded_at`. It is embedded
  unchanged under `hypervisor_host_facts.facts`, with the file's SHA-256. Template:
  `runtime/env/lab-pve-vm-amd64.host-facts.example.json`.

From inside the guest the capture adds `virtualization`: hypervisor vendor, guest vCPU
count, guest memory, and steal time (over the capture window and since boot).
`--role sut|db|loadgen` stamps `host_role` and `host_name`. `schemas/benchmark-env.schema.json`
enforces the same set for this profile id.

**Guest CPU per request excludes host-side virtio work.** The host's vhost threads move every
packet of a guest, and their CPU time is charged to no guest. `pve-thread-layout.sh cpu-time`
samples it on the host during a campaign, and `scripts/attach-host-virtio-cpu.sh` stores the
part inside each measurement window as `host-virtio-cpu.json` beside the trial's
`resource-metrics.json`. The two are reported side by side and never summed. The same file holds
`sut_clock`, the clock of the SUT's host cores in the window: they boost higher when the other guests
of the host are idle, so a topology that moves those guests away also changes the clock.

A run with the roles on separate hosts also records per trial `role-topology.json`,
`role-gates.json` (`role_commits_equal`, `guest_steal`, `clocks_close`, under
`three-host-lan-1g` also `link_share`, and the per-host interface rates in
`network_traffic` and CPU utilisation in `host_cpu`) and `orchestrator-cost.json`. Campaigns run with
the orchestrator on `exb-gen` (`role_topology.orchestrator_role: loadgen`); runs with it on `exb-sut`
carry its CPU cost in the measured guest and are never merged with them. A kernel-version axis arm
(`run-entity-read-by-id.sh --target-arm`) adds `arm-identity.txt` and `target.arm` in
`result.json`. Under `three-host-lan-1g` the host-facts file describes all three hosts
(`runtime/env/lab-pve-vm-amd64.three-host-lan-1g.host-facts.example.json`).

### Trade-offs (state them, do not hide them)

- **Virtual NIC on every request and query.** Load generator → SUT and SUT → database
  both cross virtio NICs and a software bridge on the host. The path costs host CPU
  that is charged to no guest, and it is neither loopback nor a physical wire: do not
  present these numbers as loopback results or as network-path capacity.
- **Guest-level pinning, no SMT topology in the guest.** Each guest's vCPU threads
  float inside its host-CPU set; the guest scheduler cannot tell two vCPUs on one
  physical core from two vCPUs on two cores. The pinned sets are disjoint between
  guests, which removes core-stealing between roles. It is **not core isolation**:
  other host threads and interrupts (the bridge among them) are not excluded from those
  CPUs, and cache and memory bandwidth are shared. `--cpu-affinity` inside a guest
  selects guest CPUs, not host CPUs.
- **Shared host.** The machine is laboratory equipment; another guest may be started
  on it at any time. Record `other_running_guests` in the host-facts file for each
  campaign and read the captured steal time before reading a result. Guest disks
  share one LVM-thin pool on the host's local disk — there is no room for large raw
  artefacts.
- **Hypervisor settings recorded, not controlled.** Host kernel, governor, boost and
  guest configuration are whatever the laboratory host runs. No VM
  configuration is changed for a run and nothing is installed or written on the host. The one
  intervention is the affinity of running QEMU helper threads, applied by the operator. The
  settings enter a run
  only as operator-supplied, timestamped facts, not as harness measurements.
- What we trust here: **the difference between the two arms of a kernel-version axis leg**,
  measured in both orders in one campaign with unchanged guest configuration, and read as
  exploratory. What we do not trust: absolute
  capacity, any comparison with `perf-box-amd64`, `dev-isolated` or constrained-track
  results, and promotion of any number to a baseline. Do not place a result of this
  profile in one table with a result of those.

---

## docker-container

Containerized target run. Used for compat/ and scenario/ benchmarks where
the application under test runs inside Docker.

| Field | Value |
|---|---|
| `profile_id` | `docker-container` |
| Container runtime | Docker ≥ 24 or containerd |
| CPU limit | Recorded (e.g., `--cpus 4`) |
| Memory limit | Recorded (e.g., `--memory 1g`) |
| Network mode | `host` preferred; `bridge` if noted |
| Host profile | Reference to one of the above profiles |

---

## Topology ids

A topology id states where the three roles — system under test, database, load
generator — run and what links them. It is a separate axis from the hardware profile:
results of different topologies are not comparable, whatever the hardware.

Ids follow `<host-scope>-<link>`. The host scope says how many machines carry the roles
and whether they are guests (`single-box`: one OS instance; `single-guest`: one KVM guest; `single-host-vm`: one guest
per role on one hypervisor host; `three-host`: one physical machine per role). The
link says what the request and the query cross (`loopback`, `bridge`, `lan-1g`).

| Topology id | Roles | Link | Admitted by profile |
|---|---|---|---|
| `single-box-loopback` | All in one OS instance | Loopback | every profile except `lab-pve-vm-amd64` |
| `single-host-vm-bridge` | One KVM guest per role, one hypervisor host | virtio NICs on one software bridge | `lab-pve-vm-amd64` only |
| `three-host-lan-1g` | One guest per role on three physical hosts | 1 Gbit/s Ethernet, on the bridge the guests use | `lab-pve-vm-amd64` only |
| `single-guest-loopback` | All in one KVM guest, each guest CPU pinned to one host CPU | Loopback | `lab-pve-vm-amd64` only |

Where the id is recorded:

- `env.json` → `topology` (`scripts/capture-env.sh --topology <id>` or `BENCH_TOPOLOGY`).
  Required for `lab-pve-vm-amd64`; optional for every other profile.
- `perf-box-state.json` → `topology` (written by `tools/perf-box/setup-perf-box.sh`).

The registry and the profile ↔ topology rule live in
`tools/bench/lib/hardware-profile-policy.sh` and in the `topology` property of
`schemas/benchmark-env.schema.json`.

---

## Adding a new profile

Add a new section to this file. All fields must be documented. Reference the
new `profile_id` from result JSON files.

Register the id in every place that enumerates profiles:
`schemas/benchmark-env.schema.json`, `schemas/reproducibility-metadata.schema.json`,
`runtime/profiles/guided-run-profile.schema.json` and the canonical-vocabulary check in
`tools/bench/lib/status.sh`. A profile with a direct-run claim-scope ceiling, a required topology
or required hypervisor-host facts is also registered in
`tools/bench/lib/hardware-profile-policy.sh`.
