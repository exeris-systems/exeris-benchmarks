# entity-read-by-id

**Scenario ID:** `entity-read-by-id`  
**Endpoint:** `GET /api/v1/users`  
**Mode:** `baseline-db`  
**Tier:** Community (first)  
**Driver:** wrk / h2load  
**Transport:** H1 contract (with H2 coverage where explicitly declared)

Contract note: the exercised wrk, wrk2, and h2load paths use the frozen cross-runtime endpoint `GET /api/v1/users`.
Older entity-style wording is historical only and is not the active driver path for this scenario.

---

> **IMPORTANT — LOOPBACK CAVEAT**
>
> This scenario runs client and server on the same host (`transport_mode=loopback-h1`).
> Loopback results are **not equivalent** to network-path measurements.
> All result artifacts **must** carry `transport_mode=loopback-h1`.
> Do not compare loopback results to network-path results without explicit caveats.
> The one exception to the label is a run with the load driver on another host
> (see "Roles on separate hosts"), which carries `transport_mode=network-h1`.

---

## Claim scope

| Scope | Min duration | Required profile | Allowed claims | CO risk |
|---|---|---|---|---|
| `exploratory` | 30 s | dev-isolated, dev-laptop, ci-runner | descriptive only | yes |
| `comparison-eligible` | 60 s | **perf-box-amd64** | throughput, p50 (indicative) | yes |
| `p99-stable` | 120 s | **perf-box-amd64** | P99 (wrk2 only) | yes |

> **wrk is INELIGIBLE for `p99-stable`.** P99 requires `wrk2` on `perf-box-amd64`.  
> No P99 claims from wrk output at any scope level.

---

## Seed requirement

The scenario requires a PostgreSQL database seeded with 1000 entity rows before each run.

| Field | Value |
|---|---|
| DB image | `postgres:16.2` |
| Schema migration | V1 |
| Entity count | 1000 |
| ID range | 1–1000 |
| Idempotency | `INSERT ... ON CONFLICT (id) DO UPDATE` |
| Seed file | `scenarios/entity-read-by-id/seed/entities.sql` |
| Manifest | `scenarios/entity-read-by-id/seed/seed-manifest.json` |

**Pre-run verification is mandatory.** Results produced without a passing `verify-seed.sh` exit 0 are invalid.

```bash
PGPASSWORD=benchmark bash scenarios/entity-read-by-id/seed/verify-seed.sh
```

---

## Cross-tier status

**Deferred.** Cross-tier comparison (Community vs Enterprise) is not active for this scenario.
Equivalence constraints are captured in `scenario.json#cross_tier_equivalence_constraints`
to prevent schema drift. Required fields for future eligibility: db_backend, db_image,
connection_pool_size, protocol, seed_manifest_version, transport, concurrency.

---

## Quick start (exploratory)

```bash
# 1. Start the database
docker compose -f runtime/compose/entity-read-by-id-db.yml up -d

# 2. Apply seed
PGPASSWORD=benchmark psql -h localhost -p 5432 -U benchmark -d benchmark_db \
  -f scenarios/entity-read-by-id/seed/entities.sql

# 3. Verify seed (mandatory)
PGPASSWORD=benchmark bash scenarios/entity-read-by-id/seed/verify-seed.sh

# 4. Start the application under test (e.g. exeris-benchmark-app on port 8080)

# 5. Run the benchmark (exploratory, 30s)
bash scripts/run-entity-read-by-id.sh --claim-scope exploratory --profile dev-laptop
```

Results will be written to `results/raw/entity-read-by-id/<timestamp>/`.

---

## Roles on separate hosts

`scripts/run-entity-read-by-id.sh` can put the database and the load driver on other
hosts. The runner itself always runs on the host of the target (the **sut** role): it
starts, pins and samples the target as local operations.

| Role | Parameter | Default | On another host |
|---|---|---|---|
| sut | `--sut-host` / `BENCH_SUT_HOST` | this host | only with `BENCH_ORCHESTRATOR_ROLE=loadgen`; the value is the target's address as the load generator reaches it |
| db | `--db-host` / `BENCH_DB_HOST` | this host | PostgreSQL from the same compose file, image and init SQL, started over SSH in that host's checkout; or, with `BENCH_DB_RUNTIME=native`, the distribution package prepared by `runtime/db/native/provision.sh` with the same settings and init SQL |
| loadgen | `--loadgen-host` / `BENCH_LOADGEN_HOST` | this host | `wrk` started over SSH in that host's checkout; `wrk.lua` and `WRK_REQUEST_PATH` are taken there |

