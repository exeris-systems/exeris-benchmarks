#!/usr/bin/env bash
# capture-env.sh — Capture benchmark execution environment to stdout as JSON.
# Usage:
#   ./scripts/capture-env.sh > results/raw/$(date +%Y%m%d-%H%M%S)-env.json
#   ./scripts/capture-env.sh --profile perf-box-amd64 > results/raw/env.json
#   ./scripts/capture-env.sh --profile lab-pve-vm-amd64 --topology single-host-vm-bridge \
#       --role sut --host-facts /path/to/host-facts.json --tool wrk > env-sut.json
#
# The capture describes the host it runs on. In a multi-host topology run it once
# on every role host; each run writes one env.json for that host.
#
# Options (each falls back to the environment variable, then to the default):
#   --profile <id>       hardware profile id from docs/hardware-profiles.md   [dev-laptop]
#   --tool <name>        benchmark tool the run uses        BENCH_TOOL        [jmh]
#   --topology <id>      topology id (docs/hardware-profiles.md -> Topology ids)
#                                                           BENCH_TOPOLOGY    [not recorded]
#   --role <role>        role of this host: sut | db | loadgen
#                                                           BENCH_HOST_ROLE   [not recorded]
#   --host-facts <file>  operator-supplied JSON object with the hypervisor-host facts a
#                        guest cannot read (pinned CPU set, host kernel, governor, other
#                        running guests). Must carry "recorded_at" (ISO-8601 date or
#                        date-time). Embedded unchanged under hypervisor_host_facts.facts.
#                                                           BENCH_HOST_FACTS_FILE [not recorded]
#
# On a guest (a hypervisor is detected) the output also carries `virtualization`
# (hypervisor vendor, guest vCPU count, guest memory, steal time) when a
# topology, a role or host facts are given, or the profile requires a hypervisor.
#
# Exit codes: 0 on success; 64 when the options are inconsistent with the profile
# (unknown role, topology not valid for the profile, unreadable host-facts file,
# a guest profile captured outside its hypervisor). JSON goes to stdout, diagnostics
# to stderr.
set -euo pipefail

PROFILE="dev-laptop"
BENCH_TOOL="${BENCH_TOOL:-jmh}"
TOPOLOGY="${BENCH_TOPOLOGY:-}"
HOST_ROLE="${BENCH_HOST_ROLE:-}"
HOST_FACTS_FILE="${BENCH_HOST_FACTS_FILE:-}"

# Parse arguments
_args=("$@")
_i=0
while [[ $_i -lt ${#_args[@]} ]]; do
  case "${_args[$_i]}" in
    --profile)
      (( _i++ )) || true
      PROFILE="${_args[$_i]:-dev-laptop}"
      ;;
    --tool)
      (( _i++ )) || true
      BENCH_TOOL="${_args[$_i]:-jmh}"
      ;;
    --topology)
      (( _i++ )) || true
      TOPOLOGY="${_args[$_i]:-}"
      ;;
    --role)
      (( _i++ )) || true
      HOST_ROLE="${_args[$_i]:-}"
      ;;
    --host-facts)
      (( _i++ )) || true
      HOST_FACTS_FILE="${_args[$_i]:-}"
      ;;
  esac
  (( _i++ )) || true
done

config_error() {
  echo "ERROR: capture-env.sh: $*" >&2
  exit 64
}

HARDWARE_PROFILE_POLICY_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tools/bench/lib/hardware-profile-policy.sh"
[[ -f "$HARDWARE_PROFILE_POLICY_LIB" ]] \
  || config_error "hardware profile policy library not found: $HARDWARE_PROFILE_POLICY_LIB"
# shellcheck source=/dev/null
source "$HARDWARE_PROFILE_POLICY_LIB"

assert_topology_allowed_for_profile "$PROFILE" "$TOPOLOGY" || exit 64

case "$HOST_ROLE" in
  ""|sut|db|loadgen) ;;
  *) config_error "--role must be one of sut, db, loadgen (got: $HOST_ROLE)" ;;
esac

