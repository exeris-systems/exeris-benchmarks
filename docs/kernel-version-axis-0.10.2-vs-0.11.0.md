# Kernel-version axis: 0.10.2 vs 0.11.0 vs preview/0.11.0

**Axis id:** `kernel-version-0.10.2-vs-0.11.0`
**Tier:** Community · **Protocol:** H1 · **Mode:** Pure · **Family:** Runtime · **Track:** Exploratory, within-tier
**Manifest:** `runtime/drivers/kernel-version-axis-arms.json`

The 0.11 release ships under two coordinates: `eu.exeris:0.11.0` for JDK 25 LTS without preview
features, and `eu.exeris.preview:0.11.0` for JDK 28 EA with preview features enabled (Valhalla value
classes and `StructuredTaskScope`). This document describes how they are compared against the
previous line, `eu.exeris:0.10.2`, and why the comparison is a ladder rather than a three-way.

The same manifest carries a second ladder, the **mainline ladder**, from `eu.exeris:0.11.0` through
`0.12.0` to the current release `0.13.2` on JDK 25 without preview. It shares arm C with the 0.11
ladder and is described in [Mainline ladder](#mainline-ladder-0110--0120--0132).

## Why this is not a three-way comparison

The three coordinates cannot run on the same JVM. Measured from the published jars:

| Coordinate | Class-file major | Preview classes | Runs on |
|---|---|---|---|
| `eu.exeris:exeris-kernel-core:0.10.2` | 70 | 9 / 285 | **JDK 26 only**, `--enable-preview` required |
| `eu.exeris:exeris-kernel-core:0.11.0` | 69 | 0 / 309 | JDK 25, 26, 27, 28 — no flag |
| `eu.exeris.preview:exeris-kernel-core:0.11.0` | 72 | 95 / 306 | **JDK 28 EA only**, `--enable-preview` required |

A preview-marked class file loads only on a JVM whose feature release matches its major version
exactly, so the two end points are each pinned to one JDK, and those JDKs differ. Putting 0.10.2
next to preview/0.11.0 therefore moves the kernel version, the JDK feature release, and the
language/runtime feature set simultaneously. Whatever difference came out could not be attributed to
any of the three, which makes it unusable under this repo's fairness rule.

Mainline 0.11.0 is the only coordinate that loads on more than one JDK. That makes it the bridge:
every comparison below holds everything constant except one named variable, and the end-to-end
figure is assembled from them rather than measured directly.

Two facts make the ladder cheap to build. The public SPI of mainline and preview 0.11.0 is identical
apart from four records that become `value class` — `TlsHandshakeResult`, `TlsShutdownResult`,
`EventEngineStats`, `MemoryStats` — so **no application source differs across any arm**. And the app
compiles unchanged against 0.11.0, so there is no source-level 0.10.2-to-0.11.0 migration confound
either.

## Arms

Eleven arms, all running `targets/exeris-community-app` against the same scenario and database. An arm
is identified by the **triple** (staged jar, JDK, preview flag) — four arms share a single staged
jar, so the jar path alone does not identify a run.

| Arm | Kernel | JDK | Preview flag | App release | Staged jar |
|---|---|---|---|---|---|
| A | `eu.exeris` 0.10.2 | 26 | on | 26 | `…-k0.10.2-r26p.jar` |
| B | `eu.exeris` 0.11.0 | 26 | on | 26 | `…-k0.11.0-r26p.jar` |
| C′ | `eu.exeris` 0.11.0 | 26 | off | 25 | `…-k0.11.0-r25.jar` |
| C | `eu.exeris` 0.11.0 | 25 LTS | off | 25 | `…-k0.11.0-r25.jar` |
| D | `eu.exeris` 0.11.0 | 28 EA | off | 25 | `…-k0.11.0-r25.jar` |
| D′ | `eu.exeris` 0.11.0 | 28 EA | on | 25 | `…-k0.11.0-r25.jar` |
| D″ | `eu.exeris` 0.11.0 | 28 EA | on | 28 | `…-k0.11.0-r28p.jar` |
| E | `eu.exeris.preview` 0.11.0 | 28 EA | on | 28 | `…-kpv0.11.0-r28p.jar` |
| F | `eu.exeris.preview` 0.11.1 | 28 EA | on | 28 | `…-kpv0.11.1-r28p.jar` |
| G | `eu.exeris` 0.12.0 | 25 LTS | off | 25 | `…-k0.12.0-r25.jar` |
| H | `eu.exeris` 0.13.2 | 25 LTS | off | 25 | `…-k0.13.2-r25.jar` |

Arm C is the 0.11 configuration that ships on the LTS, and the arm both ladders share. Arms E and F
are the only ones carrying Valhalla value classes and `StructuredTaskScope`. Arms G and H are the
later mainline releases under exactly arm C's JDK and flags.

## Legs

Only these twelve pairings are measurements. Everything else mixes variables.

| Leg | Isolates | Held constant |
|---|---|---|
| A → B | kernel 0.10.2 → 0.11.0 | app release, JDK, flag |
| B → C′ | app release 26 → 25, flag off | kernel, JDK |
| C′ → C | JDK 26 → 25 | byte-identical jar, kernel, flag |
| C′ → D | JDK 26 → 28 EA | byte-identical jar, kernel, flag |
| D → D′ | the preview flag alone | byte-identical jar, kernel, JDK |
| D′ → D″ | app recompiled at release 28 | kernel, JDK, flag |
| D″ → E | **Valhalla value classes + `StructuredTaskScope`** | app build, JDK, flag |
| E → F | preview 0.11.0 → 0.11.1 (the JEP 401 carrier sweep) | coordinate, app build, JDK, flag |
| D″ → F | `eu.exeris` 0.11.0 → `eu.exeris.preview` 0.11.1, measured directly | app build, JDK, flag |
| C → G | kernel 0.11.0 → 0.12.0 | app bytecode, JDK 25, flag, app's dependency pins |
| G → H | kernel 0.12.0 → 0.13.2 | app bytecode, JDK 25, flag, app's dependency pins |
| C → H | kernel 0.11.0 → 0.13.2, measured directly | app bytecode, JDK 25, flag, app's dependency pins |

Three of these are controls rather than headline numbers, and they exist because of effects that are
easy to misattribute:

- **D → D′ (flag tax).** `--enable-preview` is not free — it changes what the JVM will share from
  the default CDS archive. Without this leg that cost lands inside the Valhalla number.
- **D′ → D″ (recompile tax).** Compiling the *unchanged* app source at release 28 with preview turns
  30 of its 40 class files into preview-marked bytecode, because JEP 401 changes how the class-file
  format is interpreted. That cost belongs to the recompile, not to the preview kernel.
- **B → C′ (bridge).** Connects the JDK-26 pair to the JDK ladder. A large effect here means the
  ladder legs cannot be chained onto the release delta, and the two halves must be reported apart.

## Mainline ladder: 0.11.0 → 0.12.0 → 0.13.2

Arms C, G and H answer one question: what the mainline kernel version does on the JDK 25 LTS, from
0.11.0 to the current release. `0.12.0` is the only 0.12.x release and `0.13.2` is the newest 0.13.x
(Maven Central metadata for `eu.exeris:exeris-kernel-{spi,core,community}` lists 0.12.0, 0.13.0,
0.13.1 and 0.13.2).

Measured from the published jars:

| Coordinate | Class-file major | Preview classes | Classes (spi / core / community) | Kernel built with | Published to |
|---|---|---|---|---|---|
| `eu.exeris` 0.11.0 | 69 | 0 | 285 / 309 / 302 | JDK 25 | GitHub Packages only |
| `eu.exeris` 0.12.0 | 69 | 0 | 306 / 340 / 366 | JDK 25 | Maven Central |
| `eu.exeris` 0.13.2 | 69 | 0 | 325 / 388 / 405 | JDK 26 | Maven Central |

All three load on one JDK with one set of flags, so this ladder needs none of the bridge and control
arms the 0.11 ladder needs. `C → H` is declared and measured as its own leg rather than summed from
`C → G` and `G → H`, so the headline figure does not inherit two legs' error.

**No application source or wiring differs.** `targets/exeris-community-app` compiles unchanged
against all three kernels at release 25 without preview, and its 41 class files are byte-identical
across the three staged jars. The launch command, JVM flags and environment are the same generated
template for all three arms. At boot all three select and initialise the same four subsystems in the
same order (`memory → crypto → http → persistence`) and report the same socket backend
(`mode=auto, active=posix-hybrid, ffmArmed=true`).

**What moves besides the kernel's own classes** — each is named in the manifest's `known_confounds`:

| Difference | 0.11.0 | 0.12.0 | 0.13.2 | Legs affected |
|---|---|---|---|---|
| `bcprov-jdk18on` (transitive) | 1.84 | 1.86 | 1.87 | all three |
| `jctools-core` (transitive, live in the http subsystem) | 4.0.5 | 4.0.7 | 4.0.7 | C → G, C → H |
| `slf4j-api` (transitive) | 2.0.17 | 2.0.20 | 2.0.20 | C → G, C → H |
| Kernel's build JDK (`Build-Jdk-Spec`) | 25 | 25 | 26 | G → H, C → H |
| Subsystems in the registry (discovered, not initialised) | 10 | 12 (+`websocket`, `storage`) | 12 | C → G, C → H |
| Schema migrations shipped | 6 | 6 | 7 (+`V0.13.0__add_event_isolation_ordinal`, events subsystem) | G → H, C → H |

The application's own pins — `jackson-databind` 3.1.1, `HikariCP` 6.2.1, `postgresql` 42.7.5 — are the
same in all three jars. That keeps each leg single-variable, and it also means no arm runs the
dependency set its kernel's BOM manages (jackson 3.1.1 / 3.2.3 / 3.3.0, HikariCP 7.0.2 / 7.1.0 / 7.1.0,
postgresql 42.7.11 / 42.7.13 / 42.7.14). A figure from these legs describes the kernel under the
benchmark app's pins.

