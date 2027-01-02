#!/usr/bin/env bash
# pve-thread-layout.sh — keep QEMU helper threads off the vCPU sets of the benchmark guests.
#
# Proxmox `affinity` confines the whole QEMU process, so the vhost, I/O and main-loop threads of a
# guest compete with its vCPUs and the guest sees steal under network load. This script moves
# every thread except "CPU n/KVM" to helper CPUs outside the pinned sets.
#
# It runs on the hypervisor host as root, from standard input: nothing is written or installed there.
#
#   ssh root@<host> 'bash -s -- verify'   < scripts/pve-thread-layout.sh   # read-only (default)
#   ssh root@<host> 'bash -s -- ps'       < scripts/pve-thread-layout.sh   # read-only, ps view per thread
#   ssh root@<host> 'bash -s -- apply'    < scripts/pve-thread-layout.sh   # taskset, then verify
#   ssh root@<host> 'bash -s -- cpu-time' < scripts/pve-thread-layout.sh   # CPU ticks every second, until interrupted
#
# apply can be repeated; it changes running threads only and no VM configuration. A guest that is
# stopped and started gets new threads, so apply again. Threads QEMU starts later inherit the
# affinity of the thread that starts them.
#
#   ssh root@<host> 'bash -s -- guests'   < scripts/pve-thread-layout.sh   # running guests every 10 s, until interrupted
#
#   scripts/pve-thread-layout.sh check-file <verify output> <earliest epoch> [role...]
#       Runs anywhere. Fails unless the output shows the expected layout for the roles (default: all)
#       and was taken at or after <earliest epoch>.
#
# Exit: 0 as expected, 1 the layout differs, 2 usage or refused.
set -euo pipefail
# PVE_GUEST_NAME_SUFFIX is appended to every guest name (empty by default): give the value the guests
# of the host were created with.
SFX="${PVE_GUEST_NAME_SUFFIX:-}"

# vmid | guest name | role | vCPUs | CPUs of the vCPU threads | CPUs of every other thread
# With "=" before the vCPU list, vCPU k is pinned to the k-th CPU of the list alone; apply then moves
# the vCPU threads too. The single guest of topology single-guest-loopback (guest CPUs 0-3 target,
# 4-11 database, 12-19 load driver) is selected with PVE_THREAD_LAYOUT=loopback.
[[ "${PVE_THREAD_LAYOUT:-}" != loopback ]] || PVE_THREAD_LAYOUT="${PVE_LOOPBACK_VMID:-7811}|exb-loop${SFX}|all|20|=2,3,18,19,8-11,24-27,12-15,28-31|4-6,20-22"
# PVE_THREAD_LAYOUT=three selects the guests of pve-create-loopback-guest.sh GUEST_SET=three, each role
# on the same host CPUs as in the loopback guest and pinned one to one as there.
[[ "${PVE_THREAD_LAYOUT:-}" != three ]] || PVE_THREAD_LAYOUT="7821|exb2-sut${SFX}|sut|4|=2,3,18,19|4,20
7822|exb2-db${SFX}|db|8|=8-11,24-27|5,21
7823|exb2-loadgen${SFX}|loadgen|8|=12-15,28-31|6,22"
# PVE_THREAD_LAYOUT=lan-db and lan-loadgen select the guest of GUEST_SET=lan-db on the second host and
# of GUEST_SET=lan-loadgen on the third host of topology three-host-lan-1g (48 threads, siblings n and n+24).
[[ "${PVE_THREAD_LAYOUT:-}" != lan-db ]] || PVE_THREAD_LAYOUT="7832|exb-lan-db${SFX}|db|8|=8-11,24-27|5,21"
if [[ "${PVE_THREAD_LAYOUT:-}" == lan-loadgen ]]; then
  PVE_THREAD_LAYOUT="7833|exb-lan-loadgen${SFX}|loadgen|8|=12-15,36-39|6,30"
  PVE_SAMPLER_CPUS="${PVE_SAMPLER_CPUS:-0,24}"
fi
LAYOUT="${PVE_THREAD_LAYOUT:-7801|exb-sut${SFX}|sut|4|2,3,18,19|4,20
7802|exb-db${SFX}|db|8|8-11,24-27|5,21
7803|exb-loadgen${SFX}|loadgen|8|12-15,28-31|6,22}"
RUN_DIR="${PVE_RUN_DIR:-/var/run/qemu-server}"
CPU_DIR="${PVE_CPU_DIR:-/sys/devices/system/cpu}"
# The cpu-time loop keeps itself off every CPU named above.
SAMPLER_CPUS="${PVE_SAMPLER_CPUS:-0,16}"

die() { echo "ERROR: $*" >&2; exit 2; }