# Operator-supplied hypervisor-host facts: parsed here so a bad file fails before
# the sampling below, embedded unchanged at the end.
HOST_FACTS_JSON="null"
if [[ -n "$HOST_FACTS_FILE" ]]; then
  [[ -r "$HOST_FACTS_FILE" ]] || config_error "--host-facts file not readable: $HOST_FACTS_FILE"
  jq -e 'type == "object"' "$HOST_FACTS_FILE" >/dev/null 2>&1 \
    || config_error "--host-facts file is not a JSON object: $HOST_FACTS_FILE"
  jq -e '(.recorded_at | type == "string") and (.recorded_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?(Z|[+-][0-9]{2}:[0-9]{2}))?$"))' \
    "$HOST_FACTS_FILE" >/dev/null 2>&1 \
    || config_error "--host-facts file needs \"recorded_at\" as an ISO-8601 date or date-time: $HOST_FACTS_FILE"
  if command -v sha256sum >/dev/null 2>&1; then
    _host_facts_sha256="$(sha256sum "$HOST_FACTS_FILE" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    _host_facts_sha256="$(shasum -a 256 "$HOST_FACTS_FILE" | awk '{print $1}')"
  else
    _host_facts_sha256="unavailable"
  fi
  HOST_FACTS_JSON="$(jq -c \
    --arg file_name "$(basename "$HOST_FACTS_FILE")" \
    --arg file_sha256 "$_host_facts_sha256" \
    '{
      source: "operator-supplied",
      recorded_at: .recorded_at,
      file_name: $file_name,
      file_sha256: $file_sha256,
      facts: .
    }' "$HOST_FACTS_FILE")"
elif hardware_profile_requires_host_facts "$PROFILE"; then
  config_error "hardware profile '$PROFILE' requires --host-facts <file> (or BENCH_HOST_FACTS_FILE): the pinned CPU set, host kernel, governor and other running guests cannot be read from inside a guest"
fi

MALLOC_ARENA_MAX_VAL="${MALLOC_ARENA_MAX:-not_set}"

normalize_integer_json() {
  local value="${1:-}"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$value"
  else
    printf '0\n'
  fi
}