Defaults that live in kernel code and are not printed at boot are not verified equal by anything
here. The three arms receive the same environment; a default that changed between versions is part
of that leg's kernel delta and is reported as such.

## Workload contracts

The axis runs **both** contracts of `entity-read-by-id`, in separate result trees, never averaged
together:

| Key | Contract | Endpoint | Window (per target) |
|---|---|---|---|
| `light` | `fixed_contract_cross_runtime_h1_single_read_v1` | `GET /api/v1/user?id=1` | 300 s warmup + 900 s |
| `heavy` | `fixed_contract_cross_runtime_h1_v1` | `GET /api/v1/users` | 60 s warmup + 120 s |

They answer different questions and neither substitutes for the other. On the heavy aggregate read
most of the response time is Postgres, so kernel-internal effects compress toward zero — but that is
what a user's aggregate endpoint actually experiences. The light single-row read is where a Valhalla
or JIT difference can show at all. Its 300 s warmup is not padding: this path is JIT-sensitive, which
is also why the short `-debug` contracts are pipeline checks only and never results.

The request path is derived from the contract's own `endpoint` field, so a contract cannot be driven
at another contract's path.

## Running it

```bash
# 1. Build and stage the eight app variants. Each staged jar is verified: class-file version and
#    preview bit of the app's and of the shaded kernel's classes, and the kernel's version stamp.
scripts/build-kernel-version-axis-jars.sh

# 2. Regenerate driver wiring from the manifest; --check asserts no drift
scripts/generate-kernel-version-axis-wiring.sh
scripts/generate-kernel-version-axis-wiring.sh --check

# 3. Hard entry condition: every arm must boot, serve both contracts, and prove its identity
scripts/verify-kernel-version-axis-boot.sh

# 4. Pipeline check on the short debug contracts before committing the real run
scripts/run-kernel-version-axis-campaign.sh --legs "D-double-prime->E" \
  --contracts light-debug --repeats 1 --output-dir /tmp/axis-pipeline-smoke

# 5. The campaign (re-runs boot verification itself unless --skip-boot-verify)
scripts/run-kernel-version-axis-campaign.sh --repeats 3
scripts/run-kernel-version-axis-campaign.sh --contracts heavy --repeats 3
```