# "2-3,18" -> "2,3,18"
expand() {
  local part i out=""
  local -a parts
  IFS=',' read -r -a parts <<<"$1"
  for part in "${parts[@]}"; do
    for (( i = ${part%-*}; i <= ${part#*-}; i++ )); do out+="${out:+,}$i"; done
  done
  printf '%s\n' "$out"
}

# want_cpus <kind> <thread name> <vcpu set> <helper set>: sets WANT, the CPUs the thread belongs on.
want_cpus() {
  local -a list
  WANT="$4"
  [[ "$1" == vcpu ]] || return 0
  WANT="$3"
  if [[ "$3" == "="* ]]; then
    IFS=',' read -r -a list <<<"$(expand "${3#=}")"
    WANT="${2#CPU }"; WANT="${list[${WANT%/KVM}]:-none}"
  fi
}

# PID of the guest, after checking that the process is that guest.
guest_pid() {
  local vmid="$1" name="$2" pid cmdline
  [[ -r "${RUN_DIR}/${vmid}.pid" ]] || return 1
  pid="$(tr -d '[:space:]' < "${RUN_DIR}/${vmid}.pid")"
  [[ "$pid" =~ ^[0-9]+$ && -d "/proc/${pid}/task" ]] || return 1
  cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
  [[ " $cmdline" == *" -id ${vmid} "* && " $cmdline" == *" -name ${name}"[,\ ]* ]] \
    || die "process ${pid} of VM ${vmid} is not guest '${name}'; nothing was changed"
  printf '%s\n' "$pid"
}

# Task directories of the guest: its threads, and vhost workers that run as kernel threads.
VHOST_KTHREADS=()
find_vhost_kthreads() {
  local pid="$1" dir comm
  VHOST_KTHREADS=()
  for dir in /proc/[0-9]*; do
    IFS= read -r comm 2>/dev/null < "${dir}/comm" || continue
    if [[ "$comm" == "vhost-${pid}" ]]; then VHOST_KTHREADS+=("${dir}/task/${dir##*/}"); fi
  done
}

# read_task <task dir>: sets COMM, KIND, AFFINITY; returns 1 when the thread is gone and
# ends the script when a thread that exists cannot be read, so none is left out silently.
read_task() {
  local line
  local -a status
  AFFINITY=""
  IFS= read -r COMM 2>/dev/null < "$1/comm" || return 1
  case "$COMM" in
    "CPU "*/KVM) KIND=vcpu ;;
    vhost-*)     KIND=vhost ;;
    *)           KIND=other ;;
  esac
  # mapfile, not a read loop: read seeks back after every line, the kernel then renders the file
  # again, and a thread that went from running to sleeping shifts every later line.
  mapfile -t status 2>/dev/null < "$1/status" || return 1
  for line in "${status[@]}"; do
    if [[ "$line" == Cpus_allowed_list:* ]]; then AFFINITY="${line##*[[:space:]]}"; break; fi
  done
  [[ -n "$AFFINITY" ]] && return 0
  [[ ! -d "$1" ]] || die "cannot read the affinity of thread ${1##*/} ($COMM)"
  return 1
}

verify() {
  local vmid name role vcpus vcpu_set helper_set pid dir want state bad=0
  echo "# host-thread-layout v1 at=$(date +%s) host=$(uname -n)"
  echo "# vmid role pid tid kind affinity expected state thread"
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    if ! pid="$(guest_pid "$vmid" "$name")"; then
      echo "$vmid $role - - missing - - DIFFERS -"; bad=1; continue
    fi
    find_vhost_kthreads "$pid"
    for dir in /proc/"$pid"/task/* "${VHOST_KTHREADS[@]}"; do
      read_task "$dir" || continue
      want_cpus "$KIND" "$COMM" "$vcpu_set" "$helper_set"
      want="$(expand "$WANT")"; AFFINITY="$(expand "$AFFINITY")"; state=ok
      [[ "$AFFINITY" == "$want" ]] || { state=DIFFERS; bad=1; }
      echo "$vmid $role $pid ${dir##*/} $KIND $AFFINITY $want $state $COMM"
    done
  done <<<"$LAYOUT"
  if [[ "$bad" == 0 ]]; then echo "# result ok"; else echo "# result DIFFERS"; fi
  return "$bad"
}

apply() {
  local vmid name role vcpus vcpu_set helper_set pid dir
  local -a pids=()
  # Every guest is checked before any thread is moved.
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    pid="$(guest_pid "$vmid" "$name")" || die "guest ${name} (${vmid}) is not running; nothing was changed"
    pids+=("$pid")
  done <<<"$LAYOUT"
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    pid="${pids[0]}"; pids=("${pids[@]:1}")
    find_vhost_kthreads "$pid"
    for dir in /proc/"$pid"/task/* "${VHOST_KTHREADS[@]}"; do
      read_task "$dir" || continue
      [[ "$KIND" != vcpu || "$vcpu_set" == "="* ]] || continue
      want_cpus "$KIND" "$COMM" "$vcpu_set" "$helper_set"
      [[ "$WANT" != none ]] || die "${COMM} of ${name} has no CPU in the layout"
      if [[ "$(expand "$AFFINITY")" == "$(expand "$WANT")" ]]; then continue; fi
      taskset -cp "$WANT" "${dir##*/}" >/dev/null || [[ ! -d "$dir" ]]
    done
  done <<<"$LAYOUT"
  verify
}