normalize_number_json() {
  local value="${1:-}"
  if [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf '%s\n' "$value"
  else
    printf '0\n'
  fi
}

capture_tool_version() {
  local tool_name="${1:-}"
  shift || true

  if [[ -z "$tool_name" ]] || ! command -v "$tool_name" >/dev/null 2>&1; then
    printf 'not_installed\n'
    return 0
  fi

  local raw_output=""
  local first_non_empty_line=""

  raw_output="$("$tool_name" "$@" 2>&1 || true)"
  first_non_empty_line="$(printf '%s\n' "$raw_output" | awk 'NF { print; exit }')"

  if [[ -n "$first_non_empty_line" ]]; then
    printf '%s\n' "$first_non_empty_line"
  else
    printf 'not_installed\n'
  fi
}

extract_java_major() {
  local java_output="${1:-}"
  local first_line version_value

  first_line="$(printf '%s\n' "$java_output" | head -1)"
  version_value=""

  if [[ "$first_line" =~ version[[:space:]]+\"([^\"]+)\" ]]; then
    version_value="${BASH_REMATCH[1]}"
  elif [[ "$first_line" =~ ^openjdk[[:space:]]+([0-9][^[:space:]]*) ]]; then
    version_value="${BASH_REMATCH[1]}"
  elif [[ "$first_line" =~ ^java[[:space:]]+([0-9][^[:space:]]*) ]]; then
    version_value="${BASH_REMATCH[1]}"
  fi

  version_value="${version_value%%-*}"
  version_value="${version_value%%+*}"

  if [[ "$version_value" =~ ^1[.]([0-9]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$version_value" =~ ^([0-9]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '0\n'
  fi
}

detect_jdk_vendor() {
  local vendor_raw=""
  local vendor_norm=""

  # A role host without a JDK (database, load generator) still yields a capture.
  if ! command -v java >/dev/null 2>&1; then
    printf '%s\n' "unknown|unknown"
    return 0
  fi

  vendor_raw=$(java -XshowSettings:properties -version 2>&1 | awk -F'= ' '/^[[:space:]]*java.vendor[[:space:]]*=/ {print $2; exit}')
  if [[ -z "$vendor_raw" ]]; then
    vendor_raw=$(java -version 2>&1 | head -1)
  fi

  vendor_norm=$(echo "$vendor_raw" | tr '[:upper:]' '[:lower:]')
  case "$vendor_norm" in
    *oracle*) printf '%s\n' "oracle|$vendor_raw" ;;
    *eclipse*adoptium*|*temurin*) printf '%s\n' "temurin|$vendor_raw" ;;
    *graalvm*|*graal\ vm*|*graal*) printf '%s\n' "graalvm|$vendor_raw" ;;
    *openjdk*) printf '%s\n' "openjdk|$vendor_raw" ;;
    *) printf '%s\n' "unknown|$vendor_raw" ;;
  esac
}

ISO_NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# CPU
CPU_MODEL="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs || sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'unknown')"
PHYSICAL_CORES="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || sysctl -n hw.physicalcpu 2>/dev/null || echo 0)"
LOGICAL_THREADS="$(nproc 2>/dev/null || sysctl -n hw.logicalcpu 2>/dev/null || echo 0)"
ARCH="$(uname -m)"
CPU_GOVERNOR="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo 'unknown')"
# Turbo/boost + isolcpus: readable only on bare metal (a hypervisor hides them),
# so they stay unknown/empty on cloud VMs and are populated for perf-box-amd64.
# The `perf-box-amd64` profile pins boost off for latency baselines — recording
# it makes a boost-on vs boost-off mislabel impossible to hide.
CPU_TURBO_BOOST="unknown"
if [[ -r /sys/devices/system/cpu/cpufreq/boost ]]; then
  [[ "$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)" == "1" ]] && CPU_TURBO_BOOST="true" || CPU_TURBO_BOOST="false"
elif [[ -r /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
  [[ "$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null)" == "0" ]] && CPU_TURBO_BOOST="true" || CPU_TURBO_BOOST="false"
elif [[ -r /sys/devices/system/cpu/cpu0/cpufreq/base_frequency ]]; then
  # amd-pstate active mode: boost on iff scaling_max_freq exceeds base_frequency.
  _bf="$(cat /sys/devices/system/cpu/cpu0/cpufreq/base_frequency 2>/dev/null)"
  _sm="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null)"
  if [[ -n "$_bf" && -n "$_sm" ]]; then [[ "$_sm" -gt "$_bf" ]] && CPU_TURBO_BOOST="true" || CPU_TURBO_BOOST="false"; fi
fi
CPU_ISOLATED="$(cat /sys/devices/system/cpu/isolated 2>/dev/null || echo '')"

# Memory
MEM_GB="$(LC_ALL=C awk '/MemTotal/{printf "%.1f", $2/1024/1024}' /proc/meminfo 2>/dev/null || \
  python3 -c "import subprocess; r=subprocess.run(['sysctl','-n','hw.memsize'],capture_output=True,text=True); print(round(int(r.stdout)/(1024**3),1))" 2>/dev/null || \
  echo 0)"

# OS / kernel
OS_NAME="$(uname -s)"
OS_VERSION="$(uname -r)"
KERNEL_RELEASE="$(uname -r)"

# OS CPU scheduler (advisory). The CFS→EEVDF switch alone can move worst-case
# throughput materially (kernel default flipped to EEVDF in 6.6), so this is a
# first-class fairness axis, not hygiene. Detection is best-effort:
#   1) /sys/kernel/debug/sched/features — authoritative when debugfs is readable.
#      EEVDF exposes PLACE_LAG / RUN_TO_PARITY; CFS exposed GENTLE_FAIR_SLEEPERS.
#   2) Fallback: kernel version (>= 6.6 ⇒ eevdf default, otherwise cfs).
# Reports "unknown" rather than guessing when neither signal is conclusive.
detect_os_scheduler() {
  local feats=""
  if [[ -r /sys/kernel/debug/sched/features ]]; then
    feats="$(cat /sys/kernel/debug/sched/features 2>/dev/null || true)"
  fi
  if [[ -n "$feats" ]]; then
    case "$feats" in
      *BORE*)                                       printf 'bore\n'; return 0 ;;
      *PLACE_LAG*|*RUN_TO_PARITY*|*PLACE_DEADLINE_INITIAL*) printf 'eevdf\n'; return 0 ;;
      *GENTLE_FAIR_SLEEPERS*|*START_DEBIT*|*LAST_BUDDY*)    printf 'cfs\n';   return 0 ;;
      *) ;;  # inconclusive feature set — fall through to the version-based fallback below
    esac
  fi
  # Version fallback (Linux only).
  if [[ "$(uname -s)" == "Linux" ]]; then
    local rel maj min
    rel="$(uname -r)"
    maj="${rel%%.*}"
    min="${rel#*.}"; min="${min%%.*}"
    if [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]]; then
      if (( maj > 6 || (maj == 6 && min >= 6) )); then
        printf 'eevdf\n'; return 0
      else
        printf 'cfs\n'; return 0
      fi
    fi
  fi
  printf 'unknown\n'
}
OS_SCHEDULER="$(detect_os_scheduler)"