Addresses are kept in one place: a roles file (`--roles-file` / `BENCH_ROLES_FILE`,
template `runtime/env/role-hosts.example.env`). A value may be an SSH alias; it is
resolved once to the address used in the target URL and the JDBC URL. With no role
parameter set, the run is the single-host run described above, unchanged.

The runner is started on the SUT host, or on the load-generator host with
`BENCH_ORCHESTRATOR_ROLE=loadgen` (all three hosts named, `--target-arm` only). Then only the target and
a resource sampler that writes a local file run on the SUT host during the measurement window, and the
SSH connections opened before warm-up stay idle. `role_topology.orchestrator_role` records the placement;
results of the two placements are not merged.

```bash
# on the SUT host (default placement); lab debug contracts (5 s warmup, 15 s measurement, 4 threads, 128 connections)
export BENCH_TOPOLOGY=single-host-vm-bridge
export BENCH_HOST_FACTS_FILE=/path/to/host-facts.json

# heavy: GET /api/v1/users
scripts/run-entity-read-by-id.sh --profile lab-pve-vm-amd64 --claim-scope exploratory \
  --roles-file /path/to/role-hosts.env --contract fixed_contract_lab_pve_h1_debug

# light: GET /api/v1/user?id=1
scripts/run-entity-read-by-id.sh --profile lab-pve-vm-amd64 --claim-scope exploratory \
  --roles-file /path/to/role-hosts.env --contract fixed_contract_lab_pve_h1_single_read_debug
```

### Lab contracts

The `fixed_contract_lab_*` contracts in `scenario.json` keep the workload of the contract named in
`derived_from_contract` (endpoint, threads, connections, window, payload, seed) and differ in
placement and labels: `transport_mode: network-h1`, `required_profile: lab-pve-vm-amd64`,
`required_topology`, `claim_scope: exploratory`, `execution_class: exploratory`. They are not
`required_contracts` of the pair manifest, so `run-comparative.sh` refuses them.

