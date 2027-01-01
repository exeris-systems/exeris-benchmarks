#!/usr/bin/env bash
# axis-exploratory.sh — the kernel-version axis campaign under a hardware profile
# whose claim-scope ceiling is exploratory.
#
# Sourced by scripts/run-kernel-version-axis-campaign.sh, which provides the
# option variables and log/die/arm_field/contract_field/declared_legs/
# assert_declared_leg/stop_all_arms. Each arm of a step is measured by its own
# scripts/run-entity-read-by-id.sh run; scripts/run-comparative.sh is not used
# and no comparative-result.json is written.
#
# The campaign's execution_class is exploratory and each trial's claim_scope
# stays exploratory: one trial is not a comparison. A leg step additionally gets
# the four strict-gate files (stage7-gate-report.csv, stage7-gate-summary.json,
# claim-status.json, rejection-codes.json). claim-status.json is
# comparison_eligible only when every gate listed in the report passes; it covers
# within-profile kernel-axis leg deltas inside the campaign and nothing else.
#
# Entry point: axis_lab_main
#
# Exit: 0 campaign complete, 1 at least one failed step or an entry failure,
#       2 refused arguments (nothing started), 3 a stop rule fired
#       (campaign-stop.json). A leg step fails unless it is comparison_eligible;
#       a debug-contract or single-arm step fails only when it cannot be used.
#
# Stop rules, checked before every trial, after every trial and after a failure:
#   guest_unreachable          SSH probe to another role host fails 3 times
#                              BENCH_STOP_PROBE_INTERVAL_SECONDS apart        [10]
#   guest_rebooted             boot_id differs from the start
#   guest_address_changed      resolved address, host name or machine-id differs,
#                              or the guest no longer holds the address
#   guest_steal                that gate failed in the trial's role-gates.json
#   free_disk_below_threshold  free MB of / or the checkout on a role host under
#                              BENCH_MIN_FREE_DISK_MB                        [3072]
#   copy_off_timeout           with --copy-off wait, a leg was not acknowledged within
#                              BENCH_COPY_OFF_TIMEOUT_SECONDS                [1800]

# Sourced at file scope: these libraries declare global arrays.
for _axis_lib in tools/bench/lib/hardware-profile-policy.sh tools/bench/lib/role-hosts.sh; do
  if [[ ! -f "$_axis_lib" ]]; then
    echo "[axis] ERROR: missing library: $_axis_lib" >&2
    exit 2
  fi
  # shellcheck source=/dev/null
  source "$_axis_lib"
done

AXIS_LAB_DEFAULT_TOPOLOGY="single-host-vm-bridge"
AXIS_LAB_LAN_TOPOLOGY="three-host-lan-1g"

declare -A AXIS_LAB_START_ADDRESS=()
declare -A AXIS_LAB_START_HOSTNAME=()
declare -A AXIS_LAB_START_MACHINE_ID=()
declare -A AXIS_LAB_START_BOOT_ID=()
declare -A AXIS_LAB_BOOT_EPOCH=()
declare -A AXIS_LAB_PROBE=()

axis_lab_refuse() { echo "[axis] ERROR: $*" >&2; exit 2; }

axis_lab_contract_id() {
  local key="$1" host="pve"
  [[ "$2" == "$AXIS_LAB_LAN_TOPOLOGY" ]] && host="lan1g"
  case "$key" in
    light)       echo "fixed_contract_lab_${host}_h1_single_read_v1" ;;
    light-debug) echo "fixed_contract_lab_${host}_h1_single_read_debug" ;;
    heavy)       echo "fixed_contract_lab_${host}_h1_v1" ;;
    heavy-debug) echo "fixed_contract_lab_${host}_h1_debug" ;;
    *) return 1 ;;
  esac
}

# True when the arm runs on JDK 25 without the preview flag.
axis_lab_arm_eligible() {
  local arm="$1"
  [[ "$(arm_field "$arm" jdk_feature 2>/dev/null)" == "25" \
     && "$(arm_field "$arm" enable_preview_flag 2>/dev/null)" == "False" ]]
}

axis_lab_slug() { echo "$1" | tr -d ' ' | tr '>' '_' | tr -- '-' '_'; }

# --- role probes --------------------------------------------------------------

# POSIX script run on a role host.
axis_lab_probe_script() {
  local address="$1" repo="$2"
  printf 'a=%s\nrepo=%s\n' "$(_bench_role_sq "$address")" "$(_bench_role_sq "$repo")"
  cat <<'PROBE_SH'
echo "boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
echo "boot_epoch=$(awk '$1 == "btime" { print $2 }' /proc/stat)"
echo "machine_id=$(cat /etc/machine-id 2>/dev/null)"
echo "host_name=$(uname -n)"
case "$(ip -o route get "$a" 2>/dev/null)" in local*) echo "address_held=yes" ;; *) echo "address_held=no" ;; esac
echo "free_mb=$(df -Pk / "$repo" 2>/dev/null | awk 'NR > 1 { if (m == "" || $4 < m) m = $4 } END { if (m != "") printf "%d", m / 1024 }')"
PROBE_SH
}

# axis_lab_probe <role>: prints the probe output; non-zero when the host cannot
# be reached. A fresh connection every time, so a hung control master cannot
# stand in for the host.
axis_lab_probe() {
  local role="$1"
  if [[ -z "$(_bench_role_dest "$role")" ]]; then
    sh -c "$(axis_lab_probe_script "$(_bench_role_address "$role")" "$REPO_ROOT")"
    return $?
  fi
  _bench_role_user_ssh_opts
  ssh -n -o ControlPath=none -o ControlMaster=no -o BatchMode=yes -o ClearAllForwardings=yes \
    -o "ConnectTimeout=${BENCH_ROLE_SSH_CONNECT_TIMEOUT:-10}" -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
    "${BENCH_ROLE_USER_SSH_OPTS[@]}" "$(_bench_role_dest "$role")" \
    "$(axis_lab_probe_script "$(_bench_role_address "$role")" "$(_bench_role_repo "$role")")" 2>/dev/null
}

axis_lab_probe_value() { sed -n "s/^$2=//p" <<<"${AXIS_LAB_PROBE[$1]}" | head -n 1 | tr -d '\r'; }

axis_lab_role_parameter() {
  case "$1" in
    sut)     echo "$BENCH_SUT_HOST" ;;
    db)      echo "$BENCH_DB_HOST" ;;
    loadgen) echo "$BENCH_LOADGEN_HOST" ;;
  esac
}