# JDK
JAVA_VERSION_OUTPUT=""
if command -v java >/dev/null 2>&1; then
  JAVA_VERSION_OUTPUT="$(java -version 2>&1 || true)"
fi
JAVA_VERSION_STR="$(printf '%s\n' "$JAVA_VERSION_OUTPUT" | head -1)"
if [[ -z "$JAVA_VERSION_STR" ]]; then
  JAVA_VERSION_STR='unknown'
fi
JAVA_MAJOR="$(extract_java_major "$JAVA_VERSION_OUTPUT")"
JDK_VENDOR_INFO="$(detect_jdk_vendor)"
JAVA_VENDOR="${JDK_VENDOR_INFO%%|*}"
JAVA_VENDOR_RAW="${JDK_VENDOR_INFO#*|}"
if [[ -z "$JAVA_VENDOR_RAW" ]]; then
  JAVA_VENDOR_RAW='unknown'
fi

# JMH version (from micro/jmh if present)
JMH_VERSION="$(grep -m1 '<jmh.version>' "$(dirname "$0")/../micro/jmh/pom.xml" 2>/dev/null | grep -oP '(?<=>)[^<]+' || echo 'unknown')"

# Tool versions
WRK_VERSION="$(capture_tool_version wrk --version)"
WRK2_VERSION="$(capture_tool_version wrk2 --version)"
H2LOAD_VERSION="$(capture_tool_version h2load --version)"
K6_VERSION="$(capture_tool_version k6 version)"

# Resolve active tool version for benchmark_tool.version
case "$BENCH_TOOL" in
  wrk)    BENCH_TOOL_VERSION="$WRK_VERSION" ;;
  wrk2)   BENCH_TOOL_VERSION="$WRK2_VERSION" ;;
  h2load) BENCH_TOOL_VERSION="$H2LOAD_VERSION" ;;
  k6)     BENCH_TOOL_VERSION="$K6_VERSION" ;;
  jmh)    BENCH_TOOL_VERSION="$JMH_VERSION" ;;
  *)      BENCH_TOOL_VERSION="unknown" ;;
esac

# JVM flags: collect from benchmark env vars used in this repo.
_jvm_flags_parts=()
for _jvmvar in BENCHMARK_JVM_ARGS JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS; do
  if [[ -n "${!_jvmvar:-}" ]]; then
    _jvm_flags_parts+=("${!_jvmvar}")
  fi
done
JVM_FLAGS_COLLECTED="$(IFS=' '; printf '%s' "${_jvm_flags_parts[*]}")"

# cgroup / CPU limit context (best-effort, Linux only).
CGROUP_VERSION="unknown"
CGROUP_CPU_QUOTA="unknown"
CGROUP_CPU_PERIOD="unknown"
CGROUP_CPUSET="unknown"
CGROUP_MEM_LIMIT="unknown"
if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then
  CGROUP_VERSION="v2"
  if [[ -f /sys/fs/cgroup/cpu.max ]]; then
    read -r _cg_quota _cg_period < /sys/fs/cgroup/cpu.max 2>/dev/null || true
    CGROUP_CPU_QUOTA="${_cg_quota:-unknown}"
    CGROUP_CPU_PERIOD="${_cg_period:-unknown}"
  fi
  CGROUP_CPUSET="$(cat /sys/fs/cgroup/cpuset.cpus.effective 2>/dev/null || echo 'unknown')"
  CGROUP_MEM_LIMIT="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo 'unknown')"
