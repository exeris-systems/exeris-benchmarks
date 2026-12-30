#!/usr/bin/env bash
# target-arm.sh — resolve, start, identify and stop a kernel-version axis arm on the host this runs on.
#
# Sourced by scripts/run-entity-read-by-id.sh when it runs on the SUT host, and by
# tools/bench/sut-agent.sh when the runner is on another host, so both start an arm the same way.

if [[ -n "${_BENCH_TARGET_ARM_SH_LOADED:-}" ]]; then
  return 0
fi
_BENCH_TARGET_ARM_SH_LOADED=1

# bench_arm_resolve <repo_root> <arm json>
# Sets ARM_ENV_FILE, ARM_JAVA_HOME and ARM_PID_FILE, and exports the arm's JDK home variable.
# Refuses (return 1) a missing env file, jar or JDK, and a port that already has a listener.
bench_arm_resolve() {
  local repo_root="$1" arm_json="$2" target jar home_var port
  target="$(jq -r '.target_id' <<<"$arm_json" | tr -d '\r')"
  jar="$(jq -r '.staged_jar' <<<"$arm_json" | tr -d '\r')"
  home_var="$(jq -r '.jdk_home_var' <<<"$arm_json" | tr -d '\r')"
  port="$(jq -r '.port' <<<"$arm_json" | tr -d '\r')"
  ARM_ENV_FILE="${repo_root}/runtime/drivers/env/${target}.env"
  [[ -f "$ARM_ENV_FILE" ]] || { echo "ERROR: --target-arm $target: missing env file $ARM_ENV_FILE" >&2; return 1; }
  [[ -f "${repo_root}/${jar}" ]] || { echo "ERROR: --target-arm $target: missing staged jar ${jar} (scripts/build-kernel-version-axis-jars.sh)" >&2; return 1; }
  command -v ss >/dev/null 2>&1 || { echo "ERROR: --target-arm requires 'ss' to check that the arm's port is free" >&2; return 1; }
  if [[ -n "$(ss -ltnH "sport = :${port}" 2>/dev/null)" ]]; then
    echo "ERROR: --target-arm $target: port ${port} already has a listener; an arm is never moved to another port" >&2
    return 1
  fi
  ARM_JAVA_HOME="${!home_var:-}"
  if [[ -z "$ARM_JAVA_HOME" ]]; then
    ARM_JAVA_HOME="$(set +u; set -a; source "$ARM_ENV_FILE" >/dev/null 2>&1; printf '%s' "$ARM_JAVA_HOME")"
  fi
  [[ -x "$ARM_JAVA_HOME/bin/java" ]] || { echo "ERROR: --target-arm $target: no java at '${ARM_JAVA_HOME}/bin/java' (set ${home_var})" >&2; return 1; }
  export "${home_var}=${ARM_JAVA_HOME}"
  ARM_PID_FILE="$(unset EXTERNAL_PID_FILE; set +u; source "$ARM_ENV_FILE" >/dev/null 2>&1; printf '%s' "$EXTERNAL_PID_FILE")"
  [[ -n "$ARM_PID_FILE" ]] || { echo "ERROR: $ARM_ENV_FILE sets no EXTERNAL_PID_FILE" >&2; return 1; }
}

# bench_arm_start <env_file> <port> <pid_file>
# Runs the env file's own EXTERNAL_START_CMD in a subshell. What every arm gets identically
# (EXERIS_DB_*, SERVER_CPU_AFFINITY, EXERIS_HTTP_BIND_HOST) is exported by the caller. The process
# is not a child of this shell; it is tracked through the pid file.
bench_arm_start() {
  local env_file="$1" port="$2" pid_file="$3"
  if [[ -n "$(ss -ltnH "sport = :${port}" 2>/dev/null)" ]]; then
    echo "ERROR: port ${port} has a listener; an arm is never moved to another port" >&2
    return 1
  fi
  rm -f "$pid_file"
  (
    unset EXERIS_DB_CONNECTION_TIMEOUT_MS EXTERNAL_PID_FILE
    set -a
    # shellcheck source=/dev/null
    source "$env_file" >/dev/null 2>&1
    set +a
    eval "$EXTERNAL_START_CMD"
  )
  if [[ ! -s "$pid_file" ]]; then
    echo "ERROR: the start command of $env_file wrote no pid to $pid_file" >&2
    return 1
  fi
}

# bench_arm_provenance <repo_root> <arm json> <pid>: what the live process runs with, as JSON.
bench_arm_provenance() {
  local repo_root="$1" arm_json="$2" pid="$3" jar jvm_flags jdk_version jdbc_params jar_sha
  jar="$(jq -r '.staged_jar' <<<"$arm_json" | tr -d '\r')"
  jvm_flags="$(tr '\0' '\n' < "/proc/$pid/cmdline" \
    | awk 'NR == 1 { next } $0 == "-jar" { exit } { print }' | jq -R . | jq -cs .)"
  jdk_version="$("/proc/$pid/exe" -XshowSettings:properties -version 2>&1 \
    | awk -F' = ' '/java\.runtime\.version/ { print $2; exit }')"
  jdbc_params="$(tr '\0' '\n' < "/proc/$pid/environ" \
    | awk '/^EXERIS_DB_JDBC_URL=/ { i = index($0, "?"); if (i) print substr($0, i + 1); exit }')"
  jar_sha="$(sha256sum "$repo_root/$jar" | awk '{print $1}')"
  if [[ -z "$jdk_version" || -z "$jdbc_params" ]]; then
    echo "ERROR: could not read the JDK version or the JDBC parameters of the running arm (pid $pid)" >&2
    return 1
  fi
  jq -c \
    --arg sha "$jar_sha" --arg jdk "$jdk_version" --arg jdbc "$jdbc_params" --argjson flags "$jvm_flags" \
    '{target_id, arm, staged_jar, staged_jar_sha256: $sha, kernel_group_id, kernel_version,
      jdk_version: $jdk, jvm_flags: $flags, jdbc_params: $jdbc}' <<<"$arm_json"
}

bench_arm_stop() {
  local pid="$1" i
  kill "$pid" >/dev/null 2>&1 || true
  # Not a child of this shell, so `wait` would return at once.
  for i in $(seq 1 60); do
    kill -0 "$pid" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  echo "WARN: arm pid $pid still alive after 30 s; sending SIGKILL" >&2
  kill -9 "$pid" >/dev/null 2>&1 || true
}