JDK locations are overridden with `JDK25_HOME`, `JDK26_HOME`, `JDK28_HOME`. On the perf box these are
`/opt/jdk25` (Temurin 25.0.4+7 LTS), `/opt/jdk26` (Temurin 26.0.1+8) and `/opt/jdk28` (28-ea+10-569).
The perf-box contracts require `required_profile=perf-box-amd64`, so their comparative stage only
runs there; steps 1–3 run anywhere. A profile with `execution_class` exploratory has its own execution path and the
`fixed_contract_lab_*` contracts, described below.

### The mainline ladder alone

Arms C, G and H need JDK 25 only, so the mainline ladder runs on a host without JDK 26 or 28:

```bash
# 1. Three jars. k0.12.0-r25 and k0.13.2-r25 resolve from Maven Central and need no GitHub Packages
#    credentials; k0.11.0-r25 resolves from GitHub Packages and does.
scripts/build-kernel-version-axis-jars.sh k0.11.0-r25 k0.12.0-r25 k0.13.2-r25

# 2. Boot-verify the arms of the three legs (a leg selects both of its arms)
scripts/verify-kernel-version-axis-boot.sh "C->G" "G->H" "C->H"

# 3. The campaign, verifying only the arms it runs
scripts/run-kernel-version-axis-campaign.sh --legs "C->G,G->H,C->H" --boot-verify-scope selected
```