elif [[ -d /sys/fs/cgroup/cpu ]]; then
  CGROUP_VERSION="v1"
  CGROUP_CPU_QUOTA="$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us 2>/dev/null || echo 'unknown')"
  CGROUP_CPU_PERIOD="$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us 2>/dev/null || echo 'unknown')"
  CGROUP_CPUSET="$(cat /sys/fs/cgroup/cpuset/cpuset.cpus 2>/dev/null || echo 'unknown')"
  CGROUP_MEM_LIMIT="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo 'unknown')"
fi

# cgroups v2 memory (container-aware RSS/WSS for Kubernetes eviction tracking)
CGROUP_V2_AVAILABLE=false
CGROUP_MEM_CURRENT_BYTES=0
CGROUP_MEM_WSS_BYTES=0
if [[ -f /sys/fs/cgroup/memory.current ]]; then
  CGROUP_V2_AVAILABLE=true
  CGROUP_MEM_CURRENT_BYTES="$(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo '0')"
  # WSS = inactive_file + active_file from cgroups v2 memory.stat
  CGROUP_MEM_WSS_BYTES="$(awk \
    '/^inactive_file/{inactive=$2} /^active_file/{active=$2} END{print active+0+inactive+0}' \
    /sys/fs/cgroup/memory.stat 2>/dev/null || echo '0')"
fi

# Virtualization (guest-side facts). A guest can name its hypervisor and count its
# own vCPUs and memory; it cannot see the host CPUs it is pinned to, the host
# kernel or the host governor — those arrive through --host-facts.
# Prints "<vendor>|<source>"; vendor is "none" when no hypervisor is detected.
detect_hypervisor() {
  local vendor=""
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    vendor="$(systemd-detect-virt --vm 2>/dev/null || true)"
    if [[ -n "$vendor" && "$vendor" != "none" ]]; then
      printf '%s|systemd-detect-virt\n' "$vendor"
      return 0
    fi
  fi
  if command -v lscpu >/dev/null 2>&1; then
    vendor="$( (LC_ALL=C lscpu 2>/dev/null || true) \
      | awk -F: '/^Hypervisor vendor/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print tolower($2) }' \
      | head -1 || true)"
    if [[ -n "$vendor" ]]; then
      printf '%s|lscpu\n' "$vendor"
      return 0
    fi
  fi
  if grep -qE '^flags[[:space:]]*:.*[[:space:]]hypervisor([[:space:]]|$)' /proc/cpuinfo 2>/dev/null; then
    printf 'unknown|cpuinfo-hypervisor-flag\n'
    return 0
  fi
  printf 'none|none\n'
}

# Prints "<steal ticks> <total ticks>" from the aggregate cpu line of /proc/stat
# (total = user+nice+system+idle+iowait+irq+softirq+steal), "0 0" when unreadable.
read_proc_stat_steal() {
  local line=""
  line="$(awk '$1 == "cpu" { total = 0; for (i = 2; i <= 9; i++) total += $i; print $9 + 0, total; exit }' /proc/stat 2>/dev/null || true)"
  if [[ "$line" =~ ^[0-9]+[[:space:]][0-9]+$ ]]; then
    printf '%s\n' "$line"
  else
    printf '0 0\n'
  fi
}

HYPERVISOR_INFO="$(detect_hypervisor)"
HYPERVISOR_VENDOR="${HYPERVISOR_INFO%%|*}"
HYPERVISOR_SOURCE="${HYPERVISOR_INFO#*|}"

_required_hypervisor="$(hardware_profile_required_hypervisor "$PROFILE")"
RECORD_VIRTUALIZATION=0
if [[ "$HYPERVISOR_VENDOR" != "none" && -n "${TOPOLOGY}${HOST_ROLE}${HOST_FACTS_FILE}${_required_hypervisor}" ]]; then
  RECORD_VIRTUALIZATION=1