axis_lab_record_start() {
  local role
  for role in db loadgen sut; do
    if ! AXIS_LAB_PROBE[$role]="$(axis_lab_probe "$role")"; then
      axis_lab_fail_entry role_probe "role '${role}' cannot be probed; nothing was measured"
    fi
    AXIS_LAB_START_ADDRESS[$role]="$(_bench_role_address "$role")"
    AXIS_LAB_START_HOSTNAME[$role]="$(axis_lab_probe_value "$role" host_name)"
    AXIS_LAB_START_MACHINE_ID[$role]="$(axis_lab_probe_value "$role" machine_id)"
    AXIS_LAB_START_BOOT_ID[$role]="$(axis_lab_probe_value "$role" boot_id)"
    AXIS_LAB_BOOT_EPOCH[$role]="$(axis_lab_probe_value "$role" boot_epoch)"
    [[ -n "${AXIS_LAB_START_BOOT_ID[$role]}" && -n "${AXIS_LAB_START_MACHINE_ID[$role]}" ]] \
      || axis_lab_fail_entry role_probe "role '${role}': boot_id or machine-id is unreadable"
  done
  local json="{}"
  for role in sut db loadgen; do
    json="$(jq -c --arg role "$role" \
      --arg address "${AXIS_LAB_START_ADDRESS[$role]}" \
      --arg host_name "${AXIS_LAB_START_HOSTNAME[$role]}" \
      --arg machine_id "${AXIS_LAB_START_MACHINE_ID[$role]}" \
      --arg boot_id "${AXIS_LAB_START_BOOT_ID[$role]}" \
      --arg commit "${BENCH_ROLE_COMMIT[$role]:-}" \
      --arg modified "${BENCH_ROLE_DIRTY[$role]:-}" \
      --arg free "$(axis_lab_probe_value "$role" free_mb)" \
      '. + {($role): {address: $address, host_name: $host_name, machine_id: $machine_id, boot_id: $boot_id,
             commit: $commit, tracked_files_modified: ($modified | tonumber? // null),
             free_disk_mb: ($free | tonumber? // null)}}' <<<"$json")"
  done
  jq -n --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg topology "$BENCH_TOPOLOGY" --argjson roles "$json" \
    --arg orchestrator "$BENCH_ORCHESTRATOR_ROLE" \
    '{recorded_at: $at, topology: $topology, orchestrator_role: $orchestrator, roles: $roles}' > "${OUTPUT_DIR}/campaign-roles.json"
}

# axis_lab_check_thread_layout <earliest epoch>
# The operator's output of `pve-thread-layout.sh verify` shows the QEMU helper
# threads off the vCPU sets. On three hosts only the SUT guest is in that layout.
axis_lab_check_thread_layout() {
  local -a roles=()
  [[ "$BENCH_TOPOLOGY" != "$AXIS_LAB_LAN_TOPOLOGY" ]] || roles=(sut)
  scripts/pve-thread-layout.sh check-file "$BENCH_HOST_THREAD_LAYOUT_FILE" "$1" "${roles[@]}"
}

# --- manifests and copy-off ---------------------------------------------------

# axis_lab_write_manifest <name> [<leg dir relative to the campaign>]
axis_lab_write_manifest() {
  local name="$1" leg_dir="${2:-}"
  mkdir -p "${OUTPUT_DIR}/copy-off"
  (
    cd "$OUTPUT_DIR" || exit 1
    {
      if [[ -n "$leg_dir" && -d "$leg_dir" ]]; then find "$leg_dir" -type f; fi
      for f in campaign-hardware-profile.json campaign-roles.json entry-conditions.txt boot-verify.log host-thread-layout.txt \
               kernel-version-axis-arms.json campaign-stop.json campaign-end.json; do
        if [[ -f "$f" ]]; then echo "$f"; fi
      done
    } | LC_ALL=C sort | while IFS= read -r f; do sha256sum -- "$f"; done
  ) > "${OUTPUT_DIR}/copy-off/${name}.sha256.tmp"
  mv "${OUTPUT_DIR}/copy-off/${name}.sha256.tmp" "${OUTPUT_DIR}/copy-off/${name}.sha256"
}

# Returns 0 once copy-off/<name>.copied holds the manifest's SHA-256.
axis_lab_wait_ack() {
  local name="$1" want got timeout deadline
  [[ "$COPY_OFF" == "wait" ]] || return 0
  timeout="${BENCH_COPY_OFF_TIMEOUT_SECONDS:-1800}"
  want="$(sha256sum "${OUTPUT_DIR}/copy-off/${name}.sha256" | awk '{print $1}')"
  deadline=$(( SECONDS + timeout ))
  log "waiting for copy-off of ${name} (scripts/pull-axis-campaign.sh on the operator machine; timeout ${timeout}s)"
  while :; do
    got="$(awk '{print $1; exit}' "${OUTPUT_DIR}/copy-off/${name}.copied" 2>/dev/null | tr -d '\r' || true)"
    if [[ "$got" == "$want" ]]; then
      log "copy-off of ${name} acknowledged"
      return 0
    fi
    (( SECONDS < deadline )) || return 1
    sleep 2
  done
}

# Names of the manifests without a matching acknowledgement, space separated.
axis_lab_unacknowledged_manifests() {
  local manifest name got out=""
  for manifest in "${OUTPUT_DIR}"/copy-off/*.sha256; do
    [[ -f "$manifest" ]] || continue
    name="$(basename "$manifest" .sha256)"
    got="$(awk '{print $1; exit}' "${OUTPUT_DIR}/copy-off/${name}.copied" 2>/dev/null | tr -d '\r' || true)"
    [[ "$got" == "$(sha256sum "$manifest" | awk '{print $1}')" ]] || out+="${out:+ }${name}"
  done
  printf '%s' "$out"
}

# Ends a campaign that failed before its first step: campaign-end.json says why
# and a last manifest lets a running pull fetch it and finish.
axis_lab_fail_entry() {
  local failure="$1" message="$2"
  jq -n --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg failure "$failure" --arg detail "$message" \
    '{ended_at: $at, failed_steps: 0, failure: $failure, detail: $detail}' > "${OUTPUT_DIR}/campaign-end.json"
  axis_lab_write_manifest "campaign__end"
  axis_lab_wait_ack "campaign__end" \
    || log "WARNING: campaign-end.json was not acknowledged by copy-off; it stays in ${OUTPUT_DIR}"
  die "$message"
}

# --- stop rules ---------------------------------------------------------------

AXIS_LAB_CURRENT_MANIFEST="campaign__entry"
AXIS_LAB_CURRENT_LEG_DIR=""
AXIS_LAB_STOP_REASON=""

# axis_lab_set_stop <reason_code> <role> <detail> <observed> <threshold> <step> <evidence>
axis_lab_set_stop() {
  AXIS_LAB_STOP_REASON="$1"
  jq -n --arg reason "$1" --arg role "$2" --arg detail "$3" --arg observed "$4" --arg threshold "$5" \
    --arg step "$6" --arg evidence "$7" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    'def nz($v): if $v == "" then null else $v end;
     {reason_code: $reason, role: nz($role), detail: $detail, observed: nz($observed),
      threshold: nz($threshold), step: nz($step), evidence_ref: nz($evidence), stopped_at: $at}' \
    > "${OUTPUT_DIR}/campaign-stop.json"
  log "STOP ${1} (${2}): ${3} [observed=${4} threshold=${5} step=${6}]"
}

# Ends a stopped campaign: copy-off of what exists, then exit 3.
axis_lab_stop_exit() {
  axis_lab_write_manifest "$AXIS_LAB_CURRENT_MANIFEST" "$AXIS_LAB_CURRENT_LEG_DIR"
  if [[ "$AXIS_LAB_STOP_REASON" != "copy_off_timeout" ]]; then
    axis_lab_wait_ack "$AXIS_LAB_CURRENT_MANIFEST" \
      || log "WARNING: the stop was not acknowledged by copy-off; the artefacts stay in ${OUTPUT_DIR}"
  fi
  log "campaign stopped: ${OUTPUT_DIR}/campaign-stop.json"
  exit 3
}

# axis_lab_check_stop <step> [<trial dir>]
# Returns 0 when no rule fires; otherwise writes campaign-stop.json, returns 1.
axis_lab_check_stop() {
  local step="$1" trial_dir="${2:-}"
  local role attempt ok interval threshold value address
  interval="${BENCH_STOP_PROBE_INTERVAL_SECONDS:-10}"

  # Reachability first: an unreadable counter on a dead guest is not steal.
  for role in $(bench_roles_remote); do
    ok=0
    for attempt in 1 2 3; do
      if AXIS_LAB_PROBE[$role]="$(axis_lab_probe "$role")"; then ok=1; break; fi
      (( attempt < 3 )) && sleep "$interval"
    done
    if [[ "$ok" != "1" ]]; then
      axis_lab_set_stop guest_unreachable "$role" \
        "the SSH probe to '$(axis_lab_role_parameter "$role")' failed 3 times ${interval} s apart. With a literal IP address in the roles file, a guest whose address changed shows up here as unreachable." \
        "unreachable" "" "$step" "$trial_dir"
      return 1
    fi
  done
  role="$(bench_roles_here)"
  if ! AXIS_LAB_PROBE[$role]="$(axis_lab_probe "$role")"; then
    axis_lab_set_stop guest_unreachable "$role" "the local probe of the runner's host failed" "probe failed" "" "$step" "$trial_dir"
    return 1
  fi

  for role in sut db loadgen; do
    value="$(axis_lab_probe_value "$role" boot_id)"
    if [[ "$value" != "${AXIS_LAB_START_BOOT_ID[$role]}" ]]; then
      axis_lab_set_stop guest_rebooted "$role" "boot_id differs from the start of the campaign" \
        "$value" "${AXIS_LAB_START_BOOT_ID[$role]}" "$step" "campaign-roles.json"
      return 1
    fi
  done

  for role in sut db loadgen; do
    address="$(bench_role_resolve_address "$(axis_lab_role_parameter "$role")" 2>/dev/null || echo unresolvable)"
    if [[ "$address" != "${AXIS_LAB_START_ADDRESS[$role]}" ]]; then
      axis_lab_set_stop guest_address_changed "$role" "the role host now resolves to another address" \
        "$address" "${AXIS_LAB_START_ADDRESS[$role]}" "$step" "campaign-roles.json"
      return 1
    fi
    value="$(axis_lab_probe_value "$role" host_name)"
    if [[ "$value" != "${AXIS_LAB_START_HOSTNAME[$role]}" ]]; then
      axis_lab_set_stop guest_address_changed "$role" "another host name answers at the role's address" \
        "$value" "${AXIS_LAB_START_HOSTNAME[$role]}" "$step" "campaign-roles.json"
      return 1
    fi
    value="$(axis_lab_probe_value "$role" machine_id)"
    if [[ "$value" != "${AXIS_LAB_START_MACHINE_ID[$role]}" ]]; then
      axis_lab_set_stop guest_address_changed "$role" "another machine-id answers at the role's address" \
        "$value" "${AXIS_LAB_START_MACHINE_ID[$role]}" "$step" "campaign-roles.json"
      return 1
    fi
    if [[ "$(axis_lab_probe_value "$role" address_held)" != "yes" ]]; then
      axis_lab_set_stop guest_address_changed "$role" "the guest no longer holds the address on an interface" \
        "not held" "${AXIS_LAB_START_ADDRESS[$role]}" "$step" "campaign-roles.json"
      return 1
    fi
  done

  if [[ -n "$trial_dir" && -f "${trial_dir}/role-gates.json" ]] \
     && [[ "$(jq -r '.gates.guest_steal.status' "${trial_dir}/role-gates.json" | tr -d '\r')" == "fail" ]]; then
    axis_lab_set_stop guest_steal "" "gate guest_steal failed in the trial" \
      "$(jq -c '.gates.guest_steal.max_steal_pct' "${trial_dir}/role-gates.json" | tr -d '\r')" \
      "$(jq -c '.gates.guest_steal.threshold_pct' "${trial_dir}/role-gates.json" | tr -d '\r')" \
      "$step" "${trial_dir#"${OUTPUT_DIR}"/}/role-gates.json"
    return 1
  fi

  threshold="${BENCH_MIN_FREE_DISK_MB:-3072}"
  for role in sut db loadgen; do
    value="$(axis_lab_probe_value "$role" free_mb)"
    if [[ ! "$value" =~ ^[0-9]+$ ]] || (( value < threshold )); then
      axis_lab_set_stop free_disk_below_threshold "$role" "free disk of / or the checkout is under the threshold (MB)" \
        "${value:-unreadable}" "$threshold" "$step" "campaign-roles.json"
      return 1
    fi
  done
  return 0
}

# --- one step -------------------------------------------------------------------

# axis_lab_write_step <step dir> <mode> <key> <contract_id> <leg> <order> <run> <track_id> <stop_reason> <side:target:exit>...
# Writes exploratory-step.json and, for a leg step, the four strict-gate files.
# Exit 0 = the step is not a failed step (see Exit above).
axis_lab_write_step() {
  python3 - "$HARDWARE_PROFILE" "$BENCH_TOPOLOGY" "$@" <<'STEP_PY'
import json, os, sys

profile, topology, out, mode, key, contract_id, leg, order, run, track, stop = sys.argv[1:12]
arms, reasons, provenance = {}, [], []
targets, sides, recorded_track = {}, [], {}
debug = key.endswith("-debug") or contract_id.endswith("_debug")

# Gates of a leg step, in report order. A gate that could not be evaluated on
# both trials and found nothing wrong is left out of the report.
GATES = [
    "trial_completion", "trial_claim_scope", "request_errors", "role_commits_equal", "guest_steal",
    "clocks_close", "other_role_gates", "role_checkout_clean", "arm_identity", "arm_equivalence",
    "metadata_completeness", "contract_eligible", "campaign_not_stopped",
]
NAMED_ROLE_GATES = {
    "role_commits_equal": "ROLE_COMMITS_NOT_EQUAL",
    "guest_steal": "GUEST_STEAL_EXCEEDED",
    "clocks_close": "CLOCKS_NOT_CLOSE",
}
# The loosest limit a passed gate may have been judged against (the defaults of
# role-hosts.sh); a BENCH_GATE_*_MAX_* override above it does not make a step eligible.
GATE_LIMITS = {"guest_steal": ("threshold_pct", 0.5), "clocks_close": ("threshold_ms", 50)}
# Closed-loop percentiles above this share of the SUT guest's vCPUs are queue depth.
CLOSED_LOOP_UTIL_LIMIT = 0.90
commits, cores, loadgen_cpu = {}, {}, {}
failures = {name: [] for name in GATES}        # gate -> [(code, reason)]
evaluated = {name: set() for name in GATES}    # gate -> sides it was evaluated on

def fail(gate, code, reason):
    failures[gate].append((code, reason))

def load(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None

def present(value):
    return isinstance(value, str) and value.strip() not in ("", "unknown")

def check_role_gates(side, gates):
    entries = (gates or {}).get("gates") or {}
    for name, code in NAMED_ROLE_GATES.items():
        evaluated[name].add(side)
        entry = entries.get(name)
        if entry is None:
            fail(name, "ROLE_GATE_MISSING", f"{side}: role gate {name} is missing")
        elif entry.get("status") != "pass":
            fail(name, code, f"{side}: role gate {name} is {entry.get('status')}")
        elif name in GATE_LIMITS:
            field, limit = GATE_LIMITS[name]
            used = entry.get(field)
            if not isinstance(used, (int, float)) or used > limit:
                fail(name, "GATE_THRESHOLD_LOOSENED",
                     f"{side}: role gate {name} was judged against {field}={used}; the limit is {limit}")
    evaluated["other_role_gates"].add(side)
    if topology == "three-host-lan-1g" and "link_share" not in entries:
        fail("other_role_gates", "ROLE_GATE_MISSING", f"{side}: role gate link_share is missing")
    for name, entry in sorted(entries.items()):
        if name not in NAMED_ROLE_GATES and entry.get("status") != "pass":
            fail("other_role_gates", "ROLE_GATE_FAILED", f"{side}: role gate {name} is {entry.get('status')}")
    if gates and gates.get("overall") != "pass" and all(e.get("status") == "pass" for e in entries.values()):
        fail("other_role_gates", "ROLE_GATE_FAILED", f"{side}: role gates overall is {gates.get('overall')}")
    commits = entries.get("role_commits_equal")
    if commits is not None:
        evaluated["role_checkout_clean"].add(side)
        for role in ("sut", "db", "loadgen"):
            modified = (commits.get("roles") or {}).get(role, {}).get("tracked_files_modified")
            if modified != 0:
                fail("role_checkout_clean", "ROLE_CHECKOUT_MODIFIED",
                     f"{side}: tracked files modified or unreadable on role {role} ({modified})")

def check_metadata(side, result):
    trial = os.path.join(out, side)
    repro = load(os.path.join(trial, "reproducibility-metadata.json")) or {}
    environment = load(os.path.join(trial, "env.json")) or {}
    jdk = repro.get("jdk") or {}
    vendor = jdk.get("vendor")
    if not present(vendor):
        vendor = (environment.get("jdk") or {}).get("vendor_raw")
    arm = (result.get("target") or {}).get("arm") or {}
    checks = {
        "commit_sha": present(repro.get("benchmark_commit_sha")),
        "jdk_vendor": present(vendor),
        "jdk_version": present(jdk.get("version")),
        "hardware_profile": present(repro.get("hardware_profile_ref")),
        "jvm_flags": isinstance(arm.get("jvm_flags"), list) and isinstance(repro.get("jvm_flags"), list),
        "scenario_id": present(repro.get("scenario_id")),
        "scenario_classification": present(repro.get("scenario_classification")),
    }
    evaluated["metadata_completeness"].add(side)
    missing = sorted(name for name, ok in checks.items() if not ok)
    if missing:
        fail("metadata_completeness", "METADATA_INCOMPLETE",
             f"{side}: reproducibility metadata missing: {' '.join(missing)}")
    metrics = result.get("metrics") or {}
    resources = load(os.path.join(trial, "resource-metrics.json")) or {}
    commits[side] = repro.get("benchmark_commit_sha")
    cores[side] = (resources.get("avg_cores_used"), (environment.get("virtualization") or {}).get("guest_vcpus"))
    recorded_profile = repro.get("hardware_profile_ref")
    if present(recorded_profile) and recorded_profile != profile:
        fail("metadata_completeness", "EQUIVALENCE_MISMATCH",
             f"{side}: the trial records hardware profile {recorded_profile}, the campaign {profile}")
    absent = [n for n in ("throughput_rps", "total_requests") if metrics.get(n) is None]
    absent += [n for n in ("cpu_time_seconds", "rss_kb_avg") if not resources.get(n)]
    if absent:
        fail("metadata_completeness", "MISSING_METRICS", f"{side}: metrics missing: {' '.join(absent)}")

for spec in sys.argv[12:]:
    side, target, code = spec.split(":")
    sides.append(side)
    targets[side] = target
    result = load(os.path.join(out, side, "result.json"))
    gates = load(os.path.join(out, side, "role-gates.json"))
    overall = gates.get("overall") if gates else None
    arms[side] = {
        "target_id": target,
        "result_ref": side + "/result.json" if result else None,
        "runner_exit": int(code) if code != "" else None,
        "gates_overall": overall,
    }
    evaluated["trial_completion"].add(side)
    if code == "":
        reasons.append(f"{side}: {target} was not run")
        fail("trial_completion", "TRIAL_MISSING", f"{side}: {target} was not run")
        continue
    if code != "0":
        reasons.append(f"{side}: runner exit {code}")
        fail("trial_completion", "BENCHMARK_EXIT_NONZERO", f"{side}: runner exit {code}")
    if overall != "pass":
        failed = sorted(n for n, g in (gates or {}).get("gates", {}).items() if g.get("status") != "pass")
        reasons.append(f"{side}: role gates {overall or 'missing'}" + (" (" + ", ".join(failed) + ")" if failed else ""))
    loadgen_cpu[side] = (((gates or {}).get("host_cpu") or {}).get("roles") or {}).get("loadgen")
    check_role_gates(side, gates)
    if not result:
        reasons.append(f"{side}: no result.json")
        fail("trial_completion", "RESULT_MISSING", f"{side}: no result.json")
        continue
    recorded_track[side] = (result.get("run_config") or {}).get("track_id") or ""
    evaluated["trial_claim_scope"].add(side)
    if result.get("claim_scope") != "exploratory":
        reasons.append(f"{side}: claim_scope {result.get('claim_scope')}")
        fail("trial_claim_scope", "NOT_COMPARISON_ELIGIBLE", f"{side}: claim_scope {result.get('claim_scope')}")
    errors = result.get("metrics", {}).get("total_errors")
    evaluated["request_errors"].add(side)
    if errors != 0:
        reasons.append(f"{side}: request errors {errors}")
        fail("request_errors", "FAILED_REQUEST_RATE_EXCEEDED", f"{side}: request errors {errors}")
    arm = result.get("target", {}).get("arm")
    evaluated["arm_identity"].add(side)
    try:
        with open(os.path.join(out, side, "arm-identity.txt")) as handle:
            identity_ok = "IDENTITY OK" in handle.read()
    except OSError:
        identity_ok = False
    if arm:
        provenance.append(arm)
        if not identity_ok or arm.get("target_id") != target:
            fail("arm_identity", "ARM_IDENTITY_UNVERIFIED", f"{side}: {target} has no passed identity check")
    else:
        reasons.append(f"{side}: result.json records no target.arm")
        fail("arm_identity", "ARM_IDENTITY_UNVERIFIED", f"{side}: result.json records no target.arm")
    check_metadata(side, result)

if len(provenance) == 2:
    evaluated["arm_equivalence"].update(sides)
    for field in ("jdbc_params", "jdk_version", "jvm_flags"):
        # An empty jvm_flags list is a value; an absent field cannot be compared.
        recorded = [isinstance(a.get(field), list) if field == "jvm_flags" else present(a.get(field))
                    for a in provenance]
        if not all(recorded):
            reasons.append(f"an arm records no {field}")
            fail("arm_equivalence", "METADATA_INCOMPLETE", f"an arm records no {field}")
        elif provenance[0].get(field) != provenance[1].get(field):
            reasons.append(f"the two arms differ in {field}")
            fail("arm_equivalence", "EQUIVALENCE_MISMATCH", f"the two arms differ in {field}")
if len({c for c in commits.values() if present(c)}) > 1:
    reasons.append("the two trials ran different benchmark commits")
    fail("arm_equivalence", "EQUIVALENCE_MISMATCH", "the two trials ran different benchmark commits")
evaluated["contract_eligible"].update(sides)
if debug:
    fail("contract_eligible", "DEBUG_CONTRACT", f"contract {contract_id} is a debug contract")
evaluated["campaign_not_stopped"].update(sides)
if stop:
    reasons.append(f"campaign stopped: {stop}")
    fail("campaign_not_stopped", "CAMPAIGN_STOPPED", f"campaign stopped: {stop}")

status = "unusable" if reasons else "usable"

codes, eligibility_reasons = [], []
for name in GATES:
    for code, reason in failures[name]:
        if code not in codes:
            codes.append(code)
        eligibility_reasons.append(reason)
if status == "unusable" and not codes:
    codes.append("STEP_UNUSABLE")
    eligibility_reasons.extend(reasons)
eligible = status == "usable" and not codes

if mode != "leg":
    step_failed = status != "usable"
elif debug:
    # A debug step exists to prove the pipeline: it is never eligible, and it
    # fails on anything a debug run is not expected to carry.
    step_failed = status != "usable" or bool(set(codes) - {"DEBUG_CONTRACT", "ROLE_CHECKOUT_MODIFIED", "GATE_THRESHOLD_LOOSENED"})
else:
    step_failed = not eligible

def write(name, document):
    with open(os.path.join(out, name), "w") as handle:
        json.dump(document, handle, indent=2)

document = {
    "schema_version": "1",
    "mode": mode,
    "step_status": status,
    "reasons": reasons,
    "execution_class": "exploratory",
    "comparison_policy": "within_profile_kernel_axis_legs_only" if mode == "leg" else "forbidden",
    "hardware_profile": profile,
    "topology": topology,
    "orchestrator_role": os.environ["BENCH_ORCHESTRATOR_ROLE"],
    "contract_key": key,
    "contract_id": contract_id,
    "leg": leg or None,
    "order": order,
    "run": int(run),
    "track_id": track,
    "arms": arms,
}
if mode == "leg":
    document["eligibility_reasons"] = eligibility_reasons
write("exploratory-step.json", document)

if mode == "leg":
    def clean(text):
        return " ".join(text.replace(",", ";").split())

    rows = []
    for number, name in enumerate(GATES, 1):
        gate = {"scope": "pair", "gate_id": f"L{number}", "gate_name": name, "caveat": ""}
        if failures[name]:
            for code in dict.fromkeys(code for code, _ in failures[name]):
                text = "; ".join(reason for c, reason in failures[name] if c == code)
                rows.append(dict(gate, pass_fail="FAIL", rejection_code=code, reason=clean(text)))
        elif len(evaluated[name]) == 2:
            passed = {"contract_eligible": "not a debug contract",
                      "campaign_not_stopped": "no stop rule fired during the step"}.get(name, "passed on both trials")
            rows.append(dict(gate, pass_fail="PASS", rejection_code="none", reason=passed))

    columns = ["scope", "gate_id", "gate_name", "pass_fail", "rejection_code", "reason", "caveat"]
    with open(os.path.join(out, "stage7-gate-report.csv"), "w", newline="\n") as handle:
        handle.write(",".join(columns) + "\n")
        for row in rows:
            handle.write(",".join(row[c] for c in columns) + "\n")

    fail_count = sum(1 for row in rows if row["pass_fail"] == "FAIL")
    write("stage7-gate-summary.json", {
        "scenario_id": "entity-read-by-id",
        "contract_id": contract_id,
        "target_a_id": targets.get("target-a", ""),
        "target_b_id": targets.get("target-b", ""),
        "track_id": {"target_a": recorded_track.get("target-a", ""), "target_b": recorded_track.get("target-b", "")},
        "pass_count": len(rows) - fail_count,
        "fail_count": fail_count,
        "all_passed": fail_count == 0,
        "rejection_codes": sorted(codes),
        "gates": rows,
    })
    write("rejection-codes.json", sorted(codes))
    claim = {
        "claim_status": "comparison_eligible" if eligible else "non_eligible",
        "reason": "all_gates_passed" if eligible else "postflight_gate_failure",
        "final_reason": "ok" if eligible else codes[0].lower(),
        "track_id": track,
        "pair_id": leg,
        "pair_order": order,
        "rejection_codes": sorted(codes),
    }
    if eligible:
        rates = {}
        for side in sides:
            result = load(os.path.join(out, side, "result.json")) or {}
            rates[side] = str((result.get("metrics") or {}).get("error_rate_pct"))
        claim["failed_request_rate_pct"] = {
            "target_a": rates.get("target-a"), "target_b": rates.get("target-b"), "threshold_pct": "0"}
        # The lab driver is closed-loop wrk. Unknown saturation is not publishable.
        used = [cores.get(side, (None, None)) for side in ("target-a", "target-b")]
        if not all(isinstance(c, (int, float)) and c > 0 and isinstance(n, int) and n > 0 for c, n in used):
            publishable, why = False, "closed_loop_driver_saturation_unknown"
        elif any(c / n > CLOSED_LOOP_UTIL_LIMIT for c, n in used):
            publishable, why = False, "closed_loop_driver_at_saturation"
        else:
            publishable, why = True, "below_saturation"
        claim["latency_percentile_eligibility"] = {
            "publishable": publishable,
            "reason": why,
            "driver_mode": "closed",
            "cores_used_target_a": str(used[0][0]),
            "cores_used_target_b": str(used[1][0]),
            "pinned_cpus": str(used[0][1]),
            # Beside the saturation verdict: a busy load generator limits the rate as well.
            "loadgen_cpu_target_a": loadgen_cpu.get("target-a"),
            "loadgen_cpu_target_b": loadgen_cpu.get("target-b"),
            "note": "Closed-loop percentiles at saturation are queue-depth/throughput, not service time. Throughput and resource metrics are unaffected. pinned_cpus is the SUT guest's vCPU count.",
        }
    write("claim-status.json", claim)
sys.exit(1 if step_failed else 0)
STEP_PY
}

# axis_lab_run_trial <trial dir> <target_id> <contract_id> <track_id>
axis_lab_run_trial() {
  local out="$1" target="$2" contract_id="$3" track="$4" rc
  set +e
  BENCH_TOPOLOGY="$BENCH_TOPOLOGY" BENCHMARK_TRACK_ID="$track" \
    ./scripts/run-entity-read-by-id.sh \
      --profile "$HARDWARE_PROFILE" --claim-scope exploratory \
      --contract "$contract_id" --target-arm "$target" --driver wrk --no-jfr \
      --roles-file "$ROLES_FILE" --output-dir "$out" 2>&1 | tee "${out}.run.log"
  rc="${PIPESTATUS[0]}"
  set -e
  return "$rc"
}

# axis_lab_run_step <mode> <key> <contract_id> <leg> <order> <run> <step dir rel> <track_id> <target_id>...
# Returns 1 for a failed step, 0 otherwise. Exits 3 on a stop rule.
axis_lab_run_step() {
  local mode="$1" key="$2" contract_id="$3" leg="$4" order="$5" run="$6" rel="$7" track="$8"
  shift 8
  local out="${OUTPUT_DIR}/${rel}" index=0 target side rc stopped="" abort=0 step_failed=0
  local -a sides=(target-a target-b) specs=()

  for target in "$@"; do
    side="${sides[$index]}"
    index=$((index + 1))
    if [[ "$abort" == "1" ]]; then
      specs+=("${side}:${target}:")
      continue
    fi
    if ! axis_lab_check_stop "$rel" ""; then
      # Nothing of this step has run yet: leave no step directory behind.
      [[ ${#specs[@]} -gt 0 ]] || axis_lab_stop_exit
      stopped="$AXIS_LAB_STOP_REASON"; abort=1
      specs+=("${side}:${target}:")
      continue
    fi
    mkdir -p "$out"
    rc=0
    axis_lab_run_trial "${out}/${side}" "$target" "$contract_id" "$track" || rc=$?
    specs+=("${side}:${target}:${rc}")
    # After every trial, and so after every failure.
    if ! axis_lab_check_stop "$rel" "${out}/${side}"; then
      stopped="$AXIS_LAB_STOP_REASON"; abort=1
    elif [[ "$rc" -ne 0 ]]; then
      abort=1
    fi
  done

  axis_lab_write_step "$out" "$mode" "$key" "$contract_id" "$leg" "$order" "$run" "$track" "$stopped" "${specs[@]}" \
    || step_failed=1
  [[ -z "$stopped" ]] || axis_lab_stop_exit
  return "$step_failed"
}

# axis_lab_log_step <contract key> <leg> <run> <order> <step dir>: the leg step's verdict.
axis_lab_log_step() {
  local key="$1" leg="$2" run="$3" order="$4" dir="$5" claim codes
  claim="$(jq -r '.claim_status' "${dir}/claim-status.json" 2>/dev/null | tr -d '\r' || true)"
  [[ "$claim" != "comparison_eligible" ]] || return 0
  if [[ "$(jq -r '.step_status' "${dir}/exploratory-step.json" 2>/dev/null | tr -d '\r' || true)" != "usable" ]]; then
    log "  WARNING: [${key}] leg ${leg} run ${run} ${order} is unusable (see ${dir}/exploratory-step.json)"
    return 0
  fi
  codes="$(jq -r '.rejection_codes | join(",")' "${dir}/claim-status.json" 2>/dev/null | tr -d '\r' || true)"
  log "  [${key}] leg ${leg} run ${run} ${order} is ${claim:-missing} (${codes:-unknown}); not usable for comparative math"
}

# Copy-off after a leg (or a single arm).
axis_lab_finish_leg() {
  axis_lab_write_manifest "$AXIS_LAB_CURRENT_MANIFEST" "$AXIS_LAB_CURRENT_LEG_DIR"
  if ! axis_lab_wait_ack "$AXIS_LAB_CURRENT_MANIFEST"; then
    axis_lab_set_stop copy_off_timeout "" "copy-off of ${AXIS_LAB_CURRENT_MANIFEST} was not acknowledged" \
      "no acknowledgement" "${BENCH_COPY_OFF_TIMEOUT_SECONDS:-1800}" "$AXIS_LAB_CURRENT_LEG_DIR" \
      "copy-off/${AXIS_LAB_CURRENT_MANIFEST}.sha256"
    axis_lab_stop_exit
  fi
}

# Moves what an earlier run in the same directory left under a campaign-level name.
axis_lab_set_aside() {
  local name="$1" stamp="$2" path="${OUTPUT_DIR}/$1"
  [[ -e "$path" ]] || return 0
  case "$name" in
    *.*) mv "$path" "${OUTPUT_DIR}/${name%.*}.${stamp}.${name##*.}" ;;
    *)   mv "$path" "${path}.${stamp}" ;;
  esac
}

axis_lab_stop_arms() {
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    bench_roles_check_connections || true
    bench_role_sut_agent stop-all-arms >/dev/null 2>&1 || true
  else
    stop_all_arms
  fi
}

# --- the campaign ---------------------------------------------------------------

axis_lab_main() {
  local key leg arm run order contract_id required topology debug_only=1 failed=0 stamp
  local leg_steps=0 eligible_steps=0
  local -a selected=() step_dirs=() verify=() targets=()

  # --- refusals: nothing is created or started ---------------------------------
  ROLES_FILE="${ROLES_FILE:-${BENCH_ROLES_FILE:-}}"
  [[ -n "$ROLES_FILE" ]] || axis_lab_refuse "hardware profile '${HARDWARE_PROFILE}' requires --roles-file <file> (or BENCH_ROLES_FILE)"
  [[ -r "$ROLES_FILE" ]] || axis_lab_refuse "roles file is not readable: $ROLES_FILE"
  [[ -z "$WARMUP_SECONDS" && -z "$MEASUREMENT_SECONDS" ]] \
    || axis_lab_refuse "--warmup-seconds and --measurement-seconds are refused under '${HARDWARE_PROFILE}': the lab contract fixes the window"
  [[ -n "${BENCH_HOST_FACTS_FILE:-}" && -r "${BENCH_HOST_FACTS_FILE:-}" ]] \
    || axis_lab_refuse "BENCH_HOST_FACTS_FILE must name the readable host-facts file (runtime/env/lab-pve-vm-amd64.host-facts.example.json)"
  [[ -n "${BENCH_HOST_THREAD_LAYOUT_FILE:-}" && -r "${BENCH_HOST_THREAD_LAYOUT_FILE:-}" ]] \
    || axis_lab_refuse "BENCH_HOST_THREAD_LAYOUT_FILE must name the output of 'pve-thread-layout.sh verify', taken on the hypervisor host after the guests started (docs/lab-pve-campaign-runbook.md)"
  [[ "$BOOT_VERIFY_SCOPE_EXPLICIT" != "all" ]] \
    || axis_lab_refuse "--boot-verify-scope all is refused under '${HARDWARE_PROFILE}': the scope is the selected arms"
  [[ "$COPY_OFF" == "wait" || "$COPY_OFF" == "none" ]] || axis_lab_refuse "--copy-off must be 'wait' or 'none'"
  [[ -z "$SINGLE_ARM" || -z "$LEGS_FILTER" ]] || axis_lab_refuse "--single-arm and --legs are mutually exclusive"
  [[ "${BENCHMARK_ENABLE_JFR:-false}" != "true" ]] \
    || axis_lab_refuse "BENCHMARK_ENABLE_JFR=true is refused: JFR belongs in a diagnostic run outside a campaign"

  export BENCH_TOPOLOGY="${BENCH_TOPOLOGY:-$AXIS_LAB_DEFAULT_TOPOLOGY}"
  topology="$BENCH_TOPOLOGY"
  assert_topology_allowed_for_profile "$HARDWARE_PROFILE" "$topology" || exit 2
  local layout_problems
  layout_problems="$(axis_lab_check_thread_layout 0)" \
    || axis_lab_refuse "the QEMU thread layout differs from the expected one (scripts/pve-thread-layout.sh):"$'\n'"${layout_problems}"

  for key in "${CONTRACT_KEYS[@]}"; do
    [[ "$key" == *-debug ]] || debug_only=0
    if [[ "$topology" == "$AXIS_LAB_LAN_TOPOLOGY" && "$key" != light && "$key" != light-debug ]]; then
      axis_lab_refuse "topology ${topology} measures the single-row read only: --contracts light or light-debug (got: ${key})"
    fi
  done
  if [[ "$topology" == "$AXIS_LAB_LAN_TOPOLOGY" && -z "$SINGLE_ARM" ]]; then
    axis_lab_refuse "topology ${topology} runs with --single-arm <arm> only; legs are refused"
  fi
  [[ "$SKIP_BOOT_VERIFY" != "1" || "$debug_only" == "1" ]] || axis_lab_refuse "--skip-boot-verify is allowed with debug contracts only"

  for key in "${CONTRACT_KEYS[@]}"; do
    CONTRACT_IDS[$key]="$(axis_lab_contract_id "$key" "$topology")"
    required="$(contract_field "${CONTRACT_IDS[$key]}" required_profile 2>/dev/null || true)"
    [[ "$required" == "$HARDWARE_PROFILE" ]] \
      || axis_lab_refuse "contract ${CONTRACT_IDS[$key]} is not defined for hardware profile '${HARDWARE_PROFILE}' in scenarios/${SCENARIO_ID}/scenario.json"
    [[ "$(contract_field "${CONTRACT_IDS[$key]}" required_topology 2>/dev/null || true)" == "$topology" ]] \
      || axis_lab_refuse "contract ${CONTRACT_IDS[$key]} is not defined for topology '${topology}'"
  done

  if [[ -n "$SINGLE_ARM" ]]; then
    arm_field "$SINGLE_ARM" target_id >/dev/null 2>&1 || axis_lab_refuse "unknown arm '${SINGLE_ARM}'"
    axis_lab_arm_eligible "$SINGLE_ARM" || axis_lab_refuse "arm '${SINGLE_ARM}' is not a JDK 25 arm without preview"
    verify=("$SINGLE_ARM")
  else
    if [[ -n "$LEGS_FILTER" ]]; then
      IFS=',' read -r -a selected <<<"$LEGS_FILTER"
      for leg in "${selected[@]}"; do
        assert_declared_leg "$leg"
        axis_lab_arm_eligible "${leg%%->*}" && axis_lab_arm_eligible "${leg##*->}" \
          || axis_lab_refuse "leg '${leg}' has an arm that is not JDK 25 without preview"
      done
    else
      while IFS=$'\t' read -r leg _rest; do
        if axis_lab_arm_eligible "${leg%%->*}" && axis_lab_arm_eligible "${leg##*->}"; then
          selected+=("$leg")
        fi
      done < <(declared_legs)
    fi
    [[ ${#selected[@]} -gt 0 ]] || axis_lab_refuse "no leg selected"
    verify=("${selected[@]}")
  fi

  # Arms of the run; their env file and staged jar are looked for on the SUT host below.
  local -a arms=()
  if [[ -n "$SINGLE_ARM" ]]; then
    arms=("$SINGLE_ARM")
  else
    for leg in "${selected[@]}"; do arms+=("${leg%%->*}" "${leg##*->}"); done
  fi

  # An existing step directory is never written into.
  for key in "${CONTRACT_KEYS[@]}"; do
    for (( run = 1; run <= REPEATS; run++ )); do
      if [[ -n "$SINGLE_ARM" ]]; then
        step_dirs+=("${key}/arm-${SINGLE_ARM}/run$(printf '%02d' "$run")/solo")
      else
        for leg in "${selected[@]}"; do
          for order in ab ba; do
            step_dirs+=("${key}/$(axis_lab_slug "$leg")/run$(printf '%02d' "$run")/${order}")
          done
        done
      fi
    done
  done
  local d
  for d in "${step_dirs[@]}"; do
    [[ ! -e "${OUTPUT_DIR}/${d}" ]] \
      || axis_lab_refuse "step directory already exists: ${OUTPUT_DIR}/${d} (it is never overwritten; use a new --output-dir)"
  done
  if [[ -f "$PROFILE_MARKER" ]]; then
    local marked
    marked="$(jq -r '.topology // ""' "$PROFILE_MARKER" | tr -d '\r')"
    [[ "$marked" == "$topology" ]] \
      || axis_lab_refuse "${OUTPUT_DIR} holds a campaign of topology '${marked:-none}'; refusing to add '${topology}' trials to it"
  fi
  # A resume renames and rewrites campaign-level files that the manifests list,
  # so a manifest still to be copied off could never be verified afterwards.
  local pending
  pending="$(axis_lab_unacknowledged_manifests)"
  [[ -z "$pending" ]] \
    || axis_lab_refuse "${OUTPUT_DIR} holds manifests not yet copied off (${pending}): run scripts/pull-axis-campaign.sh until it ends, then resume, or use a new --output-dir"

  # --- role hosts --------------------------------------------------------------
  export BENCH_ROLES_FILE="$ROLES_FILE"
  bench_roles_configure "$REPO_ROOT" || exit 2
  export BENCH_ORCHESTRATOR_ROLE
  if [[ -f "$PROFILE_MARKER" ]]; then
    local marked_orchestrator
    marked_orchestrator="$(jq -r '.orchestrator_role // "sut"' "$PROFILE_MARKER" | tr -d '\r')"
    [[ "$marked_orchestrator" == "$BENCH_ORCHESTRATOR_ROLE" ]] \
      || axis_lab_refuse "${OUTPUT_DIR} holds a campaign with the orchestrator on the ${marked_orchestrator} host; refusing to add trials with it on the ${BENCH_ORCHESTRATOR_ROLE} host"
  fi
  [[ "$BENCH_ROLE_DB_REMOTE" == "1" && "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]] \
    || axis_lab_refuse "the roles file must name all three role hosts (BENCH_SUT_HOST, BENCH_DB_HOST, BENCH_LOADGEN_HOST)"
  trap 'bench_roles_cleanup' EXIT
  bench_roles_preflight "$REPO_ROOT" "" || exit 1
  for arm in "${arms[@]}"; do
    local file
    for file in "runtime/drivers/env/$(arm_field "$arm" target_id).env" "$(arm_field "$arm" staged_jar)"; do
      bench_role_in_repo sut "test -f $(_bench_role_sq "$file")" || axis_lab_refuse "missing on the SUT host: ${file}"
    done
  done
  if [[ "$debug_only" != "1" ]]; then
    local role
    for role in sut db loadgen; do
      [[ "${BENCH_ROLE_DIRTY[$role]:-}" == "0" ]] \
        || die "role '${role}': the checkout has modified tracked files (${BENCH_ROLE_DIRTY[$role]:-unreadable}); equal commits do not prove equal content"
    done
  fi

  mkdir -p "$OUTPUT_DIR"
  trap 'axis_lab_stop_arms; bench_roles_cleanup' EXIT
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local name
  for name in campaign-stop.json campaign-end.json campaign-roles.json host-thread-layout.txt boot-verify boot-verify.log; do
    axis_lab_set_aside "$name" "$stamp"
  done

  python3 - "$PROFILE_MARKER" "$HARDWARE_PROFILE" "$MANIFEST" "$topology" "$BENCH_ORCHESTRATOR_ROLE" <<'MARKER_PY'
import json, sys
marker, profile, manifest, topology, orchestrator = sys.argv[1:6]
json.dump({
    "hardware_profile": profile,
    "axis_id": json.load(open(manifest))["axis_id"],
    "topology": topology,
    "orchestrator_role": orchestrator,
    "execution_class": "exploratory",
    "execution_path": "exploratory-role-hosts",
    "note": "One campaign directory holds trials of one hardware profile, one topology and one orchestrator placement. "
            "Within-profile leg deltas from comparison_eligible steps only; not a published claim.",
}, open(marker, "w"), indent=2)
MARKER_PY

  log "exploratory campaign: topology ${topology}, orchestrator on the ${BENCH_ORCHESTRATOR_ROLE} host, contracts ${CONTRACT_SET}, repeats ${REPEATS}"
  if [[ -n "$SINGLE_ARM" ]]; then log "single arm: ${SINGLE_ARM}"; else log "legs: ${selected[*]}"; fi

  axis_lab_record_start
  cp "$MANIFEST" "${OUTPUT_DIR}/kernel-version-axis-arms.json"
  cp "$BENCH_HOST_THREAD_LAYOUT_FILE" "${OUTPUT_DIR}/host-thread-layout.txt"
  # The layout is lost when a guest is started again, so it must be younger than every guest.
  local newest=0 boot_role
  for boot_role in sut db loadgen; do
    [[ "$topology" == "$AXIS_LAB_LAN_TOPOLOGY" && "$boot_role" != sut ]] && continue
    [[ "${AXIS_LAB_BOOT_EPOCH[$boot_role]}" =~ ^[0-9]+$ ]] || axis_lab_fail_entry host_thread_layout "role '${boot_role}': boot time is unreadable"
    (( AXIS_LAB_BOOT_EPOCH[$boot_role] <= newest )) || newest="${AXIS_LAB_BOOT_EPOCH[$boot_role]}"
  done
  layout_problems="$(axis_lab_check_thread_layout "$newest")" || axis_lab_fail_entry host_thread_layout "$layout_problems"
  axis_lab_check_stop "entry" "" || axis_lab_stop_exit

  # --- boot verification: a hard entry condition ----------------------------------
  if [[ "$SKIP_BOOT_VERIFY" == "1" ]]; then
    log "WARNING: boot verification skipped; these results are not publishable"
    echo "boot_verify=skipped" > "${OUTPUT_DIR}/entry-conditions.txt"
  else
    local rc=0
    log "running boot verification against the database host (hard entry condition, selected arms)"
    ./scripts/run-entity-read-by-id.sh --profile "$HARDWARE_PROFILE" --claim-scope exploratory \
      --roles-file "$ROLES_FILE" --output-dir "${OUTPUT_DIR}/boot-verify" \
      --boot-verify-only "${verify[*]}" || rc=$?
    cp "${OUTPUT_DIR}/boot-verify/boot-verify.log" "${OUTPUT_DIR}/boot-verify.log" 2>/dev/null || true
    if [[ "$rc" -ne 0 ]]; then
      axis_lab_check_stop "boot-verify" "" || axis_lab_stop_exit
      axis_lab_fail_entry boot_verification "boot verification failed (exit ${rc}); see ${OUTPUT_DIR}/boot-verify.log. Nothing may be measured until every arm passes."
    fi
    if [[ -n "$SINGLE_ARM" ]]; then
      echo "boot_verify=passed scope=selected arms=${SINGLE_ARM}" > "${OUTPUT_DIR}/entry-conditions.txt"
    else
      echo "boot_verify=passed scope=selected legs=${selected[*]}" > "${OUTPUT_DIR}/entry-conditions.txt"
    fi
  fi

  echo "syscall_count_window_seconds=${BENCH_SYSCALL_WINDOW_SECONDS:-0} position=after_measurement" >> "${OUTPUT_DIR}/entry-conditions.txt"

  # --- trials ---------------------------------------------------------------------
  local nn slug rel track
  for key in "${CONTRACT_KEYS[@]}"; do
    contract_id="${CONTRACT_IDS[$key]}"
    log "CONTRACT ${key}: ${contract_id}"
    if [[ -n "$SINGLE_ARM" ]]; then
      targets=("$(arm_field "$SINGLE_ARM" target_id)")
      AXIS_LAB_CURRENT_LEG_DIR="${key}/arm-${SINGLE_ARM}"
      AXIS_LAB_CURRENT_MANIFEST="${key}__arm-${SINGLE_ARM}"
      for (( run = 1; run <= REPEATS; run++ )); do
        nn="$(printf '%02d' "$run")"
        rel="${AXIS_LAB_CURRENT_LEG_DIR}/run${nn}/solo"
        track="track-lab-${key}-arm_${SINGLE_ARM}-solo-${nn}"
        log "[${key}] arm ${SINGLE_ARM} run ${nn}/${REPEATS}"
        axis_lab_run_step single-arm "$key" "$contract_id" "" solo "$run" "$rel" "$track" "${targets[@]}" \
          || failed=$((failed + 1))
      done
      axis_lab_finish_leg
      continue
    fi
    for leg in "${selected[@]}"; do
      slug="$(axis_lab_slug "$leg")"
      AXIS_LAB_CURRENT_LEG_DIR="${key}/${slug}"
      AXIS_LAB_CURRENT_MANIFEST="${key}__${slug}"
      for (( run = 1; run <= REPEATS; run++ )); do
        nn="$(printf '%02d' "$run")"
        for order in ab ba; do
          targets=("$(arm_field "${leg%%->*}" target_id)" "$(arm_field "${leg##*->}" target_id)")
          [[ "$order" == "ab" ]] || targets=("${targets[1]}" "${targets[0]}")
          rel="${AXIS_LAB_CURRENT_LEG_DIR}/run${nn}/${order}"
          track="track-lab-${key}-${slug}-${order}-${nn}"
          log "[${key}] leg ${leg} run ${nn}/${REPEATS} ${order}: ${targets[*]}"
          if ! axis_lab_run_step leg "$key" "$contract_id" "$leg" "$order" "$run" "$rel" "$track" "${targets[@]}"; then
            failed=$((failed + 1))
          fi
          axis_lab_log_step "$key" "$leg" "$run" "$order" "${OUTPUT_DIR}/${rel}"
          leg_steps=$((leg_steps + 1))
          [[ "$(jq -r '.claim_status' "${OUTPUT_DIR}/${rel}/claim-status.json" 2>/dev/null | tr -d '\r')" != "comparison_eligible" ]] \
            || eligible_steps=$((eligible_steps + 1))
        done
      done
      axis_lab_finish_leg
    done
  done

  jq -n --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson failed "$failed" \
    '{ended_at: $at, failed_steps: $failed}' > "${OUTPUT_DIR}/campaign-end.json"
  axis_lab_write_manifest "campaign__end"
  axis_lab_wait_ack "campaign__end" \
    || log "WARNING: campaign-end.json was not acknowledged by copy-off; it stays in ${OUTPUT_DIR}"
  log "campaign ended: ${OUTPUT_DIR} (${failed} failed step(s))"
  log "Hardware profile ${HARDWARE_PROFILE}, topology ${topology}: exploratory campaign, not a published claim."
  [[ "$leg_steps" -eq 0 ]] \
    || log "${eligible_steps} of ${leg_steps} leg step(s) are comparison_eligible; comparative math is valid only for those, within this profile."
  [[ "$failed" -eq 0 ]] || exit 1
  exit 0
}