The staged jars verified on the development host were compiled by
`OpenJDK 25.0.5.1+2-1-24.04.1-Ubuntu`. The build prints the compiling JDK's full build string for
every variant; keep that line with the campaign.

Wall-clock for the three legs: 4 h on `light` and 36 min on `heavy` per repeat.

### Hardware profile

The campaign takes its hardware profile from the environment — `BENCHMARK_HARDWARE_PROFILE`, else
`HARDWARE_PROFILE`, else `perf-box-amd64` — and one campaign directory holds one profile:

| Profile | Default output directory |
|---|---|
| `perf-box-amd64` | `results/raw/kernel-version-axis/<timestamp>-campaign` |
| any other, e.g. `lab-pve-vm-amd64` | `results/raw/kernel-version-axis/<profile>/<timestamp>-campaign` |

For a profile other than `perf-box-amd64` an explicit `--output-dir` must carry the profile id as a
path component, and a directory that already holds another profile's campaign is refused. The
campaign writes the profile to `campaign-hardware-profile.json`.
`scripts/summarize-kernel-version-axis.sh` reads the profile from that file and from every step's
result documents and **exits 3 without printing a delta** if they name more than one profile. Trials
of one leg on two machines are two results: they are never pooled, and never rows of one table.

The comparative stage runs only where `scripts/run-comparative.sh` accepts the profile: each
contract's `required_profile` must equal it, and the campaign checks that before anything boots.

A profile with `execution_class` exploratory (`lab-pve-vm-amd64`,
`tools/bench/lib/hardware-profile-policy.sh`) does not use `run-comparative.sh`. The campaign measures
each arm of a step with `scripts/run-entity-read-by-id.sh --target-arm`, one arm running at a time,
A/B then B/A, with the roles on separate hosts, under the `fixed_contract_lab_*` contracts. It is
limited to legs whose arms are JDK 25 without preview (`C->G`, `G->H`, `C->H`). A step records
`exploratory-step.json`; a leg step also writes `stage7-gate-report.csv`, `stage7-gate-summary.json`,
`claim-status.json` and `rejection-codes.json`, and no `comparative-result.json`. `claim-status.json`
is `comparison_eligible` only when every gate passes. `summarize` pools those steps and prints leg
deltas under the header "within-profile leg deltas, exploratory campaign, not a published claim";
they license no published claim, baseline or cross-runtime statement. Procedure:
[lab-pve-campaign-runbook.md](lab-pve-campaign-runbook.md).

**Wall-clock.** Both targets are measured sequentially, so one comparative invocation costs
`2 × (warmup + duration)`: 40 min on `light`, 6 min on `heavy`. Across 7 legs × 2 orders that is
roughly **28 h light + 4 h heavy per repeat-set of 3**, and about 54 h at 5 repeats. Plan the run
against that, or split it by contract.

### pgjdbc normalization is mandatory