show_ps() {
  local vmid name rest pid f
  while IFS='|' read -r vmid name rest; do
    echo "== ${vmid} ${name}"
    pid="$(guest_pid "$vmid" "$name")" || { echo "not running"; continue; }
    ps -T -o tid,comm,psr,pcpu -p "$pid"
  done <<<"$LAYOUT"
  echo "== other running guests (record them in the host-facts file)"
  for f in "$RUN_DIR"/*.pid; do
    vmid="$(basename "$f" .pid)"
    if [[ "$vmid" =~ ^[0-9]+$ ]] && ! grep -q "^${vmid}|" <<<"$LAYOUT" && [[ -d "/proc/$(cat "$f")" ]]; then
      echo "${vmid} $(grep -E '^Cpus_allowed_list' "/proc/$(cat "$f")/status")"
    fi
  done
}

# One line per guest and second: sample <epoch us> <vmid> <role> <vhost ticks> <vhost threads>
# <other helper ticks> <vcpu ticks> <ok|DIFFERS>. Ticks are utime+stime since the thread started.
# Before them, once: "# layout <vmid> <role> <CPUs of vCPU 0,1,...>". After them, every second, for the host:
#   clock <epoch us> <cpu>:<kHz> ...    scaling_cur_freq, each value with the number of its CPU
#   host <epoch us> <ticks ...>         the "cpu" line of /proc/stat
# The order in which the shell lists cpu1, cpu10, cpu2 depends on the locale, so the number is written out.
cpu_time() {
  local vmid name role vcpus vcpu_set helper_set pid dir line now state want
  local -a fields freq_files=()
  local -A ticks pid_of
  local freq
  taskset -cp "$SAMPLER_CPUS" $$ >/dev/null
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    pid_of[$vmid]="$(guest_pid "$vmid" "$name")" || die "guest ${name} (${vmid}) is not running"
  done <<<"$LAYOUT"
  echo "# host-virtio-cpu v1 clk_tck=$(getconf CLK_TCK) host=$(uname -n)"
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    echo "# layout $vmid $role $(expand "${vcpu_set#=}")"
  done <<<"$LAYOUT"
  for dir in "$CPU_DIR"/cpu[0-9]*; do [[ ! -r "$dir/cpufreq/scaling_cur_freq" ]] || freq_files+=("$dir"); done
  while :; do
    while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
      pid="${pid_of[$vmid]}"; ticks=([vcpu]=0 [vhost]=0 [other]=0 [n]=0); state=ok
      [[ -n "${kthreads_of_pid[$pid]+x}" ]] || { find_vhost_kthreads "$pid"; kthreads_of_pid[$pid]="${VHOST_KTHREADS[*]:-}"; }
      now="${EPOCHREALTIME//[!0-9]/}"
      # shellcheck disable=SC2086
      for dir in /proc/"$pid"/task/* ${kthreads_of_pid[$pid]}; do
        read_task "$dir" || continue
        IFS= read -r line 2>/dev/null < "$dir/stat" || continue
        read -r -a fields <<<"${line##*) }"
        ticks[$KIND]=$(( ticks[$KIND] + fields[11] + fields[12] ))
        if [[ "$KIND" == vhost ]]; then ticks[n]=$(( ticks[n] + 1 )); fi
        want_cpus "$KIND" "$COMM" "$vcpu_set" "$helper_set"; want="$WANT"
        [[ "$AFFINITY" == "$want" ]] || same_cpus "$AFFINITY" "$want" || state=DIFFERS
      done
      echo "sample $now $vmid $role ${ticks[vhost]} ${ticks[n]} ${ticks[other]} ${ticks[vcpu]} $state"
    done <<<"$LAYOUT"
    line=""
    for dir in ${freq_files[@]+"${freq_files[@]}"}; do
      IFS= read -r freq 2>/dev/null < "$dir/cpufreq/scaling_cur_freq" || continue
      line+=" ${dir##*/cpu}:$freq"
    done
    [[ -z "$line" ]] || echo "clock ${EPOCHREALTIME//[!0-9]/}$line"
    read -r _ line < /proc/stat
    echo "host ${EPOCHREALTIME//[!0-9]/} $line"
    sleep 1
  done
}
# Every running guest of the host, so a trial can name what ran beside it:
# guests <epoch us> <vmid>:<name>:<CPU ticks used so far>,...   (a container is ct<id>:-:-)
# attach-host-guests.sh reads it.
guests() {
  local f vmid list pid stat
  taskset -cp "$SAMPLER_CPUS" $$ >/dev/null
  f=/sys/devices/system/cpu
  echo "# host-guests v1 host=$(uname -n) kernel=$(uname -r) clk_tck=$(getconf CLK_TCK)" \
    "driver=$(sort -u "$f"/cpu*/cpufreq/scaling_driver 2>/dev/null | paste -sd,)" \
    "governor=$(sort -u "$f"/cpu*/cpufreq/scaling_governor 2>/dev/null | paste -sd,)" \
    "epp=$(sort -u "$f"/cpu*/cpufreq/energy_performance_preference 2>/dev/null | paste -sd,)" \
    "boost=$(cat "$f/cpufreq/boost" 2>/dev/null) max_khz=$(sort -un "$f"/cpu*/cpufreq/scaling_max_freq 2>/dev/null | paste -sd,)"
  while :; do
    list=""
    for f in "$RUN_DIR"/*.pid; do
      vmid="${f##*/}"; vmid="${vmid%.pid}"
      pid="$(<"$f")"
      [[ "$vmid" =~ ^[0-9]+$ ]] && stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || continue
      read -r -a stat <<<"${stat##*) }"
      list+=",${vmid}:$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | awk 'p { sub(/,.*/, ""); print; exit } $0 == "-name" { p = 1 }'):$((stat[11] + stat[12]))"
    done
    for f in /sys/fs/cgroup/lxc/[0-9]*/; do [[ ! -d "$f" ]] || list+=",ct$(basename "$f"):-:-"; done
    echo "guests ${EPOCHREALTIME//[!0-9]/} ${list#,}"
    sleep 10
  done
}

