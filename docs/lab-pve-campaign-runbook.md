# Runbook: kernel-version axis on the lab guests (`lab-pve-vm-amd64`)

For the operator. The campaign measures the mainline ladder (arm C = kernel 0.11.0, G = 0.12.0,
H = 0.13.2, all on JDK 25 without preview) with the target on `exb-sut`, PostgreSQL on `exb-db`
and `wrk` on `exb-gen`. The campaign is started on `exb-gen` (`BENCH_ORCHESTRATOR_ROLE=loadgen`): on
`exb-sut` only the target and a sampler that writes a local file run during a measurement window. The profile is described in
[hardware-profiles.md](hardware-profiles.md#lab-pve-vm-amd64). The sections are in the order you
perform them.

## Read first

**With the thread layout of section 2 in place, the debug contracts on every leg and one single-arm run
of arm H at the real contracts have passed every gate on the guests**, with the orchestrator on `exb-sut`
(old layout). Runs of the two layouts are not merged: `summarize-kernel-version-axis.sh` refuses them. Steal stayed under 0.25 % on
every guest; without the layout it was 7-22 % under network load. Unverified:

- the legs at the real contracts (section 3, step 4);
- topology `three-host-lan-1g`.

In a simulation on a development host one `heavy-debug` trial of arm C returned non-2xx responses
(124 of 46,976) with no established cause. Any request error makes a step unusable; the summary
prints errors per arm and kind for every trial.

The campaign's `execution_class` is **exploratory**. A leg step may be `comparison_eligible` when
every gate passes (section 8); that licenses within-profile leg deltas inside one campaign, and
nothing else: no published claim, no baseline, no cross-runtime statement and no `CLAIMS.md` entry
([hardware-profiles.md](hardware-profiles.md#lab-pve-vm-amd64)). Do not place a figure of this
profile in a table with `perf-box-amd64`, `dev-isolated` or constrained-track results. Guest pinning
is not core isolation.

The guests are shared laboratory equipment on a shared host. No VM configuration is changed and
nothing is installed or written on the Proxmox hosts; the operator sets the affinity of running QEMU
helper threads (section 2). Guest addresses are not written here or in any script:
they are read from one roles file.

## 1. Provision the three guests

Guests: Ubuntu 24.04 cloud image, user `ubuntu`, key login.

| Guest | Packages and tools |
|---|---|
| `exb-sut` | JDK 25, `git`, `jq`, `curl`, `python3`, `iproute2`, `iperf3` |
| `exb-db` | `postgresql-16`, `git`, `jq`, `iproute2`, `iperf3`; no Docker |
| `exb-gen` | `wrk`, `wrk2`, `git`, `jq`, `curl`, `openssh-client`, `postgresql-client`, `python3`, `python3-jsonschema`, `iproute2`, `iperf3`, `tmux` |

1. **JDK** on `exb-sut`: Temurin `25.0.4+7`, the build named for `/opt/jdk25` in
   [kernel-version-axis-0.10.2-vs-0.11.0.md](kernel-version-axis-0.10.2-vs-0.11.0.md). Check the
   published SHA-256, unpack to `/opt/jdk25`, and confirm `/opt/jdk25/bin/java -version` prints
   `25.0.4+7`.
2. **PostgreSQL** on `exb-db` from the Ubuntu package, without Docker: the guest already separates
   the database from the other roles. Once the checkout is there (item 4), run
   `sudo runtime/db/native/provision.sh` in it. The settings are those of `runtime/compose/`. The
   server version differs from the `postgres:16.2` image used on `perf-box-amd64`; every trial
   records it under `role_topology.tuned_pg_baseline_differences` (`db_server`).
3. **`wrk`** and **`wrk2`** on `exb-gen`. The repository pins no version of either. `wrk` comes from
   the Ubuntu package; `wrk2` is built from `https://github.com/giltene/wrk2` and installed as
   `wrk2` on `PATH`. Record the commit you built. The campaign drives `wrk` only.
4. **Repository**: one commit on all three guests, at the same absolute path. This is your step:
   the commit that holds this campaign code has to be committed and made reachable from the guests
   first. A run with real contracts also refuses a checkout with modified tracked files (a debug
   run warns and tags the result), and every run refuses a `wrk.lua` on `exb-gen` that differs from
   the one on `exb-sut`.
5. **Arm env files** on `exb-sut`: `runtime/drivers/env/exeris-k0110-j25.env`,
   `exeris-k0120-j25.env` and `exeris-k0132-j25.env`. `runtime/drivers/env/*.env` is gitignored,
   so a file that was not force-added is missing from the clone. Copy a missing one by hand and
   remove Windows line endings (`sed -i 's/\r$//' <file>`).
6. **Arm jars: build once on the development host, then copy.** `k0.11.0-r25` resolves from GitHub
   Packages and needs `GITHUB_ACTOR` and `GITHUB_TOKEN`; no token goes to the lab. Set
   `JDK25_HOME` to a JDK 25 and keep the build output, which names the compiling JDK (`jdk  :`).

   ```bash
   scripts/build-kernel-version-axis-jars.sh k0.11.0-r25 k0.12.0-r25 k0.13.2-r25
   (cd targets/_staging && sha256sum exeris-community-app-k0.{11.0,12.0,13.2}-r25.jar > SHA256SUMS)
   ssh exb-sut mkdir -p <checkout>/targets/_staging
   scp targets/_staging/{SHA256SUMS,exeris-community-app-k0.{11.0,12.0,13.2}-r25.jar} exb-sut:<checkout>/targets/_staging/
   ```

   On `exb-sut`, in the checkout:

   ```bash
   (cd targets/_staging && sha256sum -c SHA256SUMS)
   scripts/build-kernel-version-axis-jars.sh --verify-only k0.11.0-r25 k0.12.0-r25 k0.13.2-r25
   ```

7. **Roles file** on `exb-gen`, outside the repository: copy `runtime/env/role-hosts.example.env`
   to `$HOME/role-hosts.env`. It is the one place the addresses are written:
   `BENCH_ORCHESTRATOR_ROLE=loadgen`, `BENCH_SUT_HOST=ubuntu@<address of exb-sut>`,
   `BENCH_DB_HOST=ubuntu@<address of exb-db>`, `BENCH_LOADGEN_HOST=ubuntu@<address of exb-gen>` and
   `BENCH_DB_RUNTIME=native`.
8. **SSH**: key login from `exb-gen` to the other two without a passphrase prompt. Connect to each
   once by the exact value in the roles file, so the host key is known; the scripts use
   `BatchMode=yes` and fail on an unknown key.
9. **Time synchronisation** on all three: `timedatectl show -p NTPSynchronized` prints
   `NTPSynchronized=yes`. The `clocks_close` gate allows 50 ms.
10. **Record every version** and keep the record with the campaign. On each guest `uname -r` and
    `dpkg-query -W` for the packages above; on `exb-gen`
    `wrk --version` and the `wrk2` commit; on `exb-sut` `/opt/jdk25/bin/java -version`. Then hold
    the packages (`sudo apt-mark hold ...`) and stop background upgrades for the campaign
    (`sudo systemctl stop unattended-upgrades apt-daily.timer apt-daily-upgrade.timer`).
    The first such record is the pin for `wrk`, the `wrk2` commit and PostgreSQL: every later provisioning installs exactly those versions (`apt-get install
    <package>=<version>`, `git checkout <commit>`), and a guest that cannot be given them is a new
    environment whose results are not pooled with earlier ones.

## 2. Pre-flight, before each campaign

**Thread layout on the hypervisor host.** Proxmox `affinity` keeps a guest's vhost and I/O threads on
the same CPUs as its vCPUs, and under network load the guest sees that as steal. After every start of
a guest, on your own machine, in the checkout, with root SSH to `pve3`: The host scripts name
the guests `exb-sut`, `exb-db` and so on; where the guests of a host carry a suffix after that name, put
`PVE_GUEST_NAME_SUFFIX=<suffix>` before `bash` in every command below and in the guest-creation
commands of this runbook.

```bash
L=scripts/pve-thread-layout.sh
ssh root@pve3 'bash -s -- ps'     < $L                     # read-only: where the threads run now
ssh root@pve3 'bash -s -- apply'  < $L                     # moves the helper threads; repeatable
ssh root@pve3 'bash -s -- verify' < $L > thread-layout.txt # read-only: every thread's affinity
scp thread-layout.txt exb-gen:
```

`apply` checks that each process is the named guest before it moves anything. Run `ps` once more
while `measure-guest-steal.sh` sends packets. The campaign reads the file from
`BENCH_HOST_THREAD_LAYOUT_FILE` and refuses to start when a thread is elsewhere or the file is older
than the last guest start. Then, on `exb-gen`:

```bash
scripts/measure-guest-steal.sh --roles-file ~/role-hosts.env   # about 90 s; every row must be ok
```

It loads each guest with CPU, with small packets and with both. The limit is the gate's 0.5 %.

On `exb-gen`, in the checkout:

```bash
source ~/role-hosts.env

# ping and iperf3, load generator -> SUT
ping -c 50 "${BENCH_SUT_HOST##*@}"
ssh "$BENCH_SUT_HOST" iperf3 -s -1 -D
iperf3 -c "${BENCH_SUT_HOST##*@}" -P 4 -t 10

# ping and iperf3, SUT -> database
ssh "$BENCH_SUT_HOST" ping -c 50 "${BENCH_DB_HOST##*@}"
ssh "$BENCH_DB_HOST" iperf3 -s -1 -D
ssh "$BENCH_SUT_HOST" iperf3 -c "${BENCH_DB_HOST##*@}" -P 4 -t 10

# steal at idle (column st), free disk, commit and modified tracked files
for h in "" "$BENCH_DB_HOST" "$BENCH_SUT_HOST"; do
  run() { if [[ -n "$h" ]]; then ssh "$h" "$1"; else bash -c "$1"; fi; }
  echo "== ${h:-loadgen}"
  run "vmstat 1 10"
  run "df -h / $PWD"
  run "git -C $PWD rev-parse HEAD; git -C $PWD status --porcelain --untracked-files=no"
done
```

The campaign stops when `/` or the checkout on any guest has less than 3072 MB free.

**Host-state file**: copy `runtime/env/lab-pve-vm-amd64.host-facts.example.json` to
`$HOME/host-facts.json`. Set `recorded_at` and `other_running_guests` for this campaign, and check
the rest against the host. It is embedded in every `env.json`.

Write the ping, iperf3 and steal results next to the version record and compare them with the idle
baseline in the profile. They are checks, not results of any scenario.

## 3. Run, in this order

On `exb-gen`, in the checkout, inside `tmux` so that a dropped VPN session does not end the run. Turn
the status line off (`tmux set -g status off`), because it is redrawn periodically:

```bash
export JDK25_HOME=/opt/jdk25          # path on exb-sut
export BENCHMARK_HARDWARE_PROFILE=lab-pve-vm-amd64
export BENCH_HOST_FACTS_FILE=$HOME/host-facts.json
export BENCH_ROLES_FILE=$HOME/role-hosts.env
export BENCH_HOST_THREAD_LAYOUT_FILE=$HOME/thread-layout.txt
AXIS=$PWD/results/raw/kernel-version-axis/lab-pve-vm-amd64
```

The campaign boot-verifies the selected arms against the database on `exb-db` before the first
step and does not start measuring without a pass (`boot-verify.log`, `entry-conditions.txt`). A
failed pass writes `campaign-end.json` with the failure and is copied off like any other ending.

**Run every campaign on `exb-gen` inside `tmux`.** It does not depend on your machine: the results stay
on the guest, and free disk is the limit (section 4). Pull them after the campaign has ended, from your
own machine (Git Bash, in your checkout, with key login to `exb-gen`): a pull during a measurement window
is work beside the load driver. Use the same `<name>` as the campaign's `--output-dir`:

```bash
scripts/pull-axis-campaign.sh --from exb-gen \
  --campaign <checkout>/results/raw/kernel-version-axis/lab-pve-vm-amd64/<name> \
  --to results/raw/kernel-version-axis/lab-pve-vm-amd64/<name>
```

**Host virtio CPU runs alongside too.** Guest CPU per request excludes the work of the vhost threads.
Start this on your own machine before the campaign, and stop it with Ctrl-C after the campaign ends. If
the connection drops, the campaign goes on; start the command again with `>>`. Only the trials that ran
in the gap are left without this figure:

```bash
ssh root@pve3 'bash -s -- cpu-time' < scripts/pve-thread-layout.sh >> <name>-host-cpu.txt
```

The same log holds the clock of every host CPU, labelled with the CPU's number, and the host's interrupt
time. **Take it for every run, fixed-rate as well as campaign:** the clock of the SUT's cores depends on
how busy the rest of the host is, so CPU per request compares work only between windows at equal clocks.
With the roles on three hosts take one log on each.

After the last copy-off, `scripts/attach-host-virtio-cpu.sh <local campaign dir> <name>-host-cpu.txt`
writes `host-virtio-cpu.json` beside each trial's `resource-metrics.json`, with the mean clock of the SUT's
cores in the window as `sut_clock`. For three hosts give `sut=<log> db=<log> loadgen=<log>`. A fixed-rate
diagnostic takes the same logs with `tools/bench/lib/transport-cost.py vhost <run dir> <log>...`. Both
print `CLOCK NOT RECORDED` for windows without a clock. The windows are matched by
clock, so `pve3` must be time-synchronised as well (`timedatectl show -p NTPSynchronized`).

### Step 1: debug contracts

```bash
scripts/run-kernel-version-axis-campaign.sh --contracts light-debug,heavy-debug \
  --legs 'C->G,G->H,C->H' --repeats 1 --output-dir $AXIS/<name>-debug
```

It must end `campaign ended: ... (0 failed step(s))`. Debug steps are never `comparison_eligible`;
one counts as failed only when it cannot be used or lacks a gate or metadata. Then confirm the
artefacts exist:

| Where | Artefacts |
|---|---|
| Campaign directory | `campaign-hardware-profile.json`, `campaign-roles.json`, `entry-conditions.txt`, `boot-verify.log`, `copy-off/*.sha256` and `*.copied`, `campaign-end.json` |
| Step (`<contract>/<leg>/run01/{ab,ba}/`) | `exploratory-step.json` (`step_status: usable`), `claim-status.json` (`non_eligible`, code `DEBUG_CONTRACT`), `rejection-codes.json`, `stage7-gate-report.csv`, `stage7-gate-summary.json` |
| Trial (`target-a/`, `target-b/`) | `result.json`, `role-topology.json`, `role-gates.json`, `orchestrator-cost.json`, `arm-identity.txt` (`IDENTITY OK`), `roles/{sut,db,loadgen}/env.json` |

```bash
find $AXIS/<name>-debug -name role-gates.json -exec \
  jq -r '[input_filename, .overall, (.gates | to_entries | map("\(.key)=\(.value.status)") | join(" "))] | @tsv' {} +
```

The gates are `role_commits_equal`, `guest_steal` and `clocks_close`.

### Step 2: read what the harness costs

```bash
find $AXIS/<name>-debug -name orchestrator-cost.json -exec \
  jq -r '[input_filename, .sut_side.status, .sut_side.cpu_seconds, .sut_side.share_of_host_cpu_pct,
          .control_connections.same_connection_after_window] | @tsv' {} +
find $AXIS/<name>-debug -name role-gates.json -exec \
  jq -r '[input_filename, .host_cpu.roles.loadgen.busy_pct, .host_cpu.roles.loadgen.max_cpu_busy_pct] | @tsv' {} +
```

- `sut_side` is the sampler's own CPU time on `exb-sut` and its share of the 4 vCPUs; its `status` must be
  `measured`. It is all the harness runs there during a window: the runner opens its SSH connections before
  the warm-up, sends nothing over them during the window (no keepalive either) and collects the sampler's
  file afterwards. `same_connection_after_window` is `false` when a connection had to be opened again.
- `host_cpu.roles.loadgen` is the utilisation of `exb-gen` over the window, for the whole guest and for its
  busiest vCPU. A leg step repeats it in `claim-status.json` beside the saturation verdict
  (`latency_percentile_eligibility`). When it is near 100 %, the load generator limits the rate.

No script gates on either and no threshold is defined. Report the values before going on.

### Step 3: endurance check

One arm at the real contracts, before committing to the ladder (the host had a power fault in
December 2026):

```bash
scripts/run-kernel-version-axis-campaign.sh --single-arm H --repeats 1 --output-dir $AXIS/<name>-endurance
```

Check that it ends with 0 failed steps and no `campaign-stop.json`, and that no guest rebooted.

### Step 4: the ladder

Legs run in turn, each repeat as A/B then B/A, one arm running at a time:

```bash
scripts/run-kernel-version-axis-campaign.sh --legs 'C->G,G->H,C->H' --repeats 5 \
  --output-dir $AXIS/<name>-ladder
```

The warmup and measurement windows alone come to 4 h per `light` repeat and 36 min per `heavy`
repeat of three legs, so about 20 h and 3 h at 5 repeats. Start-up, seeding and copy-off add to it.
`--contracts light` or `--contracts heavy` runs one of the two. One leg at a time takes about 8 h; a
later leg can go into the same `--output-dir` once the earlier results are pulled.

The summary splits the target's CPU per request into user and system time. The network path is in
system time and dilutes a relative change in total CPU, so read a change in the jar's own code from
the user time. System time can differ between arms too, when a version makes different system calls.

## 4. Artefact budget

- **JFR only in diagnostic runs**, never in a campaign; the guests have no room for large raw
  artefacts. A diagnostic run is one runner call outside a campaign, started on `exb-sut` with a second
  roles file without `BENCH_ORCHESTRATOR_ROLE` (JFR is refused from `exb-gen`):

  ```bash
  BENCH_TOPOLOGY=single-host-vm-bridge scripts/run-entity-read-by-id.sh \
    --profile lab-pve-vm-amd64 --claim-scope exploratory \
    --contract fixed_contract_lab_pve_h1_single_read_debug --target-arm exeris-k0132-j25 \
    --enable-jfr --output-dir $AXIS/<name>-jfr
  ```

  Raw `.jfr` files are not published.
- **Copy off** with the pull script (section 3). It copies, verifies checksums,
  acknowledges, and deletes nothing on the guest. It ends once `campaign-end.json` or
  `campaign-stop.json` is pulled, and a dropped connection is retried. With
  `--copy-off wait` a leg unacknowledged for 1800 s (`BENCH_COPY_OFF_TIMEOUT_SECONDS`) stops the
  campaign. Do not use git to move results;
  `.gitignore` drops `resource-samples.csv`.
- The `boot-verify/` directory is not in the copy-off manifests. Copy it with `scp` if you need the
  per-arm boot logs.
- **Free disk**: the campaign stops when `/` or the checkout on any role guest has less than
  `BENCH_MIN_FREE_DISK_MB` (3072) free. Remove only directories whose copy you have verified.

## 5. Stop rules

The campaign halts, says why, exits 3 and writes `campaign-stop.json` (`reason_code`, `role`,
`detail`, `observed`, `threshold`, `step`, `evidence_ref`, `stopped_at`):

| `reason_code` | Meaning |
|---|---|
| `guest_unreachable` | SSH to `exb-db` or `exb-sut` fails 3 times, 10 s apart. With a literal address in the roles file, a changed DHCP address looks like this. A guest that goes silent during a window is found when the window ends |
| `guest_rebooted` | A guest's boot id differs from the start |
| `guest_address_changed` | A role resolves to another address, another guest answers, or the guest no longer holds the address |
| `guest_steal` | Steal on a guest over a measurement window exceeded 0.5 %. `role` is null; the trial's `role-gates.json` names the guests |
| `free_disk_below_threshold` | See section 4 |
| `copy_off_timeout` | With `--copy-off wait`: a leg was not acknowledged in time |

A failed `clocks_close` or `link_share` gate, a runner failure or a request error makes the step
`unusable` (`exploratory-step.json` says why). The campaign goes on and ends with exit 1, as it does
for any real-contract leg step that is not `comparison_eligible`.

After a stop: first let the pull script run until it ends (`copy_off_timeout` in particular leaves
a leg unacknowledged; start the pull again if it is not running). A campaign refuses to resume into
a directory that holds a manifest without an acknowledgement. Then fix the cause, and after a DHCP
change update the roles file and connect to the new address once. Existing step directories are never
overwritten. To continue, use the same
`--output-dir` with `--contracts` and `--legs` naming only what has no step directory yet. Repeat a
half-done leg in a new campaign directory.

## 6. Phase 2: three physical hosts (`three-host-lan-1g`)

Single-row read only. The same `exb-sut` guest stays where it is; the database and the load driver
run on guests on two other hosts, joined by 1 Gbit/s on the bridge the guests use. The hosts run
different hypervisor kernels. Creating those guests is an arrangement with the laboratory, outside
these scripts.

1. Create the two new guests, each on its host, and pin them after every start. The database guest
   assumes a host with the CPU layout of `pve3`; the load-driver guest a 48-thread host whose
   siblings are CPU n and n+24. Each script refuses another layout.

   ```bash
   ssh root@<second host> "GUEST_SET=lan-db bash -s -- '$(cat ~/.ssh/id_ed25519.pub)'" < scripts/pve-create-loopback-guest.sh
   ssh root@<third host> "GUEST_SET=lan-loadgen bash -s -- '$(cat ~/.ssh/id_ed25519.pub)'" < scripts/pve-create-loopback-guest.sh
   ssh root@<second host> 'PVE_THREAD_LAYOUT=lan-db bash -s -- apply' < scripts/pve-thread-layout.sh
   ssh root@<third host> 'PVE_THREAD_LAYOUT=lan-loadgen bash -s -- apply' < scripts/pve-thread-layout.sh
   ```

   These two guests are pinned one vCPU to one host CPU; `exb-db` and `exb-gen` on `pve3` are confined
   to a set. Say so in the host-facts file. Provision them as in section 1, at the same commit and
   checkout path. The campaign checks the thread layout of `exb-sut` alone on this topology. Run
   `scripts/guest-cpu-parity.sh` in each new guest and keep the output with the campaign: the hosts
   have different processors.
2. Write a second roles file, `$HOME/role-hosts-lan.env`, naming them, with the same `exb-sut`.
3. Copy `runtime/env/lab-pve-vm-amd64.three-host-lan-1g.host-facts.example.json` to
   `$HOME/host-facts-lan.json` and fill in all three hosts, each with its own kernel.
4. Repeat the pre-flight with the second roles file.
5. Run a debug contract on the LAN topology, with its copy-off pull:

   ```bash
   BENCH_ROLES_FILE=$HOME/role-hosts-lan.env BENCH_HOST_FACTS_FILE=$HOME/host-facts-lan.json \
     BENCH_TOPOLOGY=three-host-lan-1g \
     scripts/run-kernel-version-axis-campaign.sh --single-arm H --contracts light-debug --repeats 1 \
     --output-dir $AXIS/<name>-lan-debug
   ```

   It must end with 0 failed steps. Check that `role-gates.json` holds the `link_share` gate and
   that `network_traffic.roles` has rates for `sut`, `db` and `loadgen`:

   ```bash
   find $AXIS/<name>-lan-debug -name role-gates.json -exec \
     jq '{link_share: .gates.link_share, network_traffic}' {} +
   ```

   Read the harness cost again (section 3, step 2) before going on.
6. Run the pair of campaigns, each in its own directory and each with its own two files, with the
   copy-off pull for each:

   ```bash
   # bridge: the three guests on one host
   BENCH_ROLES_FILE=$HOME/role-hosts.env BENCH_HOST_FACTS_FILE=$HOME/host-facts.json \
     scripts/run-kernel-version-axis-campaign.sh --single-arm H --contracts light --repeats 5 \
     --output-dir $AXIS/<name>-bridge-H
   # LAN: one guest per physical host
   BENCH_ROLES_FILE=$HOME/role-hosts-lan.env BENCH_HOST_FACTS_FILE=$HOME/host-facts-lan.json \
     BENCH_TOPOLOGY=three-host-lan-1g \
     scripts/run-kernel-version-axis-campaign.sh --single-arm H --contracts light --repeats 5 \
     --output-dir $AXIS/<name>-lan-H
   ```

The `link_share` gate fails a trial whose busiest host and direction carried more than 60 % of
1000 Mbit/s. `role-gates.json` records the rates (`network_traffic`) under both topologies, so the
bridge rates indicate whether the LAN campaign is likely to stay under the threshold; they do not
establish it, because the path differs and the closed-loop load's rate depends on link latency. The
rates are lower bounds: NIC offload can count fewer packets than cross the wire.

Report this phase only as a comparison of the two topologies for one workload: the two levels side
by side, with no delta computed by the harness. The two directories are never summarised together.

**Fixed-rate diagnostic across the roles.** `scripts/run-transport-cost-diagnostic.sh` runs in `exb-sut`
with `--db-host` and `--driver-host`. Add `--topology three-host-lan-1g` when those guests are on other
hosts; without it the output is labelled `single-host-vm-bridge`. Point `BENCH_HOST_FACTS_FILE` at the
facts of the same topology.

## 7. Single guest over loopback (`single-guest-loopback`)

One guest on the second host carries all three roles. The placement and its CPU map are in
[hardware-profiles.md](hardware-profiles.md#single-guest-on-one-host-single-guest-loopback).

1. **Guest.** On the host, `scripts/pve-create-loopback-guest.sh` (its header has the command)
   checks free storage and memory, then creates and starts the guest.
2. **Pinning**, after every start of the guest:

   ```bash
   ssh root@<host> 'PVE_THREAD_LAYOUT=loopback bash -s -- apply' < scripts/pve-thread-layout.sh
   ```

   The last line must read `# result ok`.
3. **Software** in the guest: the packages of all three guests in section 1, JDK 25, `wrk2`, a run of
   `runtime/db/native/provision.sh`, and `linux-tools-$(uname -r)` for `perf`. Stage the arm H jar and, for
   the diagnostic, the `quarkus-benchmark-app-tuned` jar built at release 25. Copy
   `runtime/env/lab-pve-vm-amd64.loopback.host-facts.example.json` out of the repository, fill it in and name
   it in `BENCH_HOST_FACTS_FILE`.
4. **Host log** for the whole session, kept in RAM on the host:

   ```bash
   ssh root@<host> 'cat > /run/exb-layout.sh && systemd-run --unit exb-guests bash -c \
     "timeout 12h bash /run/exb-layout.sh guests > /run/exb-guests.txt"' < scripts/pve-thread-layout.sh
   ```

5. **Diagnostic**: `scripts/run-transport-cost-diagnostic.sh --diagnostic-mode transport-cost`. The
   script header lists the options. Beyond the rounds of two servers it has: one process sampled under
   one uninterrupted load (`--samples`), the same with a new `wrk2` process and so new connections for
   every window (`--reconnect 1`), JIT compilations and deoptimisations of that process (`--jfr 1`), and
   a CPU profile of user code after the window (`--profile S`, compared between two servers with
   `tools/bench/lib/cpu-profile.py`). Every output is `non_eligible`.

   With `--jfr 1` give `--jfr-off <file>` naming the server's own JFR event types: a server commits
   them to any running recording, which fills the recording and adds CPU per request. The run fails
   when an event it did not ask for was recorded more than once a second.

   `--profile` needs async-profiler unpacked in the guest (`ASYNC_PROFILER=<its directory>`) and
   `kernel.perf_event_paranoid` at 2 or lower for the run; set it back afterwards.

   **Arrival pattern.** At one rate the cost of a request depends on how the generator spaces its
   requests, so every window records it: 10 s of arrival times of request packets (`--capture S`, needs
   `tcpdump`; headers only, kept as histograms), the index of dispersion per 1 ms (1 for random
   arrivals, 0 for an even stream), the share of gaps of 20 us or less, and the number of connections
   that carried a request. `--generator` chooses the pattern, and with `--reconnect 1` a list of them
   that the windows go through in turn against one server process:

   | `--generator` | Arrivals | Connections used |
   |---|---|---|
   | `wrk2` | batches of each `wrk2` thread (`--threads`, `--connections`) | all |
   | `hyperfoil` | evenly spaced (Hyperfoil's `wrk2` command) | the fewest that carry the load |
   | `hyperfoil-random` | random, exponential gaps (`runtime/drivers/hyperfoil/fixed-rate-random.yaml`) | the fewest that carry the load |

   Hyperfoil takes the most recently used free connection of its pool and has no setting for another
   order, so it does not spread requests over all connections. It runs through `jbang` on JDK 25
   (`curl -Ls https://sh.jbang.dev | bash -s - app setup`; 0.30.0 or newer), on the load-driver CPUs.
   Its request differs from `wrk2`'s in the Host header: lower case, and from the `wrk2` command without
   the port. Every window records the generator's CPU time and epoll calls, and for Hyperfoil its
   version, JVM flags, collector, safepoint pauses and the time sessions waited for a connection.
   `BENCH_HYPERFOIL_JVM_OPTS` adds JVM options to Hyperfoil.

   A server that closes idle connections (Exeris after 30 s) closes most of Hyperfoil's, the pool opens
   new ones, and the busy ones go idle in turn. The counters of a closed connection are gone, so in such
   a window requests are counted from Hyperfoil's own count over its test phase, as a rate
   (`requests_from`, `client_connections_replaced`). Under `wrk2` a connection that changes inside a
   window stays an error. The server can also close a connection at the moment Hyperfoil takes it from
   its pool, which Hyperfoil reports as a connection error; `BENCH_HYPERFOIL_CONNECTION_ERRORS_MAX`
   (0 by default) allows a stated number of those a run, and each window records how many it saw.

   **Hyperfoil version and collector.** Run Hyperfoil 0.30.0 with ZGC:
   `BENCH_HYPERFOIL_JVM_OPTS=-XX:+UseZGC`. Its default collector (G1) pauses it for about 30 ms several
   times a minute, and the pauses show as schedule deviation. `generator.json` of every window records
   the version, the commit, the JVM flags and the collector in use; check them before comparing
   windows of two runs.

   **Idle timeout.** Set the HTTP idle timeout to one value for every server of a run and record it:
   `EXERIS_JAVA_OPTS=-Dexeris.http.idleTimeoutMillis=1800000` and
   `QUARKUS_JAVA_OPTS=-Dquarkus.http.idle-timeout=30M`. The defaults differ (Exeris 30 s, Quarkus
   30 min), and under Hyperfoil the shorter one replaces connections inside a window. Both variables
   are added to the server's command line, which `trial.json` keeps (`command_line`).

   **Another endpoint.** `--path /health` sends the load to that path instead of the contract's
   (`ENDPOINT` in the output names it). An endpoint without database access gives the generator's own
   noise floor, which is what the gate's thresholds rest on.

   **Schedule-lag gate.** Every window reports three figures in `schedule_lag` of `diagnostic.json`:
   the rate error, the deviation from an even schedule, and the time Hyperfoil's sessions waited for a
   connection (blocked time). They decide two things.

   | Validity | Field | Requires |
   |---|---|---|
   | CPU cost | `gate`, `failed`; column `schedule_lag_gate` of `series.csv` | rate error at most 0.05 % for even starts, 0.5 % widened by three standard errors of the count for random starts; a sound generator report (`generator_health`) |
   | Latency | `latency.valid`, `latency.failed`; column `latency_valid` | the above, and deviation of `wrk2` or `hyperfoil` at most 8 ms, and blocked time at most 1 ms per second |

   A window that fails the gate is kept and marked, and the run ends with status 1. A window whose
   latency is not valid is marked only. `BENCH_SCHEDULE_RATE_ERROR_MAX_PCT`,
   `BENCH_SCHEDULE_RANDOM_RATE_ERROR_MAX_PCT`, `BENCH_SCHEDULE_DEVIATION_MAX_MS` and
   `BENCH_SCHEDULE_BLOCKED_MAX_MS_PER_S` hold the thresholds. `wrk2` reports no blocked time, so its
   latency validity rests on the capture.

   These thresholds are in force since 2027-01-01 (`thresholds_basis` in every window). Their basis is
   the calibration of that day against `/health`, 32 windows at 20,000 and 12,000 requests a second on
   both runtimes: blocked time was 0 in every window, the rate error of even starts at most 0.001 %,
   and the deviation up to 5.5 ms. The deviation threshold is interim: the figure is the span between
   the earliest and the latest packet of a capture and so rests on single packets. Windows recorded
   before that date carry the earlier rule in their `schedule_lag`: one gate that required a rate error
   of at most 0.5 %, a deviation of at most 5 ms and blocked time of at most 1 ms per second.

   **Series for several servers.** `--samples` with both `--servers` and `--rounds` gives every server
   of the list a series of its own in each round, the order reversed in every second round.

   **Hand-offs.** `--handoffs S` adds, per window, futex calls per thread (all, waits, wakes) over S
   seconds and every wake-up in the guest over 2 s, kept as wake-ups per request between named threads
   (`handoffs.json`). Voluntary context switches per thread are in `thread_counters` of every window.

   **Wake-up stacks.** `--wake-stacks S` adds, per window and after the hand-offs, S seconds of the
   stacks from which the server's threads wake other threads (`wake-stacks.json`): wake-ups per request
   for every pair of thread groups with their most frequent stacks, and under `woken_threads` how many
   wake-ups of a thread end in the next park with no system call in between, by the frame that asked
   for the wake-up. A task that makes no system call counts as no work there, so that figure is an
   upper bound. The server must run with `-XX:+PreserveFramePointer` (add it through
   `EXERIS_JAVA_OPTS` or `QUARKUS_JAVA_OPTS`), single guest only. The recording loads the driver CPUs
   and the flag changes the server's code, so such a run is not a cost measurement.
6. **Arm H**, light and heavy (`fixed_contract_lab_loopback_h1_v1`):

   ```bash
   BENCH_TOPOLOGY=single-guest-loopback BENCH_DB_RUNTIME=native BENCH_DB_CPUSET=4-11 \
     taskset -c 12-19 scripts/run-entity-read-by-id.sh --profile lab-pve-vm-amd64 --claim-scope exploratory \
     --contract fixed_contract_lab_loopback_h1_single_read_v1 --target-arm exeris-k0132-j25 \
     --cpu-affinity 0-3 --client-cpu-affinity 12-19 --output-dir <dir>
   ```

7. **Afterwards** `scripts/attach-host-guests.sh <dir> <host log> 7811`.

## 8. Reading and reporting

Every trial records each target thread's voluntary and involuntary context switches, read from `/proc`
at both ends of the measurement window (`thread-counters.json`). No tracing is involved.

`BENCH_SYSCALL_WINDOW_SECONDS=N` on the campaign adds, after a measurement and everything collected
for it, a load of its own of N seconds under which `perf` counts the target's system calls. Tracing
slows a saturated server, so the requests of that window are counted from the bytes the server
received inside it, not from the driver's rate. The measurement window is the same with and without
it; `entry-conditions.txt` records the setting. Change it between legs only.

On `exb-gen` (the script needs `python3`):

```bash
scripts/summarize-kernel-version-axis.sh $AXIS/<name>
```

The header reads "within-profile leg deltas, exploratory campaign, not a published claim". Per leg it
prints throughput per run order and pooled, the order effect, CPU per request and RSS with their
differences, user and system CPU per request over the first and the last third of each window, and each arm's highest steal, harness share of the SUT CPU and load-generator CPU, from `comparison_eligible` steps only.
A leg whose eligible steps cover one order only, or more than one benchmark commit, gets no
difference: keep all three checkouts on one commit for every step of a leg. Excluded steps are listed with
their rejection codes; debug-contract and single-arm steps are printed as levels per arm; unusable
steps and any stop are listed.

A leg step is `comparison_eligible` when every gate in its `stage7-gate-report.csv` passes: both
trials ran and exited 0, no request error, `role_commits_equal`, `guest_steal` and `clocks_close`
present and passed in both and judged against limits no looser than the defaults (a
`BENCH_GATE_GUEST_STEAL_MAX_PCT` above 0.5 or `BENCH_GATE_CLOCKS_MAX_SKEW_MS` above 50 gives
`GATE_THRESHOLD_LOOSENED`), one benchmark commit across the two trials, no modified tracked file on any role host, arm identity verified, both
arms with the same JDK, JVM flags and JDBC parameters, reproducibility metadata and metrics
complete, a real contract, and no stop. These deltas stay inside the campaign: they are not a
published claim, seed no baseline and say nothing about another runtime.

The driver is closed-loop, so read `latency_percentile_eligibility` in an eligible step's
`claim-status.json` before quoting a percentile: it is `publishable: false` when the SUT used more
than 90 % of its vCPUs or when that cannot be computed. The leg differences cover throughput, CPU
per request and RSS only.

RSS is not a footprint figure: these arms set no heap size, so RSS records what the collector
committed. Do not quote it as footprint (see "Metric selection on a DB-bound contract" in
[kernel-version-axis-0.10.2-vs-0.11.0.md](kernel-version-axis-0.10.2-vs-0.11.0.md)).

Before a campaign directory is committed, replace the guests' addresses, machine ids, boot ids and
the identifying part of their host names with `tools/redact-result-identifiers.sh` (see
"Redaction of identifiers" in `results/README.md`); the rules file with the identifiers stays on the
operator's machine.