Stage 8's DB-config gate rejects any run whose JDBC URL leaves `prepareThreshold`,
`defaultRowFetchSize`, `adaptiveFetch` or `preferQueryMode` to the driver's defaults. Both arms of a
leg inherit one environment here, so equality alone proves nothing — the parameters have to be pinned
explicitly. The campaign defaults `EXERIS_DB_JDBC_URL` to the normalized form and refuses to start if
an overriding URL is missing any of the four, rather than letting a multi-hour run reach Stage 8 and
be rejected wholesale:

```
jdbc:postgresql://localhost:5432/benchmark_db?prepareThreshold=1&defaultRowFetchSize=0&adaptiveFetch=false&preferQueryMode=extended
```

### Eligibility is read from the verdict, not the exit code

`run-comparative.sh` can exit 0 on a step whose `claim-status.json` is `non_eligible` — the gates
passed but a precondition did not. The campaign reads `claim_status` after every step run through
`run-comparative.sh`, and after every real-contract leg step of the exploratory path below, and
counts anything other than `comparison_eligible` as a failure, so a run cannot be reported complete
while banking steps whose comparative math is invalid. A usable debug-contract or single-arm step of
the exploratory path is not a failed step.

The campaign runs each leg in both orders (A/B and B/A) per repeat, and **refuses any pair that is
not a declared leg**. The same discipline is registered in the scenario's
`comparative-pair-manifest.json`, so calling `run-comparative.sh` directly cannot produce an
undeclared cross-JDK number either — the A-vs-E end-point pair is listed under `forbidden_pairs`.

## Guards

Four arms differ only by JDK and JVM flag while sharing one staged jar. If a launcher resolved the
wrong `JAVA_HOME`, they would all run one JVM, the campaign would complete, every gate would pass,
and the axis would report a JDK effect that does not exist. Two checks make that failure loud:

- `scripts/verify-kernel-version-axis-boot.sh` — boots every arm, requires `/health` 200, requires
  both the light single-row read **and** the aggregate read to return 200 with a body, requires a
  404 for an absent row, and re-derives the arm's triple from `/proc`. A 404 on the light contract
  is the GET-with-query defect, not a missing row, and is indistinguishable from one at the driver.
- `tools/verify-kernel-version-axis-identity.sh` — the same identity check against an already
  running target, by PID resolved from the listening socket rather than from a pid file. The
  campaign calls it after starting each arm.

## What the preview coordinate actually changes (measured 2026-08-12)

Before reading any D''->E result, know how much Valhalla is in the build. Counted with `javap` over
the published jars:

| artifact | `value class` | classes |
|---|---|---|
| `exeris-kernel-spi` | 4 | 285 |
| `exeris-kernel-core` | 2 | 306 |
| `exeris-kernel-community` | 0 | 302 |
| benchmark app | 0 | 40 |

Six value classes in 893 — and none of them is reachable on this scenario's request path:

- `TlsHandshakeResult`, `TlsShutdownResult` — TLS only; these runs are cleartext H1.
- `EventEngineStats`, `MemoryStats` — telemetry; `EXERIS_ENABLE_TELEMETRY_SUBSYSTEM=false`.
- `TransactionRetryPolicy`, `SyscallHandles` — configuration/startup objects, not per-request.

StructuredTaskScope is the same story. Three core classes use it: `InMemoryEventBus` and
`OutboxOrchestrator` (the **events** subsystem) and `SubsystemOrchestrator` (bootstrap, once). The
measured arms log `Selector resolved 4 subsystem(s): memory, crypto, persistence, http` — events is
never initialized.

**So a null on D''->E is the expected result, not a finding about Valhalla.** The leg compares two
builds that are functionally identical on the exercised path. What it does establish is worth
keeping: the preview build carries no measurable penalty for *being* a preview build — neither the
preview-marked bytecode nor the `--enable-preview` flag costs anything on throughput or CPU/req.

**Do not read the preview-marked class count as adoption.** Core is 95/306 preview-marked but only
2/306 are value classes, and the app is 30/40 marked with **zero** value classes from source that
uses no preview feature at all. Marking follows JEP 401's reinterpretation of the class-file format
(`ACC_IDENTITY`), not usage. Reading it as adoption overstates by roughly 50x.

