#!/usr/bin/env bash
# role-hosts.sh — place the three benchmark roles on separate hosts.
#
# Source this file; it defines functions and variables only. Nothing here runs
# until a caller invokes bench_roles_configure, and with no role parameter set
# that call leaves every role on the local host and opens no connection.
#
# Roles:   sut      the benchmark target
#          db       PostgreSQL
#          loadgen  the load driver
#
# BENCH_ORCHESTRATOR_ROLE names the role host the runner is started on:
#   sut      the default, and the only value for a run with a local role.
#   loadgen  needs all three role hosts. The runner reaches the SUT host over SSH
#            (tools/bench/sut-agent.sh) before and after the measurement window.
#            During the window only the target and a sampler that writes a local
#            file run there, and the runner waits for the load driver. The control
#            connections are opened before warm-up, are held without keepalive
#            messages, and serve every later command.
#
# Role parameters (each defaults to the local host):
#   BENCH_SUT_HOST      address or name of the SUT host, as the load generator
#                       reaches it. With BENCH_ORCHESTRATOR_ROLE=loadgen it is
#                       [user@]host, an SSH destination.
#   BENCH_DB_HOST       [user@]host of the database host (SSH destination)
#   BENCH_LOADGEN_HOST  [user@]host of the load-generator host (SSH destination
#                       unless the runner is started there)
#
# One place for the addresses: BENCH_ROLES_FILE names a KEY=VALUE file that may
# set the three parameters and the keys below. Values already present in the
# environment (or given on the runner's command line) win over the file.
#   BENCH_ORCHESTRATOR_ROLE   sut or loadgen, see above                  [sut]
#   BENCH_SUT_REPO_DIR, BENCH_DB_REPO_DIR, BENCH_LOADGEN_REPO_DIR
#                       path of the repository checkout on that host
#                       [same absolute path as on the runner's host]
#   BENCH_ROLE_SSH_OPTS extra ssh options, space separated (e.g. "-F /path/config")
#   BENCH_DB_RUNTIME    how PostgreSQL runs on the database host: compose (the
#                       repository's compose file) or native (the distribution
#                       package, prepared by runtime/db/native/provision.sh) [compose]
#
# The preflight refuses role checkouts on different commits. A load-generator
# wrk.lua that differs from the SUT copy is refused too. Modified tracked files
# are refused for the real lab contracts and comparison-eligible runs, and are
# otherwise reported and tagged on the result.
#
# A host value is resolved once, on the runner's host, to the LAN address every URL
# uses: `ssh -G <host>` gives the configured HostName (so an SSH alias works),
# then the resolver gives its IPv4 address. Requests and queries go straight to
# that address; SSH carries control commands and the driver's stdout only, and
# every connection is opened with ClearAllForwardings=yes.
#
# Gate thresholds:
#   BENCH_GATE_GUEST_STEAL_MAX_PCT   steal share of CPU time per host over the
#                                    measurement window                    [0.5]
#   BENCH_GATE_CLOCKS_MAX_SKEW_MS    worst-case clock difference between any
#                                    two role hosts                        [50]
#   BENCH_GATE_LINK_SHARE_MAX_PCT    share of the link rate that the busiest
#                                    host and direction may carry, gate
#                                    link_share (three-host-lan-1g only)   [60]
#   BENCH_LINK_RATE_MBIT             link rate the share is taken of     [1000]
# A kernel-axis leg step judged against a steal or skew limit above the default
# is not comparison_eligible.

if [[ -n "${_BENCH_ROLE_HOSTS_SH_LOADED:-}" ]]; then
  return 0
fi
_BENCH_ROLE_HOSTS_SH_LOADED=1

BENCH_ROLE_MODE=0
BENCH_ROLE_DB_REMOTE=0
# 1 when the load driver runs on another host than the target, wherever the runner is.
BENCH_ROLE_LOADGEN_REMOTE=0
# 1 when the runner is on the load-generator host.
BENCH_ROLE_SUT_REMOTE=0
BENCH_ROLE_SUT_ADDR="localhost"
BENCH_ROLE_DB_ADDR="localhost"
# SSH destination of a role; empty = the runner's own host.
BENCH_ROLE_SUT_DEST=""
BENCH_ROLE_DB_DEST=""
BENCH_ROLE_LOADGEN_DEST=""
BENCH_ROLE_SUT_REPO=""
BENCH_ROLE_DB_REPO=""
BENCH_ROLE_LOADGEN_REPO=""
BENCH_ROLE_SSH_CONTROL_DIR=""
BENCH_ROLE_SSH_ARGS=()
BENCH_ROLE_SSH_RUN=()
BENCH_ROLE_SUT_ENV=()
BENCH_ROLE_GATES_OVERALL=""
BENCH_ROLE_COMMITS_EQUAL=""
BENCH_ROLE_DB_CONTAINER="exeris-benchmark-db"
BENCH_ROLE_DB_UNIT="postgresql@16-main"
BENCH_ROLE_DB_NATIVE_CONF="runtime/db/native/entity-read-by-id.conf"

declare -A BENCH_ROLE_COMMIT=()
declare -A BENCH_ROLE_HOSTNAME=()
declare -A BENCH_ROLE_DIRTY=()
declare -A BENCH_ROLE_BOOT_ID=()
declare -A BENCH_ROLE_REMOTE_TMP=()
declare -A BENCH_ROLE_STEAL_SNAP=()
declare -A BENCH_ROLE_NET_SNAP=()
declare -A BENCH_ROLE_CPU_SNAP=()
declare -A BENCH_ROLE_MASTER_SNAP=()
declare -A BENCH_ROLE_CLOCK=()
declare -A BENCH_ROLE_ORCH_SNAP=()
declare -A BENCH_ROLE_EVIDENCE=()

# --- small helpers ----------------------------------------------------------

bench_role_is_local() {
  local value="${1:-}"
  case "${value##*@}" in
    ""|localhost|127.0.0.1|::1) return 0 ;;
    *) return 1 ;;
  esac
}

# POSIX single-quote a word for the remote shell.
_bench_role_sq() {
  local s="${1//\'/\'\\\'\'}"
  printf "'%s'" "$s"
}

# Microseconds since the epoch, without a fork where bash provides it.
_bench_role_now_us() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local t="${EPOCHREALTIME//[!0-9]/}"
    printf '%s\n' "$((10#$t))"
    return 0
  fi
  local s n
  read -r s n <<<"$(date '+%s %N')"
  printf '%s\n' "$(( s * 1000000 + 10#$n / 1000 ))"
}

_bench_role_is_ipv4() {
  [[ "${1:-}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]
}

_bench_role_user_ssh_opts() {
  BENCH_ROLE_USER_SSH_OPTS=()
  if [[ -n "${BENCH_ROLE_SSH_OPTS:-}" ]]; then
    # shellcheck disable=SC2206
    BENCH_ROLE_USER_SSH_OPTS=( ${BENCH_ROLE_SSH_OPTS} )
  fi
}

# bench_roles_load_file <file>
# KEY=VALUE lines, '#' comments. Only the documented keys are accepted; a key
# that already has a non-empty value keeps it.
bench_roles_load_file() {
  local file="$1" line key value
  if [[ ! -r "$file" ]]; then
    echo "ERROR: roles file is not readable: $file" >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ ! "$line" =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]]; then
      echo "ERROR: roles file $file: not a KEY=VALUE line: $line" >&2
      return 1
    fi
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
    case "$key" in
      BENCH_SUT_HOST|BENCH_DB_HOST|BENCH_LOADGEN_HOST|BENCH_ORCHESTRATOR_ROLE|BENCH_SUT_REPO_DIR|BENCH_DB_REPO_DIR|BENCH_LOADGEN_REPO_DIR|BENCH_ROLE_SSH_OPTS|BENCH_DB_RUNTIME)
        if [[ -z "${!key:-}" ]]; then
          printf -v "$key" '%s' "$value"
        fi
        ;;
      *)
        echo "ERROR: roles file $file: unknown key '$key' (allowed: BENCH_SUT_HOST, BENCH_DB_HOST, BENCH_LOADGEN_HOST, BENCH_ORCHESTRATOR_ROLE, BENCH_SUT_REPO_DIR, BENCH_DB_REPO_DIR, BENCH_LOADGEN_REPO_DIR, BENCH_ROLE_SSH_OPTS, BENCH_DB_RUNTIME)" >&2
        return 1
        ;;
    esac
  done < "$file"
}

# bench_role_resolve_address <[user@]host> -> IPv4 address on stdout
bench_role_resolve_address() {
  local host="${1##*@}" configured="" address=""
  _bench_role_user_ssh_opts
  if command -v ssh >/dev/null 2>&1; then
    configured="$(ssh "${BENCH_ROLE_USER_SSH_OPTS[@]}" -G "$host" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }' || true)"
  fi
  [[ -n "$configured" ]] || configured="$host"
  if _bench_role_is_ipv4 "$configured"; then
    printf '%s\n' "$configured"
    return 0
  fi
  if command -v getent >/dev/null 2>&1; then
    address="$(getent ahostsv4 "$configured" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
  fi
  if _bench_role_is_ipv4 "$address"; then
    printf '%s\n' "$address"
    return 0
  fi
  echo "ERROR: cannot resolve role host '$1' to an IPv4 address (ssh HostName: '$configured')" >&2
  return 1
}

# True when <address> is configured on an interface of this host.
bench_role_address_is_local() {
  local address="$1"
  if command -v ip >/dev/null 2>&1; then
    ip -o -4 addr show 2>/dev/null | awk '{ split($4, p, "/"); print p[1] }' | grep -Fxq "$address" && return 0
  fi
  if command -v hostname >/dev/null 2>&1; then
    hostname -I 2>/dev/null | tr ' ' '\n' | grep -Fxq "$address" && return 0
  fi
  return 1
}