fi
if [[ -n "$_required_hypervisor" && "$HYPERVISOR_VENDOR" != "$_required_hypervisor" ]]; then
  config_error "hardware profile '$PROFILE' describes ${_required_hypervisor} guests, but this host reports hypervisor '$HYPERVISOR_VENDOR'; capture on the role guest itself or use the profile of this host"
fi

read -r _steal_ticks_start _total_ticks_start <<<"$(read_proc_stat_steal)"
_steal_window_start="$(date +%s.%N)"

# CPU Steal Time sample (advisory — hypervisor/cloud environments only)
CPU_STEAL_PCT_SAMPLE=0
if command -v vmstat >/dev/null 2>&1; then
  CPU_STEAL_PCT_SAMPLE="$(vmstat 1 3 2>/dev/null \
    | awk 'NR>2{sum+=$17; count++} END{if(count>0) printf "%.2f", sum/count; else print 0}')"
elif [[ "$RECORD_VIRTUALIZATION" == "1" ]]; then
  sleep 2
fi

# Guest block: steal over the window spanned by the sample above, and since boot.
VIRTUALIZATION_JSON="null"
if [[ "$RECORD_VIRTUALIZATION" == "1" ]]; then
  read -r _steal_ticks_end _total_ticks_end <<<"$(read_proc_stat_steal)"
  _steal_window_end="$(date +%s.%N)"
  VIRTUALIZATION_JSON="$(jq -nc \
    --arg hypervisor_vendor "$HYPERVISOR_VENDOR" \
    --arg detection_source "$HYPERVISOR_SOURCE" \
    --argjson guest_vcpus "$(normalize_integer_json "$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 0)")" \
    --argjson guest_memory_kb "$(normalize_integer_json "$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)")" \
    --argjson steal_start "$_steal_ticks_start" \
    --argjson total_start "$_total_ticks_start" \
    --argjson steal_end "$_steal_ticks_end" \
    --argjson total_end "$_total_ticks_end" \
    --argjson window_start "$(normalize_number_json "$_steal_window_start")" \
    --argjson window_end "$(normalize_number_json "$_steal_window_end")" \
    'def pct(part; whole): if whole > 0 then ((part / whole * 10000) | round / 100) else 0 end;
     {
       hypervisor_vendor: $hypervisor_vendor,
       detection_source: $detection_source,
       guest_vcpus: $guest_vcpus,
       guest_memory_kb: $guest_memory_kb,
       steal: {
         window_seconds: ((($window_end - $window_start) * 100) | round / 100),
         window_steal_pct: pct($steal_end - $steal_start; $total_end - $total_start),
         since_boot_steal_pct: pct($steal_end; $total_end),
         since_boot_steal_ticks: $steal_end,
         since_boot_total_ticks: $total_end
       }
     }')"
fi

HOST_NAME=""
if [[ -n "$HOST_ROLE" ]]; then
  HOST_NAME="$(uname -n 2>/dev/null || echo 'unknown')"
fi