declare -A kthreads_of_pid=() SAME=()
# Remembered, so the loop forks only for a pair it has not seen.
same_cpus() {
  [[ -n "${SAME["$1=$2"]:-}" ]] || SAME["$1=$2"]="$([[ "$(expand "$1")" == "$(expand "$2")" ]] && echo yes || echo no)"
  [[ "${SAME["$1=$2"]}" == yes ]]
}

check_file() {
  local file="$1" earliest="$2" vmid name role vcpus vcpu_set helper_set at rows bad=0
  shift 2
  [[ -r "$file" ]] || die "not readable: $file"
  at="$(sed -nE '1s/^# host-thread-layout v1 at=([0-9]+) .*/\1/p' "$file" | tr -d '\r')"
  [[ -n "$at" ]] || { echo "not an output of 'pve-thread-layout.sh verify': $file"; return 1; }
  if (( at < earliest )); then
    echo "taken at $(date -u -d "@$at" +%FT%TZ), before a guest started ($(date -u -d "@$earliest" +%FT%TZ)): run apply and verify again"
    bad=1
  fi
  while IFS='|' read -r vmid name role vcpus vcpu_set helper_set; do
    [[ $# -eq 0 || " $* " == *" $role "* ]] || continue
    rows="$(tr -d '\r' < "$file" | awk -v id="$vmid" -v n="$vcpus" -v one="$([[ "$vcpu_set" == "="* ]] && echo 1)" -v v="$(expand "${vcpu_set#=}")" -v h="$(expand "$helper_set")" '
      BEGIN { split(v, cpu, ",") }
      $1 != id { next }
      { count[$5]++; want = ($5 == "vcpu") ? v : h
        if ($5 == "vcpu" && one) { k = $10; sub(/\/KVM$/, "", k); want = cpu[k + 1] }
        if ($6 != want) printf "%s %s thread %s (%s) is on CPUs %s, expected %s\n", id, $2, $4, $5, $6, want }
      END {
        if (count["vcpu"] != n) printf "%s: %d vCPU threads listed, expected %d\n", id, count["vcpu"], n
        if (!count["vhost"]) printf "%s: no vhost thread listed\n", id
        if (!count["other"]) printf "%s: no other QEMU thread listed\n", id
      }')"
    if [[ -n "$rows" ]]; then echo "$rows"; bad=1; fi
  done <<<"$LAYOUT"
  return "$bad"
}

main() {
  case "${1:-verify}" in
    verify)     verify ;;
    apply)      apply ;;
    ps)         show_ps ;;
    cpu-time)   cpu_time ;;
    guests)     guests ;;
    check-file) [[ $# -ge 3 && "$3" =~ ^[0-9]+$ ]] || die "check-file needs <file> <earliest epoch>"; shift; check_file "$@" ;;
    *)          die "unknown command '$1' (verify, ps, apply, cpu-time, guests, check-file)" ;;
  esac
}
main "$@"