# --- configuration (no connection is opened here) ---------------------------

# bench_roles_configure
# Reads BENCH_SUT_HOST / BENCH_DB_HOST / BENCH_LOADGEN_HOST (and BENCH_ROLES_FILE),
# decides the placement, and resolves the addresses. Returns 1 with a message on
# an inconsistent set. With no role parameter set it returns 0 and leaves
# BENCH_ROLE_MODE=0.
bench_roles_configure() {
  local repo_root="$1"
  local topology="${BENCH_TOPOLOGY:-}"

  if [[ -n "${BENCH_ROLES_FILE:-}" ]]; then
    bench_roles_load_file "$BENCH_ROLES_FILE" || return 1
  fi

  BENCH_SUT_HOST="${BENCH_SUT_HOST:-}"
  BENCH_DB_HOST="${BENCH_DB_HOST:-}"
  BENCH_LOADGEN_HOST="${BENCH_LOADGEN_HOST:-}"
  BENCH_DB_RUNTIME="${BENCH_DB_RUNTIME:-compose}"
  case "$BENCH_DB_RUNTIME" in
    compose|native) ;;
    *) echo "ERROR: BENCH_DB_RUNTIME must be compose or native, is '${BENCH_DB_RUNTIME}'" >&2; return 1 ;;
  esac

  BENCH_ORCHESTRATOR_ROLE="${BENCH_ORCHESTRATOR_ROLE:-sut}"
  case "$BENCH_ORCHESTRATOR_ROLE" in
    sut) ;;
    loadgen)
      if bench_role_is_local "$BENCH_SUT_HOST" || bench_role_is_local "$BENCH_DB_HOST" || bench_role_is_local "$BENCH_LOADGEN_HOST"; then
        echo "ERROR: BENCH_ORCHESTRATOR_ROLE=loadgen needs all three role hosts (BENCH_SUT_HOST, BENCH_DB_HOST, BENCH_LOADGEN_HOST)." >&2
        return 1
      fi
      BENCH_ROLE_SUT_REMOTE=1
      ;;
    *) echo "ERROR: BENCH_ORCHESTRATOR_ROLE must be sut or loadgen, is '${BENCH_ORCHESTRATOR_ROLE}'" >&2; return 1 ;;
  esac

  bench_role_is_local "$BENCH_DB_HOST" || BENCH_ROLE_DB_REMOTE=1
  bench_role_is_local "$BENCH_LOADGEN_HOST" || BENCH_ROLE_LOADGEN_REMOTE=1

  if [[ "$BENCH_ROLE_DB_REMOTE" == "0" && "$BENCH_ROLE_LOADGEN_REMOTE" == "0" ]]; then
    if ! bench_role_is_local "$BENCH_SUT_HOST"; then
      echo "ERROR: --sut-host / BENCH_SUT_HOST is the address at which a load generator on another host reaches the target." >&2
      echo "       It has no meaning while the load generator is local: set --loadgen-host too, or drop --sut-host." >&2
      return 1
    fi
    if [[ "$topology" == "single-host-vm-bridge" || "$topology" == "three-host-lan-1g" ]]; then
      echo "ERROR: topology '${topology}' puts the three roles on three hosts, but no role host is set." >&2
      echo "       Set --db-host and --loadgen-host (and --sut-host), or name them in --roles-file <file>." >&2
      return 1
    fi
    return 0
  fi

  BENCH_ROLE_MODE=1

  if [[ "$topology" == "single-box-loopback" || "$topology" == "single-guest-loopback" ]]; then
    echo "ERROR: topology '${topology}' means all roles share one OS instance, but a role host is set (db='${BENCH_DB_HOST}', loadgen='${BENCH_LOADGEN_HOST}')." >&2
    return 1
  fi

  local tool
  for tool in ssh jq git; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "ERROR: running a role on another host requires '$tool' on the runner's host" >&2
      return 1
    fi
  done

  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    if bench_role_is_local "$BENCH_SUT_HOST"; then
      echo "ERROR: --loadgen-host is set, so the load generator needs the target's LAN address: set --sut-host / BENCH_SUT_HOST." >&2
      return 1
    fi
    BENCH_ROLE_SUT_ADDR="$(bench_role_resolve_address "$BENCH_SUT_HOST")" || return 1
    BENCH_ROLE_EVIDENCE[loadgen_addr]="$(bench_role_resolve_address "$BENCH_LOADGEN_HOST")" || return 1
    if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
      if ! bench_role_address_is_local "${BENCH_ROLE_EVIDENCE[loadgen_addr]}"; then
        echo "ERROR: BENCH_ORCHESTRATOR_ROLE=loadgen, but --loadgen-host '${BENCH_LOADGEN_HOST}' resolves to ${BENCH_ROLE_EVIDENCE[loadgen_addr]}, which is not an address of this host." >&2
        echo "       Start the runner on the load-generator host." >&2
        return 1
      fi
      BENCH_ROLE_SUT_DEST="$BENCH_SUT_HOST"
      BENCH_ROLE_SUT_REPO="${BENCH_SUT_REPO_DIR:-$repo_root}"
      BENCH_ROLE_LOADGEN_REPO="$repo_root"
    else
      if ! bench_role_address_is_local "$BENCH_ROLE_SUT_ADDR"; then
        echo "ERROR: --sut-host '${BENCH_SUT_HOST}' resolves to ${BENCH_ROLE_SUT_ADDR}, which is not an address of this host." >&2
        echo "       With BENCH_ORCHESTRATOR_ROLE=sut the runner starts, pins and samples the target as local operations: start it on the SUT host." >&2
        return 1
      fi
      BENCH_ROLE_SUT_REPO="$repo_root"
      BENCH_ROLE_LOADGEN_DEST="$BENCH_LOADGEN_HOST"
      BENCH_ROLE_LOADGEN_REPO="${BENCH_LOADGEN_REPO_DIR:-$repo_root}"
    fi
  elif ! bench_role_is_local "$BENCH_SUT_HOST"; then
    echo "ERROR: --sut-host is set but the load generator is local; the request path would stay on loopback. Drop --sut-host or set --loadgen-host." >&2
    return 1
  fi

  if [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]]; then
    BENCH_ROLE_DB_ADDR="$(bench_role_resolve_address "$BENCH_DB_HOST")" || return 1
    BENCH_ROLE_DB_DEST="$BENCH_DB_HOST"
    BENCH_ROLE_DB_REPO="${BENCH_DB_REPO_DIR:-$repo_root}"
  fi

  if [[ "$topology" == "single-host-vm-bridge" || "$topology" == "three-host-lan-1g" ]]; then
    if [[ "$BENCH_ROLE_DB_REMOTE" != "1" || "$BENCH_ROLE_LOADGEN_REMOTE" != "1" ]]; then
      echo "ERROR: topology '${topology}' needs one host per role: set both --db-host and --loadgen-host." >&2
      return 1
    fi
    if [[ "$BENCH_ROLE_DB_ADDR" == "$BENCH_ROLE_SUT_ADDR" \
       || "${BENCH_ROLE_EVIDENCE[loadgen_addr]}" == "$BENCH_ROLE_SUT_ADDR" \
       || "${BENCH_ROLE_EVIDENCE[loadgen_addr]}" == "$BENCH_ROLE_DB_ADDR" ]]; then
      echo "ERROR: topology '${topology}' needs three distinct hosts (sut=${BENCH_ROLE_SUT_ADDR} db=${BENCH_ROLE_DB_ADDR} loadgen=${BENCH_ROLE_EVIDENCE[loadgen_addr]})." >&2
      return 1
    fi
    local address
    for address in "$BENCH_ROLE_SUT_ADDR" "$BENCH_ROLE_DB_ADDR" "${BENCH_ROLE_EVIDENCE[loadgen_addr]}"; do
      if [[ "$address" == 127.* ]]; then
        echo "ERROR: topology '${topology}' needs three distinct hosts, but a role resolves to the loopback address ${address}." >&2
        return 1
      fi
    done
  fi
  return 0
}

# --- SSH --------------------------------------------------------------------

bench_roles_ssh_init() {
  [[ -n "$BENCH_ROLE_SSH_CONTROL_DIR" ]] && return 0
  BENCH_ROLE_SSH_CONTROL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bench-role-ssh.XXXXXX")"
  _bench_role_user_ssh_opts
  local alive=5
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    # A held connection sends nothing while a window runs, so a dead peer is found by a
    # deadline on each command instead (see bench_roles_check_connections).
    alive=0
    BENCH_ROLE_SSH_RUN=(timeout "${BENCH_ROLE_SSH_COMMAND_TIMEOUT:-600}")
  fi
  BENCH_ROLE_SSH_ARGS=(
    -o BatchMode=yes
    -o "ConnectTimeout=${BENCH_ROLE_SSH_CONNECT_TIMEOUT:-10}"
    -o ControlMaster=auto
    -o "ControlPath=${BENCH_ROLE_SSH_CONTROL_DIR}/%C"
    -o ControlPersist=yes
    -o "ServerAliveInterval=${alive}"
    -o ServerAliveCountMax=3
    -o ClearAllForwardings=yes
    "${BENCH_ROLE_USER_SSH_OPTS[@]}"
  )
}

# bench_role_ssh <dest> <command string>   (stdin closed; an empty dest is this host)
bench_role_ssh() {
  local dest="$1"; shift
  if [[ -z "$dest" ]]; then
    bash -c "$*" </dev/null
    return
  fi
  "${BENCH_ROLE_SSH_RUN[@]}" ssh -n "${BENCH_ROLE_SSH_ARGS[@]}" "$dest" "$@"
}