`comparison_policy` is `within_profile_kernel_axis_legs_only` on the two `single-host-vm-bridge`
real contracts and `forbidden` on the debug and LAN contracts. A trial of this runner is never a
comparison: its `claim_scope` stays `exploratory`. Only the kernel-version axis campaign can mark a
leg step `comparison_eligible`, which covers leg deltas inside that campaign and no published claim,
baseline or cross-runtime statement (see
[hardware-profiles.md](../../docs/hardware-profiles.md#lab-pve-vm-amd64)).

| Contract | Endpoint | Warmup / duration | Topology |
|---|---|---|---|
| `fixed_contract_lab_pve_h1_single_read_v1` | `/api/v1/user?id=1` | 300 s / 900 s | `single-host-vm-bridge` |
| `fixed_contract_lab_pve_h1_v1` | `/api/v1/users` | 60 s / 120 s | `single-host-vm-bridge` |
| `fixed_contract_lab_pve_h1_single_read_debug` | `/api/v1/user?id=1` | 5 s / 15 s | `single-host-vm-bridge` |
| `fixed_contract_lab_pve_h1_debug` | `/api/v1/users` | 5 s / 15 s | `single-host-vm-bridge` |
| `fixed_contract_lab_lan1g_h1_single_read_v1` | `/api/v1/user?id=1` | 300 s / 900 s | `three-host-lan-1g` |
| `fixed_contract_lab_lan1g_h1_single_read_debug` | `/api/v1/user?id=1` | 5 s / 15 s | `three-host-lan-1g` |

`--contract` with a lab id takes the window, concurrency and endpoint from the contract and refuses
`--threads`, `--connections`, `--warmup` and `--duration`. It requires `--claim-scope exploratory`,
the contract's profile and `BENCH_TOPOLOGY`, and all three role hosts.

### Kernel-version axis arms

`--target-arm <target_id>` (or `BENCH_TARGET_ARM`) measures an arm of
`runtime/drivers/kernel-version-axis-arms.json` instead of building a target: it runs the
`EXTERNAL_START_CMD` of `runtime/drivers/env/<target_id>.env` with that arm's staged jar, JDK and
port. A listener on the port is refused, the live process is checked against the manifest before
warmup (`arm-identity.txt`), and `result.json` records `target.arm` (jar hash, kernel and JDK
version, JVM flags, JDBC parameters). It is refused with `--target-build native`,
TLS and `BENCHMARK_ALLOW_EXTERNAL_TARGET=1`.

### Boot verification against the database host

`--boot-verify-only "<selector> ..."` starts and seeds the database on its role host, runs
`scripts/verify-kernel-version-axis-boot.sh` against it, writes `boot-verify.log` and `boot-logs/`,
and exits with the verifier's code without measuring.

The campaign over these pieces is described in
[docs/lab-pve-campaign-runbook.md](../../docs/lab-pve-campaign-runbook.md).

What holds on this path:

- **Direct paths.** Requests go from the load generator to the target's LAN address and
  queries from the target to the database's LAN address. No proxy, tunnel or forwarder
  sits in either path: a database container uses host networking (a published bridge
  port would add one; a database container in any other network mode is refused), and SSH carries control commands and the driver's stdout only.
- **One commit.** Every role checkout must be on the commit of the SUT checkout, or the
  run is refused before anything starts.
- **pgjdbc normalisation is mandatory.** `preferQueryMode`, `prepareThreshold`,
  `defaultRowFetchSize` and `adaptiveFetch` stay on the JDBC URL; only its host changes.
- **Not the tuned-PG baseline.** The tuned override's container cpuset is not applied on
  the database host; PostgreSQL is confined by that host's own pinning instead. The
  result names the differences (`db_cpuset`, `db_network_path`, and `db_server` for a native server) under
  `role_topology.tuned_pg_baseline_differences`.
- **Latency source.** The driver's own percentiles are the only latency source. No
  latency is computed across hosts; the clock gate exists so logs can be read together.
- **Scope.** `--driver wrk`, cleartext, `--claim-scope exploratory`. The result carries
  `transport_mode=network-h1` when the load generator is on another host, and
  `role_topology`; it is not comparable with a loopback result.

Trial-directory additions:

| File | Content |
|---|---|
| `roles/sut/env.json`, `roles/db/env.json`, `roles/loadgen/env.json` | One `capture-env.sh` capture per role host (`env.json` at the top level is the SUT capture) |
| `role-topology.json` | Placement, resolved addresses, commits, request/query path, differences from the tuned-PG baseline |
| `role-gates.json` | The gates with their inputs and thresholds, the per-host interface rates (`network_traffic`) and CPU utilisation (`host_cpu`) |
| `orchestrator-cost.json` | CPU time of the runner on its host over the measurement window; `sut_side` holds the sampler's own CPU time when the runner is on the load-generator host |
| `driver-wrk.log` | The driver's raw stdout, as returned by the load-generator host |

Gates, recorded per trial:

| Gate | Passes when | Threshold |
|---|---|---|
| `role_commits_equal` | all role checkouts are on one commit (a difference refuses the run) | — |
| `guest_steal` | steal time on every role host over the measurement window is at or under the threshold | `BENCH_GATE_GUEST_STEAL_MAX_PCT`, default `0.5` |
| `clocks_close` | the worst-case clock difference between any two role hosts is at or under the threshold | `BENCH_GATE_CLOCKS_MAX_SKEW_MS`, default `50` |

Under `three-host-lan-1g` there is a fourth gate, `link_share`: the busiest host and direction over
the measurement window, `(bytes + 24 * packets) * 8 / seconds`, is at or under
`BENCH_GATE_LINK_SHARE_MAX_PCT` (`60`) of `BENCH_LINK_RATE_MBIT` (`1000`). An unreadable counter
fails it. NIC offload can count fewer packets than cross the wire, so the rate is a lower bound.

Before anything starts, a run also refuses a load-generator `wrk.lua` whose SHA-256 differs from the
SUT copy, and, under a multi-host topology, a loopback role address or two roles with one `boot_id`.
Modified tracked files on a role checkout refuse the non-debug lab contracts and
`comparison-eligible` runs; otherwise the run warns and the result is tagged
`role-checkout-modified:<role>`. With a remote load generator a failed warmup fails the run.

`total_errors` counts non-2xx/3xx responses plus the `wrk`/`wrk2` socket errors (connect, read,
write, timeout).

A failed `guest_steal`, `clocks_close` or `link_share` gate keeps the artefacts, lowers the result's
`claim_scope` to `descriptive_only`, and makes the script exit 1.

`orchestrator-cost.json` exists because a runner on the SUT host shares the target's CPUs: read
`share_of_host_cpu_pct` before reading a throughput figure from this path (`sut_side.share_of_host_cpu_pct`
with the runner on the load-generator host). It is
measured only with the load generator on another host; otherwise its `status` is
`not_measured`, because the driver is a child of the runner.

---

## Concurrency

| Parameter | Value |
|---|---|
| Connections | 128 |
| Threads | 4 |
| Connection pool size | 10 (declared fixed variable) |

> The current `wrk.env` and `wrk2.env` contract fixes the client at 128 connections and 4 threads.
> `connection_pool_size` is a declared fixed variable — do not vary without a new scenario version.