Testing the footprint claim needs value classes on per-request allocation paths — buffers,
request/response objects, `RouteMatch`, header entries. As of 0.11.0-preview none of those are value
classes, so no window length or repeat count can make this axis answer the question.

## Metric selection on a DB-bound contract

Throughput cannot discriminate this axis on `heavy`: Postgres saturates its cpuset (measured 91.65 %
mean, median sample 100 %) while the server sits at 2.93 of 4 pinned cores, so every arm reports the
database's ceiling. **CPU per request** stays valid — it is normalised per request, so it remains a
property of the runtime while throughput is externally pinned — and is well conditioned here
(CV 0.54-1.01 % against 0.33-0.71 % for rps).

**RSS is NOT a footprint measurement unless the heap is matched and fixed.** The arms as generated
carry no `-Xms`/`-Xmx`, so on a 62 GB box the default ergonomic heap is ~15.5 GB and RSS records
whatever the collector happened to commit: CV 2.6-5.6 %, confidence intervals near +/-10 %. The
2026-07-29 footprint work used a matched `-Xms256m -Xmx256m` on every arm for exactly this reason.
Add the same before quoting any RSS number from this axis.

## Known confounds

- **EA vs GA.** JDK 28 is `28-ea+10-569`; JDK 25 and 26 are GA. Every leg crossing into JDK 28
  inherits an early-access-vs-GA difference that no arm here separates out. This applies to
  `C′ → D`, and therefore to any figure chained through it, including the headline.
- **The release delta is only measurable at JDK 26.** Arm A cannot be moved, so `A → B` is a
  JDK-26 statement and does not by itself say what 0.11.0 does on the LTS.
- **DB-bound compression.** Community persistence is JDBC over HikariCP, so on the heavy aggregate
  contract most of the response time is Postgres and kernel-internal effects compress toward zero.
  Read `light` before `heavy` when attributing a delta to the kernel, and do not carry a `light`
  conclusion onto `heavy` or the reverse.
- **Build host vs run host.** The staged jars are built on the developer box and run on the perf box,
  so the javac that produced arm A/B's release-26 classes was Oracle 26 while the perf box runs
  Temurin 26.0.1. The same jar serves both arms of every leg, so this cannot bias a leg — but it does
  mean the artifacts are not reproducible from the perf box alone without the same build inputs.

- **Mainline ladder: transitive versions move with the kernel.** `bcprov-jdk18on`, `jctools-core`
  and `slf4j-api` come from the kernel's POM and change inside the kernel legs (table under
  [Mainline ladder](#mainline-ladder-0110--0120--0132)). `jctools-core` is live in the measured
  process, so `C → G` and `C → H` are "kernel 0.11.0 with jctools 4.0.5" against "a later kernel
  with jctools 4.0.7", and no arm separates the two.
- **Mainline ladder: the kernel's build JDK moves at 0.13.2** (JDK 25 → 26, same class-file major
  69), and the arms run the benchmark app's dependency pins rather than each release's BOM.
- **Hardware profile is a dataset boundary.** The JDK 25 build differs per host, so a leg's two arms
  share a JDK build only within one profile.

## Reporting rules

- The end-to-end 0.10.2 → preview/0.11.0 figure is **a sum of legs, never a measured pair**. Publish
  it only alongside its decomposition.
- Label every row with the kernel coordinate *and* the JDK *and* the preview flag. "0.11.0" alone is
  ambiguous between arms B, C′, C, D, D′ and D″.
- Do not call arm E's delta "Valhalla" without the flag tax and recompile tax subtracted — those are
  legs `D → D′` and `D′ → D″`, and they are part of what a user adopting the preview line pays.
- This is a within-tier, within-exeris ladder. No arm here is a cross-runtime number.
- Report `C → G`, `G → H` and `C → H` as kernel-version deltas "with the transitive versions the
  kernel carries", never as the effect of a single change. `C → H` is the measured figure; the sum
  of `C → G` and `G → H` is a cross-check on it, not a substitute.
- State the hardware profile on every row. Results of two profiles go in separate tables.