# bench_role_ssh_stdin <dest> <command string>   (stdin forwarded)
bench_role_ssh_stdin() {
  local dest="$1"; shift
  if [[ -z "$dest" ]]; then
    bash -c "$*"
    return
  fi
  "${BENCH_ROLE_SSH_RUN[@]}" ssh "${BENCH_ROLE_SSH_ARGS[@]}" "$dest" "$@"
}

_bench_role_dest() {
  case "$1" in
    sut)     printf '%s\n' "$BENCH_ROLE_SUT_DEST" ;;
    db)      printf '%s\n' "$BENCH_ROLE_DB_DEST" ;;
    loadgen) printf '%s\n' "$BENCH_ROLE_LOADGEN_DEST" ;;
    *)       printf '\n' ;;
  esac
}

_bench_role_repo() {
  case "$1" in
    sut)     printf '%s\n' "$BENCH_ROLE_SUT_REPO" ;;
    db)      printf '%s\n' "$BENCH_ROLE_DB_REPO" ;;
    loadgen) printf '%s\n' "$BENCH_ROLE_LOADGEN_REPO" ;;
    *)       printf '\n' ;;
  esac
}

# Roles the runner reaches over SSH, one per line.
bench_roles_remote() {
  [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]] && printf 'sut\n'
  [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]] && printf 'db\n'
  [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" && "$BENCH_ROLE_SUT_REMOTE" != "1" ]] && printf 'loadgen\n'
  return 0
}

# Every role with a host of its own, one per line; the SUT host always.
bench_roles_all() {
  printf 'sut\n'
  [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]] && printf 'db\n'
  [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]] && printf 'loadgen\n'
  return 0
}

# The role whose host the runner is on.
bench_roles_here() { if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then echo loadgen; else echo sut; fi; }

# bench_role_in_repo <role> <command string>: run in that role's checkout.
bench_role_in_repo() {
  local role="$1" cmd="$2"
  bench_role_ssh "$(_bench_role_dest "$role")" "cd $(_bench_role_sq "$(_bench_role_repo "$role")") && ${cmd}"
}

# PID of the control master serving <dest>, empty when none.
_bench_role_master_pid() {
  ssh "${BENCH_ROLE_SSH_ARGS[@]}" -O check "$1" 2>&1 | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p' | head -1
}

# bench_role_tmp <role>: sets BENCH_ROLE_REMOTE_TMP[<role>], a directory on that host removed by cleanup.
bench_role_tmp() {
  local role="$1"
  [[ -z "${BENCH_ROLE_REMOTE_TMP[$role]:-}" ]] || return 0
  BENCH_ROLE_REMOTE_TMP[$role]="$(bench_role_ssh "$(_bench_role_dest "$role")" "mktemp -d /tmp/bench-role.XXXXXX" | tr -d '[:space:]')"
  [[ -n "${BENCH_ROLE_REMOTE_TMP[$role]}" ]] \
    || { echo "ERROR: role '$role': cannot create a temporary directory on its host" >&2; return 1; }
}

# bench_role_sut_agent <operation> <argument>...
# tools/bench/sut-agent.sh in the SUT checkout, with BENCH_ROLE_SUT_ENV (K=V words) exported.
bench_role_sut_agent() {
  local cmd="env" word
  for word in "${BENCH_ROLE_SUT_ENV[@]}" tools/bench/sut-agent.sh "$@"; do cmd+=" $(_bench_role_sq "$word")"; done
  bench_role_in_repo sut "$cmd"
}

# bench_role_pull <role> <remote dir> <local dir>: copies the directory's content.
bench_role_pull() {
  bench_role_ssh "$(_bench_role_dest "$1")" "tar -C $(_bench_role_sq "$2") -cf - ." | tar -C "$3" -xf -
}

# bench_roles_check_connections
# Every held connection answers within 30 s. One that does not is dropped, so that the next command
# opens a new one or fails quickly, and the call returns 1.
bench_roles_check_connections() {
  local role dest rc=0
  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    dest="$(_bench_role_dest "$role")"
    timeout 30 ssh -n "${BENCH_ROLE_SSH_ARGS[@]}" "$dest" true >/dev/null 2>&1 && continue
    ssh "${BENCH_ROLE_SSH_ARGS[@]}" -O exit "$dest" >/dev/null 2>&1 || true
    echo "WARNING: the control connection to role '$role' does not answer" >&2
    rc=1
  done < <(bench_roles_remote)
  return "$rc"
}

# bench_roles_connections_snapshot <label>: the pid of every control master, "<role>=<pid> ...".
bench_roles_connections_snapshot() {
  local role out=""
  while IFS= read -r role; do
    [[ -n "$role" ]] && out+="${out:+ }${role}=$(_bench_role_master_pid "$(_bench_role_dest "$role")" || true)"
  done < <(bench_roles_remote)
  BENCH_ROLE_MASTER_SNAP[$1]="$out"
}

# --- preflight --------------------------------------------------------------

# bench_roles_preflight <repo_root> <client_cpu_affinity>
# Opens the connections, reads each checkout's commit, and refuses (return 1)
# when the commits differ, a role host lacks a tool it needs, or two roles of a
# multi-host topology run on one OS instance.
bench_roles_preflight() {
  local repo_root="$1" client_affinity="${2:-}"
  local role dest repo info err_file mismatch=0 here commit
  here="$(bench_roles_here)"

  bench_roles_ssh_init

  commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
  if [[ -z "$commit" ]]; then
    echo "ERROR: cannot read the commit of the checkout at $repo_root" >&2
    return 1
  fi
  BENCH_ROLE_COMMIT[$here]="$commit"
  BENCH_ROLE_HOSTNAME[$here]="$(uname -n)"
  BENCH_ROLE_BOOT_ID[$here]="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '[:space:]')"
  BENCH_ROLE_DIRTY[$here]="$(git -C "$repo_root" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d '[:space:]')"

  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    dest="$(_bench_role_dest "$role")"
    repo="$(_bench_role_repo "$role")"
    # stdout is parsed line by line, so ssh warnings (stderr) are kept apart.
    err_file="${BENCH_ROLE_SSH_CONTROL_DIR}/preflight-${role}.err"
    if ! info="$(bench_role_in_repo "$role" "git rev-parse HEAD && uname -n && git status --porcelain --untracked-files=no | wc -l && { cat /proc/sys/kernel/random/boot_id 2>/dev/null || true; }" 2>"$err_file")"; then
      echo "ERROR: role '$role': cannot read the checkout at ${dest}:${repo}" >&2
      sed 's/^/       /' "$err_file" >&2
      return 1
    fi
    BENCH_ROLE_COMMIT[$role]="$(sed -n '1p' <<<"$info" | tr -d '[:space:]')"
    BENCH_ROLE_HOSTNAME[$role]="$(sed -n '2p' <<<"$info" | tr -d '[:space:]')"
    BENCH_ROLE_DIRTY[$role]="$(sed -n '3p' <<<"$info" | tr -d '[:space:]')"
    BENCH_ROLE_BOOT_ID[$role]="$(sed -n '4p' <<<"$info" | tr -d '[:space:]')"
    if [[ "${BENCH_ROLE_COMMIT[$role]}" != "$commit" ]]; then
      mismatch=1
    fi
  done < <(bench_roles_remote)

  if [[ "$mismatch" == "1" ]]; then
    BENCH_ROLE_COMMITS_EQUAL="fail"
    echo "ERROR: gate role_commits_equal failed: the role checkouts are on different commits; refusing to start." >&2
    printf '       %-8s %s  %s  (%s)\n' "$here" "${BENCH_ROLE_HOSTNAME[$here]}" "$commit" "$repo_root" >&2
    while IFS= read -r role; do
      [[ -n "$role" ]] || continue
      printf '       %-8s %s  %s  (%s:%s)\n' "$role" "${BENCH_ROLE_HOSTNAME[$role]}" "${BENCH_ROLE_COMMIT[$role]}" \
        "$(_bench_role_dest "$role")" "$(_bench_role_repo "$role")" >&2
    done < <(bench_roles_remote)
    echo "       Check out one commit on every role host and start again." >&2
    return 1
  fi
  BENCH_ROLE_COMMITS_EQUAL="pass"

  # Distinct addresses do not prove distinct machines; the boot id of the
  # running kernel does.
  if [[ "${BENCH_TOPOLOGY:-}" == "single-host-vm-bridge" || "${BENCH_TOPOLOGY:-}" == "three-host-lan-1g" ]]; then
    local -A seen=()
    for role in sut db loadgen; do
      info="${BENCH_ROLE_BOOT_ID[$role]:-}"
      if [[ -z "$info" ]]; then
        echo "ERROR: role '$role': boot_id is unreadable, so topology '${BENCH_TOPOLOGY}' cannot be confirmed" >&2
        return 1
      fi
      if [[ -n "${seen[$info]:-}" ]]; then
        echo "ERROR: topology '${BENCH_TOPOLOGY}' needs three distinct hosts, but roles '${seen[$info]}' and '${role}' report the same boot_id (one running OS instance)." >&2
        return 1
      fi
      seen[$info]="$role"
    done
  fi

  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    if ! bench_role_ssh "$BENCH_ROLE_LOADGEN_DEST" "command -v wrk >/dev/null 2>&1"; then
      echo "ERROR: role 'loadgen': wrk is not on PATH on ${BENCH_ROLE_LOADGEN_DEST}" >&2
      return 1
    fi
    if [[ -n "$client_affinity" ]] && ! bench_role_ssh "$BENCH_ROLE_LOADGEN_DEST" "command -v taskset >/dev/null 2>&1"; then
      echo "ERROR: role 'loadgen': --client-cpu-affinity requires taskset on ${BENCH_ROLE_LOADGEN_DEST}" >&2
      return 1
    fi
  fi

  if [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]]; then
    if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
      if ! bench_role_ssh "$BENCH_ROLE_DB_DEST" "sudo -n true && systemctl cat ${BENCH_ROLE_DB_UNIT} >/dev/null 2>&1 && test -f /etc/postgresql/16/main/conf.d/exeris-benchmark.conf"; then
        echo "ERROR: role 'db': ${BENCH_ROLE_DB_DEST} has no provisioned PostgreSQL 16, or sudo asks for a password there. Run sudo runtime/db/native/provision.sh in its checkout." >&2
        return 1
      fi
    elif ! bench_role_ssh "$BENCH_ROLE_DB_DEST" "docker compose version >/dev/null 2>&1 || command -v docker-compose >/dev/null 2>&1"; then
      echo "ERROR: role 'db': docker compose is not available on ${BENCH_ROLE_DB_DEST}" >&2
      return 1
    fi
    if ! command -v psql >/dev/null 2>&1; then
      echo "ERROR: role 'db' is on another host, so seeding and diagnostics need psql on the runner's host (package postgresql-client)" >&2
      return 1
    fi
    if command -v docker >/dev/null 2>&1 \
       && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$BENCH_ROLE_DB_CONTAINER"; then
      echo "ERROR: a local container '$BENCH_ROLE_DB_CONTAINER' is running on the runner's host; the seed and diagnostics helpers would query it instead of ${BENCH_ROLE_DB_ADDR}. Remove it first." >&2
      return 1
    fi
  fi
  return 0
}