jq -n \
  --arg schema_version "1" \
  --arg captured_at "$ISO_NOW" \
  --arg hardware_profile "$PROFILE" \
  --arg cpu_model "$CPU_MODEL" \
  --argjson physical_cores "$(normalize_integer_json "$PHYSICAL_CORES")" \
  --argjson logical_threads "$(normalize_integer_json "$LOGICAL_THREADS")" \
  --arg arch "$ARCH" \
  --arg cpu_governor "$CPU_GOVERNOR" \
  --arg cpu_turbo_boost "$CPU_TURBO_BOOST" \
  --arg cpu_isolated "$CPU_ISOLATED" \
  --argjson memory_gb "$(normalize_number_json "$MEM_GB")" \
  --arg os_name "$OS_NAME" \
  --arg os_version "$OS_VERSION" \
  --arg kernel "$KERNEL_RELEASE" \
  --arg os_scheduler "$OS_SCHEDULER" \
  --arg jdk_vendor "$JAVA_VENDOR" \
  --arg jdk_vendor_raw "$JAVA_VENDOR_RAW" \
  --arg jdk_version "$JAVA_VERSION_STR" \
  --argjson jdk_major "$(normalize_integer_json "$JAVA_MAJOR")" \
  --arg jmh_version "$JMH_VERSION" \
  --arg bench_tool "$BENCH_TOOL" \
  --arg bench_tool_version "$BENCH_TOOL_VERSION" \
  --arg wrk_version "$WRK_VERSION" \
  --arg wrk2_version "$WRK2_VERSION" \
  --arg h2load_version "$H2LOAD_VERSION" \
  --arg k6_version "$K6_VERSION" \
  --arg jvm_flags_raw "$JVM_FLAGS_COLLECTED" \
  --arg malloc_arena_max "$MALLOC_ARENA_MAX_VAL" \
  --arg cgroup_version "$CGROUP_VERSION" \
  --arg cgroup_cpu_quota "$CGROUP_CPU_QUOTA" \
  --arg cgroup_cpu_period "$CGROUP_CPU_PERIOD" \
  --arg cgroup_cpuset "$CGROUP_CPUSET" \
  --arg cgroup_mem_limit "$CGROUP_MEM_LIMIT" \
  --argjson cgroup_v2_available "$CGROUP_V2_AVAILABLE" \
  --argjson cgroup_memory_current_bytes "$(normalize_integer_json "$CGROUP_MEM_CURRENT_BYTES")" \
  --argjson cgroup_memory_wss_bytes "$(normalize_integer_json "$CGROUP_MEM_WSS_BYTES")" \
  --argjson cpu_steal_pct_sample "$(normalize_number_json "$CPU_STEAL_PCT_SAMPLE")" \
  --arg topology "$TOPOLOGY" \
  --arg host_role "$HOST_ROLE" \
  --arg host_name "$HOST_NAME" \
  --argjson virtualization "$VIRTUALIZATION_JSON" \
  --argjson hypervisor_host_facts "$HOST_FACTS_JSON" \
  '{
    schema_version: $schema_version,
    captured_at: $captured_at,
    hardware_profile: $hardware_profile
  }
  + (if $topology != "" then { topology: $topology } else {} end)
  + (if $host_role != "" then { host_role: $host_role, host_name: $host_name } else {} end)
  + (if $virtualization != null then { virtualization: $virtualization } else {} end)
  + (if $hypervisor_host_facts != null then { hypervisor_host_facts: $hypervisor_host_facts } else {} end)
  + {
    cpu: ({
      model: $cpu_model,
      physical_cores: $physical_cores,
      logical_threads: $logical_threads,
      architecture: $arch,
      cpu_governor: $cpu_governor
    }
    + (if $cpu_turbo_boost != "unknown" then { turbo_boost: ($cpu_turbo_boost == "true") } else {} end)
    + (if $cpu_isolated != "" then { isolated_cpus: $cpu_isolated } else {} end)),
    memory_gb: $memory_gb,
    os: { name: $os_name, version: $os_version },
    kernel: $kernel,
    os_scheduler: $os_scheduler,
    jdk: {
      vendor: $jdk_vendor,
      vendor_raw: $jdk_vendor_raw,
      version: $jdk_version,
      major_version: $jdk_major
    },
    jvm_flags: ($jvm_flags_raw | split(" ") | map(select(length > 0))),
    malloc_arena_max: $malloc_arena_max,
    cgroup: {
      version: $cgroup_version,
      cpu_quota_us: $cgroup_cpu_quota,
      cpu_period_us: $cgroup_cpu_period,
      cpuset: $cgroup_cpuset,
      memory_limit: $cgroup_mem_limit
    },
    cgroup_v2_available: $cgroup_v2_available,
    cgroup_memory_current_bytes: $cgroup_memory_current_bytes,
    cgroup_memory_wss_bytes: $cgroup_memory_wss_bytes,
    cpu_steal_pct_sample: $cpu_steal_pct_sample,
    cpu_steal_advisory: true,
    benchmark_tool: { name: $bench_tool, version: $bench_tool_version },
    toolchain: {
      wrk: $wrk_version,
      wrk2: $wrk2_version,
      h2load: $h2load_version,
      k6: $k6_version,
      jmh: $jmh_version
    }
  }'