# Roles whose checkout has modified tracked files or an unreadable count, one
# "<role>=<count>" per line.
bench_roles_modified_checkouts() {
  local role
  for role in $(bench_roles_all); do
    [[ "${BENCH_ROLE_DIRTY[$role]:-}" == "0" ]] || printf '%s=%s\n' "$role" "${BENCH_ROLE_DIRTY[$role]:-unreadable}"
  done
}

# bench_roles_check_checkouts <strict 0|1>
# Call after the preflight. Equal commits do not prove equal content: strict
# refuses (return 1) a modified checkout, otherwise it is a warning.
bench_roles_check_checkouts() {
  local strict="$1" modified
  modified="$(bench_roles_modified_checkouts | paste -sd' ' -)"
  [[ -n "$modified" ]] || return 0
  if [[ "$strict" == "1" ]]; then
    echo "ERROR: role checkouts have modified tracked files (${modified}); equal commits do not prove equal content. Refusing to start." >&2
    return 1
  fi
  echo "WARNING: role checkouts have modified tracked files (${modified}); equal commits do not prove equal content. The result is tagged role-checkout-modified." >&2
}

# bench_roles_loadgen_assert_script <repo_root> <script path relative to a checkout>
bench_roles_loadgen_assert_script() {
  local repo_root="$1" script="$2" remote_sha local_sha
  remote_sha="$(bench_role_in_repo loadgen "sha256sum $(_bench_role_sq "$script") | cut -d' ' -f1" 2>/dev/null | tr -d '[:space:]' || true)"
  local_sha="$(sha256sum "${repo_root}/${script}" | cut -d' ' -f1)"
  if [[ -z "$remote_sha" || "$remote_sha" != "$local_sha" ]]; then
    echo "ERROR: role 'loadgen': the driver script differs from the SUT checkout (${script}: loadgen=${remote_sha:-unreadable} sut=${local_sha}); refusing to start." >&2
    return 1
  fi
}

# --- database role ----------------------------------------------------------

_BENCH_ROLE_COMPOSE_PICK="if docker compose version >/dev/null 2>&1; then c='docker compose'; else c='docker-compose'; fi"

# bench_roles_db_start <compose_file> <override_file> <init_sql_file> <local_init_sql>
# Paths are relative to the checkout. The same compose file, image and init SQL
# as a single-host run; BENCH_DB_CPUSET is emptied so no cpuset is applied
# inside the guest.
bench_roles_db_start() {
  local compose_file="$1" override_file="$2" init_sql="$3" local_init_sql="$4"
  local remote_sha local_sha
  remote_sha="$(bench_role_in_repo db "sha256sum $(_bench_role_sq "$init_sql") | cut -d' ' -f1" | tr -d '[:space:]')"
  local_sha="$(sha256sum "$local_init_sql" | cut -d' ' -f1)"
  if [[ -z "$remote_sha" || "$remote_sha" != "$local_sha" ]]; then
    echo "ERROR: role 'db': init SQL differs from the SUT checkout (${init_sql}: db=${remote_sha:-unreadable} sut=${local_sha})" >&2
    return 1
  fi
  BENCH_ROLE_EVIDENCE[db_init_sql_sha256]="$remote_sha"
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    # A restart per trial, as the compose path gives: every arm meets empty shared buffers.
    bench_role_in_repo db "cmp -s $(_bench_role_sq "$BENCH_ROLE_DB_NATIVE_CONF") /etc/postgresql/16/main/conf.d/exeris-benchmark.conf" || {
      echo "ERROR: role 'db': the installed PostgreSQL settings differ from ${BENCH_ROLE_DB_NATIVE_CONF}. Run sudo runtime/db/native/provision.sh on ${BENCH_ROLE_DB_DEST}." >&2
      return 1
    }
    BENCH_ROLE_EVIDENCE[db_config_sha256]="$(bench_role_in_repo db "sha256sum $(_bench_role_sq "$BENCH_ROLE_DB_NATIVE_CONF") | cut -d' ' -f1" | tr -d '[:space:]')"
    bench_role_in_repo db "sudo -n systemctl restart ${BENCH_ROLE_DB_UNIT} && sudo -n -u postgres psql -X -q -v ON_ERROR_STOP=1 -d benchmark_db < $(_bench_role_sq "$init_sql") >/dev/null"
    return
  fi
  BENCH_ROLE_EVIDENCE[db_compose_files]="${compose_file} ${override_file}"
  bench_role_in_repo db "${_BENCH_ROLE_COMPOSE_PICK}; BENCH_DB_CPUSET= \$c -f $(_bench_role_sq "$compose_file") -f $(_bench_role_sq "$override_file") up -d"
}

# Prints one line of SQL output from the packaged server.
_bench_role_native_sql() {
  bench_role_ssh "$BENCH_ROLE_DB_DEST" "cd / && sudo -n -u postgres psql -X -tAc $(_bench_role_sq "$1")" 2>/dev/null | tr -d '\r'
}

# compose: the query path carries no forwarder only when the PostgreSQL container
# uses the database host's network; a published bridge port would add one.
# native: every setting of the benchmark's file is the one in force.
bench_roles_db_assert_host_network() {
  local mode
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    local overridden wanted applied
    wanted="$(grep -cE '^[a-z_]+ *=' "$BENCH_ROLE_DB_NATIVE_CONF")"
    applied="$(_bench_role_native_sql "SELECT count(*) FROM pg_file_settings WHERE sourcefile LIKE '%/conf.d/exeris-benchmark.conf' AND applied AND error IS NULL")"
    overridden="$(_bench_role_native_sql "SELECT count(*) FROM pg_settings WHERE pending_restart")"
    if [[ "$applied" != "$wanted" || "$overridden" != "0" ]]; then
      echo "ERROR: role 'db': ${applied:-no} of ${wanted} benchmark settings are in force on ${BENCH_ROLE_DB_DEST} (pending restart: ${overridden:-unreadable}); a later file or ALTER SYSTEM overrides them." >&2
      return 1
    fi
    return 0
  fi
  mode="$(bench_role_ssh "$BENCH_ROLE_DB_DEST" "docker inspect -f '{{.HostConfig.NetworkMode}}' $(_bench_role_sq "$BENCH_ROLE_DB_CONTAINER")" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "$mode" != "host" ]]; then
    echo "ERROR: role 'db': container ${BENCH_ROLE_DB_CONTAINER} on ${BENCH_ROLE_DB_DEST} has network mode '${mode:-unreadable}', not 'host'; a forwarder would sit in the query path." >&2
    return 1
  fi
}

bench_roles_db_healthy() {
  local status
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    bench_role_ssh "$BENCH_ROLE_DB_DEST" "systemctl is-active --quiet ${BENCH_ROLE_DB_UNIT} && pg_isready -q"
    return
  fi
  status="$(bench_role_ssh "$BENCH_ROLE_DB_DEST" "docker inspect -f '{{.State.Health.Status}}' $(_bench_role_sq "$BENCH_ROLE_DB_CONTAINER") 2>/dev/null" 2>/dev/null || true)"
  [[ "$(tr -d '[:space:]' <<<"$status")" == "healthy" ]]
}

bench_roles_db_stop() {
  local compose_file="$1" override_file="$2"
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    bench_role_ssh "$BENCH_ROLE_DB_DEST" "sudo -n systemctl stop ${BENCH_ROLE_DB_UNIT}" >/dev/null 2>&1 || true
    return 0
  fi
  bench_role_in_repo db "${_BENCH_ROLE_COMPOSE_PICK}; \$c -f $(_bench_role_sq "$compose_file") -f $(_bench_role_sq "$override_file") down --remove-orphans" >/dev/null 2>&1 || true
}

# Records what actually runs on the database host.
bench_roles_db_record() {
  local line
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    BENCH_ROLE_EVIDENCE[db_server_version]="$(_bench_role_native_sql "SHOW server_version")"
    return 0
  fi
  line="$(bench_role_ssh "$BENCH_ROLE_DB_DEST" "docker inspect -f '{{.Config.Image}}|{{.Image}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.CpusetCpus}}' $(_bench_role_sq "$BENCH_ROLE_DB_CONTAINER")" 2>/dev/null || true)"
  line="${line%$'\r'}"
  BENCH_ROLE_EVIDENCE[db_image]="$(cut -d'|' -f1 <<<"$line")"
  BENCH_ROLE_EVIDENCE[db_image_id]="$(cut -d'|' -f2 <<<"$line")"
  BENCH_ROLE_EVIDENCE[db_network_mode]="$(cut -d'|' -f3 <<<"$line")"
  BENCH_ROLE_EVIDENCE[db_cpuset]="$(cut -d'|' -f4 <<<"$line")"
}

# --- load-generator role ----------------------------------------------------

# bench_roles_loadgen_command <client_cpu_affinity> <request_path> <argv...>
# Prints the command string run on the load-generator host: in its checkout,
# with WRK_REQUEST_PATH set for that checkout's wrk.lua, optionally under
# taskset. Relative paths in argv resolve against that checkout.
bench_roles_loadgen_command() {
  local affinity="$1" request_path="$2"; shift 2
  local cmd arg
  cmd="cd $(_bench_role_sq "$BENCH_ROLE_LOADGEN_REPO") && WRK_REQUEST_PATH=$(_bench_role_sq "$request_path")"
  if [[ -n "$affinity" ]]; then
    cmd+=" taskset -c $(_bench_role_sq "$affinity")"
  fi
  for arg in "$@"; do
    cmd+=" $(_bench_role_sq "$arg")"
  done
  printf '%s' "$cmd"
}

# Records the driver script and version the load-generator checkout provides.
bench_roles_loadgen_record() {
  local script_path="$1" tool="$2"
  BENCH_ROLE_EVIDENCE[loadgen_script]="$script_path"
  BENCH_ROLE_EVIDENCE[loadgen_script_sha256]="$(bench_role_in_repo loadgen "sha256sum $(_bench_role_sq "$script_path") | cut -d' ' -f1" 2>/dev/null | tr -d '[:space:]' || true)"
  BENCH_ROLE_EVIDENCE[loadgen_tool_version]="$(bench_role_ssh "$BENCH_ROLE_LOADGEN_DEST" "$(_bench_role_sq "$tool") --version 2>&1 | head -1" 2>/dev/null | tr -d '\r' || true)"
  BENCH_ROLE_EVIDENCE[loadgen_route_to_sut]="$(bench_role_ssh "$BENCH_ROLE_LOADGEN_DEST" "ip -o route get $(_bench_role_sq "$BENCH_ROLE_SUT_ADDR") 2>/dev/null | head -1" 2>/dev/null | tr -d '\r' | sed 's/[[:space:]]*$//' || true)"
}

# Records the route the SUT host uses for queries.
bench_roles_sut_record() {
  if [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]]; then
    BENCH_ROLE_EVIDENCE[sut_route_to_db]="$(bench_role_ssh "$BENCH_ROLE_SUT_DEST" "ip -o route get $(_bench_role_sq "$BENCH_ROLE_DB_ADDR") 2>/dev/null | head -1" 2>/dev/null | sed 's/[[:space:]]*$//' || true)"
  fi
}

# --- one env.json per role host ---------------------------------------------

# bench_roles_capture_envs <output_dir> <profile> <tool>
# <output_dir>/env.json is the capture the caller already wrote on the runner's
# host; it is copied to that role's roles/<role>/env.json, and each role on
# another host is captured there from its own checkout. <output_dir>/env.json is
# the SUT capture when this returns.
bench_roles_capture_envs() {
  local output_dir="$1" profile="$2" tool="$3"
  local role dest remote_tmp facts_arg remote_cmd here
  here="$(bench_roles_here)"

  mkdir -p "$output_dir/roles/$here"
  cp "$output_dir/env.json" "$output_dir/roles/$here/env.json"

  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    dest="$(_bench_role_dest "$role")"
    mkdir -p "$output_dir/roles/$role"
    facts_arg=""
    if [[ -n "${BENCH_HOST_FACTS_FILE:-}" ]]; then
      bench_role_tmp "$role" || return 1
      remote_tmp="${BENCH_ROLE_REMOTE_TMP[$role]}"
      bench_role_ssh_stdin "$dest" "cat > $(_bench_role_sq "$remote_tmp/$(basename "$BENCH_HOST_FACTS_FILE")")" < "$BENCH_HOST_FACTS_FILE"
      facts_arg="BENCH_HOST_FACTS_FILE=$(_bench_role_sq "$remote_tmp/$(basename "$BENCH_HOST_FACTS_FILE")") "
    fi
    remote_cmd="BENCH_TOPOLOGY=$(_bench_role_sq "${BENCH_TOPOLOGY:-}") ${facts_arg}scripts/capture-env.sh --profile $(_bench_role_sq "$profile") --tool $(_bench_role_sq "$tool") --role $(_bench_role_sq "$role")"
    if [[ "$role" == "sut" && -n "${ARM_JAVA_HOME:-}" ]]; then
      # The capture sees the arm's JDK, as it does when the runner is on this host.
      remote_cmd="JAVA_HOME=$(_bench_role_sq "$ARM_JAVA_HOME") PATH=$(_bench_role_sq "$ARM_JAVA_HOME/bin"):\"\$PATH\" ${remote_cmd}"
    fi
    if ! bench_role_in_repo "$role" "$remote_cmd" > "$output_dir/roles/$role/env.json"; then
      echo "ERROR: role '$role': capture-env.sh failed on $dest" >&2
      return 1
    fi
    if ! jq -e --arg role "$role" '.host_role == $role' "$output_dir/roles/$role/env.json" >/dev/null 2>&1; then
      echo "ERROR: role '$role': the capture from $dest is not an env.json for that role" >&2
      return 1
    fi
  done < <(bench_roles_remote)
  cmp -s "$output_dir/roles/sut/env.json" "$output_dir/env.json" || cp "$output_dir/roles/sut/env.json" "$output_dir/env.json"
  return 0
}

# --- gate inputs ------------------------------------------------------------

# "steal total" ticks from an aggregate /proc/stat cpu line on stdin
# (total = user+nice+system+idle+iowait+irq+softirq+steal).
_bench_role_parse_cpu_line() {
  awk '$1 == "cpu" { print $9 + 0, $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9; exit }'
}

# "<cpu> <busy ticks> <total ticks>" for the aggregate and every logical CPU, on one line.
# Busy is everything but idle and iowait.
_bench_role_parse_cpu_busy() {
  awk '$1 ~ /^cpu/ { t = 0; for (i = 2; i <= 9; i++) t += $i; printf "%s%s %d %d", s, $1, t - $5 - $6, t; s = " " }'
}

# {role: {busy_pct, max_cpu_busy_pct, logical_cpus}} over the measurement window.
_bench_role_host_cpu_json() {
  local role out="{}"
  for role in $(bench_roles_all); do
    out="$(jq -c --arg role "$role" --arg start "${BENCH_ROLE_CPU_SNAP["$role:start"]:-}" --arg end "${BENCH_ROLE_CPU_SNAP["$role:end"]:-}" '
      def cpus($text): ($text | split(" ") | map(select(. != ""))) as $w
        | [range(0; ($w | length); 3) as $i | {key: $w[$i], value: [($w[$i + 1] | tonumber), ($w[$i + 2] | tonumber)]}] | from_entries;
      cpus($start) as $s | cpus($end) as $e
      | [$e | to_entries[] | select($s[.key] != null and .value[1] > $s[.key][1])
         | {key, value: ((.value[0] - $s[.key][0]) * 100 / (.value[1] - $s[.key][1]))}] as $busy
      | . + {($role): {
          busy_pct: ($busy | map(select(.key == "cpu") | .value) | first),
          max_cpu_busy_pct: ($busy | map(select(.key != "cpu") | .value) | max),
          logical_cpus: ($busy | map(select(.key != "cpu")) | length)}}' <<<"$out")"
  done
  printf '%s\n' "$out"
}

# POSIX script, run on the host that holds <address>: the cpu lines of
# /proc/stat, then "net <epoch_ns> <if> <rx_bytes> <rx_packets> <tx_bytes>
# <tx_packets>" for the interface that holds the address ("-" when none does).
_bench_role_snapshot_script() {
  local address="$1"
  printf 'a=%s\n' "$(_bench_role_sq "$address")"
  cat <<'SNAPSHOT_SH'
grep '^cpu' /proc/stat
i=$(ip -o -4 addr show 2>/dev/null | awk -v a="$a" '{ split($4, p, "/"); if (p[1] == a) { print $2; exit } }')
d=/sys/class/net/$i/statistics
if [ -n "$i" ] && [ -r "$d/rx_bytes" ]; then
  echo "net $(date +%s%N) $i $(cat "$d/rx_bytes") $(cat "$d/rx_packets") $(cat "$d/tx_bytes") $(cat "$d/tx_packets")"
else
  echo "net $(date +%s%N) -"
fi
SNAPSHOT_SH
}

_bench_role_address() {
  case "$1" in
    sut)     printf '%s\n' "$BENCH_ROLE_SUT_ADDR" ;;
    db)      printf '%s\n' "$BENCH_ROLE_DB_ADDR" ;;
    loadgen) printf '%s\n' "${BENCH_ROLE_EVIDENCE[loadgen_addr]:-}" ;;
    *)       printf '\n' ;;
  esac
}

# bench_roles_steal_snapshot <label>   (label: start | end)
# Reads, in one command per role host, the CPU ticks (gate guest_steal) and the
# interface counters (network_traffic, gate link_share).
bench_roles_steal_snapshot() {
  local label="$1" role out
  for role in $(bench_roles_all); do
    out="$(bench_role_ssh "$(_bench_role_dest "$role")" "$(_bench_role_snapshot_script "$(_bench_role_address "$role")")" 2>/dev/null || true)"
    BENCH_ROLE_CPU_SNAP["$role:$label"]="$(_bench_role_parse_cpu_busy <<<"$out" || true)"
    BENCH_ROLE_STEAL_SNAP["$role:$label"]="$(_bench_role_parse_cpu_line <<<"$out" || true)"
    BENCH_ROLE_NET_SNAP["$role:$label"]="$(awk '$1 == "net" && NF == 7 { print $2, $3, $4, $5, $6, $7; exit }' <<<"$out" || true)"
  done
  return 0
}

# {role: {interface, window_seconds, rx_mbit_per_s, tx_mbit_per_s}}; the values
# are null when a counter could not be read at both ends of the window.
_bench_role_network_json() {
  local role out="{}"
  for role in $(bench_roles_all); do
    out="$(jq -c --arg role "$role" --arg start "${BENCH_ROLE_NET_SNAP["$role:start"]:-}" --arg end "${BENCH_ROLE_NET_SNAP["$role:end"]:-}" '
      ($start | split(" ") | map(select(. != ""))) as $s
      | ($end | split(" ") | map(select(. != ""))) as $e
      | (if ($s | length) == 6 and ($e | length) == 6 and $s[1] == $e[1] then
           (($e[0] | tonumber) - ($s[0] | tonumber)) / 1000000000 else 0 end) as $sec
      | def rate($b; $p):
          (($e[$b] | tonumber) - ($s[$b] | tonumber)) as $bytes
          | (($e[$p] | tonumber) - ($s[$p] | tonumber)) as $packets
          | if $bytes < 0 or $packets < 0 then null
            else (($bytes + 24 * $packets) * 8 / $sec / 1000000) end;
        . + {($role): (
          if $sec > 0 then
            {interface: $s[1], window_seconds: $sec, rx_mbit_per_s: rate(2; 3), tx_mbit_per_s: rate(4; 5)}
          else
            {interface: null, window_seconds: null, rx_mbit_per_s: null, tx_mbit_per_s: null}
          end)}' <<<"$out")"
  done
  printf '%s\n' "$out"
}

# bench_roles_measure_clocks [samples]
# For every role on another host: offset of its clock against this host's, from
# the sample with the shortest round trip; the half round trip is the
# uncertainty. Stored as "<offset_us> <uncertainty_us>".
bench_roles_measure_clocks() {
  local samples="${1:-5}" role dest i t0 t1 rtt best_rtt best_offset remote s n remote_us
  BENCH_ROLE_CLOCK[$(bench_roles_here)]="0 0"
  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    dest="$(_bench_role_dest "$role")"
    best_rtt=""; best_offset=""
    for (( i = 0; i < samples; i++ )); do
      t0="$(_bench_role_now_us)"
      remote="$(bench_role_ssh "$dest" "date '+%s %N'" 2>/dev/null || true)"
      t1="$(_bench_role_now_us)"
      read -r s n <<<"$remote"
      [[ "${s:-}" =~ ^[0-9]+$ && "${n:-}" =~ ^[0-9]+$ ]] || continue
      remote_us=$(( s * 1000000 + 10#$n / 1000 ))
      rtt=$(( t1 - t0 ))
      if [[ -z "$best_rtt" ]] || (( rtt < best_rtt )); then
        best_rtt="$rtt"
        best_offset=$(( remote_us - (t0 + rtt / 2) ))
      fi
    done
    if [[ -n "$best_rtt" ]]; then
      BENCH_ROLE_CLOCK[$role]="${best_offset} $(( (best_rtt + 1) / 2 ))"
    else
      BENCH_ROLE_CLOCK[$role]=""
    fi
  done < <(bench_roles_remote)
  return 0
}

# --- what the runner itself costs on its host -------------------------------

# bench_roles_orchestrator_snapshot <label> <root_pid> <excluded_pid>
# CPU ticks consumed so far by the runner: the shell <root_pid>, every live
# descendant, every descendant already reaped, and the SSH control masters. The
# subtree under <excluded_pid> (the benchmark target) is left out. Stored as
# "<self> <reaped> <live> <masters> <epoch_us>".
bench_roles_orchestrator_snapshot() {
  local label="$1" root="$2" exclude="${3:-}"
  local pid line rest self=0 reaped=0 live=0 masters=0 role master_pid
  local -a f
  local pids

  pids="$(ps -e -o pid=,ppid= 2>/dev/null | awk -v root="$root" -v ex="$exclude" '
    { parent[$1] = $2; ids[++n] = $1 }
    END {
      for (i = 1; i <= n; i++) {
        p = ids[i]; q = p; keep = 0; depth = 0
        while (q != "" && q != 0 && depth < 64) {
          if (ex != "" && q == ex) { keep = 0; break }
          if (q == root) { keep = 1; break }
          q = parent[q]; depth++
        }
        if (keep) print p
      }
    }' || true)"

  for pid in $pids; do
    [[ -r "/proc/$pid/stat" ]] || continue
    IFS= read -r line < "/proc/$pid/stat" 2>/dev/null || continue
    rest="${line##*) }"
    read -r -a f <<<"$rest"
    (( ${#f[@]} >= 15 )) || continue
    if [[ "$pid" == "$root" ]]; then
      self=$(( self + f[11] + f[12] ))
    else
      live=$(( live + f[11] + f[12] ))
    fi
    reaped=$(( reaped + f[13] + f[14] ))
  done

  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    master_pid="$(_bench_role_master_pid "$(_bench_role_dest "$role")" || true)"
    [[ -n "$master_pid" && -r "/proc/$master_pid/stat" ]] || continue
    IFS= read -r line < "/proc/$master_pid/stat" 2>/dev/null || continue
    rest="${line##*) }"
    read -r -a f <<<"$rest"
    (( ${#f[@]} >= 15 )) || continue
    masters=$(( masters + f[11] + f[12] ))
  done < <(bench_roles_remote | sort -u)

  BENCH_ROLE_ORCH_SNAP[$label]="${self} ${reaped} ${live} ${masters} $(_bench_role_now_us)"
}

# --- artefacts --------------------------------------------------------------

# bench_roles_write_orchestrator_cost <output_file> <target_pid> [<sampler cost file>]
# On the load-generator host the runner's CPU time includes the load driver; what the harness costs
# the SUT host is then the sampler's own record, copied to .sut_side.
bench_roles_write_orchestrator_cost() {
  local out="$1" target_pid="${2:-}" sampler_file="${3:-}" sampler='{"status": "not_measured", "reason": "no sampler record was collected from the SUT host"}'
  if [[ -n "$sampler_file" && -f "$sampler_file" ]]; then sampler="$(cat "$sampler_file")"; fi
  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" != "1" ]]; then
    jq -n '{status: "not_measured", reason: "the load driver is a child of the runner on the SUT host, so the runner CPU time cannot be separated from the driver CPU time"}' > "$out"
    return 0
  fi
  local s_self s_reaped s_live s_masters s_us e_self e_reaped e_live e_masters e_us
  read -r s_self s_reaped s_live s_masters s_us <<<"${BENCH_ROLE_ORCH_SNAP[start]:-}"
  read -r e_self e_reaped e_live e_masters e_us <<<"${BENCH_ROLE_ORCH_SNAP[end]:-}"
  if [[ -z "${s_us:-}" || -z "${e_us:-}" ]]; then
    jq -n '{status: "not_measured", reason: "no CPU snapshot was taken around the measurement window"}' > "$out"
    return 0
  fi
  jq -n \
    --argjson s_self "$s_self" --argjson s_reaped "$s_reaped" --argjson s_live "$s_live" --argjson s_masters "$s_masters" --argjson s_us "$s_us" \
    --argjson e_self "$e_self" --argjson e_reaped "$e_reaped" --argjson e_live "$e_live" --argjson e_masters "$e_masters" --argjson e_us "$e_us" \
    --argjson clk_tck "$(getconf CLK_TCK 2>/dev/null || echo 100)" \
    --argjson cpus "$(nproc 2>/dev/null || echo 1)" \
    --arg target_pid "$target_pid" \
    --arg host_name "$(uname -n)" \
    --arg here "$(bench_roles_here)" --argjson sampler "$sampler" \
    --arg masters_start "${BENCH_ROLE_MASTER_SNAP[start]:-}" --arg masters_end "${BENCH_ROLE_MASTER_SNAP[end]:-}" \
    '
    def pids($text): $text | split(" ") | map(select(. != "") | split("=") | {key: .[0], value: .[1]}) | from_entries;
    ($e_self - $s_self) as $d_self
    | ($e_reaped - $s_reaped) as $d_reaped
    | ($e_live - $s_live) as $d_live
    | ($e_masters - $s_masters) as $d_masters
    | ($d_self + $d_reaped + $d_live + $d_masters) as $ticks
    | (($e_us - $s_us) / 1000000) as $wall
    | ($ticks / $clk_tck) as $cpu_s
    | {
        status: "measured",
        host_role: $here,
        host_name: $host_name,
        scope: "CPU time of the runner on the SUT host between the two snapshots that bracket the measurement window: the runner shell, its live descendants (resource sampler, OS sidecars, the ssh client that carries the driver output), descendants already reaped, and the SSH control masters. The benchmark target and its children are excluded.",
        not_included: [
          "kernel network and softirq time not charged to a runner process",
          "the sshd session that carries the runner own terminal output",
          "a runner descendant that was orphaned while still running, which includes the pidstat and mpstat sidecars of BENCH_OS_SIDECARS=1"
        ],
        excluded_target_pid: (if $target_pid == "" then null else ($target_pid | tonumber) end),
        window: {
          start_epoch_ms: ($s_us / 1000 | floor),
          end_epoch_ms: ($e_us / 1000 | floor),
          wall_seconds: $wall
        },
        clk_tck: $clk_tck,
        host_logical_cpus: $cpus,
        cpu_ticks: {
          runner_shell: $d_self,
          reaped_descendants: $d_reaped,
          live_descendants: $d_live,
          ssh_control_masters: $d_masters,
          total: $ticks
        },
        cpu_seconds: $cpu_s,
        mean_cores: (if $wall > 0 then ($cpu_s / $wall) else null end),
        share_of_host_cpu_pct: (if $wall > 0 then ($cpu_s / ($wall * $cpus) * 100) else null end)
      }
    | if $here == "loadgen" then
        .scope = "CPU time on the load-generator host of the runner, the load driver it waits for and the SSH control masters, between the two snapshots that bracket the measurement window. The driver is in reaped_descendants. host_cpu in role-gates.json is the utilisation of the whole host."
        | .not_included = ["kernel network and softirq time not charged to one of these processes"]
        | .sut_side = $sampler
        | pids($masters_start) as $a | pids($masters_end) as $b
        | .control_connections = {
            opened_before_window: ($a | length > 0 and all(.[]; . != "")),
            same_connection_after_window: ($a == $b and ($a | length > 0)),
            master_pids: $a
          }
      else . end' > "$out"
}

_bench_role_steal_json() {
  # prints a JSON object {role: {start..., pct}} for the SUT host and every remote role
  local role start end out="{}"
  for role in $(bench_roles_all); do
    start="${BENCH_ROLE_STEAL_SNAP["$role:start"]:-}"
    end="${BENCH_ROLE_STEAL_SNAP["$role:end"]:-}"
    out="$(jq -c --arg role "$role" --arg start "$start" --arg end "$end" --arg host "${BENCH_ROLE_HOSTNAME[$role]:-}" '
      ($start | split(" ") | map(select(. != "") | tonumber)) as $s
      | ($end | split(" ") | map(select(. != "") | tonumber)) as $e
      | . + {($role): (
          if ($s | length) == 2 and ($e | length) == 2 and ($e[1] - $s[1]) > 0 then
            { host_name: $host,
              steal_ticks: ($e[0] - $s[0]),
              total_ticks: ($e[1] - $s[1]),
              steal_pct: (($e[0] - $s[0]) * 100 / ($e[1] - $s[1])) }
          else
            { host_name: $host, steal_ticks: null, total_ticks: null, steal_pct: null }
          end)}' <<<"$out")"
  done
  printf '%s\n' "$out"
}

_bench_role_clocks_json() {
  local role out="{}" offset uncertainty
  for role in $(bench_roles_all); do
    read -r offset uncertainty <<<"${BENCH_ROLE_CLOCK[$role]:-}"
    out="$(jq -c --arg role "$role" --arg offset "${offset:-}" --arg uncertainty "${uncertainty:-}" --arg host "${BENCH_ROLE_HOSTNAME[$role]:-}" '
      . + {($role): {
        host_name: $host,
        offset_vs_sut_ms: (if $offset == "" then null else (($offset | tonumber) / 1000) end),
        uncertainty_ms: (if $uncertainty == "" then null else (($uncertainty | tonumber) / 1000) end)
      }}' <<<"$out")"
  done
  printf '%s\n' "$out"
}

# bench_roles_write_gates <output_file>
# Writes the gates and the per-host network_traffic, and sets
# BENCH_ROLE_GATES_OVERALL to pass | fail. Under BENCH_TOPOLOGY=three-host-lan-1g
# the gate set includes link_share.
bench_roles_write_gates() {
  local out="$1"
  local steal_max="${BENCH_GATE_GUEST_STEAL_MAX_PCT:-0.5}"
  local skew_max="${BENCH_GATE_CLOCKS_MAX_SKEW_MS:-50}"
  local link_max="${BENCH_GATE_LINK_SHARE_MAX_PCT:-60}"
  local link_rate="${BENCH_LINK_RATE_MBIT:-1000}"
  local link_gate=false
  [[ "${BENCH_TOPOLOGY:-}" == "three-host-lan-1g" ]] && link_gate=true
  local commits="{}" role
  for role in $(bench_roles_all); do
    commits="$(jq -c --arg role "$role" --arg commit "${BENCH_ROLE_COMMIT[$role]:-}" --arg host "${BENCH_ROLE_HOSTNAME[$role]:-}" \
      --arg dirty "${BENCH_ROLE_DIRTY[$role]:-}" \
      '. + {($role): {host_name: $host, commit_sha: $commit, tracked_files_modified: (if $dirty == "" then null else ($dirty | tonumber) end)}}' <<<"$commits")"
  done

  jq -n \
    --argjson commits "$commits" \
    --argjson steal "$(_bench_role_steal_json)" \
    --argjson clocks "$(_bench_role_clocks_json)" \
    --argjson steal_max "$steal_max" \
    --argjson skew_max "$skew_max" \
    --argjson network "$(_bench_role_network_json)" \
    --argjson link_max "$link_max" \
    --argjson link_rate "$link_rate" \
    --argjson link_gate "$link_gate" \
    --argjson host_cpu "$(_bench_role_host_cpu_json)" \
    --arg here "$(bench_roles_here)" \
    --arg timestamp "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
    '
    def status($ok): if $ok then "pass" else "fail" end;
    ($commits | [.[].commit_sha] | (length > 0 and (unique | length) == 1 and (.[0] | length) > 0)) as $commits_ok
    | ($steal | [.[].steal_pct]) as $steal_values
    | ($steal_values | all(. != null and . <= $steal_max)) as $steal_ok
    | ($clocks | to_entries) as $c
    | ([ range(0; $c | length) as $i | range($i + 1; $c | length) as $j
         | { pair: ($c[$i].key + "-" + $c[$j].key),
             skew_ms: (if $c[$i].value.offset_vs_sut_ms == null or $c[$j].value.offset_vs_sut_ms == null then null
                       else (($c[$i].value.offset_vs_sut_ms - $c[$j].value.offset_vs_sut_ms) | fabs) end),
             skew_bound_ms: (if $c[$i].value.offset_vs_sut_ms == null or $c[$j].value.offset_vs_sut_ms == null then null
                       else ((($c[$i].value.offset_vs_sut_ms - $c[$j].value.offset_vs_sut_ms) | fabs)
                             + $c[$i].value.uncertainty_ms + $c[$j].value.uncertainty_ms) end) } ]) as $pairs
    | ($pairs | all(.skew_bound_ms != null and .skew_bound_ms <= $skew_max)) as $clocks_ok
    | ([$network | to_entries[] | .value.rx_mbit_per_s, .value.tx_mbit_per_s]) as $rates
    | ($rates | map(select(. != null)) | max) as $max_rate
    | (if $max_rate == null or $link_rate <= 0 then null else ($max_rate * 100 / $link_rate) end) as $max_share
    | (($rates | length) == 6 and ($rates | all(. != null)) and $max_share != null and $max_share <= $link_max) as $link_ok
    | {
        timestamp: $timestamp,
        network_traffic: {
          basis: "(bytes + 24 * packets) * 8 / seconds per interface and direction, from /sys/class/net counters read with the /proc/stat reads that bracket the measurement window; 24 bytes are preamble, frame check sequence and inter-frame gap. NIC offload can count fewer packets than cross the wire, so each rate is a lower bound.",
          link_rate_mbit: $link_rate,
          max_rate_mbit_per_s: $max_rate,
          max_share_pct: $max_share,
          roles: $network
        },
        host_cpu: {
          basis: "share of CPU ticks that are neither idle nor iowait, between the /proc/stat reads that bracket the measurement window; max_cpu_busy_pct is the busiest logical CPU",
          roles: $host_cpu
        },
        gates: {
          role_commits_equal: {
            status: status($commits_ok),
            rule: "one commit on every role checkout; a difference refuses the run before anything starts",
            roles: $commits
          },
          guest_steal: {
            status: status($steal_ok),
            rule: "steal share of all CPU ticks on each role host, between the /proc/stat reads that bracket the measurement window, at or under the threshold",
            threshold_pct: $steal_max,
            max_steal_pct: ($steal_values | map(select(. != null)) | max),
            roles: $steal
          },
          clocks_close: {
            status: status($clocks_ok),
            rule: "worst-case clock difference between any two role hosts (offset difference plus both measurement uncertainties) at or under the threshold; used to read logs together, never to compute a latency",
            threshold_ms: $skew_max,
            max_skew_bound_ms: ($pairs | map(.skew_bound_ms | select(. != null)) | max),
            roles: $clocks,
            pairs: $pairs
          }
        }
      }
    | (if $link_gate then
         .gates.link_share = {
           status: status($link_ok),
           rule: "highest of the six per-host, per-direction rates at or under the threshold share of the link rate; an unreadable counter fails",
           threshold_pct: $link_max,
           link_rate_mbit: $link_rate,
           max_share_pct: $max_share
         }
       else . end)
    | (if any(.gates.role_commits_equal.roles[]; .tracked_files_modified != 0) then
         .gates.role_commits_equal.note = "tracked files are modified or unreadable on at least one checkout: equal commits do not prove equal content"
       else . end)
    | (if $here != "sut" then
         .gates.clocks_close.roles |= map_values(with_entries(if .key == "offset_vs_sut_ms" then .key = "offset_vs_loadgen_ms" else . end))
       else . end)
    | .overall = (if ([.gates[].status] | all(. == "pass")) then "pass" else "fail" end)
    ' > "$out"

  BENCH_ROLE_GATES_OVERALL="$(jq -r '.overall' "$out")"
}

# bench_roles_write_topology <output_file> <output_dir> <tuned_override_file> <cpu_affinity> <client_cpu_affinity> <db_port> <target_port>
bench_roles_write_topology() {
  local out="$1" output_dir="$2" tuned_file="$3" cpu_affinity="${4:-}" client_affinity="${5:-}" db_port="$6" target_port="$7"
  local tuned_cpuset=""
  if [[ -f "$tuned_file" ]]; then
    tuned_cpuset="$(awk '$1 == "cpuset:" { gsub(/"/, "", $2); print $2; exit }' "$tuned_file" | tr -d '\r')"
  fi

  jq -n \
    --arg topology "${BENCH_TOPOLOGY:-}" \
    --arg output_dir "$output_dir" \
    --arg sut_host "${BENCH_SUT_HOST:-}" --arg sut_addr "$BENCH_ROLE_SUT_ADDR" --arg sut_name "${BENCH_ROLE_HOSTNAME[sut]:-}" --arg sut_commit "${BENCH_ROLE_COMMIT[sut]:-}" \
    --arg db_remote "$BENCH_ROLE_DB_REMOTE" --arg db_host "${BENCH_DB_HOST:-}" --arg db_addr "$BENCH_ROLE_DB_ADDR" --arg db_name "${BENCH_ROLE_HOSTNAME[db]:-}" --arg db_commit "${BENCH_ROLE_COMMIT[db]:-}" --arg db_repo "$BENCH_ROLE_DB_REPO" \
    --arg lg_remote "$BENCH_ROLE_LOADGEN_REMOTE" --arg lg_host "${BENCH_LOADGEN_HOST:-}" --arg lg_addr "${BENCH_ROLE_EVIDENCE[loadgen_addr]:-}" --arg lg_name "${BENCH_ROLE_HOSTNAME[loadgen]:-}" --arg lg_commit "${BENCH_ROLE_COMMIT[loadgen]:-}" --arg lg_repo "$BENCH_ROLE_LOADGEN_REPO" \
    --arg db_port "$db_port" --arg target_port "$target_port" \
    --arg db_image "${BENCH_ROLE_EVIDENCE[db_image]:-}" --arg db_image_id "${BENCH_ROLE_EVIDENCE[db_image_id]:-}" \
    --arg db_network_mode "${BENCH_ROLE_EVIDENCE[db_network_mode]:-}" --arg db_cpuset "${BENCH_ROLE_EVIDENCE[db_cpuset]:-}" \
    --arg db_runtime "$BENCH_DB_RUNTIME" --arg db_server_version "${BENCH_ROLE_EVIDENCE[db_server_version]:-}" --arg db_config_sha256 "${BENCH_ROLE_EVIDENCE[db_config_sha256]:-}" \
    --arg db_init_sql_sha256 "${BENCH_ROLE_EVIDENCE[db_init_sql_sha256]:-}" --arg db_compose_files "${BENCH_ROLE_EVIDENCE[db_compose_files]:-}" \
    --arg lg_script "${BENCH_ROLE_EVIDENCE[loadgen_script]:-}" --arg lg_script_sha "${BENCH_ROLE_EVIDENCE[loadgen_script_sha256]:-}" \
    --arg lg_tool_version "${BENCH_ROLE_EVIDENCE[loadgen_tool_version]:-}" \
    --arg lg_route "${BENCH_ROLE_EVIDENCE[loadgen_route_to_sut]:-}" --arg sut_route "${BENCH_ROLE_EVIDENCE[sut_route_to_db]:-}" \
    --arg here "$(bench_roles_here)" --arg sut_repo "$BENCH_ROLE_SUT_REPO" \
    --arg tuned_file "$tuned_file" --arg tuned_cpuset "$tuned_cpuset" \
    --arg cpu_affinity "$cpu_affinity" --arg client_affinity "$client_affinity" \
    '
    def nz($v): if $v == "" then null else $v end;
    {
      topology: nz($topology),
      orchestrator_role: $here,
      roles: {
        sut: ({
          placement: (if $here == "sut" then "local" else "remote" end),
          host_parameter: nz($sut_host),
          address: (if $lg_remote == "1" then $sut_addr else "localhost" end),
          host_name: nz($sut_name),
          commit_sha: nz($sut_commit),
          env_ref: ($output_dir + "/roles/sut/env.json")
        } + (if $here == "sut" then {} else {checkout: $sut_repo} end)),
        db: (if $db_remote == "1" then {
          placement: "remote",
          host_parameter: $db_host,
          address: $db_addr,
          host_name: nz($db_name),
          commit_sha: nz($db_commit),
          checkout: $db_repo,
          env_ref: ($output_dir + "/roles/db/env.json"),
          runtime: $db_runtime,
          server_version: nz($db_server_version),
          config_sha256: nz($db_config_sha256),
          image: nz($db_image),
          image_id: nz($db_image_id),
          container_network_mode: nz($db_network_mode),
          container_cpuset: $db_cpuset,
          init_sql_sha256: nz($db_init_sql_sha256),
          compose_files: ($db_compose_files | split(" ") | map(select(. != "")))
        } else {
          placement: "colocated-with-sut",
          address: "localhost",
          env_ref: ($output_dir + "/roles/sut/env.json")
        } end),
        loadgen: (if $lg_remote == "1" then {
          placement: (if $here == "loadgen" then "local" else "remote" end),
          host_parameter: $lg_host,
          address: nz($lg_addr),
          host_name: nz($lg_name),
          commit_sha: nz($lg_commit),
          checkout: $lg_repo,
          env_ref: ($output_dir + "/roles/loadgen/env.json"),
          driver_script: nz($lg_script),
          driver_script_sha256: nz($lg_script_sha),
          tool_version: nz($lg_tool_version)
        } else {
          placement: "colocated-with-sut",
          address: "localhost",
          env_ref: ($output_dir + "/roles/sut/env.json")
        } end)
      },
      paths: {
        request: {
          from: "loadgen", to: "sut",
          address: (if $lg_remote == "1" then ($sut_addr + ":" + $target_port) else ("localhost:" + $target_port) end),
          direct: true,
          route: nz($lg_route)
        },
        query: {
          from: "sut", to: "db",
          address: ($db_addr + ":" + $db_port),
          direct: true,
          route: nz($sut_route)
        },
        control: (if $here == "sut" then
            "ssh from the sut host, ClearAllForwardings=yes; carries commands and the driver stdout only"
          else
            "ssh from the loadgen host, ClearAllForwardings=yes, opened before warm-up and held; idle during the measurement window"
          end)
      },
      tuned_pg_baseline_differences: (if $db_remote == "1" then [
        {
          name: "db_cpuset",
          tuned_pg_baseline: ("PostgreSQL container cpuset " + $tuned_cpuset + " on the shared host (" + $tuned_file + ")"),
          this_run: "no container cpuset; PostgreSQL is confined by the hypervisor-level pinning of the database guest, recorded in roles.db.env_ref -> hypervisor_host_facts",
          container_cpuset: $db_cpuset
        },
        {
          name: "db_network_path",
          tuned_pg_baseline: "host networking on the shared host; queries cross loopback",
          this_run: ((if $db_runtime == "native" then "no container" else "host networking" end) + " on the database host; queries cross the LAN to " + $db_addr + ":" + $db_port)
        }
      ] + (if $db_runtime == "native" then [
        {
          name: "db_server",
          tuned_pg_baseline: "container image postgres:16.2; the benchmark role is a superuser",
          this_run: ("PostgreSQL " + $db_server_version + " from the distribution package, same settings; the benchmark role owns its database and is not a superuser")
        }
      ] else [] end) else [] end),
      cpu_affinity: {
        target: nz($cpu_affinity),
        load_driver: nz($client_affinity),
        scope: "CPU ids of the host each process runs on. On a guest these are guest CPUs: they do not select host CPUs and do not isolate a core."
      }
    }' > "$out"
}

# bench_roles_merge_into_result <result_file> <topology_file> <gates_file> <output_dir>
# Adds role_topology to the result. A failed gate lowers claim_scope to
# descriptive_only and tags the result.
bench_roles_merge_into_result() {
  local result="$1" topology_file="$2" gates_file="$3" output_dir="$4" tmp
  tmp="$(mktemp)"
  jq --slurpfile topology "$topology_file" --slurpfile gates "$gates_file" --arg output_dir "$output_dir" '
    .role_topology = ($topology[0] + {
      gates: ($gates[0].gates | map_values({status: .status})),
      gates_overall: $gates[0].overall,
      gates_ref: ($output_dir + "/role-gates.json"),
      orchestrator_cost_ref: ($output_dir + "/orchestrator-cost.json")
    })
    | if $gates[0].overall != "pass" then
        .claim_scope = "descriptive_only"
        | .tags = ((.tags // []) + ($gates[0].gates | to_entries | map(select(.value.status != "pass") | "role-gate-failed:" + .key)))
      else . end
    | ($gates[0].gates.role_commits_equal.roles | to_entries
       | map(select(.value.tracked_files_modified != 0) | "role-checkout-modified:" + .key)) as $modified
    | if ($modified | length) > 0 then .tags = ((.tags // []) + $modified) else . end
    ' "$result" > "$tmp" && mv "$tmp" "$result"
}

# --- teardown ---------------------------------------------------------------

bench_roles_cleanup() {
  local role dest
  [[ "$BENCH_ROLE_MODE" == "1" && -n "$BENCH_ROLE_SSH_CONTROL_DIR" ]] || return 0
  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    dest="$(_bench_role_dest "$role")"
    if [[ -n "${BENCH_ROLE_REMOTE_TMP[$role]:-}" ]]; then
      bench_role_ssh "$dest" "rm -rf $(_bench_role_sq "${BENCH_ROLE_REMOTE_TMP[$role]}")" >/dev/null 2>&1 || true
    fi
  done < <(bench_roles_remote)
  while IFS= read -r role; do
    [[ -n "$role" ]] || continue
    ssh "${BENCH_ROLE_SSH_ARGS[@]}" -O exit "$(_bench_role_dest "$role")" >/dev/null 2>&1 || true
  done < <(bench_roles_remote)
  rm -rf "$BENCH_ROLE_SSH_CONTROL_DIR" 2>/dev/null || true
  BENCH_ROLE_SSH_CONTROL_DIR=""
}
