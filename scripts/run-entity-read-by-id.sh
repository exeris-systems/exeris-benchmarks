#!/usr/bin/env bash
set -euo pipefail

# Usage: run-entity-read-by-id.sh [--contract fixed_contract_v1] [--claim-scope exploratory|comparison-eligible] [--profile <hw-profile>] [--output-dir <path>] [--threads <int>] [--connections <int>] [--duration <N>s] [--warmup <N>s] [--driver wrk|h2load|wrk2] [--h2load-axis h1|h2c] [--backend-mode default-vt|locality-aware] [--target-runtime auto|community|locality|spring|spring-runtime-on-exeris|quarkus] [--target-build jvm|native] [--cpu-affinity <cpuset>] [--client-cpu-affinity <cpuset>]
#   --client-cpu-affinity pins the load driver (wrk/h2load) to a cpuset DISJOINT from --cpu-affinity, so the
#   target is the bottleneck and its CPU-efficiency shows as throughput. Local target-bound recipe on a 12-core box:
#   --cpu-affinity 0-2 --client-cpu-affinity 3-9 (target 3 cores, driver 7, leave 10-11 for OS/Postgres).
#   --driver h2load is exploratory-only (h2load H1 vs wrk H1 is not directly comparable; h2load emits no latency percentiles). --h2load-axis h2c selects the "HTTP/2, no --h1" axis (transport_mode=loopback-h2); whether the wire is cleartext h2c or h2-over-TLS depends on BENCHMARK_TLS_ENABLED and is recorded in result.json `tls`.
#
# Role hosts: [--sut-host <addr>] [--db-host <[user@]host>] [--loadgen-host <[user@]host>] [--roles-file <file>]
#   Each role defaults to the local host; with none set, everything runs on this host over loopback.
#   --sut-host      BENCH_SUT_HOST      address or name of the SUT host as the load generator reaches it. The runner
#                                       runs there unless BENCH_ORCHESTRATOR_ROLE=loadgen.
#   --db-host       BENCH_DB_HOST       PostgreSQL runs on that host (SSH destination), from the same compose file,
#                                       image and init SQL, with host networking and no container cpuset; or from
#                                       the distribution package when BENCH_DB_RUNTIME=native.
#   --loadgen-host  BENCH_LOADGEN_HOST  the load driver runs on that host (SSH destination), from its own checkout
#                                       (wrk.lua and WRK_REQUEST_PATH are taken there). Requires --sut-host.
#   --roles-file    BENCH_ROLES_FILE    KEY=VALUE file holding the three hosts (and BENCH_DB_RUNTIME, BENCH_DB_REPO_DIR,
#                                       BENCH_LOADGEN_REPO_DIR, BENCH_ROLE_SSH_OPTS): the one place addresses are
#                                       read from. Template: runtime/env/role-hosts.example.env.
#   BENCH_ORCHESTRATOR_ROLE=loadgen (environment or roles file; default sut): the runner is started on the
#                                       load-generator host and reaches the SUT host over SSH outside the
#                                       measurement window. --target-arm only; JFR and OS sidecars are refused.
#   With a role on another host: requests and queries go straight to the resolved LAN address (no proxy, tunnel
#   or forwarder); SSH carries control commands and the driver's stdout. Every role checkout must be on one commit
#   or the run is refused. The trial directory gains roles/<role>/env.json, role-topology.json, role-gates.json
#   (role_commits_equal, guest_steal, clocks_close, and link_share under BENCH_TOPOLOGY=three-host-lan-1g; the
#   per-host interface rates are always under network_traffic) and orchestrator-cost.json; result.json gains role_topology
#   and transport_mode=network-h1 when the load generator is remote. A failed gate lowers claim_scope to
#   descriptive_only and the script exits 1 after writing the artefacts. Supported with --driver wrk, cleartext,
#   --claim-scope exploratory. Details: tools/bench/lib/role-hosts.sh, scenarios/entity-read-by-id/README.md.
#
# Kernel-version axis arm: [--target-arm <target_id>] (BENCH_TARGET_ARM; unset = the runner builds and launches its
#   own target). Launches the arm declared in runtime/drivers/kernel-version-axis-arms.json through the
#   EXTERNAL_START_CMD of runtime/drivers/env/<target_id>.env: the arm's staged jar, JDK and port. The port is never
#   relocated (a listener on it is refused), the live process is checked by
#   tools/verify-kernel-version-axis-identity.sh before warmup (arm-identity.txt), and result.json gains target.arm.
#   Not available with --target-build native, --backend-mode locality-aware, TLS or BENCHMARK_ALLOW_EXTERNAL_TARGET=1.
#
# Boot verification against this runner's database: [--boot-verify-only "<selector> ..."]
#   Runs the role preflight, database start, seed and seed check, then scripts/verify-kernel-version-axis-boot.sh
#   with the selectors against the same JDBC URL the measured arm gets. Writes boot-verify.log and boot-logs/, exits
#   with the verifier's code. No measurement and no result.json.
#
# Lab contracts: --contract fixed_contract_lab_* takes threads, connections, warmup, duration and endpoint from
#   scenarios/entity-read-by-id/scenario.json. It requires --claim-scope exploratory, the contract's profile and
#   BENCH_TOPOLOGY, and all three role hosts; explicit --threads, --connections, --warmup and --duration are refused.
#   result.json gains run_config.contract_id, run_config.track_id (BENCHMARK_TRACK_ID) and
#   run_config.metadata.hardware_profile.
#
# CPU affinity on a guest: --cpu-affinity and --client-cpu-affinity take CPU ids of the host the process runs on
#   (--client-cpu-affinity applies on the load-generator host when --loadgen-host is set). Inside a KVM guest
#   these are guest CPUs. They are NOT equivalent to the same flags on bare metal: a guest CPU is not a fixed
#   host CPU, the guest sees no SMT topology, so a guest cpuset can neither select physical cores nor keep two
#   pins off one core, and it isolates nothing from host threads. The flags then only partition the guest's own
#   vCPUs between processes in that guest. See docs/hardware-profiles.md -> lab-pve-vm-amd64.
#
# Orchestrates the entity-read-by-id E2E benchmark run:
#   1. Validate claim-scope
#   2. Start DB (Docker Compose)
#   3. Apply seed (psql entities.sql)
#   4. Verify seed (verify-seed.sh) — abort on failure
#   5. Capture env
#   6. Warmup (60s, discarded)
#   7. Measure (duration per claim-scope)
#   8. Write result artifact with transport_mode, seed_ref, claim_scope
#   9. Schema-validate result artifact

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
READINESS_LIB="${REPO_ROOT}/tools/bench/lib/readiness.sh"
if [[ ! -f "$READINESS_LIB" ]]; then
  echo "ERROR: readiness library not found: $READINESS_LIB" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$READINESS_LIB"
# shellcheck source=/dev/null
source "${REPO_ROOT}/tools/bench/lib/wrk-output.sh"

JFR_LIB="${REPO_ROOT}/tools/bench/lib/jfr.sh"
# shellcheck source=/dev/null
[[ -f "$JFR_LIB" ]] && source "$JFR_LIB"

RESOURCE_SAMPLER_LIB="${REPO_ROOT}/tools/bench/lib/resource-sampler.sh"
# shellcheck source=/dev/null
[[ -f "$RESOURCE_SAMPLER_LIB" ]] && source "$RESOURCE_SAMPLER_LIB"
# shellcheck source=/dev/null
source "${REPO_ROOT}/tools/bench/lib/thread-counters.sh"
OS_SAMPLER_LIB="${REPO_ROOT}/tools/bench/lib/os-sampler.sh"
# shellcheck source=/dev/null
[[ -f "$OS_SAMPLER_LIB" ]] && source "$OS_SAMPLER_LIB"
ROLE_HOSTS_LIB="${REPO_ROOT}/tools/bench/lib/role-hosts.sh"
if [[ ! -f "$ROLE_HOSTS_LIB" ]]; then
  echo "ERROR: role hosts library not found: $ROLE_HOSTS_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$ROLE_HOSTS_LIB"
WRK_OUTPUT_LIB="${REPO_ROOT}/tools/bench/lib/wrk-output.sh"
if [[ ! -f "$WRK_OUTPUT_LIB" ]]; then
  echo "ERROR: wrk output library not found: $WRK_OUTPUT_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$WRK_OUTPUT_LIB"

# Values taken from the environment, before defaults: a lab contract fixes these
# and refuses one that differs.
ENV_THREADS="${THREADS:-}"
ENV_CONNECTIONS="${CONNECTIONS:-}"
ENV_WARMUP="${WARMUP:-}"
ENV_ENDPOINT_PATH="${ENTITY_READ_ENDPOINT_PATH:-}"
CLI_WINDOW_FLAGS=()
TARGET_ARM="${BENCH_TARGET_ARM:-}"
BOOT_VERIFY_ONLY=""
BOOT_VERIFY_ONLY_SET=0
LAB_CONTRACT=0
ARM_ENV_FILE=""
ARM_PID_FILE=""
ARM_LOG_FILE=""
ARM_PROVENANCE_JSON=""

CLAIM_SCOPE="${CLAIM_SCOPE:-exploratory}"
PROFILE="${PROFILE:-dev-laptop}"
OUTPUT_DIR="${OUTPUT_DIR:-results/raw/entity-read-by-id/$(date +%Y%m%d-%H%M%S)}"
THREADS="${THREADS:-4}"
CONNECTIONS="${CONNECTIONS:-128}"
EXERIS_DB_POOL_MIN_SIZE="${EXERIS_DB_POOL_MIN_SIZE:-16}"
EXERIS_DB_POOL_MAX_SIZE="${EXERIS_DB_POOL_MAX_SIZE:-256}"
# Fail loud on an inconsistent pool pair instead of silently clamping. The kernel
# rejects min > max (IllegalArgumentException at bootstrap), but the more important
# hazard here is fairness: an ambient EXERIS_DB_POOL_MAX_SIZE leaking from a prior
# (e.g. constrained) run overrides max while min falls back to its default 16,
# producing both a crash AND a per-target pool divergence. Refuse to run rather
# than mask it — set BOTH vars (or neither) so every target shares one pool config.
if [[ "$EXERIS_DB_POOL_MIN_SIZE" =~ ^[0-9]+$ && "$EXERIS_DB_POOL_MAX_SIZE" =~ ^[0-9]+$ ]] \
   && (( EXERIS_DB_POOL_MIN_SIZE > EXERIS_DB_POOL_MAX_SIZE )); then
  echo "ERROR: EXERIS_DB_POOL_MIN_SIZE=${EXERIS_DB_POOL_MIN_SIZE} > EXERIS_DB_POOL_MAX_SIZE=${EXERIS_DB_POOL_MAX_SIZE}." >&2
  echo "       Likely an ambient EXERIS_DB_POOL_MAX_SIZE leaked from a prior run while min fell back to its default." >&2
  echo "       Set BOTH EXERIS_DB_POOL_MIN_SIZE and EXERIS_DB_POOL_MAX_SIZE consistently, or 'unset' both to use the matched defaults (16/256)." >&2
  exit 1
fi
# DB connection-acquisition timeout (ms). Defaults to 30000 to match Spring
# Hikari (~30 s) and Quarkus Agroal, so cold-start / latency-spike pool
# contention surfaces as latency on ALL targets instead of fail-fast
# connectionExhausted → HTTP 500 only on the kernel-backed targets (community /
# spring-on-exeris). This is a fairness leveler: without it the Exeris targets
# are handicapped at the harness layer, not the runtime layer. The constrained
# wrapper overrides this (it sets a short timeout on purpose, to tolerate
# transient queuing under CPU throttling) and that explicit value wins via :-.
#
# REGRESSION/BASELINE CALLOUT (docs/regression-policy.md): this default changed
# from "unset" (framework default) to 30000 and applies to ALL targets
# (community / spring / spring-on-exeris / quarkus), not just the kernel-backed
# ones. Any baseline captured BEFORE this default was introduced predates a
# harness-config change, so old-vs-new comparisons cross that change and are NOT
# directly comparable — re-capture the affected baselines rather than diffing
# across the boundary. Export an explicit EXERIS_DB_CONNECTION_TIMEOUT_MS to pin
# the prior behavior for a controlled before/after.
EXERIS_DB_CONNECTION_TIMEOUT_MS="${EXERIS_DB_CONNECTION_TIMEOUT_MS:-30000}"
WARMUP="${WARMUP:-60s}"
BACKEND_MODE="${BACKEND_MODE:-default-vt}"
TARGET_RUNTIME="${TARGET_RUNTIME:-auto}"
TARGET_BUILD="${TARGET_BUILD:-jvm}"
CPU_AFFINITY="${CPU_AFFINITY:-}"
CLIENT_CPU_AFFINITY="${CLIENT_CPU_AFFINITY:-}"
# Role hosts. Unset = the role runs on this host. Resolved after argument parsing
# by bench_roles_configure (tools/bench/lib/role-hosts.sh).
BENCH_SUT_HOST="${BENCH_SUT_HOST:-}"
BENCH_DB_HOST="${BENCH_DB_HOST:-}"
BENCH_LOADGEN_HOST="${BENCH_LOADGEN_HOST:-}"
BENCH_ROLES_FILE="${BENCH_ROLES_FILE:-}"
# Host part of the target URL and of the database URL. Both are the local host
# unless a role parameter moves the other end of that path to another host.
TARGET_HOST="localhost"
DB_HOST_ADDR="localhost"
PERF_STAT_REQUIRED="${BENCHMARK_REQUIRE_PERF_STAT:-0}"
BACKEND_EVIDENCE_REQUIRED="${BENCHMARK_REQUIRE_BACKEND_EVIDENCE:-0}"
ALLOW_EXTERNAL_DB="${BENCHMARK_ALLOW_EXTERNAL_DB:-0}"
LOCALITY_MODE_ENABLED="${BENCHMARK_ENABLE_LOCALITY_MODE:-0}"
BENCHMARK_LOCALITY_STRICT="${BENCHMARK_LOCALITY_STRICT:-0}"
SKIP_TARGET_BUILD="${BENCHMARK_SKIP_TARGET_BUILD:-0}"
ENTITY_READ_PREFLIGHT_TIMEOUT="${ENTITY_READ_PREFLIGHT_TIMEOUT:-60}"
# /health readiness does not imply the data endpoint is warm: under constrained
# CPU (e.g. 0.5 vCPU) the first /api/v1/users hit can transiently 500 while the
# request/persistence path finishes warming. Poll the data endpoint until it is
# actually serving 200, instead of aborting on a single early miss.
ENTITY_READ_PREFLIGHT_READY_SECONDS="${ENTITY_READ_PREFLIGHT_READY_SECONDS:-30}"
# JFR recording of the target during measurement (opt-in; default off so existing
# callers are unchanged). Community track is OSS, so the raw .jfr is kept as-is.
ENABLE_JFR="${BENCHMARK_ENABLE_JFR:-false}"
JFR_SETTINGS="${BENCHMARK_JFR_SETTINGS:-profile}"
ALLOW_EXTERNAL_TARGET="${BENCHMARK_ALLOW_EXTERNAL_TARGET:-0}"
TARGET_PORT="${BENCHMARK_TARGET_PORT:-8080}"
DURATION_OVERRIDE=""
CONTRACT_NAME=""
# Load driver. wrk (default) drives H1 over wrk.lua and yields a full latency
# distribution (p50/p75/p90/p99). h2load drives H1 (--h1 -m 1, mirrors the wrk
# contract) or H2c (-m N) and yields throughput + min/max/mean/sd only — h2load
# has NO percentile output, so p50/p75/p90/p99 are recorded as null (honest, not
# faked). wrk2/k6 are handled by their own runners (run-wrk2.sh / run-k6.sh).
DRIVER="${DRIVER:-wrk}"
# Transport axis when DRIVER=h2load. h1 = cleartext HTTP/1.1 (loopback-h1),
# h2c = the "HTTP/2, no --h1" axis. Its real wire protocol depends on the endpoint
# scheme: cleartext http:// -> true h2c (loopback-h2c); TLS https:// -> h2 over TLS
# via ALPN (loopback-h2-tls). h2c is exploratory-only per
# scenarios/entity-read-by-id/h2load.flags (not comparable to H1 or wrk).
H2LOAD_AXIS="${ENTITY_READ_H2LOAD_AXIS:-h1}"
H2LOAD_AXIS_LABEL="$H2LOAD_AXIS"   # human label, refined once TLS state is known
H2LOAD_H2C_MAX_CONCURRENT_STREAMS="${H2LOAD_H2C_MAX_CONCURRENT_STREAMS:-10}"
# TLS toggle. When the guided launcher (or any caller) sets BENCHMARK_TLS_ENABLED=1
# the managed target is launched with TLS (it inherits EXERIS_SSL_ENABLED /
# EXERIS_TRANSPORT_CERT_PATH from the environment), so the client must speak https
# and tolerate the self-signed smoke cert. Default (unset/0) is plain HTTP — byte
# identical to the pre-toggle behavior.
TLS_ENABLED="${BENCHMARK_TLS_ENABLED:-0}"
if [[ "$TLS_ENABLED" == "1" ]]; then TARGET_SCHEME="https"; CURL_INSECURE_OPT="-k"; else TARGET_SCHEME="http"; CURL_INSECURE_OPT=""; fi
BASE_URL_FROM_ENV="${BASE_URL:-}"
BASE_URL="${BASE_URL:-${TARGET_SCHEME}://localhost:${TARGET_PORT}}"
# Endpoint path the load driver actually requests. Defaults to the aggregate read
# (/api/v1/users) - byte-identical to the historical hard-coded behavior, so every
# existing caller is unchanged. The constrained single-read matrix sets
# ENTITY_READ_ENDPOINT_PATH=/api/v1/user?id=1 (the constrained wrapper derives it
# from the fixed contract's `endpoint`), so preflight, warmup, and the measurement
# window all hit the same path. For wrk the request path is chosen inside wrk.lua,
# so it is forwarded via WRK_REQUEST_PATH (the command-line URL only pins host:port
# for wrk); h2load and the curl preflight use the path in the URL directly.
ENTITY_READ_ENDPOINT_PATH="${ENTITY_READ_ENDPOINT_PATH:-/api/v1/users}"
case "$ENTITY_READ_ENDPOINT_PATH" in
  /*) ;;
  *) echo "ERROR: ENTITY_READ_ENDPOINT_PATH must be an absolute path starting with '/' (got: '$ENTITY_READ_ENDPOINT_PATH')" >&2; exit 1 ;;
esac
export WRK_REQUEST_PATH="$ENTITY_READ_ENDPOINT_PATH"
SCENARIO_DIR="scenarios/entity-read-by-id"
DB_COMPOSE_FILE="runtime/compose/entity-read-by-id-db.yml"
# Backend container network mode (fairness gate). entity-read-by-id is a CROSS-STACK
# comparison (exeris vs spring vs quarkus against the same Postgres), so bridge/NAT
# taxes chattier runtimes asymmetrically. DB_HOST_NETWORK=1 (or BENCH_BACKEND_NETWORK=host)
# layers the host-net override so the DB shares the host network. Recorded in result.json.
# DB network override selection (both host modes share the host network; only cpuset differs):
#   BENCH_DB_TUNED=1  -> tuned override = host-net + PG cpuset isolation (the tuned-PG baseline).
#   DB_HOST_NETWORK=1 -> plain host-net override = host-net, NO cpuset.
# BENCH_DB_TUNED takes precedence: without this, a constrained/tuned run that also sets
# DB_HOST_NETWORK=1 would recreate the DB via the plain host-net override and SILENTLY DROP the
# cpuset isolation, reintroducing PG<->app core contention. `compose_db up -d` is idempotent, so
# once the tuned override is applied the per-run re-invocations are no-ops (no DB churn).
if [[ "${BENCH_DB_TUNED:-0}" == "1" ]]; then
  DB_COMPOSE_HOSTNET_OVERRIDE="runtime/compose/entity-read-by-id-db.tuned.yml"
  BACKEND_NETWORK_MODE="host"
elif [[ "${DB_HOST_NETWORK:-0}" == "1" || "${BENCH_BACKEND_NETWORK:-}" == "host" ]]; then
  DB_COMPOSE_HOSTNET_OVERRIDE="runtime/compose/entity-read-by-id-db.host-net.yml"
  BACKEND_NETWORK_MODE="host"
else
  DB_COMPOSE_HOSTNET_OVERRIDE="runtime/compose/entity-read-by-id-db.host-net.yml"
  BACKEND_NETWORK_MODE="bridge"
fi
DB_INIT_SQL_FILE="${REPO_ROOT}/runtime/compose/entity-read-by-id-init.sql"
TARGET_MODULE_POM_COMMUNITY="targets/exeris-community-app/pom.xml"
TARGET_JAR_GLOB_COMMUNITY="targets/exeris-community-app/target/exeris-community-app-*.jar"
TARGET_NATIVE_BIN_GLOB_COMMUNITY="targets/exeris-community-app/target/exeris-community-app"
TARGET_APP_NAME_COMMUNITY="exeris-community-app"
TARGET_MODULE_POM_LOCALITY="targets/exeris-community-app-locality/pom.xml"
TARGET_JAR_GLOB_LOCALITY="targets/exeris-community-app-locality/target/exeris-community-app-locality-*.jar"
TARGET_NATIVE_BIN_GLOB_LOCALITY="targets/exeris-community-app-locality/target/exeris-community-app-locality"
TARGET_APP_NAME_LOCALITY="exeris-community-app-locality"
TARGET_MODULE_POM_SPRING="targets/spring-benchmark-app/pom.xml"
TARGET_JAR_GLOB_SPRING="targets/spring-benchmark-app/target/spring-benchmark-app-*.jar"
TARGET_NATIVE_BIN_GLOB_SPRING="targets/spring-benchmark-app/target/spring-benchmark-app"
TARGET_APP_NAME_SPRING="spring-benchmark-app"
# Spring MVC hosted on exeris-spring-runtime (Compat Mode) — distinct module from the
# Tomcat/Axon spring-benchmark-app. The jar shares the spring-benchmark-app artifact name
# but lives under a different module path, so the glob below is unambiguous.
TARGET_MODULE_POM_SPRING_ON_EXERIS="targets/exeris-spring-runtime-app-comp/pom.xml"
TARGET_JAR_GLOB_SPRING_ON_EXERIS="targets/exeris-spring-runtime-app-comp/target/spring-benchmark-app-*.jar"
TARGET_NATIVE_BIN_GLOB_SPRING_ON_EXERIS="targets/exeris-spring-runtime-app-comp/target/spring-benchmark-app"
TARGET_APP_NAME_SPRING_ON_EXERIS="exeris-spring-runtime-app-comp"
TARGET_MODULE_POM_QUARKUS="targets/quarkus-benchmark-app/pom.xml"
TARGET_JAR_GLOB_QUARKUS="targets/quarkus-benchmark-app/target/quarkus-benchmark-app-*-runner.jar"
TARGET_NATIVE_BIN_GLOB_QUARKUS="targets/quarkus-benchmark-app/target/quarkus-benchmark-app-*-runner"
TARGET_APP_NAME_QUARKUS="quarkus-benchmark-app"
# Quarkus "tuned" target: pure-JDBC (no ORM) + native epoll transport + native BoringSSL
# TLS; counterpart of default-Quarkus quarkus-hibernate. Distinct module/target dir
# (quarkus-benchmark-app-tuned) keeps its jar glob from matching the Hibernate
# quarkus-benchmark-app jar.
TARGET_MODULE_POM_QUARKUS_TUNED="targets/quarkus-benchmark-app-tuned/pom.xml"
TARGET_JAR_GLOB_QUARKUS_TUNED="targets/quarkus-benchmark-app-tuned/target/quarkus-benchmark-app-tuned-*-runner.jar"
TARGET_NATIVE_BIN_GLOB_QUARKUS_TUNED="targets/quarkus-benchmark-app-tuned/target/quarkus-benchmark-app-tuned-*-runner"
TARGET_APP_NAME_QUARKUS_TUNED="quarkus-benchmark-app-tuned"
# Quarkus JBS-repro target: pure-JDBC like quarkus-tuned but built WITHOUT netty native
# epoll transport and WITHOUT netty-tcnative BoringSSL on the classpath (pure JDK NIO +
# JSSE). Isolated sibling used to reproduce the C2xLoom Jackson-serialize SIGSEGV under
# h2-over-TLS; NOT a benchmark-grade target. Kept off the comparative path on purpose.
TARGET_MODULE_POM_QUARKUS_JDBC_JSSE="targets/quarkus-benchmark-app-jdbc-jsse/pom.xml"
TARGET_JAR_GLOB_QUARKUS_JDBC_JSSE="targets/quarkus-benchmark-app-jdbc-jsse/target/quarkus-benchmark-app-jdbc-jsse-*-runner.jar"
TARGET_NATIVE_BIN_GLOB_QUARKUS_JDBC_JSSE="targets/quarkus-benchmark-app-jdbc-jsse/target/quarkus-benchmark-app-jdbc-jsse-*-runner"
TARGET_APP_NAME_QUARKUS_JDBC_JSSE="quarkus-benchmark-app-jdbc-jsse"
TARGET_MODULE_POM="$TARGET_MODULE_POM_COMMUNITY"
TARGET_JAR_GLOB="$TARGET_JAR_GLOB_COMMUNITY"
TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_COMMUNITY"
TARGET_APP_NAME="$TARGET_APP_NAME_COMMUNITY"
TARGET_RUNTIME_EFFECTIVE="community"
CAPTURE_DB_DIAGNOSTICS_SCRIPT="$SCENARIO_DIR/capture-db-diagnostics.sh"
DB_PORT="${DB_PORT:-5432}"
TARGET_APP_LOG=""
TARGET_APP_PID=""
TARGET_APP_STARTED=0
TARGET_PID_FILE="/tmp/${TARGET_APP_NAME}-benchmark.pid"
COMPOSE_BIN=""
DB_LAUNCH_MODE=""
DB_CONTAINER_NAME="exeris-benchmark-db"
DB_MANAGED=0

CONTRACT_FIXED_THREADS=4
CONTRACT_FIXED_CONNECTIONS=128
CONTRACT_FIXED_WARMUP_SECONDS=60
CONTRACT_FIXED_DURATION_SECONDS=120
CONTRACT_FIXED_PROFILE="perf-box-amd64"
CONTRACT_FIXED_CLAIM_SCOPE="comparison-eligible"

# --- GraalVM auto-resolution for native builds ----------------------------
# A native build (mvn -Pnative) needs a GraalVM whose JDK MAJOR matches the
# target's required Java version — preview features (this app uses
# --enable-preview) only compile on the exact same major. The ambient JAVA_HOME
# is often a plain JDK, so resolve a matching GraalVM and scope it to the build.
graalvm_major() {
  local home="$1" v=""
  if [[ -r "$home/release" ]]; then
    v="$(awk -F'"' '/^JAVA_VERSION=/{print $2; exit}' "$home/release" 2>/dev/null)"
  fi
  if [[ -z "$v" && -x "$home/bin/java" ]]; then
    v="$("$home/bin/java" -version 2>&1 | head -1 | sed -E 's/.*version "([0-9]+).*/\1/')"
  fi
  v="${v%%.*}"
  printf '%s\n' "$v"
}

# resolve_graalvm_home <want_major> -> prints a GraalVM home with native-image and
# (if want_major non-empty) matching JDK major. Precedence: BENCHMARK_GRAALVM_HOME,
# GRAALVM_HOME, sdkman candidates, native-image on PATH.
resolve_graalvm_home() {
  local want="$1" cand best=""
  for cand in "${BENCHMARK_GRAALVM_HOME:-}" "${GRAALVM_HOME:-}"; do
    [[ -n "$cand" && -x "$cand/bin/native-image" ]] || continue
    if [[ -z "$want" || "$(graalvm_major "$cand")" == "$want" ]]; then
      printf '%s\n' "$cand"; return 0
    fi
  done
  for cand in "$HOME"/.sdkman/candidates/java/*/; do
    cand="${cand%/}"
    [[ -x "$cand/bin/native-image" ]] || continue
    if [[ -z "$want" || "$(graalvm_major "$cand")" == "$want" ]]; then
      best="$cand"
    fi
  done
  if [[ -n "$best" ]]; then printf '%s\n' "$best"; return 0; fi
  if command -v native-image >/dev/null 2>&1; then
    cand="$(dirname "$(dirname "$(command -v native-image)")")"
    if [[ -z "$want" || "$(graalvm_major "$cand")" == "$want" ]]; then
      printf '%s\n' "$cand"; return 0
    fi
  fi
  return 1
}

# List GraalVM homes + majors found, for diagnostics on failure.
list_graalvm_candidates() {
  local cand
  for cand in "$HOME"/.sdkman/candidates/java/*/; do
    cand="${cand%/}"
    [[ -x "$cand/bin/native-image" ]] && printf '    %s (Java %s)\n' "$cand" "$(graalvm_major "$cand")"
  done
}

require_positive_int() {
  local name="$1"
  local value="$2"
  if ! [[ "$value" =~ ^[0-9]+$ ]] || [[ "$value" -le 0 ]]; then
    echo "ERROR: $name must be a positive integer (got: $value)" >&2
    exit 1
  fi
}

require_duration_seconds() {
  local name="$1"
  local value="$2"
  if ! [[ "$value" =~ ^[0-9]+s$ ]]; then
    echo "ERROR: $name must match <N>s (got: $value)" >&2
    exit 1
  fi
}

to_us() {
  local token="$1"
  if [[ -z "$token" ]]; then
    echo ""
    return 0
  fi

  if [[ "$token" =~ ^([0-9]*\.?[0-9]+)(us|ms|s)$ ]]; then
    local value="${BASH_REMATCH[1]}"
    local unit="${BASH_REMATCH[2]}"
    LC_ALL=C awk -v v="$value" -v u="$unit" 'BEGIN {
      if (u == "us") {
        printf "%.6f", v
      } else if (u == "ms") {
        printf "%.6f", v * 1000
      } else if (u == "s") {
        printf "%.6f", v * 1000000
      }
    }'
    return 0
  fi

  echo ""
}

assert_contract_match() {
  local flag_name="$1"
  local actual="$2"
  local expected="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: --contract $CONTRACT_NAME requires $flag_name=$expected (got: $actual)" >&2
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --contract) CONTRACT_NAME="$2"; shift 2 ;;
    --claim-scope) CLAIM_SCOPE="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --threads) THREADS="$2"; CLI_WINDOW_FLAGS+=(--threads); shift 2 ;;
    --connections) CONNECTIONS="$2"; CLI_WINDOW_FLAGS+=(--connections); shift 2 ;;
    --duration) DURATION_OVERRIDE="$2"; CLI_WINDOW_FLAGS+=(--duration); shift 2 ;;
    --warmup) WARMUP="$2"; CLI_WINDOW_FLAGS+=(--warmup); shift 2 ;;
    --target-arm) TARGET_ARM="${2:?--target-arm needs a target id}"; shift 2 ;;
    --boot-verify-only) BOOT_VERIFY_ONLY="${2-}"; BOOT_VERIFY_ONLY_SET=1; shift 2 ;;
    --backend-mode) BACKEND_MODE="$2"; shift 2 ;;
    --driver) DRIVER="$2"; shift 2 ;;
    --h2load-axis) H2LOAD_AXIS="$2"; shift 2 ;;
    --target-runtime) TARGET_RUNTIME="$2"; shift 2 ;;
    --target-build) TARGET_BUILD="$2"; shift 2 ;;
    --cpu-affinity) CPU_AFFINITY="$2"; shift 2 ;;
    --client-cpu-affinity) CLIENT_CPU_AFFINITY="$2"; shift 2 ;;
    --sut-host) BENCH_SUT_HOST="$2"; shift 2 ;;
    --db-host) BENCH_DB_HOST="$2"; shift 2 ;;
    --loadgen-host) BENCH_LOADGEN_HOST="$2"; shift 2 ;;
    --roles-file) BENCH_ROLES_FILE="$2"; shift 2 ;;
    -h|--help) awk 'NR >= 4 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    --enable-jfr) ENABLE_JFR="true"; shift ;;
    --no-jfr) ENABLE_JFR="false"; shift ;;
    --jfr-settings) JFR_SETTINGS="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# Lab contract: the window, the concurrency and the endpoint come from the
# scenario's contract, so none of them can be given separately.
if [[ "$CONTRACT_NAME" == fixed_contract_lab_* ]]; then
  LAB_CONTRACT=1
  SCENARIO_FILE="${REPO_ROOT}/scenarios/entity-read-by-id/scenario.json"
  LAB_CONTRACT_JSON="$(jq -ce --arg id "$CONTRACT_NAME" '.fixed_contracts[$id] // empty' "$SCENARIO_FILE")" || {
    echo "ERROR: contract '$CONTRACT_NAME' is not defined in $SCENARIO_FILE" >&2
    exit 1
  }
  lab_field() { jq -r --arg f "$1" '.[$f] // empty' <<<"$LAB_CONTRACT_JSON" | tr -d '\r'; }
  if [[ ${#CLI_WINDOW_FLAGS[@]} -gt 0 ]]; then
    echo "ERROR: --contract $CONTRACT_NAME fixes threads, connections, warmup and duration; ${CLI_WINDOW_FLAGS[0]} is not allowed with it" >&2
    exit 1
  fi
  LAB_THREADS="$(lab_field threads)"
  LAB_CONNECTIONS="$(lab_field connections)"
  LAB_WARMUP="$(lab_field warmup_seconds)s"
  LAB_DURATION="$(lab_field duration_seconds)s"
  LAB_ENDPOINT="$(lab_field endpoint)"
  LAB_ENDPOINT="${LAB_ENDPOINT#* }"
  for _pair in "THREADS:${ENV_THREADS}:${LAB_THREADS}" "CONNECTIONS:${ENV_CONNECTIONS}:${LAB_CONNECTIONS}" \
               "WARMUP:${ENV_WARMUP}:${LAB_WARMUP}" "ENTITY_READ_ENDPOINT_PATH:${ENV_ENDPOINT_PATH}:${LAB_ENDPOINT}"; do
    IFS=':' read -r _name _given _fixed <<<"$_pair"
    if [[ -n "$_given" && "$_given" != "$_fixed" ]]; then
      echo "ERROR: --contract $CONTRACT_NAME requires ${_name}=${_fixed} (got from the environment: ${_given})" >&2
      exit 1
    fi
  done
  THREADS="$LAB_THREADS"
  CONNECTIONS="$LAB_CONNECTIONS"
  WARMUP="$LAB_WARMUP"
  DURATION_OVERRIDE="$LAB_DURATION"
  ENTITY_READ_ENDPOINT_PATH="$LAB_ENDPOINT"
  export WRK_REQUEST_PATH="$ENTITY_READ_ENDPOINT_PATH"
  assert_contract_match "--profile" "$PROFILE" "$(lab_field required_profile)"
  assert_contract_match "BENCH_TOPOLOGY" "${BENCH_TOPOLOGY:-}" "$(lab_field required_topology)"
  assert_contract_match "--claim-scope" "$CLAIM_SCOPE" "exploratory"
fi

# Hardware-profile policy: the profile's direct-run claim scope and its topology
# rule are checked before anything is built, started or captured.
HARDWARE_PROFILE_POLICY_LIB="${REPO_ROOT}/tools/bench/lib/hardware-profile-policy.sh"
if [[ ! -f "$HARDWARE_PROFILE_POLICY_LIB" ]]; then
  echo "ERROR: hardware profile policy library not found: $HARDWARE_PROFILE_POLICY_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$HARDWARE_PROFILE_POLICY_LIB"
assert_claim_scope_allowed_for_profile "$PROFILE" "$CLAIM_SCOPE" || exit 1
assert_topology_allowed_for_profile "$PROFILE" "${BENCH_TOPOLOGY:-}" || exit 1
if [[ "${BENCH_TOPOLOGY:-}" == "single-guest-loopback" ]]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/tools/bench/lib/guest-window.sh"
  if [[ -z "$CPU_AFFINITY" || -z "$CLIENT_CPU_AFFINITY" || -z "${BENCH_DB_CPUSET:-}" || "${BENCH_DB_RUNTIME:-}" != "native" ]]; then
    echo "ERROR: topology single-guest-loopback needs --cpu-affinity, --client-cpu-affinity, BENCH_DB_CPUSET and BENCH_DB_RUNTIME=native, so that each role has its own CPUs" >&2
    exit 1
  fi
fi

if [[ "$BOOT_VERIFY_ONLY_SET" == "1" ]]; then
  if [[ -z "${BOOT_VERIFY_ONLY// }" ]]; then
    echo "ERROR: --boot-verify-only needs at least one selector (arm letter, target id or declared leg)" >&2
    exit 1
  fi
  if [[ -n "$TARGET_ARM" ]]; then
    echo "ERROR: --boot-verify-only boots the arms named by its selectors; it cannot be combined with --target-arm" >&2
    exit 1
  fi
fi

# Kernel-version axis arm: the manifest fixes its port, jar and JDK.
if [[ -n "$TARGET_ARM" ]]; then
  if [[ "$TARGET_BUILD" == "native" ]]; then
    echo "ERROR: --target-arm cannot be combined with --target-build native" >&2; exit 1
  fi
  if [[ "$BACKEND_MODE" == "locality-aware" ]]; then
    echo "ERROR: --target-arm cannot be combined with --backend-mode locality-aware" >&2; exit 1
  fi
  if [[ "$TLS_ENABLED" == "1" ]]; then
    echo "ERROR: --target-arm cannot be combined with TLS (BENCHMARK_TLS_ENABLED=1)" >&2; exit 1
  fi
  if [[ "$ALLOW_EXTERNAL_TARGET" == "1" ]]; then
    echo "ERROR: --target-arm cannot be combined with BENCHMARK_ALLOW_EXTERNAL_TARGET=1: the runner starts the arm it measures" >&2; exit 1
  fi
  if [[ "$TARGET_RUNTIME" != "auto" && "$TARGET_RUNTIME" != "community" ]]; then
    echo "ERROR: --target-arm is a Community arm; --target-runtime $TARGET_RUNTIME cannot be combined with it" >&2; exit 1
  fi
  if [[ -n "$BASE_URL_FROM_ENV" ]]; then
    echo "ERROR: BASE_URL is set in the environment; with --target-arm the URL follows the arm's port. Unset BASE_URL." >&2; exit 1
  fi
  ARM_MANIFEST="${REPO_ROOT}/runtime/drivers/kernel-version-axis-arms.json"
  ARM_JSON="$(jq -ce --arg id "$TARGET_ARM" '.arms[] | select(.target_id == $id)' "$ARM_MANIFEST")" || {
    echo "ERROR: --target-arm '$TARGET_ARM' is not a target_id in $ARM_MANIFEST" >&2; exit 1
  }
  arm_json_field() { jq -r --arg f "$1" '.[$f]' <<<"$ARM_JSON" | tr -d '\r'; }
  ARM_NAME="$(arm_json_field arm)"
  ARM_JAR="$(arm_json_field staged_jar)"
  ARM_JDK_HOME_VAR="$(arm_json_field jdk_home_var)"
  TARGET_PORT="$(arm_json_field port)"
  BASE_URL="${TARGET_SCHEME}://localhost:${TARGET_PORT}"
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/tools/bench/lib/target-arm.sh"
  if [[ -n "$BENCH_ROLES_FILE" ]]; then
    bench_roles_load_file "$BENCH_ROLES_FILE" || exit 1
  fi
  # With the runner on the load-generator host the SUT host answers these after the role preflight.
  if [[ "${BENCH_ORCHESTRATOR_ROLE:-sut}" == "sut" ]]; then
    bench_arm_resolve "$REPO_ROOT" "$ARM_JSON" || exit 1
    # env.json, jcmd and every other JDK call of this run see the arm's JDK.
    export JAVA_HOME="$ARM_JAVA_HOME" PATH="$ARM_JAVA_HOME/bin:$PATH"
  fi
  ARM_LOG_FILE="/tmp/exeris-${TARGET_ARM}-${TARGET_PORT}.log"
  # An arm gets no connection-acquisition timeout from the harness, as on the
  # kernel-version-axis path that launches both arms of a leg.
  unset EXERIS_DB_CONNECTION_TIMEOUT_MS
fi

# Role placement. With no role parameter set this resolves to "all local" and
# changes nothing below. Otherwise the runner is on the SUT host, and the
# database and/or the load driver run on the named hosts; or, with
# BENCH_ORCHESTRATOR_ROLE=loadgen, the runner is on the load-generator host.
bench_roles_configure "$REPO_ROOT" || exit 1
# BENCH_SYSCALL_WINDOW_SECONDS=N: after the measurement and its collection, a load of its own under which
# the target's system calls are counted for N seconds. The measurement window is not touched.
SYSCALL_WINDOW_SECONDS="${BENCH_SYSCALL_WINDOW_SECONDS:-0}"
if [[ ! "$SYSCALL_WINDOW_SECONDS" =~ ^[0-9]+$ ]] || [[ "$SYSCALL_WINDOW_SECONDS" != "0" && ( "$BENCH_ROLE_SUT_REMOTE" != "1" || "$DRIVER" != "wrk" ) ]]; then
  echo "ERROR: BENCH_SYSCALL_WINDOW_SECONDS takes whole seconds and needs BENCH_ORCHESTRATOR_ROLE=loadgen and --driver wrk." >&2
  exit 1
fi
if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
  if [[ -z "$TARGET_ARM" && "$BOOT_VERIFY_ONLY_SET" != "1" ]]; then
    echo "ERROR: BENCH_ORCHESTRATOR_ROLE=loadgen measures a kernel-version axis arm only: set --target-arm." >&2
    exit 1
  fi
  if [[ "$ENABLE_JFR" == "true" || "${BENCH_OS_SIDECARS:-0}" == "1" || "$BACKEND_EVIDENCE_REQUIRED" == "1" ]]; then
    echo "ERROR: --enable-jfr, BENCH_OS_SIDECARS=1 and BENCHMARK_REQUIRE_BACKEND_EVIDENCE=1 need the runner on the SUT host (BENCH_ORCHESTRATOR_ROLE=sut)." >&2
    exit 1
  fi
  if [[ -n "${JAVA_TOOL_OPTIONS:-}${JDK_JAVA_OPTIONS:-}" ]]; then
    echo "ERROR: JAVA_TOOL_OPTIONS / JDK_JAVA_OPTIONS are not passed on to the SUT host; unset them or use EXERIS_JAVA_OPTS." >&2
    exit 1
  fi
fi
if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
  if [[ "$CLAIM_SCOPE" != "exploratory" ]]; then
    echo "ERROR: a run with a role on another host is exploratory-only (got --claim-scope $CLAIM_SCOPE): no contract of this runner is defined for a network path between the roles." >&2
    exit 1
  fi
  if [[ "$TLS_ENABLED" == "1" ]]; then
    echo "ERROR: BENCHMARK_TLS_ENABLED=1 is not supported with a role on another host." >&2
    exit 1
  fi
  if [[ "$DRIVER" != "wrk" ]]; then
    echo "ERROR: a run with a role on another host supports --driver wrk only (got: $DRIVER)." >&2
    exit 1
  fi
  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    if [[ "$PERF_STAT_REQUIRED" == "1" || "${BENCHMARK_CAPTURE_PERF_STAT:-0}" == "1" ]]; then
      echo "ERROR: perf-stat capture wraps the local load driver and is not supported with --loadgen-host." >&2
      exit 1
    fi
    if [[ -n "$BASE_URL_FROM_ENV" ]]; then
      echo "ERROR: BASE_URL is set in the environment and --loadgen-host is set; the target URL is derived from --sut-host. Unset BASE_URL." >&2
      exit 1
    fi
    if [[ "$ALLOW_EXTERNAL_TARGET" == "1" ]]; then
      echo "ERROR: BENCHMARK_ALLOW_EXTERNAL_TARGET=1 is not supported with --loadgen-host: the runner must start the target it measures." >&2
      exit 1
    fi
    TARGET_HOST="$BENCH_ROLE_SUT_ADDR"
    BASE_URL="${TARGET_SCHEME}://${TARGET_HOST}:${TARGET_PORT}"
  fi
  if [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]]; then
    if [[ "$DB_PORT" != "5432" ]]; then
      echo "ERROR: --db-host runs PostgreSQL with host networking on port 5432; DB_PORT=$DB_PORT cannot be honoured." >&2
      exit 1
    fi
    if [[ "$ALLOW_EXTERNAL_DB" == "1" ]]; then
      echo "ERROR: BENCHMARK_ALLOW_EXTERNAL_DB=1 is not supported with --db-host: the database role is started from its checkout." >&2
      exit 1
    fi
    # The pgjdbc normalisation is mandatory on this path; only the URL host changes.
    for _pgjdbc_key in preferQueryMode prepareThreshold defaultRowFetchSize adaptiveFetch; do
      if [[ -n "${BENCH_PGJDBC_FAIR_PARAMS:-}" && "&${BENCH_PGJDBC_FAIR_PARAMS}" != *"&${_pgjdbc_key}="* ]]; then
        echo "ERROR: BENCH_PGJDBC_FAIR_PARAMS omits '${_pgjdbc_key}'; with --db-host the four pgjdbc parameters (preferQueryMode, prepareThreshold, defaultRowFetchSize, adaptiveFetch) are mandatory." >&2
        exit 1
      fi
    done
    if [[ -n "${BENCH_DB_CPUSET:-}" || "${BENCH_DB_TUNED:-0}" == "1" ]]; then
      echo "NOTE: [roles] BENCH_DB_CPUSET / the tuned override's container cpuset is not applied on the database host; the difference from the tuned-PG baseline is recorded in role-topology.json."
    fi
    DB_HOST_ADDR="$BENCH_ROLE_DB_ADDR"
    # Host networking on the database host: a published bridge port would put a
    # NAT/userland forwarder in the query path.
    DB_COMPOSE_HOSTNET_OVERRIDE="runtime/compose/entity-read-by-id-db.host-net.yml"
    BACKEND_NETWORK_MODE="host"
    export PGHOST="$DB_HOST_ADDR" PGPORT="$DB_PORT"
  fi
  # No proxy for any HTTP client the runner itself starts (readiness, preflight).
  export NO_PROXY="*" no_proxy="*"
fi

case "$BACKEND_MODE" in
  default-vt|locality-aware)
    ;;
  *)
    echo "ERROR: --backend-mode must be default-vt or locality-aware (got: $BACKEND_MODE)" >&2
    exit 1
    ;;
esac

case "$TARGET_RUNTIME" in
  auto|community|locality|spring|spring-runtime-on-exeris|quarkus|quarkus-tuned|quarkus-jdbc|quarkus-jdbc-jsse)
    ;;
  *)
    echo "ERROR: --target-runtime must be auto, community, locality, spring, spring-runtime-on-exeris, quarkus, or quarkus-tuned (legacy: quarkus-jdbc) (got: $TARGET_RUNTIME)" >&2
    exit 1
    ;;
esac

case "$TARGET_BUILD" in
  jvm|native)
    ;;
  *)
    echo "ERROR: --target-build must be jvm or native (got: $TARGET_BUILD)" >&2
    exit 1
    ;;
esac

# --- Load-driver resolution ------------------------------------------------
# Derive the tool/transport/protocol labels up front so env capture and every
# result artifact stamp the driver that ACTUALLY ran. This runner is wrk- and
# wrk + h2load measured inline; wrk2 is launched-then-DELEGATED to run-wrk2.sh for
# the CO-free latency measurement (this script does not reimplement its semantics).
# k6 still has its own dedicated runner (different output/parser).
case "$DRIVER" in
  wrk)
    TOOL_NAME="wrk"
    TRANSPORT_MODE="loopback-h1"
    PROTOCOL="h1"
    BENCHMARK_FAMILY="runtime-wrk"
    ;;
  h2load)
    if ! command -v h2load >/dev/null 2>&1; then
      echo "ERROR: --driver h2load requires the h2load command (nghttp2)" >&2
      exit 1
    fi
    case "$H2LOAD_AXIS" in
      h1)
        TRANSPORT_MODE="loopback-h1"
        PROTOCOL="h1"
        H2LOAD_AXIS_LABEL="h1 (cleartext)"
        ;;
      h2c)
        # H2c is exploratory-only and NOT comparable to H1 or to wrk results
        # (scenarios/entity-read-by-id/h2load.flags). Refuse to mint a
        # comparison-eligible artifact over it.
        if [[ "$CLAIM_SCOPE" == "comparison-eligible" ]]; then
          echo "ERROR: --driver h2load --h2load-axis h2c is exploratory-only (not comparable to H1/wrk); use --claim-scope exploratory." >&2
          exit 1
        fi
        # The h2load "h2c" axis means "HTTP/2, no --h1". transport_mode is the schema
        # enum value (loopback-h2) for both; TLS vs cleartext is orthogonal and is
        # carried by the `tls` field, NOT by faking an "h2c" transport label when the
        # endpoint is actually TLS. The human axis label below reflects the real wire.
        #   - cleartext http://  -> true h2c (prior-knowledge)
        #   - TLS      https:// -> h2 negotiated via ALPN
        # The post-load ALPN-fallback guard below still fails the run if the server
        # did NOT actually negotiate h2, so an H1-only target can never be H2.
        TRANSPORT_MODE="loopback-h2"
        PROTOCOL="h2"
        if [[ "$TLS_ENABLED" == "1" ]]; then
          H2LOAD_AXIS_LABEL="h2 (TLS/ALPN)"
        else
          H2LOAD_AXIS_LABEL="h2c (cleartext prior-knowledge)"
        fi
        ;;
      *)
        echo "ERROR: --h2load-axis must be h1 or h2c (got: $H2LOAD_AXIS)" >&2
        exit 1
        ;;
    esac
    # h2load H1 vs wrk H1 are NOT directly comparable without a cross-driver
    # caveat; the comparison-eligible contract is wrk-defined, so block the mix.
    if [[ "$CLAIM_SCOPE" == "comparison-eligible" ]]; then
      echo "ERROR: --driver h2load is not comparison-eligible (the fixed contract is wrk-defined; h2load H1 vs wrk H1 needs a cross-driver caveat). Use --claim-scope exploratory." >&2
      exit 1
    fi
    TOOL_NAME="h2load"
    BENCHMARK_FAMILY="runtime-h2load"
    ;;
  wrk2)
    # wrk2 is a CO-free sub-saturation LATENCY experiment (HTTP/1.1). This runner
    # does not reimplement it: it launches the target + seeds the DB as usual, then
    # DELEGATES the measurement phase to scripts/run-wrk2.sh (saturation-discovery
    # -> warmup -> wrk2 fixed -R, HdrHistogram), and reads back its result. wrk2
    # needs both wrk (discovery/warmup) and wrk2 (measurement).
    if ! command -v wrk2 >/dev/null 2>&1 || ! command -v wrk >/dev/null 2>&1; then
      echo "ERROR: --driver wrk2 requires both wrk2 and wrk in PATH (wrk drives saturation discovery + warmup)." >&2
      exit 1
    fi
    # CO-free latency at a sub-saturation rate is a different measurement than the
    # wrk-defined throughput contract; never mint a comparison-eligible artifact.
    if [[ "$CLAIM_SCOPE" == "comparison-eligible" ]]; then
      echo "ERROR: --driver wrk2 is exploratory-only (CO-free sub-saturation latency, not the wrk-defined throughput contract). Use --claim-scope exploratory." >&2
      exit 1
    fi
    TOOL_NAME="wrk2"
    TRANSPORT_MODE="loopback-h1"
    PROTOCOL="h1"
    BENCHMARK_FAMILY="runtime-wrk2"
    ;;
  k6)
    echo "ERROR: --driver k6 is not supported by this runner. Use scripts/run-k6.sh." >&2
    exit 1
    ;;
  *)
    echo "ERROR: --driver must be wrk, h2load, or wrk2 (got: $DRIVER)" >&2
    exit 1
    ;;
esac

if [[ "$LAB_CONTRACT" == "1" && "${BENCH_TOPOLOGY:-}" != "single-guest-loopback" ]]; then
  if [[ "$BENCH_ROLE_DB_REMOTE" != "1" || "$BENCH_ROLE_LOADGEN_REMOTE" != "1" || -z "${BENCH_SUT_HOST:-}" ]]; then
    echo "ERROR: --contract $CONTRACT_NAME requires all three role hosts: --sut-host, --db-host and --loadgen-host (or --roles-file)" >&2
    exit 1
  fi
fi

# A load driver on another host reaches the target over the network, not loopback.
if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
  TRANSPORT_MODE="network-h1"
fi

if [[ "$BACKEND_MODE" == "locality-aware" ]] && [[ "$TARGET_RUNTIME" == "spring" || "$TARGET_RUNTIME" == "spring-runtime-on-exeris" || "$TARGET_RUNTIME" == "quarkus" ]]; then
  echo "ERROR: --backend-mode locality-aware is Exeris-only and cannot be combined with --target-runtime $TARGET_RUNTIME" >&2
  exit 1
fi

if [[ "$BACKEND_MODE" == "locality-aware" ]]; then
  if [[ "$BENCHMARK_LOCALITY_STRICT" == "1" ]] && [[ "$LOCALITY_MODE_ENABLED" != "1" ]]; then
    echo "ERROR: --backend-mode locality-aware in strict mode requires BENCHMARK_ENABLE_LOCALITY_MODE=1 (VT scheduler API not verified available)." >&2
    echo "       Unset BENCHMARK_LOCALITY_STRICT or set BENCHMARK_ENABLE_LOCALITY_MODE=1."
    exit 1
  fi
  if [[ "$BENCHMARK_LOCALITY_STRICT" == "0" ]]; then
    echo "WARN: [locality] Running locality-aware in non-strict mode; VT scheduler override may fall back to default scheduler if API unavailable."
  fi
fi

if [[ "${BENCHMARK_REQUIRE_CPU_PINNING:-0}" == "1" ]] && [[ -z "$CPU_AFFINITY" ]]; then
  echo "ERROR: BENCHMARK_REQUIRE_CPU_PINNING=1 requires --cpu-affinity <cpuset>" >&2
  exit 1
fi

if [[ -n "$CPU_AFFINITY" ]] && ! command -v taskset >/dev/null 2>&1; then
  echo "ERROR: --cpu-affinity requires taskset command" >&2
  exit 1
fi

if [[ -n "$CLIENT_CPU_AFFINITY" && "$BENCH_ROLE_LOADGEN_REMOTE" != "1" ]] && ! command -v taskset >/dev/null 2>&1; then
  echo "ERROR: --client-cpu-affinity requires taskset command" >&2
  exit 1
fi

if [[ "$PERF_STAT_REQUIRED" == "1" ]] && ! command -v perf >/dev/null 2>&1; then
  echo "ERROR: BENCHMARK_REQUIRE_PERF_STAT=1 requires perf command" >&2
  exit 1
fi

if [[ "$BACKEND_EVIDENCE_REQUIRED" != "0" && "$BACKEND_EVIDENCE_REQUIRED" != "1" ]]; then
  echo "ERROR: BENCHMARK_REQUIRE_BACKEND_EVIDENCE must be 0 or 1 (got: $BACKEND_EVIDENCE_REQUIRED)" >&2
  exit 1
fi

if [[ "$ALLOW_EXTERNAL_DB" != "0" && "$ALLOW_EXTERNAL_DB" != "1" ]]; then
  echo "ERROR: BENCHMARK_ALLOW_EXTERNAL_DB must be 0 or 1 (got: $ALLOW_EXTERNAL_DB)" >&2
  exit 1
fi

if [[ "$LOCALITY_MODE_ENABLED" != "0" && "$LOCALITY_MODE_ENABLED" != "1" ]]; then
  echo "ERROR: BENCHMARK_ENABLE_LOCALITY_MODE must be 0 or 1 (got: $LOCALITY_MODE_ENABLED)" >&2
  exit 1
fi

if [[ "$BENCHMARK_LOCALITY_STRICT" != "0" && "$BENCHMARK_LOCALITY_STRICT" != "1" ]]; then
  echo "ERROR: BENCHMARK_LOCALITY_STRICT must be 0 or 1 (got: $BENCHMARK_LOCALITY_STRICT)" >&2
  exit 1
fi

if [[ "$SKIP_TARGET_BUILD" != "0" && "$SKIP_TARGET_BUILD" != "1" ]]; then
  echo "ERROR: BENCHMARK_SKIP_TARGET_BUILD must be 0 or 1 (got: $SKIP_TARGET_BUILD)" >&2
  exit 1
fi

if [[ "$ALLOW_EXTERNAL_TARGET" != "0" && "$ALLOW_EXTERNAL_TARGET" != "1" ]]; then
  echo "ERROR: BENCHMARK_ALLOW_EXTERNAL_TARGET must be 0 or 1 (got: $ALLOW_EXTERNAL_TARGET)" >&2
  exit 1
fi

require_positive_int "BENCHMARK_TARGET_PORT" "$TARGET_PORT"

require_positive_int "--threads" "$THREADS"
require_positive_int "--connections" "$CONNECTIONS"
require_duration_seconds "--warmup" "$WARMUP"
if [[ -n "$DURATION_OVERRIDE" ]]; then
  require_duration_seconds "--duration" "$DURATION_OVERRIDE"
fi

if [[ -n "$CONTRACT_NAME" && "$LAB_CONTRACT" == "0" ]]; then
  case "$CONTRACT_NAME" in
    fixed_contract_v1|fixed_contract_backend_mode_h1_v1)
      ;;
    *)
      echo "ERROR: Unsupported contract '$CONTRACT_NAME'. Supported: fixed_contract_v1, fixed_contract_backend_mode_h1_v1" >&2
      exit 1
      ;;
  esac

  if [[ -n "$DURATION_OVERRIDE" ]]; then
    echo "ERROR: --duration override is not allowed with --contract $CONTRACT_NAME" >&2
    exit 1
  fi

  assert_contract_match "--threads" "$THREADS" "$CONTRACT_FIXED_THREADS"
  assert_contract_match "--connections" "$CONNECTIONS" "$CONTRACT_FIXED_CONNECTIONS"
  assert_contract_match "--warmup" "$WARMUP" "${CONTRACT_FIXED_WARMUP_SECONDS}s"
  assert_contract_match "--claim-scope" "$CLAIM_SCOPE" "$CONTRACT_FIXED_CLAIM_SCOPE"
  assert_contract_match "--profile" "$PROFILE" "$CONTRACT_FIXED_PROFILE"

  if [[ "$CONTRACT_NAME" == "fixed_contract_backend_mode_h1_v1" ]]; then
    if [[ "$TARGET_RUNTIME" != "auto" && "$TARGET_RUNTIME" != "locality" ]]; then
      echo "ERROR: --contract fixed_contract_backend_mode_h1_v1 only supports --target-runtime auto or locality (got: $TARGET_RUNTIME)" >&2
      exit 1
    fi
    if [[ -z "$CPU_AFFINITY" ]]; then
      echo "ERROR: --contract fixed_contract_backend_mode_h1_v1 requires --cpu-affinity (requires_cpu_pinning=true)" >&2
      exit 1
    fi
    BACKEND_EVIDENCE_REQUIRED=0
  fi
fi

# claim_scope enforcement
case "$CLAIM_SCOPE" in
  exploratory)
    DURATION=30s
    ;;
  comparison-eligible)
    DURATION=60s
    if [[ "$PROFILE" != "perf-box-amd64" ]]; then
      echo "ERROR: comparison-eligible requires --profile perf-box-amd64 (got: $PROFILE)" >&2
      exit 1
    fi
    if [[ -z "$CPU_AFFINITY" ]] && [[ "${BENCHMARK_WAIVE_CPU_AFFINITY:-0}" != "1" ]]; then
      echo "ERROR: comparison-eligible requires --cpu-affinity <cpuset> for reproducible pinning (set BENCHMARK_WAIVE_CPU_AFFINITY=1 to waive)" >&2
      exit 1
    fi
    ;;
  p99-stable)
    echo "ERROR: p99-stable requires wrk2 (CO-free). wrk is INELIGIBLE. Use run-wrk2.sh." >&2
    exit 1
    ;;
  *)
    echo "ERROR: Unknown claim-scope: $CLAIM_SCOPE. Valid: exploratory, comparison-eligible, p99-stable" >&2
    exit 1
    ;;
esac

if [[ -n "$DURATION_OVERRIDE" ]]; then
  if [[ "$CLAIM_SCOPE" != "exploratory" ]]; then
    echo "ERROR: --duration override is only allowed with --claim-scope exploratory" >&2
    exit 1
  fi
  DURATION="$DURATION_OVERRIDE"
fi

if [[ -n "$CONTRACT_NAME" && "$LAB_CONTRACT" == "0" ]]; then
  assert_contract_match "duration" "$DURATION" "${CONTRACT_FIXED_DURATION_SECONDS}s"
fi

if [[ "$TARGET_RUNTIME" == "auto" ]]; then
  if [[ "$CONTRACT_NAME" == "fixed_contract_backend_mode_h1_v1" ]] || [[ "$BACKEND_MODE" == "locality-aware" ]]; then
    TARGET_MODULE_POM="$TARGET_MODULE_POM_LOCALITY"
    TARGET_JAR_GLOB="$TARGET_JAR_GLOB_LOCALITY"
    TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_LOCALITY"
    TARGET_APP_NAME="$TARGET_APP_NAME_LOCALITY"
    TARGET_RUNTIME_EFFECTIVE="locality"
  else
    TARGET_MODULE_POM="$TARGET_MODULE_POM_COMMUNITY"
    TARGET_JAR_GLOB="$TARGET_JAR_GLOB_COMMUNITY"
    TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_COMMUNITY"
    TARGET_APP_NAME="$TARGET_APP_NAME_COMMUNITY"
    TARGET_RUNTIME_EFFECTIVE="community"
  fi
else
  case "$TARGET_RUNTIME" in
    community)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_COMMUNITY"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_COMMUNITY"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_COMMUNITY"
      TARGET_APP_NAME="$TARGET_APP_NAME_COMMUNITY"
      TARGET_RUNTIME_EFFECTIVE="community"
      ;;
    locality)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_LOCALITY"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_LOCALITY"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_LOCALITY"
      TARGET_APP_NAME="$TARGET_APP_NAME_LOCALITY"
      TARGET_RUNTIME_EFFECTIVE="locality"
      ;;
    spring)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_SPRING"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_SPRING"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_SPRING"
      TARGET_APP_NAME="$TARGET_APP_NAME_SPRING"
      TARGET_RUNTIME_EFFECTIVE="spring"
      ;;
    spring-runtime-on-exeris)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_SPRING_ON_EXERIS"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_SPRING_ON_EXERIS"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_SPRING_ON_EXERIS"
      TARGET_APP_NAME="$TARGET_APP_NAME_SPRING_ON_EXERIS"
      TARGET_RUNTIME_EFFECTIVE="spring-runtime-on-exeris"
      ;;
    quarkus)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_QUARKUS"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_QUARKUS"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_QUARKUS"
      TARGET_APP_NAME="$TARGET_APP_NAME_QUARKUS"
      TARGET_RUNTIME_EFFECTIVE="quarkus"
      ;;
    quarkus-tuned|quarkus-jdbc)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_QUARKUS_TUNED"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_QUARKUS_TUNED"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_QUARKUS_TUNED"
      TARGET_APP_NAME="$TARGET_APP_NAME_QUARKUS_TUNED"
      TARGET_RUNTIME_EFFECTIVE="quarkus-tuned"
      ;;
    quarkus-jdbc-jsse)
      TARGET_MODULE_POM="$TARGET_MODULE_POM_QUARKUS_JDBC_JSSE"
      TARGET_JAR_GLOB="$TARGET_JAR_GLOB_QUARKUS_JDBC_JSSE"
      TARGET_NATIVE_BIN_GLOB="$TARGET_NATIVE_BIN_GLOB_QUARKUS_JDBC_JSSE"
      TARGET_APP_NAME="$TARGET_APP_NAME_QUARKUS_JDBC_JSSE"
      TARGET_RUNTIME_EFFECTIVE="quarkus-jdbc-jsse"
      ;;
  esac
fi

if [[ "$TARGET_BUILD" == "native" ]] && [[ "$TARGET_RUNTIME_EFFECTIVE" == "locality" ]]; then
  echo "ERROR: --target-build native is not supported for effective runtime locality (targets/exeris-community-app-locality)" >&2
  exit 1
fi
if [[ "$TARGET_BUILD" == "native" ]] && [[ "$TARGET_RUNTIME_EFFECTIVE" == "spring-runtime-on-exeris" ]]; then
  echo "ERROR: --target-build native is not supported for effective runtime spring-runtime-on-exeris (targets/exeris-spring-runtime-app-comp is JVM-only for entity-read-by-id)" >&2
  exit 1
fi
if [[ "$TLS_ENABLED" == "1" ]] && [[ "$TARGET_RUNTIME_EFFECTIVE" == "spring-runtime-on-exeris" ]]; then
  # The compat target is H1-plaintext only: it does NOT honor EXERIS_SSL_ENABLED /
  # EXERIS_TRANSPORT_CERT_PATH (see targets/exeris-spring-runtime-app-comp/README.md
  # "Removed (no longer honored)"). With TLS on we would point an https client at an
  # http-only server and get connection failures that look like a target fault. Fail
  # closed rather than emit a confusing/invalid run.
  echo "ERROR: BENCHMARK_TLS_ENABLED=1 is not supported for spring-runtime-on-exeris (H1-plaintext only; the target ignores the TLS env). Unset BENCHMARK_TLS_ENABLED for this target." >&2
  exit 1
fi
if [[ -n "$TARGET_ARM" ]]; then
  TARGET_APP_NAME="$TARGET_ARM"
fi
TARGET_PID_FILE="/tmp/${TARGET_APP_NAME}-benchmark.pid"
if [[ -n "$TARGET_ARM" ]]; then
  # The arm's own pid file, so the campaign's stop commands find the process too.
  TARGET_PID_FILE="$ARM_PID_FILE"
fi

DURATION_SECONDS="${DURATION%s}"
WARMUP_SECONDS="${WARMUP%s}"

# Role preflight: reach every role host, compare the checkouts' commits and
# check the tools each role needs. A refusal here leaves no trial directory.
if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
  trap bench_roles_cleanup EXIT
  bench_roles_preflight "$REPO_ROOT" "$CLIENT_CPU_AFFINITY" || exit 1
  STRICT_CHECKOUTS=0
  if [[ "$CLAIM_SCOPE" == "comparison-eligible" ]] \
     || [[ "$CONTRACT_NAME" == fixed_contract_lab_* && "$CONTRACT_NAME" != *_debug ]]; then
    STRICT_CHECKOUTS=1
  fi
  bench_roles_check_checkouts "$STRICT_CHECKOUTS" || exit 1
  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    bench_roles_loadgen_assert_script "$REPO_ROOT" "$SCENARIO_DIR/wrk.lua" || exit 1
  fi
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    # The JDK homes name paths on the SUT host.
    for _jdk_home_var in $(jq -r '[.arms[].jdk_home_var] | unique[]' runtime/drivers/kernel-version-axis-arms.json | tr -d '\r'); do
      [[ -z "${!_jdk_home_var:-}" ]] || BENCH_ROLE_SUT_ENV+=("${_jdk_home_var}=${!_jdk_home_var}")
    done
    bench_role_tmp sut || exit 1
    SUT_TRIAL_DIR="${BENCH_ROLE_REMOTE_TMP[sut]}/trial"
    if [[ -n "$TARGET_ARM" ]]; then
      _arm_paths="$(bench_role_sut_agent check-arm "$TARGET_ARM")" || exit 1
      ARM_JAVA_HOME="${_arm_paths%%$'\t'*}"
      [[ "$SYSCALL_WINDOW_SECONDS" == "0" ]] || bench_role_sut_agent syscalls-check || exit 1
    fi
  fi
fi

mkdir -p "$OUTPUT_DIR"
TARGET_APP_LOG="$OUTPUT_DIR/target-app.log"
if [[ -n "$TARGET_ARM" ]]; then
  # The arm's start command logs under /tmp; cleanup copies it to target-app.log.
  TARGET_APP_LOG="$ARM_LOG_FILE"
fi

resolve_db_launcher() {
  if [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]]; then
    # The database role runs on its own host; nothing is launched locally.
    DB_LAUNCH_MODE="role-host"
    return 0
  fi
  if [[ "$BENCH_DB_RUNTIME" == "native" ]]; then
    # The packaged PostgreSQL of this host, driven by the same helpers with no SSH in between.
    DB_LAUNCH_MODE="role-host"
    BENCH_ROLE_DB_REPO="$REPO_ROOT"
    if [[ "$DB_PORT" != "5432" ]] || ! command -v psql >/dev/null 2>&1; then
      echo "ERROR: BENCH_DB_RUNTIME=native needs DB_PORT=5432 and psql" >&2
      exit 1
    fi
    return 0
  fi
  if docker compose version >/dev/null 2>&1; then
    COMPOSE_BIN="docker compose"
    DB_LAUNCH_MODE="compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_BIN="docker-compose"
    DB_LAUNCH_MODE="compose"
  elif command -v docker >/dev/null 2>&1; then
    DB_LAUNCH_MODE="docker-run"
  else
    echo "ERROR: Neither compose nor docker runtime is available" >&2
    exit 1
  fi
}

compose_db() {
  # Layer the host-net override when host mode is requested (fairness gate). Applies
  # to every compose subcommand; harmless for non-up commands (same project/services).
  local _net_args=()
  if [[ "${BACKEND_NETWORK_MODE:-bridge}" == "host" && -f "$DB_COMPOSE_HOSTNET_OVERRIDE" ]]; then
    _net_args=( -f "$DB_COMPOSE_HOSTNET_OVERRIDE" )
  fi
  if [[ "$COMPOSE_BIN" == "docker compose" ]]; then
    docker compose -f "$DB_COMPOSE_FILE" "${_net_args[@]}" "$@"
  else
    docker-compose -f "$DB_COMPOSE_FILE" "${_net_args[@]}" "$@"
  fi
}

start_db() {
  if [[ "$DB_LAUNCH_MODE" == "role-host" ]]; then
    if [[ "$BENCH_ROLE_DB_REMOTE" != "1" && -n "${BENCH_DB_CPUSET:-}" ]]; then
      sudo -n systemctl set-property --runtime "$BENCH_ROLE_DB_UNIT" "AllowedCPUs=${BENCH_DB_CPUSET}"
    fi
    echo "[step 2/9] Starting benchmark DB on the database host ${BENCH_ROLE_DB_DEST:-(this host)} (${DB_HOST_ADDR}:${DB_PORT}, runtime ${BENCH_DB_RUNTIME})"
    bench_roles_db_start "$DB_COMPOSE_FILE" "$DB_COMPOSE_HOSTNET_OVERRIDE" \
      "runtime/compose/entity-read-by-id-init.sql" "$DB_INIT_SQL_FILE"
    DB_MANAGED=1
    bench_roles_db_assert_host_network || exit 1
    return 0
  fi
  if db_accepting_connections; then
    if [[ "$ALLOW_EXTERNAL_DB" == "1" ]]; then
      echo "[step 2/9] Reusing already-running local benchmark DB on localhost:$DB_PORT"
      DB_LAUNCH_MODE="external"
      DB_MANAGED=0
      return 0
    fi

    echo "[step 2/9] WARN: External DB detected on localhost:$DB_PORT but reuse is disabled (BENCHMARK_ALLOW_EXTERNAL_DB=0); launching managed DB for reproducibility"
  fi

  if [[ "$DB_LAUNCH_MODE" == "compose" ]]; then
    if [[ "$DB_PORT" == "5432" ]] && port_reachable 5432 && [[ "$ALLOW_EXTERNAL_DB" != "1" ]]; then
      DB_LAUNCH_MODE="docker-run"
      echo "[step 2/9] WARN: localhost:5432 is occupied and external DB reuse is disabled; switching from compose to docker-run fallback"
    fi
  fi

  if [[ "$DB_LAUNCH_MODE" == "compose" ]]; then
    compose_db up -d
    DB_MANAGED=1
  else
    # Network args for the docker-run fallback. Host mode binds 5432 directly on the
    # host (no -p, no port remap); if 5432 is occupied this fails loudly — which is
    # correct, host networking cannot share an occupied port.
    local _run_net_args=()
    if [[ "${BACKEND_NETWORK_MODE:-bridge}" == "host" ]]; then
      echo "[step 2/9] WARN: docker-run fallback with host networking (DB binds host:5432 directly)."
      _run_net_args=( --network host )
    else
      if [[ "$DB_PORT" == "5432" ]] && port_reachable 5432; then
        DB_PORT=55432
        echo "[step 2/9] WARN: localhost:5432 is occupied by a different service; using localhost:$DB_PORT"
      fi
      _run_net_args=( -p "$DB_PORT":5432 )
    fi
    echo "[step 2/9] WARN: Using docker-run fallback for managed benchmark DB"
    docker rm -f "$DB_CONTAINER_NAME" >/dev/null 2>&1 || true
    docker run -d --name "$DB_CONTAINER_NAME" \
      -e POSTGRES_DB=benchmark_db \
      -e POSTGRES_USER=benchmark \
      -e POSTGRES_PASSWORD=benchmark \
      "${_run_net_args[@]}" \
      --mount "type=bind,source=$DB_INIT_SQL_FILE,target=/docker-entrypoint-initdb.d/01-pg-stat-statements-init.sql,readonly" \
      --health-cmd 'pg_isready -U benchmark -d benchmark_db' \
      --health-interval 5s \
      --health-timeout 5s \
      --health-retries 10 \
      --tmpfs /var/lib/postgresql/data \
      postgres:16.2 \
      postgres -c max_connections=300 -c shared_buffers=256MB -c work_mem=8MB -c shared_preload_libraries=pg_stat_statements >/dev/null
    DB_MANAGED=1
  fi
}

db_accepting_connections() {
  if command -v psql >/dev/null 2>&1; then
    PGPASSWORD=benchmark psql -h "$DB_HOST_ADDR" -p "$DB_PORT" -U benchmark -d benchmark_db -c 'SELECT 1' >/dev/null 2>&1
    return $?
  fi

  if [[ "$DB_LAUNCH_MODE" == "docker-run" ]] && docker ps --format '{{.Names}}' | grep -Fxq "$DB_CONTAINER_NAME"; then
    docker exec -e PGPASSWORD=benchmark "$DB_CONTAINER_NAME" psql -U benchmark -d benchmark_db -c 'SELECT 1' >/dev/null 2>&1
    return $?
  fi

  return 1
}

apply_seed_sql() {
  local seed_apply="$REPO_ROOT/runtime/db/seed/seed-apply.sh"

  if [[ "$DB_LAUNCH_MODE" == "docker-run" ]] && docker ps --format '{{.Names}}' | grep -Fxq "$DB_CONTAINER_NAME"; then
    DB_CONTAINER_NAME="$DB_CONTAINER_NAME" \
    PGUSER=benchmark PGDATABASE=benchmark_db PGPASSWORD=benchmark \
    bash "$seed_apply"
    return 0
  fi

  if command -v psql >/dev/null 2>&1; then
    PGHOST="$DB_HOST_ADDR" PGPORT="$DB_PORT" PGUSER=benchmark \
    PGDATABASE=benchmark_db PGPASSWORD=benchmark \
    bash "$seed_apply"
    return 0
  fi

  echo "ERROR: psql is required when benchmark DB is not managed by docker-run" >&2
  return 1
}

query_seed_user_count() {
  if command -v psql >/dev/null 2>&1; then
    PGPASSWORD=benchmark psql -h "$DB_HOST_ADDR" -p "$DB_PORT" -U benchmark -d benchmark_db -t -A -c "SELECT COUNT(*) FROM users"
    return 0
  fi

  if [[ "$DB_LAUNCH_MODE" == "docker-run" ]] && docker ps --format '{{.Names}}' | grep -Fxq "$DB_CONTAINER_NAME"; then
    docker exec -e PGPASSWORD=benchmark "$DB_CONTAINER_NAME" psql -U benchmark -d benchmark_db -t -A -c "SELECT COUNT(*) FROM users"
    return 0
  fi

  echo "ERROR: psql is required to verify seed user count when DB is external" >&2
  return 1
}

verify_seed_fallback() {
  local manifest="$SCENARIO_DIR/seed/seed-manifest.json"
  local seed_file="$REPO_ROOT/runtime/db/seed/v1_core.sql"
  local expected_count expected_sha256 actual_sha256 actual_count

  if ! command -v jq >/dev/null 2>&1; then
    echo "ERROR: jq is required but not installed" >&2
    return 1
  fi

  expected_count=$(jq -r '.user_count // .entity_count' "$manifest")
  expected_sha256=$(jq -r '.seed_file_sha256' "$manifest")
  if [[ -n "$expected_sha256" && "$expected_sha256" != "skip" ]]; then
    actual_sha256=$(sha256sum "$seed_file" | awk '{print $1}')
    if [[ "$actual_sha256" != "$expected_sha256" ]]; then
      echo "SEED FILE HASH MISMATCH: expected $expected_sha256 got $actual_sha256"
      return 1
    fi
  else
    echo "SEED FILE HASH CHECK: skipped (manifest seed_file_sha256=$expected_sha256)"
  fi

  actual_count=$(query_seed_user_count)
  if ! [[ "$actual_count" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Could not query user count. Output: $actual_count" >&2
    return 1
  fi

  if [[ "$actual_count" != "$expected_count" ]]; then
    echo "SEED USER COUNT MISMATCH: expected $expected_count, got $actual_count"
    return 1
  fi

  echo "SEED VERIFIED: users=$actual_count, hash OK, migration V1 (fallback)"
  return 0
}

is_db_healthy() {
  if [[ "$DB_LAUNCH_MODE" == "role-host" ]]; then
    bench_roles_db_healthy && db_accepting_connections
  elif [[ "$DB_LAUNCH_MODE" == "compose" ]]; then
    compose_db ps | grep -q "healthy"
  elif [[ "$DB_LAUNCH_MODE" == "external" ]]; then
    db_accepting_connections || port_reachable "$DB_PORT"
  else
    [[ "$(docker inspect -f '{{.State.Health.Status}}' "$DB_CONTAINER_NAME" 2>/dev/null || true)" == "healthy" ]]
  fi
}

stop_db() {
  if [[ "$DB_MANAGED" -ne 1 ]]; then
    return 0
  fi

  if [[ "$DB_LAUNCH_MODE" == "role-host" ]]; then
    bench_roles_db_stop "$DB_COMPOSE_FILE" "$DB_COMPOSE_HOSTNET_OVERRIDE"
  elif [[ "$DB_LAUNCH_MODE" == "compose" ]]; then
    compose_db down --remove-orphans >/dev/null 2>&1 || true
  else
    docker rm -f "$DB_CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
}

target_reachable() {
  if curl -sf $CURL_INSECURE_OPT "$BASE_URL/health" >/dev/null 2>&1; then
    return 0
  fi
  if curl -sf $CURL_INSECURE_OPT "$BASE_URL/health/ready" >/dev/null 2>&1; then
    return 0
  fi
  if bench_port_reachable "$TARGET_PORT"; then
    return 0
  fi
  return 1
}

port_reachable() {
  local port="$1"
  if (echo > /dev/tcp/127.0.0.1/"$port") >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

wait_for_target() {
  # Heavier targets (Spring Boot, Quarkus+Hibernate) under constrained CPU
  # (e.g. 0.5 vCPU) can take well over 60s to become reachable; allow override.
  local timeout="${ENTITY_READ_TARGET_READINESS_SECONDS:-60}"
  for _ in $(seq 1 "$timeout"); do
    if target_reachable; then
      return 0
    fi
    sleep 1
  done
  return 1
}

pgjdbc_fair_params() {
  printf '%s' "${BENCH_PGJDBC_FAIR_PARAMS:-preferQueryMode=extended&prepareThreshold=1&defaultRowFetchSize=0&adaptiveFetch=false}"
}

# Starts the arm (tools/bench/lib/target-arm.sh) with what every arm gets identically.
# With the runner on the load-generator host TARGET_APP_PID is a pid on the SUT host.
launch_target_arm() {
  local fair
  fair="$(pgjdbc_fair_params)"
  echo "[step 6/9] Starting kernel-version axis arm ${ARM_NAME} (${TARGET_ARM}) on port ${TARGET_PORT}, JDK ${ARM_JAVA_HOME}"
  echo "[step 6/9] pgjdbc fairness params (identical on every arm): ${fair}"
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    local name
    local -a sut_env=("${BENCH_ROLE_SUT_ENV[@]}")
    for name in $(compgen -e EXERIS_); do BENCH_ROLE_SUT_ENV+=("${name}=${!name}"); done
    BENCH_ROLE_SUT_ENV+=(
      "EXERIS_DB_JDBC_URL=jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?${fair}"
      EXERIS_DB_USERNAME=benchmark EXERIS_DB_PASSWORD=benchmark
      "EXERIS_DB_POOL_MIN_SIZE=$EXERIS_DB_POOL_MIN_SIZE" "EXERIS_DB_POOL_MAX_SIZE=$EXERIS_DB_POOL_MAX_SIZE"
      "SERVER_CPU_AFFINITY=$CPU_AFFINITY" "EXERIS_HTTP_BIND_HOST=${EXERIS_HTTP_BIND_HOST:-$TARGET_HOST}")
    TARGET_APP_PID="$(bench_role_sut_agent start-arm "$TARGET_ARM")" || exit 1
    BENCH_ROLE_SUT_ENV=("${sut_env[@]}" "JAVA_HOME=${ARM_JAVA_HOME}" "PATH=${ARM_JAVA_HOME}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
  else
    (
      export EXERIS_DB_JDBC_URL="jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?${fair}"
      export EXERIS_DB_USERNAME=benchmark EXERIS_DB_PASSWORD=benchmark
      export EXERIS_DB_POOL_MIN_SIZE EXERIS_DB_POOL_MAX_SIZE
      export SERVER_CPU_AFFINITY="$CPU_AFFINITY"
      if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
        export EXERIS_HTTP_BIND_HOST="${EXERIS_HTTP_BIND_HOST:-$TARGET_HOST}"
      fi
      bench_arm_start "$ARM_ENV_FILE" "$TARGET_PORT" "$ARM_PID_FILE"
    ) || exit 1
    TARGET_APP_PID="$(cat "$ARM_PID_FILE")"
  fi
  [[ "$TARGET_APP_PID" =~ ^[0-9]+$ ]] || { echo "ERROR: arm ${ARM_NAME} was started without a pid" >&2; exit 1; }
  TARGET_APP_STARTED=1
  mark_run_phase launch
}

# Checks the live process against the manifest and records what it runs with.
verify_and_record_target_arm() {
  local identity="$OUTPUT_DIR/arm-identity.txt"
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    if ! ARM_PROVENANCE_JSON="$(bench_role_sut_agent identity "$TARGET_ARM" "$TARGET_APP_PID" 2>"$identity")"; then
      cat "$identity" >&2
      echo "ERROR: the live process on port $TARGET_PORT is not arm $TARGET_ARM; see $identity" >&2
      exit 1
    fi
  else
    if ! "$REPO_ROOT/tools/verify-kernel-version-axis-identity.sh" "$TARGET_ARM" "$TARGET_PORT" > "$identity" 2>&1; then
      cat "$identity" >&2
      echo "ERROR: the live process on port $TARGET_PORT is not arm $TARGET_ARM; see $identity" >&2
      exit 1
    fi
    ARM_PROVENANCE_JSON="$(bench_arm_provenance "$REPO_ROOT" "$ARM_JSON" "$TARGET_APP_PID")" || exit 1
  fi
  echo "[step 6/9] Arm identity verified -> $identity"
}

stop_target_arm() {
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    bench_role_sut_agent stop-arm "$TARGET_APP_PID" || true
  else
    bench_arm_stop "$TARGET_APP_PID"
  fi
}

target_alive() {
  [[ "$TARGET_APP_STARTED" -eq 1 && -n "$TARGET_APP_PID" ]] || return 1
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    bench_role_sut_agent alive "$TARGET_APP_PID"
  else
    kill -0 "$TARGET_APP_PID" >/dev/null 2>&1
  fi
}

# Copies the arm's log from the SUT host into the trial directory.
pull_target_log() {
  bench_role_ssh "$BENCH_ROLE_SUT_DEST" "cat $(_bench_role_sq "$ARM_LOG_FILE")" > "$OUTPUT_DIR/target-app.log" 2>/dev/null || true
}

resolve_target_artifact() {
  TARGET_APP_JAR=""
  TARGET_APP_BIN=""

  if [[ "$TARGET_BUILD" == "jvm" ]]; then
    TARGET_APP_JAR=$(ls -1 $TARGET_JAR_GLOB 2>/dev/null | grep -Ev '(\\.original$|-sources\\.jar$|-javadoc\\.jar$)' | sort | tail -n 1 || true)
    [[ -n "$TARGET_APP_JAR" ]]
    return $?
  fi

  TARGET_APP_BIN=$(ls -1 $TARGET_NATIVE_BIN_GLOB 2>/dev/null | grep -Ev '(\\.txt$|\\.jar$|\\.original$)' | while IFS= read -r candidate; do
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      echo "$candidate"
    fi
  done | sort | tail -n 1 || true)
  [[ -n "$TARGET_APP_BIN" ]]
}

stop_stale_local_target_if_any() {
  if [[ ! -f "$TARGET_PID_FILE" ]]; then
    return 0
  fi

  local stale_pid
  stale_pid="$(cat "$TARGET_PID_FILE" 2>/dev/null || true)"
  if [[ -z "$stale_pid" ]]; then
    rm -f "$TARGET_PID_FILE"
    return 0
  fi

  if kill -0 "$stale_pid" >/dev/null 2>&1; then
    echo "[step 6/9] WARN: Stopping stale local benchmark target process (pid=$stale_pid)"
    kill "$stale_pid" >/dev/null 2>&1 || true
    wait "$stale_pid" 2>/dev/null || true
  fi

  rm -f "$TARGET_PID_FILE"
}

verify_backend_mode_evidence() {
  local timeout=20
  local descriptor_token="Backend mode evidence: descriptorBackendMode=$BACKEND_MODE"
  local manifest_token="startupManifestBackendMode=$BACKEND_MODE"

  if [[ ! -f "$TARGET_APP_LOG" ]]; then
    echo "ERROR: Target log not found for backend mode evidence: $TARGET_APP_LOG" >&2
    return 1
  fi

  for _ in $(seq 1 "$timeout"); do
    if grep -Fq "$descriptor_token" "$TARGET_APP_LOG" && grep -Fq "$manifest_token" "$TARGET_APP_LOG"; then
      echo "[step 6/9] Backend mode evidence verified: $BACKEND_MODE"
      return 0
    fi
    sleep 1
  done

  echo "ERROR: backend mode evidence missing or mismatched after ${timeout}s (expected mode=$BACKEND_MODE)" >&2
  echo "ERROR: expected tokens: '$descriptor_token' and '$manifest_token'" >&2
  if [[ -f "$TARGET_APP_LOG" ]]; then
    echo "---- backend-mode evidence lines ----"
    grep -E "descriptorBackendMode=|startupManifestBackendMode=" "$TARGET_APP_LOG" || true
    echo "---- end backend-mode evidence lines ----"
  fi
  return 1
}

# Crash-safe run-phase marker. Each transition atomically overwrites phase.state with
# a single "<phase> <epoch_ms>" line; the file survives SIGKILL (e.g. a cgroup OOM
# kill leaves the JVM no chance to log anything), so the constrained wrapper can read
# the furthest phase reached and attribute a kill to warmup vs measure vs teardown.
# Productive phases only — cleanup() records teardown liveness in teardown.state.
mark_run_phase() {
  [[ -n "${OUTPUT_DIR:-}" ]] || return 0
  printf '%s %s\n' "$1" "$(date +%s%3N)" > "${OUTPUT_DIR}/phase.state" 2>/dev/null || true
}

# The result of the trial does not depend on this step: a failure is recorded, not fatal.
count_syscalls_after_measurement() {
  local seconds=$((SYSCALL_WINDOW_SECONDS + 15)) log="$OUTPUT_DIR/syscall-window-driver.log" load why="" rate port="${BASE_URL##*:}" remote="${SUT_TRIAL_DIR}-syscalls"
  local -a driver=(wrk -t "$THREADS" -c "$CONNECTIONS" -d "${seconds}s" --script "$SCENARIO_DIR/wrk.lua" --latency "$BASE_URL$ENTITY_READ_ENDPOINT_PATH")
  bash -c "$(bench_roles_loadgen_command "$CLIENT_CPU_AFFINITY" "$WRK_REQUEST_PATH" "${driver[@]}")" > "$log" 2>&1 &
  load=$!
  sleep 10
  bench_role_sut_agent syscalls "$TARGET_APP_PID" "$remote" "$SYSCALL_WINDOW_SECONDS" "$port" || why="perf failed on the SUT host"
  wait "$load" || why="${why:-the load driver failed}"
  [[ -n "$why" ]] || bench_role_pull sut "$remote" "$OUTPUT_DIR" || why="the counts could not be collected"
  rate="$(sed -n 's/^Requests\/sec:[[:space:]]*//p' "$log")"
  [[ -n "$why" || -n "$rate" ]] || why="the load driver printed no rate"
  [[ -n "$why" ]] || python3 tools/bench/lib/transport-cost.py syscalls "$OUTPUT_DIR" "$rate" || why="the counts are unusable"
  [[ -z "$why" ]] && return 0
  jq -n --arg why "$why" '{status: "not_measured", reason: $why}' > "$OUTPUT_DIR/syscalls-per-request.json"
  return 1
}

cleanup() {
  local exit_code=$?
  # Stop the target resource sampler first so an interrupted run never leaks an
  # orphaned sampler subshell polling a now-dead /proc/<pid>.
  if command -v bench_stop_resource_sampler >/dev/null 2>&1; then
    bench_stop_resource_sampler || true
  fi
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    bench_roles_check_connections || true
    bench_role_sut_agent sampler-stop "$SUT_TRIAL_DIR" >/dev/null 2>&1 || true
  fi
  # Stop OS sidecars on any exit path (guarded: trap may fire before assignment).
  if [[ -n "${TARGET_PIDSTAT_PID:-}" ]]; then
    bench_stop_pidstat_sampler "$TARGET_PIDSTAT_PID" "${TARGET_PIDSTAT_CSV:-/dev/null}" 2>/dev/null || true
    TARGET_PIDSTAT_PID=""
  fi
  if [[ -n "${HOST_MPSTAT_PID:-}" ]]; then
    bench_stop_mpstat_sampler "$HOST_MPSTAT_PID" "${HOST_MPSTAT_CSV:-/dev/null}" 2>/dev/null || true
    HOST_MPSTAT_PID=""
  fi
  # Record whether the target was still alive when teardown began. If it died before
  # this point the kill happened during the run (warmup/measure); if it was alive an
  # OOM seen after this is a teardown-phase kill. Written even on the OOM-killed path
  # so the constrained wrapper can split "died in measure" from "died after measure".
  local target_alive_at_teardown=0
  if target_alive; then
    target_alive_at_teardown=1
  fi
  if [[ -n "${OUTPUT_DIR:-}" ]]; then
    printf 'target_alive_at_teardown=%s %s\n' "$target_alive_at_teardown" "$(date +%s%3N)" \
      > "${OUTPUT_DIR}/teardown.state" 2>/dev/null || true
  fi
  if [[ "$target_alive_at_teardown" -eq 1 ]]; then
    echo "[cleanup] Stopping benchmark target app (pid=$TARGET_APP_PID)..."
    if [[ -n "$TARGET_ARM" ]]; then
      stop_target_arm
    else
      kill "$TARGET_APP_PID" >/dev/null 2>&1 || true
      wait "$TARGET_APP_PID" 2>/dev/null || true
    fi
  fi
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    [[ "$TARGET_APP_STARTED" -ne 1 ]] || pull_target_log
  elif [[ -n "$TARGET_ARM" && "$TARGET_APP_STARTED" -eq 1 && -f "$ARM_LOG_FILE" ]]; then
    cp "$ARM_LOG_FILE" "$OUTPUT_DIR/target-app.log" 2>/dev/null || true
  fi
  # An arm's pid file is removed only for a process this run started.
  if [[ "$BENCH_ROLE_SUT_REMOTE" != "1" ]] && [[ -z "$TARGET_ARM" || "$TARGET_APP_STARTED" -eq 1 ]]; then
    rm -f "$TARGET_PID_FILE"
  fi
  echo "[cleanup] Stopping benchmark DB..."
  stop_db
  bench_roles_cleanup
  trap - EXIT
  exit "$exit_code"
}

resolve_db_launcher
trap cleanup EXIT
mark_run_phase setup

echo "[entity-read-by-id] claim_scope=$CLAIM_SCOPE profile=$PROFILE driver=$DRIVER transport=$TRANSPORT_MODE duration=$DURATION warmup=$WARMUP threads=$THREADS connections=$CONNECTIONS target_runtime=$TARGET_RUNTIME target_build=$TARGET_BUILD effective_runtime=$TARGET_RUNTIME_EFFECTIVE target_app=$TARGET_APP_NAME skip_target_build=$SKIP_TARGET_BUILD db_pool_min=$EXERIS_DB_POOL_MIN_SIZE db_pool_max=$EXERIS_DB_POOL_MAX_SIZE db_conn_timeout_ms=${EXERIS_DB_CONNECTION_TIMEOUT_MS:-<default>} output=$OUTPUT_DIR"
if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
  echo "[entity-read-by-id] roles: topology=${BENCH_TOPOLOGY:-<not recorded>} orchestrator=$(bench_roles_here) sut=${BENCH_ROLE_SUT_DEST:-local}(${BENCH_ROLE_HOSTNAME[sut]}) target_url=$BASE_URL db=$([[ "$BENCH_ROLE_DB_REMOTE" == "1" ]] && echo "${BENCH_ROLE_DB_DEST}(${DB_HOST_ADDR}:${DB_PORT})" || echo local) loadgen=$([[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]] && echo "${BENCH_ROLE_LOADGEN_DEST:-local}" || echo local) commit=${BENCH_ROLE_COMMIT[sut]}"
  if [[ -n "$CPU_AFFINITY" || -n "$CLIENT_CPU_AFFINITY" ]]; then
    echo "NOTE: [roles] --cpu-affinity/--client-cpu-affinity select CPUs of the host each process runs on. On a guest these are guest CPUs, not host CPUs, and isolate no core; recorded as such in role-topology.json."
  fi
fi

# Step 2: Start DB
echo "[step 2/9] Starting benchmark DB..."
start_db
echo "[step 2/9] Waiting for DB to be healthy..."
for i in $(seq 1 30); do
  if is_db_healthy; then
    break
  fi
  sleep 2
done

if ! is_db_healthy; then
  echo "ERROR: benchmark DB failed to become healthy" >&2
  exit 1
fi

# Step 3: Apply seed
echo "[step 3/9] Applying seed..."
apply_seed_sql

# Step 4: Verify seed — abort on failure
echo "[step 4/9] Verifying seed..."
if command -v psql >/dev/null 2>&1; then
  PGPASSWORD=benchmark PGPORT="$DB_PORT" bash "$SCENARIO_DIR/seed/verify-seed.sh"
else
  verify_seed_fallback
fi

if [[ "$BOOT_VERIFY_ONLY_SET" == "1" ]]; then
  read -r -a boot_selectors <<<"$BOOT_VERIFY_ONLY"
  echo "[boot-verify] Verifying ${boot_selectors[*]} against ${DB_HOST_ADDR}:${DB_PORT} (no measurement follows)"
  set +e
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    BENCH_ROLE_SUT_ENV+=("EXERIS_DB_JDBC_URL=jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?$(pgjdbc_fair_params)"
      EXERIS_DB_USERNAME=benchmark EXERIS_DB_PASSWORD=benchmark)
    bench_role_sut_agent boot-verify "$SUT_TRIAL_DIR" "${boot_selectors[@]}"
    boot_rc=$?
    bench_role_pull sut "$SUT_TRIAL_DIR" "$OUTPUT_DIR" || boot_rc=1
  else
    EXERIS_DB_JDBC_URL="jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?$(pgjdbc_fair_params)" \
    EXERIS_DB_USERNAME=benchmark \
    EXERIS_DB_PASSWORD=benchmark \
    LOG_DIR="$OUTPUT_DIR/boot-logs" \
      ./scripts/verify-kernel-version-axis-boot.sh "${boot_selectors[@]}" > "$OUTPUT_DIR/boot-verify.log" 2>&1
    boot_rc=$?
  fi
  set -e
  tail -n 6 "$OUTPUT_DIR/boot-verify.log"
  echo "[boot-verify] exit=$boot_rc -> $OUTPUT_DIR/boot-verify.log"
  exit "$boot_rc"
fi

BENCH_SCENARIO_DIAGNOSTICS_DIR="$OUTPUT_DIR/db-diagnostics"
mkdir -p "$BENCH_SCENARIO_DIAGNOSTICS_DIR"
echo "[diag] Capturing PostgreSQL diagnostics..."
PGHOST="${PGHOST:-localhost}" \
PGPORT="$DB_PORT" \
PGDATABASE="${PGDATABASE:-benchmark_db}" \
PGUSER="${PGUSER:-benchmark}" \
PGPASSWORD="${PGPASSWORD:-benchmark}" \
BENCH_SCENARIO_DIAGNOSTICS_DIR="$BENCH_SCENARIO_DIAGNOSTICS_DIR" \
BENCH_CAPTURE_DB_EXPLAIN="${BENCH_CAPTURE_DB_EXPLAIN:-0}" \
bash "$CAPTURE_DB_DIAGNOSTICS_SCRIPT"

# Step 5: Capture env
echo "[step 5/9] Capturing environment..."
if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
  # One capture per role host: this host, then every role on another
  # host from its own checkout, collected under roles/<role>/env.json.
  ./scripts/capture-env.sh --profile "$PROFILE" --tool "$TOOL_NAME" --role "$(bench_roles_here)" > "$OUTPUT_DIR/env.json"
  bench_roles_capture_envs "$OUTPUT_DIR" "$PROFILE" "$TOOL_NAME"
  echo "[step 5/9] Role env captures: $(cd "$OUTPUT_DIR" && ls roles/*/env.json | paste -sd' ' -)"
  echo "[step 5/9] Measuring clock offsets between the role hosts..."
  bench_roles_measure_clocks 5
else
  ./scripts/capture-env.sh --profile "$PROFILE" --tool "$TOOL_NAME" > "$OUTPUT_DIR/env.json"
fi

# Step 6: Warmup
echo "[step 6/9] Ensuring benchmark target app is available..."
if [[ -z "$TARGET_ARM" && "$ALLOW_EXTERNAL_TARGET" != "1" ]]; then
  stop_stale_local_target_if_any
  if bench_port_reachable "$TARGET_PORT"; then
    requested_target_port="$TARGET_PORT"
    TARGET_PORT="$(bench_find_available_local_port "$TARGET_PORT")"
    BASE_URL="${TARGET_SCHEME}://${TARGET_HOST}:${TARGET_PORT}"
    echo "[step 6/9] WARN: localhost:$requested_target_port is occupied and external target reuse is disabled; using managed target on localhost:$TARGET_PORT"
  fi
fi

if [[ -z "$TARGET_ARM" ]] && target_reachable; then
  if [[ "$ALLOW_EXTERNAL_TARGET" != "1" ]]; then
    echo "ERROR: benchmark target already reachable at $BASE_URL and BENCHMARK_ALLOW_EXTERNAL_TARGET is not 1" >&2
    echo "ERROR: external target is disallowed for backendMode integrity" >&2
    exit 1
  fi
  if [[ "$BACKEND_EVIDENCE_REQUIRED" == "1" ]]; then
    echo "ERROR: external target reuse cannot satisfy mandatory backend mode evidence in this script path" >&2
    echo "ERROR: set BENCHMARK_REQUIRE_BACKEND_EVIDENCE=0 to allow external target with warning-only evidence semantics" >&2
    exit 1
  fi
  echo "[step 6/9] WARN: Reusing externally managed target at $BASE_URL (BENCHMARK_ALLOW_EXTERNAL_TARGET=1); backend mode evidence cannot be guaranteed"
fi

if [[ -n "$TARGET_ARM" ]]; then
  launch_target_arm
fi

# Never reached with an arm: a failed arm launch must not fall through to
# building and starting the default target.
if [[ -z "$TARGET_ARM" ]] && ! target_reachable; then
  artifact_found=0
  if resolve_target_artifact; then
    artifact_found=1
  fi

  if [[ "$SKIP_TARGET_BUILD" == "1" ]]; then
    if [[ "$artifact_found" -ne 1 ]]; then
      echo "ERROR: BENCHMARK_SKIP_TARGET_BUILD=1 requires prebuilt target artifacts (runtime=$TARGET_RUNTIME_EFFECTIVE build=$TARGET_BUILD)" >&2
      if [[ "$TARGET_BUILD" == "jvm" ]]; then
        echo "ERROR: prebuild command: mvn -f \"$TARGET_MODULE_POM\" -DskipTests package" >&2
      else
        case "$TARGET_RUNTIME_EFFECTIVE" in
          community|spring)
            echo "ERROR: prebuild command: mvn -f \"$TARGET_MODULE_POM\" -Pnative -DskipTests native:compile" >&2
            ;;
          quarkus)
            echo "ERROR: prebuild command: mvn -f \"$TARGET_MODULE_POM\" -Pnative -Dquarkus.native.enabled=true -DskipTests package" >&2
            ;;
          *)
            echo "ERROR: unsupported effective runtime for native build: $TARGET_RUNTIME_EFFECTIVE" >&2
            ;;
        esac
      fi
      exit 1
    fi
    if [[ "$TARGET_BUILD" == "jvm" ]]; then
      echo "[step 6/9] Using prebuilt benchmark target jar (BENCHMARK_SKIP_TARGET_BUILD=1): $TARGET_APP_JAR"
    else
      echo "[step 6/9] Using prebuilt benchmark target binary (BENCHMARK_SKIP_TARGET_BUILD=1): $TARGET_APP_BIN"
    fi
  else
    echo "[step 6/9] Building benchmark target app..."
    if [[ "$TARGET_BUILD" == "jvm" ]]; then
      mvn -f "$TARGET_MODULE_POM" -DskipTests package
    else
      # native-image needs multiple GB — it cannot build inside the constrained
      # cgroup scope. Refuse fast with the prebuild path instead of OOMing.
      if [[ "${BENCHMARK_CONSTRAINED_SCOPE_ACTIVE:-0}" == "1" ]]; then
        echo "ERROR: cannot build a native image inside the constrained cgroup scope (native-image needs GBs)." >&2
        echo "  Prebuild ONCE unconstrained, then re-run constrained (which will use the prebuilt binary):" >&2
        echo "    scripts/run-entity-read-by-id.sh --target-runtime $TARGET_RUNTIME_EFFECTIVE --target-build native --claim-scope exploratory --duration 1s   # builds + smoke" >&2
        echo "  or: GRAALVM auto-selected — mvn -f $TARGET_MODULE_POM -Pnative -DskipTests native:compile (with JAVA_HOME=a Java-matching GraalVM)." >&2
        exit 1
      fi
      # Required Java major for this target (drives GraalVM selection; preview
      # features need an exact-major GraalVM). Fall back to empty = accept any.
      APP_JAVA_MAJOR="$(grep -oE '<java\.version>[0-9]+' "$TARGET_MODULE_POM" 2>/dev/null | grep -oE '[0-9]+' | head -1)"
      if [[ -z "$APP_JAVA_MAJOR" ]]; then
        APP_JAVA_MAJOR="$(grep -oE '<maven\.compiler\.release>[0-9]+' "$TARGET_MODULE_POM" 2>/dev/null | grep -oE '[0-9]+' | head -1)"
      fi
      GRAALVM_BUILD_HOME="$(resolve_graalvm_home "$APP_JAVA_MAJOR" || true)"
      if [[ -z "$GRAALVM_BUILD_HOME" ]]; then
        echo "ERROR: --target-build native requires a GraalVM with native-image${APP_JAVA_MAJOR:+ for Java $APP_JAVA_MAJOR}, but none was found." >&2
        echo "  Checked: BENCHMARK_GRAALVM_HOME, GRAALVM_HOME, ~/.sdkman/candidates/java/*, native-image on PATH." >&2
        echo "  GraalVM installs detected:" >&2
        list_graalvm_candidates >&2 || true
        echo "  Fix: 'sdk install java <ver>-graal' matching Java ${APP_JAVA_MAJOR:-N}, or set BENCHMARK_GRAALVM_HOME=/path/to/graalvm." >&2
        exit 1
      fi
      echo "[step 6/9] native build using GraalVM: $GRAALVM_BUILD_HOME (Java $(graalvm_major "$GRAALVM_BUILD_HOME"))"
      # Scope GraalVM to the build only; clear JAVA_TOOL_OPTIONS so a constrained
      # run's -Xmx/-XX heap flags don't cripple the (memory-hungry) native-image
      # compile. The produced binary is self-contained and needs no JDK to run.
      case "$TARGET_RUNTIME_EFFECTIVE" in
        community|spring)
          env GRAALVM_HOME="$GRAALVM_BUILD_HOME" JAVA_HOME="$GRAALVM_BUILD_HOME" JAVA_TOOL_OPTIONS= \
            mvn -f "$TARGET_MODULE_POM" -Pnative -DskipTests native:compile
          ;;
        quarkus)
          env GRAALVM_HOME="$GRAALVM_BUILD_HOME" JAVA_HOME="$GRAALVM_BUILD_HOME" JAVA_TOOL_OPTIONS= \
            mvn -f "$TARGET_MODULE_POM" -Pnative -Dquarkus.native.enabled=true -DskipTests package
          ;;
        locality)
          echo "ERROR: --target-build native is not supported for effective runtime locality" >&2
          exit 1
          ;;
        *)
          echo "ERROR: unsupported effective runtime for native build: $TARGET_RUNTIME_EFFECTIVE" >&2
          exit 1
          ;;
      esac
    fi

    if ! resolve_target_artifact; then
      if [[ "$TARGET_BUILD" == "jvm" ]]; then
        echo "ERROR: benchmark target jar not found after build (glob: $TARGET_JAR_GLOB)" >&2
      else
        echo "ERROR: benchmark target native binary not found/executable after build (glob: $TARGET_NATIVE_BIN_GLOB)" >&2
      fi
      exit 1
    fi
  fi

  echo "[step 6/9] Starting benchmark target app..."
  # Cross-arm pgjdbc fairness (equalize adaptive-fetch/portals + protocol): exeris (via
  # its QueryResult persistence layer) and quarkus (via Agroal) both drive the bundled
  # pgjdbc driver, but through different layers whose fetch / portal / adaptive / prepare
  # DEFAULTS can diverge. Pin the query-protocol params IDENTICALLY on both arms' URLs so
  # the comparison measures the runtime, not JDBC driver-config drift. exeris honors
  # pgjdbc URL params on exeris.persistence.jdbcUrl, quarkus/Agroal on the datasource URL,
  # so a single shared param string covers both. Choice: extended protocol + server-side
  # prepared statements (prepareThreshold=1) + fetch-all (defaultRowFetchSize=0 -> unnamed
  # portal, no cursor) + adaptiveFetch OFF -> deterministic, identical query wire for both.
  # Overridable via BENCH_PGJDBC_FAIR_PARAMS.
  _pgjdbc_fair="$(pgjdbc_fair_params)"
  echo "[step 6/9] pgjdbc fairness params (identical on both arms): ${_pgjdbc_fair}"
  TARGET_CMD=(env \
    EXERIS_PORT="$TARGET_PORT" \
    EXERIS_HTTP_PORT="$TARGET_PORT" \
    EXERIS_DB_JDBC_URL="jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?${_pgjdbc_fair}" \
    EXERIS_DB_USERNAME=benchmark \
    EXERIS_DB_PASSWORD=benchmark \
    EXERIS_DB_POOL_MIN_SIZE="$EXERIS_DB_POOL_MIN_SIZE" \
    EXERIS_DB_POOL_MAX_SIZE="$EXERIS_DB_POOL_MAX_SIZE" \
    SPRING_DATASOURCE_URL="jdbc:postgresql://${DB_HOST_ADDR}:$DB_PORT/benchmark_db?${_pgjdbc_fair}" \
    SPRING_DATASOURCE_USERNAME=benchmark \
    SPRING_DATASOURCE_PASSWORD=benchmark \
    SPRING_DATASOURCE_HIKARI_MINIMUM_IDLE="$EXERIS_DB_POOL_MIN_SIZE" \
    SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE="$EXERIS_DB_POOL_MAX_SIZE" \
    QUARKUS_DATASOURCE_JDBC_MIN_SIZE="$EXERIS_DB_POOL_MIN_SIZE" \
    QUARKUS_DATASOURCE_JDBC_MAX_SIZE="$EXERIS_DB_POOL_MAX_SIZE")

  # A load driver on another host reaches the target at its LAN address. The
  # community target binds loopback unless EXERIS_HTTP_BIND_HOST says otherwise,
  # so bind exactly the address the driver is given (an explicit value wins).
  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    TARGET_CMD+=("EXERIS_HTTP_BIND_HOST=${EXERIS_HTTP_BIND_HOST:-$TARGET_HOST}")
    echo "[step 6/9] Target bind host: ${EXERIS_HTTP_BIND_HOST:-$TARGET_HOST} (reached by the load generator at $BASE_URL)"
  fi

  # TLS: when enabled, force the kernel/Spring TLS switches on the launched target.
  # The cert/key paths (EXERIS_TRANSPORT_CERT_PATH/KEY_PATH) are inherited from the
  # environment (the guided launcher provisions a smoke cert); warn if absent.
  if [[ "$TLS_ENABLED" == "1" ]]; then
    TARGET_CMD+=(
      EXERIS_SSL_ENABLED=true
      EXERIS_INSECURE_REQUESTS=disabled
      SERVER_SSL_ENABLED=true
      # Cross-stack fairness: pin the TLS 1.3 suite so every target negotiates the
      # same AES-128-GCM-SHA256 Exeris uses natively (the Quarkus target defaults to
      # the JDK's pick — AES-256 — which would pay more crypto CPU). Applied here on
      # the comparative path, not baked into the target's own config. Overridable.
      "EXERIS_TLS_CIPHER_SUITES=${EXERIS_TLS_CIPHER_SUITES:-TLS_AES_128_GCM_SHA256}"
    )
    if [[ -z "${EXERIS_TRANSPORT_CERT_PATH:-}" || ! -f "${EXERIS_TRANSPORT_CERT_PATH:-/nonexistent}" ]]; then
      echo "[step 6/9] WARN: BENCHMARK_TLS_ENABLED=1 but EXERIS_TRANSPORT_CERT_PATH is unset/missing; the HTTPS target may fail to start. Set EXERIS_TRANSPORT_CERT_PATH/KEY_PATH (or launch via run-guided.sh, which auto-provisions a smoke cert)."
    fi
  fi

  # HTTP/2 posture for the launched target — set ONLY for an h2 run. The Quarkus
  # and Spring targets default http2 OFF (quarkus.http.http2 / server.http2.enabled
  # = ${EXERIS_HTTP2_ENABLED:false}), so the HARNESS must enable h2 for an h2 run,
  # exactly as run-e2e-shop-order-saga-baseline.sh does — without it an h2 run
  # launches an H1-only server (over TLS it omits h2 from ALPN -> silent fallback;
  # over cleartext it rejects the h2c preface).
  #
  # For h1 we deliberately set NOTHING here and let every target keep its defaults:
  # Quarkus/Spring default http2 off (pure H1), and the Exeris kernel defaults
  # maxVersion=HTTP_2 / h2cUpgrade=true and serves H1 to an H1 client. Forcing
  # EXERIS_HTTP_MAX_VERSION=HTTP_1_1 here previously broke the kernel's H1+TLS path
  # (regression) — never override the kernel's HTTP version on the H1 baseline.
  if [[ "$PROTOCOL" == "h2" ]]; then
    TARGET_CMD+=(
      EXERIS_HTTP2_ENABLED=true
      SERVER_HTTP2_ENABLED=true
      EXERIS_HTTP_MAX_VERSION=HTTP_2
    )
    if [[ "$TLS_ENABLED" == "1" ]]; then
      TARGET_CMD+=(EXERIS_HTTP_H2C_UPGRADE_ENABLED=false)
    else
      TARGET_CMD+=(EXERIS_HTTP_H2C_UPGRADE_ENABLED=true)
    fi
  fi

  # Optional connection-acquisition timeout. Mapped per target family in the
  # native unit each expects: Exeris/Hikari take milliseconds; Quarkus Agroal
  # takes a Duration, so convert ms -> ISO-8601 (e.g. 5000 -> PT5S). Only appended
  # when explicitly set, so unconstrained runs keep framework defaults.
  if [[ -n "${EXERIS_DB_CONNECTION_TIMEOUT_MS:-}" ]]; then
    # LC_ALL=C so the decimal separator is a dot, not a locale comma (PT2.5S, not PT2,5S).
    QUARKUS_ACQ_TIMEOUT="$(LC_ALL=C awk -v ms="$EXERIS_DB_CONNECTION_TIMEOUT_MS" 'BEGIN { printf "PT%gS", ms / 1000 }')"
    TARGET_CMD+=(
      "EXERIS_DB_CONNECTION_TIMEOUT_MS=$EXERIS_DB_CONNECTION_TIMEOUT_MS"
      "SPRING_DATASOURCE_HIKARI_CONNECTION_TIMEOUT=$EXERIS_DB_CONNECTION_TIMEOUT_MS"
      "QUARKUS_DATASOURCE_JDBC_ACQUISITION_TIMEOUT=$QUARKUS_ACQ_TIMEOUT"
    )
  fi

  if [[ "$TARGET_BUILD" == "jvm" ]]; then
    TARGET_CMD+=(java)
    # Extra JVM flags for the managed target (e.g. -Djdk.virtualThreadScheduler.parallelism=1
    # or -XX:TieredStopAtLevel=1). This runner builds its OWN `java` command instead of the
    # registry EXTERNAL_START_CMD, so it must honor QUARKUS_JAVA_OPTS here too — otherwise the
    # flag is silently dropped. Word-split intentionally (JVM flags are space-separated, no spaces).
    if [[ -n "${QUARKUS_JAVA_OPTS:-}" ]]; then
      # shellcheck disable=SC2206
      TARGET_CMD+=( ${QUARKUS_JAVA_OPTS} )
    fi
    # exeris-spring-runtime-app-comp embeds the Exeris kernel in-process (web/tx/
    # data/flow), whose classes are compiled with preview features and need native
    # access + module opens — exactly like the standalone community/locality targets.
    # Without these the JVM refuses to load the kernel ("Preview features are not
    # enabled"). The plain Tomcat "spring" runtime does NOT need them. Same flag set
    # as community here (entity-read defaults to the pgq graph backend, so the
    # Neo4j-only jdk.internal.module open used on the saga path is not required).
    if [[ "$TARGET_RUNTIME_EFFECTIVE" == "community" || "$TARGET_RUNTIME_EFFECTIVE" == "locality" || "$TARGET_RUNTIME_EFFECTIVE" == "spring-runtime-on-exeris" ]]; then
      TARGET_CMD+=(--add-opens java.base/sun.nio.ch=ALL-UNNAMED --add-opens java.base/java.io=ALL-UNNAMED --enable-native-access=ALL-UNNAMED)
      TARGET_CMD+=(--enable-preview)
    fi
    if [[ "$TARGET_RUNTIME_EFFECTIVE" == "community" || "$TARGET_RUNTIME_EFFECTIVE" == "locality" ]]; then
      TARGET_CMD+=(-Dexeris.backend.mode="$BACKEND_MODE")
      TARGET_CMD+=(-Dexeris.backend.mode.strict="$BENCHMARK_LOCALITY_STRICT")
    fi
    TARGET_CMD+=(-jar "$TARGET_APP_JAR")
  else
    TARGET_CMD+=("$TARGET_APP_BIN")
    if [[ "$TARGET_RUNTIME_EFFECTIVE" == "community" ]]; then
      TARGET_CMD+=(-Dexeris.backend.mode="$BACKEND_MODE")
      TARGET_CMD+=(-Dexeris.backend.mode.strict="$BENCHMARK_LOCALITY_STRICT")
    fi
  fi

  if [[ -n "$CPU_AFFINITY" ]]; then
    echo "[step 6/9] Applying CPU affinity via taskset: $CPU_AFFINITY"
    TARGET_CMD=(taskset -c "$CPU_AFFINITY" "${TARGET_CMD[@]}")
  fi

  "${TARGET_CMD[@]}" > "$TARGET_APP_LOG" 2>&1 &
  TARGET_APP_PID=$!
  echo "$TARGET_APP_PID" > "$TARGET_PID_FILE"
  TARGET_APP_STARTED=1
  mark_run_phase launch
fi

mark_run_phase readiness
echo "[step 6/9] Waiting for target readiness (<=${ENTITY_READ_TARGET_READINESS_SECONDS:-60}s)..."
if ! wait_for_target; then
  echo "ERROR: benchmark target app failed readiness check within ${ENTITY_READ_TARGET_READINESS_SECONDS:-60}s" >&2
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    pull_target_log
    TARGET_APP_LOG="$OUTPUT_DIR/target-app.log"
  fi
  if [[ -f "$TARGET_APP_LOG" ]]; then
    echo "---- target-app.log (tail) ----"
    tail -n 60 "$TARGET_APP_LOG" || true
    echo "---- end target-app.log ----"
  fi
  exit 1
fi

if [[ -n "$TARGET_ARM" ]]; then
  verify_and_record_target_arm
fi

PREFLIGHT_BODY_FILE="$OUTPUT_DIR/preflight-users-aggregate.json"
preflight_ok=0
preflight_deadline=$(( SECONDS + ENTITY_READ_PREFLIGHT_READY_SECONDS ))
preflight_attempts=0
while :; do
  preflight_attempts=$(( preflight_attempts + 1 ))
  if bench_run_endpoint_preflight "$BASE_URL$ENTITY_READ_ENDPOINT_PATH" "$PREFLIGHT_BODY_FILE" "$ENTITY_READ_PREFLIGHT_TIMEOUT"; then
    preflight_ok=1
    break
  fi
  if (( SECONDS >= preflight_deadline )); then
    break
  fi
  # Endpoint reachable but not serving 200 yet (data path still warming) — retry.
  sleep 1
done
if [[ "$preflight_ok" -ne 1 ]]; then
  echo "[step 6/9] Endpoint preflight status: $BENCH_PREFLIGHT_HTTP_CODE (after ${preflight_attempts} attempt(s) over ${ENTITY_READ_PREFLIGHT_READY_SECONDS}s)"
  echo "ERROR: endpoint preflight failed for $BASE_URL$ENTITY_READ_ENDPOINT_PATH (status=$BENCH_PREFLIGHT_HTTP_CODE)" >&2
  echo "ERROR: preflight response body saved at $PREFLIGHT_BODY_FILE" >&2
  exit 1
fi
echo "[step 6/9] Endpoint preflight status: $BENCH_PREFLIGHT_HTTP_CODE (ready after ${preflight_attempts} attempt(s))"

echo "[step 6/9] Payload preflight preview ($ENTITY_READ_ENDPOINT_PATH):"
bench_print_preflight_payload_preview "$PREFLIGHT_BODY_FILE" 512

if [[ "$TARGET_APP_STARTED" -eq 1 && "$BACKEND_EVIDENCE_REQUIRED" == "1" ]]; then
  verify_backend_mode_evidence
elif [[ "$TARGET_APP_STARTED" -eq 0 && "$BACKEND_EVIDENCE_REQUIRED" == "1" ]]; then
  echo "ERROR: backend mode evidence is mandatory but no local target was started; no local log evidence is available" >&2
  exit 1
fi

# Optional JFR recording of the target during warmup+measurement (jcmd-based;
# only meaningful when this runner manages a local JVM target).
JFR_FILE=""
if [[ "$ENABLE_JFR" == "true" ]]; then
  if ! command -v bench_start_jfr_recording >/dev/null 2>&1; then
    echo "WARN: --enable-jfr requested but jfr lib not available; skipping JFR"
    ENABLE_JFR="false"
  elif [[ "$TARGET_APP_STARTED" -ne 1 || -z "$TARGET_APP_PID" ]]; then
    echo "WARN: --enable-jfr requested but no locally-managed target (external/native?); skipping JFR"
    ENABLE_JFR="false"
  else
    JFR_LOGS_DIR="$OUTPUT_DIR/logs"
    mkdir -p "$JFR_LOGS_DIR"
    JFR_FILE="$OUTPUT_DIR/target-entity-read-by-id-$(date -u +%Y%m%dT%H%M%SZ).jfr"
    echo "[step 6/9] Starting JFR recording (settings=$JFR_SETTINGS) on target pid=$TARGET_APP_PID"
    bench_start_jfr_recording "$TARGET_APP_PID" "$JFR_LOGS_DIR" "entity-read-by-id" "$JFR_SETTINGS" || true
  fi
fi

# h2load transport flags for the resolved axis (empty for wrk). --h1 forces
# cleartext HTTP/1.1 with one request per connection (-m 1) to mirror wrk H1;
# h2c uses HTTP/2 prior-knowledge with -m <streams>.
H2LOAD_FLAGS=()
if [[ "$DRIVER" == "h2load" ]]; then
  if [[ "$H2LOAD_AXIS" == "h1" ]]; then
    H2LOAD_FLAGS=(--h1 -m 1)
  else
    H2LOAD_FLAGS=(-m "$H2LOAD_H2C_MAX_CONCURRENT_STREAMS")
  fi
fi

if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
  # The connections every later command uses are open before the warm-up.
  bench_roles_check_connections || { echo "ERROR: a role host does not answer; nothing was measured" >&2; exit 1; }
fi

mark_run_phase warmup
echo "[step 6/9] Warmup ($WARMUP, driver=$DRIVER)..."
if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
  # Same wrk invocation as below, run on the load-generator host from its checkout.
  bench_role_ssh "$BENCH_ROLE_LOADGEN_DEST" "$(bench_roles_loadgen_command "$CLIENT_CPU_AFFINITY" "$WRK_REQUEST_PATH" \
    wrk -t "$THREADS" -c "$CONNECTIONS" -d "$WARMUP" --script "$SCENARIO_DIR/wrk.lua" "$BASE_URL$ENTITY_READ_ENDPOINT_PATH")" > /dev/null \
    || { echo "ERROR: warmup on ${BENCH_ROLE_LOADGEN_DEST:-this host} failed (exit $?); the target is not measured cold" >&2; exit 1; }
elif [[ "$DRIVER" == "h2load" ]]; then
  h2load "${H2LOAD_FLAGS[@]}" -c "$CONNECTIONS" -t "$THREADS" -D "$WARMUP_SECONDS" "$BASE_URL$ENTITY_READ_ENDPOINT_PATH" > /dev/null 2>&1 || true
else
  wrk -t "$THREADS" -c "$CONNECTIONS" -d "$WARMUP" --script "$SCENARIO_DIR/wrk.lua" "$BASE_URL$ENTITY_READ_ENDPOINT_PATH" > /dev/null || true
fi

# Step 6.5: Reset pg_stat_statements counters before measurement
PG_STAT_STATEMENTS_WRAPPER_SCRIPT="$SCENARIO_DIR/pg_stat_statements-wrapper.sh"
if [[ -f "$PG_STAT_STATEMENTS_WRAPPER_SCRIPT" ]]; then
  source "$PG_STAT_STATEMENTS_WRAPPER_SCRIPT"
  echo "[step 6.5/9] Resetting pg_stat_statements counters before measurement..."
  pg_stat_statements_reset || true
fi

# Step 6.6: Start target resource sampler (target-side CPU/RSS/threads + JVM heap/
# NMT breakdown). Started here — after warmup, immediately before measurement — so
# the summarized cpu_time/RSS reflect the measurement window only, not warmup. This
# is what lets unconstrained runs express results per resource (rps/effective-core,
# rps/MB-RSS) and be compared across stacks (community/spring/quarkus).
RESOURCE_SAMPLES_CSV="$OUTPUT_DIR/resource-samples.csv"
RESOURCE_METRICS_JSON="$OUTPUT_DIR/resource-metrics.json"
RESOURCE_TARGET_PID=""
if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
  echo "[step 6.6/9] Starting target resource sampler on the SUT host for pid=$TARGET_APP_PID (local file, collected after the window)"
  bench_role_sut_agent sampler-start "$TARGET_APP_PID" "$SUT_TRIAL_DIR" || exit 1
elif command -v bench_start_resource_sampler >/dev/null 2>&1; then
  if [[ "$TARGET_APP_STARTED" -eq 1 && -n "$TARGET_APP_PID" ]]; then
    RESOURCE_TARGET_PID="$TARGET_APP_PID"
  else
    # External/reused target: no managed PID, so resolve it from the listening port.
    RESOURCE_TARGET_PID="$(bench_detect_pid_for_port "$TARGET_PORT" 2>/dev/null || true)"
  fi
  if [[ -n "$RESOURCE_TARGET_PID" && -d "/proc/$RESOURCE_TARGET_PID" ]]; then
    echo "[step 6.6/9] Starting target resource sampler for pid=$RESOURCE_TARGET_PID"
    bench_thread_counters "$RESOURCE_TARGET_PID" "$OUTPUT_DIR/thread-counters-start"
    bench_start_resource_sampler "$RESOURCE_TARGET_PID" "$RESOURCE_SAMPLES_CSV"
  else
    echo "[step 6.6/9] WARN: target pid not resolved (external/native?); resource-metrics.json will record pid-undetected"
    RESOURCE_TARGET_PID=""
  fi
fi

# OS-level sidecars (opt-in via BENCH_OS_SIDECARS=1, default OFF). entity-read is a
# cross-stack comparison, so per-thread %wait (C2 starvation) and per-CPU %sys/%soft
# (network/softirq burn) matter here too. See tools/bench/lib/os-sampler.sh.
OS_SIDECARS_LOGS_DIR="$OUTPUT_DIR/logs"
TARGET_PIDSTAT_CSV="$OS_SIDECARS_LOGS_DIR/target-pidstat.csv"
HOST_MPSTAT_CSV="$OS_SIDECARS_LOGS_DIR/host-mpstat.csv"
TARGET_PIDSTAT_PID=""
HOST_MPSTAT_PID=""
if [[ "${BENCH_OS_SIDECARS:-0}" == "1" ]] && command -v bench_start_pidstat_sampler >/dev/null 2>&1; then
  mkdir -p "$OS_SIDECARS_LOGS_DIR"
  if [[ -n "$RESOURCE_TARGET_PID" ]]; then
    TARGET_PIDSTAT_PID="$(bench_start_pidstat_sampler "$RESOURCE_TARGET_PID" "$TARGET_PIDSTAT_CSV" 1)"
    [[ -n "$TARGET_PIDSTAT_PID" ]] && echo "[step 6.6/9] pidstat sidecar → $TARGET_PIDSTAT_CSV"
  fi
  HOST_MPSTAT_PID="$(bench_start_mpstat_sampler "$HOST_MPSTAT_CSV" 1)"
  [[ -n "$HOST_MPSTAT_PID" ]] && echo "[step 6.6/9] mpstat sidecar → $HOST_MPSTAT_CSV"
fi

# Step 7: Measure
mark_run_phase measure
echo "[step 7/9] Measuring ($DURATION)..."
PERF_STAT_FILE="$OUTPUT_DIR/perf-stat.csv"
if [[ "$DRIVER" == "wrk2" ]]; then
  # wrk2 path: the target is already up + seeded (above); DELEGATE the measurement
  # to run-wrk2.sh (saturation-discovery -> warmup -> wrk2 fixed -R, HdrHistogram).
  # JFR + OS sidecars (started around this section) wrap the whole delegated run, so
  # they cover discovery+warmup+measure, not just the measurement window. perf-stat
  # is not wired for the delegated path. WRK2_TARGET_RPS (env) pins the rate; else
  # run-wrk2.sh auto-derives ~75% of observed saturation.
  WRK2_LATENCY_JSON="$OUTPUT_DIR/wrk2-latency.json"
  WRK2_RAW_FILE="${WRK2_LATENCY_JSON%.json}.raw.txt"
  echo "[step 7/9] Delegating CO-free latency measurement to run-wrk2.sh (HTTP/1.1, sub-saturation)"
  set +e
  LOAD_OUT=$(
    WRK_BASE_URL_OVERRIDE="$BASE_URL" \
    WRK_PATH_OVERRIDE="$ENTITY_READ_ENDPOINT_PATH" \
    WRK2_THREADS_OVERRIDE="$THREADS" \
    WRK2_CONNECTIONS_OVERRIDE="$CONNECTIONS" \
    WRK2_DURATION_OVERRIDE="$DURATION" \
    WRK2_CLIENT_CPU_AFFINITY="$CLIENT_CPU_AFFINITY" \
    WRK2_RESULT_JSON_OVERRIDE="$WRK2_LATENCY_JSON" \
    WRK2_TARGET_RPS="${WRK2_TARGET_RPS:-}" \
    HARDWARE_PROFILE="$PROFILE" \
    "$REPO_ROOT/scripts/run-wrk2.sh" "scenarios/entity-read-by-id" "scenarios/entity-read-by-id" 2>&1
  )
  WRK2_EXIT_CODE=$?
  set -e
  echo "$LOAD_OUT"
  if [[ "$WRK2_EXIT_CODE" -ne 0 || ! -f "$WRK2_LATENCY_JSON" ]]; then
    echo "ERROR: delegated wrk2 measurement failed (exit=$WRK2_EXIT_CODE); see output above." >&2
    exit 1
  fi
else
  if [[ "$DRIVER" == "h2load" ]]; then
    # --log-file captures per-request timings (start_us, status, dur_us) for the
    # MEASUREMENT run only (the warmup h2load above is not logged), so the latency
    # percentiles h2load itself omits can be computed offline. See
    # tools/aggregate-h2load-latency.sh (closed-loop / coordinated-omission caveat).
    H2LOAD_LOG_FILE="$OUTPUT_DIR/h2load-requests.log"
    LOAD_CMD=(h2load "${H2LOAD_FLAGS[@]}" -c "$CONNECTIONS" -t "$THREADS" -D "$DURATION_SECONDS" --log-file="$H2LOAD_LOG_FILE" "$BASE_URL$ENTITY_READ_ENDPOINT_PATH")
  else
    LOAD_CMD=(wrk -t "$THREADS" -c "$CONNECTIONS" -d "$DURATION" --script "$SCENARIO_DIR/wrk.lua" --latency "$BASE_URL$ENTITY_READ_ENDPOINT_PATH")
  fi

  # Pin the load driver to a cpuset disjoint from the target (--cpu-affinity) so the driver does not
  # steal the target's cores. Wrapping LOAD_CMD covers both the perf-stat and plain execution paths.
  if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
    # The driver runs on the load-generator host, in its checkout: wrk.lua and the
    # request path (WRK_REQUEST_PATH) are resolved there, and --client-cpu-affinity
    # is applied there. Its stdout comes back over SSH and is parsed below.
    LOAD_REMOTE_CMD="$(bench_roles_loadgen_command "$CLIENT_CPU_AFFINITY" "$WRK_REQUEST_PATH" "${LOAD_CMD[@]}")"
    if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
      LOAD_CMD=(bash -c "$LOAD_REMOTE_CMD")
    else
      LOAD_CMD=(ssh -n "${BENCH_ROLE_SSH_ARGS[@]}" "$BENCH_ROLE_LOADGEN_DEST" "$LOAD_REMOTE_CMD")
    fi
    echo "[step 7/9] Load driver on ${BENCH_ROLE_LOADGEN_DEST:-this host}: ${LOAD_REMOTE_CMD}"
    bench_roles_loadgen_record "$SCENARIO_DIR/wrk.lua" "$TOOL_NAME"
  elif [[ -n "$CLIENT_CPU_AFFINITY" ]]; then
    echo "[step 7/9] Pinning load driver via taskset: $CLIENT_CPU_AFFINITY (keep disjoint from target $CPU_AFFINITY)"
    LOAD_CMD=(taskset -c "$CLIENT_CPU_AFFINITY" "${LOAD_CMD[@]}")
  fi

  if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
    # Gate input and runner-cost bracket. The /proc/stat reads on the role hosts
    # sit outside the CPU snapshots, and the snapshots sit immediately around the
    # driver call, so the runner cost covers the measurement window only.
    bench_roles_sut_record
    [[ "$BENCH_ROLE_DB_REMOTE" == "1" ]] && bench_roles_db_record
    # A pid on the SUT host means nothing in this host's process table.
    ORCHESTRATOR_EXCLUDED_PID="${TARGET_APP_PID:-}"
    [[ "$BENCH_ROLE_SUT_REMOTE" != "1" ]] || ORCHESTRATOR_EXCLUDED_PID=""
    bench_roles_steal_snapshot start
    [[ "$BENCH_ROLE_SUT_REMOTE" != "1" ]] || bench_roles_connections_snapshot start
    bench_roles_orchestrator_snapshot start "$$" "$ORCHESTRATOR_EXCLUDED_PID"
  fi

  if [[ "${BENCH_TOPOLOGY:-}" == "single-guest-loopback" ]]; then
    bench_guest_window_start "$OUTPUT_DIR"
  fi

  if [[ "$PERF_STAT_REQUIRED" == "1" || "${BENCHMARK_CAPTURE_PERF_STAT:-0}" == "1" ]]; then
    if ! command -v perf >/dev/null 2>&1; then
      echo "ERROR: perf-stat capture requested but perf command is unavailable" >&2
      exit 1
    fi
    PERF_NO_SCALE="${BENCHMARK_PERF_NO_SCALE:-1}"
    if [[ "$PERF_NO_SCALE" != "0" && "$PERF_NO_SCALE" != "1" ]]; then
      echo "ERROR: BENCHMARK_PERF_NO_SCALE must be 0 or 1 (got '$PERF_NO_SCALE')" >&2
      exit 1
    fi
    PERF_ARGS=(-x, -o "$PERF_STAT_FILE")
    if [[ "$PERF_NO_SCALE" == "1" ]]; then
      if perf stat --help 2>&1 | grep -q -- '--no-scale'; then
        PERF_ARGS=(--no-scale "${PERF_ARGS[@]}")
      else
        echo "WARN: perf --no-scale not supported by this perf version; running perf stat with scaling enabled"
      fi
    fi
    echo "[step 7/9] Capturing perf stat to $PERF_STAT_FILE"
    set +e
    LOAD_OUT=$(perf stat "${PERF_ARGS[@]}" -- "${LOAD_CMD[@]}" 2>&1)
    PERF_EXIT_CODE=$?
    set -e
    if [[ "$PERF_EXIT_CODE" -ne 0 ]]; then
      PERF_ERROR_LOG="$OUTPUT_DIR/perf-error.log"
      printf '%s\n' "$LOAD_OUT" > "$PERF_ERROR_LOG"
      echo "ERROR: perf stat execution failed (exit_code=$PERF_EXIT_CODE)" >&2
      echo "ERROR: perf diagnostics saved to $PERF_ERROR_LOG" >&2
      echo "$LOAD_OUT"
      exit "$PERF_EXIT_CODE"
    fi
  else
    LOAD_OUT=$("${LOAD_CMD[@]}" 2>&1)
  fi
  if [[ "${BENCH_TOPOLOGY:-}" == "single-guest-loopback" ]]; then
    bench_guest_window_end "$OUTPUT_DIR" "$CPU_AFFINITY" "${BENCH_DB_CPUSET:-}" "$CLIENT_CPU_AFFINITY"
  fi
  if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
    bench_roles_orchestrator_snapshot end "$$" "$ORCHESTRATOR_EXCLUDED_PID"
    if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
      bench_roles_connections_snapshot end
      bench_roles_check_connections || true
    fi
    bench_roles_steal_snapshot end
  fi
  echo "$LOAD_OUT"
fi

# Persist the driver's raw output as a first-class run artifact, the same way the
# target's stdout is kept in target-app.log. The parsed result.json is a lossy
# projection of this; the raw log is the ground truth for what the load client
# (and which HTTP version/axis) actually did — needed for honest reproducibility.
# Extract the TLS negotiation h2load prints (ground truth for what the wire did).
# Empty for cleartext / for drivers that don't report it (wrk/wrk2).
TLS_PROTOCOL="$(printf '%s\n' "$LOAD_OUT" | sed -n 's/^TLS Protocol:[[:space:]]*//p' | head -1)"
TLS_CIPHER="$(printf '%s\n' "$LOAD_OUT" | sed -n 's/^Cipher:[[:space:]]*//p' | head -1)"
TLS_ALPN="$(printf '%s\n' "$LOAD_OUT" | sed -n 's/^Application protocol:[[:space:]]*//p' | head -1)"

if [[ -n "${OUTPUT_DIR:-}" ]]; then
  DRIVER_LOG="$OUTPUT_DIR/driver-${DRIVER}.log"
  {
    printf '# driver: %s  protocol: %s  transport: %s  tls: %s' \
      "$DRIVER" "${PROTOCOL:-?}" "${TRANSPORT_MODE:-?}" \
      "$([[ "$TLS_ENABLED" == "1" ]] && echo on || echo off)"
    [[ "$DRIVER" == "h2load" ]] && printf '  h2load-axis: %s' "${H2LOAD_AXIS_LABEL:-${H2LOAD_AXIS:-?}}"
    [[ -n "$TLS_PROTOCOL" ]] && printf '  negotiated: %s/%s/%s' "$TLS_PROTOCOL" "${TLS_ALPN:-?}" "$TLS_CIPHER"
    printf '\n# command: %s\n\n' "${LOAD_CMD[*]}"
    printf '%s\n' "$LOAD_OUT"
  } > "$DRIVER_LOG" 2>/dev/null \
    && echo "[entity-read-by-id] driver raw output saved: $DRIVER_LOG" \
    || echo "WARN: could not write driver log to $DRIVER_LOG" >&2
fi

# Honesty guard (defense in depth): when h2load runs over TLS it negotiates the
# HTTP version via ALPN and SILENTLY falls back to HTTP/1.1 if the server omits h2.
# If we asked for HTTP/2 but h2 did not negotiate, the measured traffic was H1 —
# fail rather than record an H1 run under an H2 (PROTOCOL=h2) label.
if [[ "$DRIVER" == "h2load" && "$PROTOCOL" == "h2" ]]; then
  # (1) Negative signal: an explicit ALPN fallback to HTTP/1.1 (covers the TLS path).
  if printf '%s\n' "$LOAD_OUT" | grep -Eq 'Server does not support ALPN|Falling back to HTTP/1\.1|No protocol negotiated'; then
    echo "ERROR: h2load requested HTTP/2 but the server did not negotiate h2 (ALPN fallback to HTTP/1.1 detected in the driver output)." >&2
    echo "ERROR: the measured traffic ran HTTP/1.1, so it cannot be labeled HTTP/2 ('$BASE_URL' served TLS without advertising h2 via ALPN)." >&2
    echo "ERROR: this target does not speak HTTP/2 over TLS; use a cleartext h2c endpoint (TLS off) against an h2c-capable target. Raw driver output: ${DRIVER_LOG:-<unsaved>}" >&2
    exit 1
  fi
  # (2) Positive signal (TLS only): require h2load to report it negotiated h2 via
  # ALPN. This fails closed even if a future nghttp2 reworded the fallback notice
  # above — absence of the positive marker is treated as not-h2. Cleartext h2c uses
  # prior-knowledge (no ALPN, no "Application protocol" line), so assert under TLS only.
  if [[ "$TLS_ENABLED" == "1" ]] \
     && ! printf '%s\n' "$LOAD_OUT" | grep -Eiq 'Application protocol:[[:space:]]*h2([[:space:]]|$)'; then
    echo "ERROR: h2load requested HTTP/2 over TLS but did not report 'Application protocol: h2' (ALPN did not confirm h2)." >&2
    echo "ERROR: refusing to label the run HTTP/2 without positive h2 negotiation evidence. Raw driver output: ${DRIVER_LOG:-<unsaved>}" >&2
    exit 1
  fi
fi

# Stop the resource sampler the moment measurement ends, so the sampled window is
# exactly the measurement window (summarize/augment happen below while the target
# is still alive, before cleanup tears it down).
if command -v bench_stop_resource_sampler >/dev/null 2>&1; then
  bench_stop_resource_sampler || true
  [[ -z "$RESOURCE_TARGET_PID" ]] || bench_thread_counters "$RESOURCE_TARGET_PID" "$OUTPUT_DIR/thread-counters-end"
fi
if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
  bench_role_sut_agent sampler-stop "$SUT_TRIAL_DIR" || true
fi
# Stop OS sidecars at the same boundary (converts raw tool output to CSV; no-op if
# not started).
if [[ -n "${TARGET_PIDSTAT_PID:-}" ]]; then
  bench_stop_pidstat_sampler "$TARGET_PIDSTAT_PID" "$TARGET_PIDSTAT_CSV"; TARGET_PIDSTAT_PID=""
fi
if [[ -n "${HOST_MPSTAT_PID:-}" ]]; then
  bench_stop_mpstat_sampler "$HOST_MPSTAT_PID" "$HOST_MPSTAT_CSV"; HOST_MPSTAT_PID=""
fi

# Fail loudly if the target died during measurement or no requests completed: a
# crashed/unreachable target must NOT be written out as a successful result.
if [[ "$TARGET_APP_STARTED" -eq 1 && -n "$TARGET_APP_PID" ]] && ! target_alive; then
  echo "ERROR: benchmark target (pid=$TARGET_APP_PID) died during measurement — run is INVALID (not a result)." >&2
  echo "ERROR: inspect $TARGET_APP_LOG and any hs_err_pid*.log / core dump in $REPO_ROOT." >&2
  [[ "$ENABLE_JFR" == "true" ]] && echo "NOTE: JFR was enabled. A SIGSEGV in JfrStorage::flush_regular_buffer from a virtual-thread frame is NOT a JDK flake — it means a custom JFR event was held (begin -> blocking op -> commit) across a virtual-thread unmount, flushing a stale carrier-bound buffer (reproducible on JDK 26 GA 26+35). --no-jfr is only a workaround to keep the run going, NOT a diagnosis. Fix is kernel-side: emit such events single-phase, after the blocking op. Check the target frame in hs_err_pid*.log (e.g. fixed for ConnectionAcquireEvent)."
  exit 1
fi
if [[ "$DRIVER" == "h2load" ]]; then
  # h2load: "requests: N total, N started, N done, ..."
  _LOAD_COMPLETED_REQUESTS="$(printf '%s\n' "$LOAD_OUT" | sed -nE 's/^requests:[[:space:]]*[0-9]+ total,[[:space:]]*[0-9]+ started,[[:space:]]*([0-9]+) done.*/\1/p' | head -1)"
else
  # wrk: "N requests in 2.00m, ..."
  _LOAD_COMPLETED_REQUESTS="$(printf '%s\n' "$LOAD_OUT" | sed -nE 's/^[[:space:]]*([0-9]+) requests in .*/\1/p' | head -1)"
fi
if [[ -n "$_LOAD_COMPLETED_REQUESTS" && "$_LOAD_COMPLETED_REQUESTS" -eq 0 ]]; then
  echo "ERROR: measurement completed 0 requests (target unreachable or crashed) — run is INVALID (not a result)." >&2
  echo "ERROR: inspect $TARGET_APP_LOG (socket errors above indicate the target was not serving)." >&2
  exit 1
fi
# Measurement window closed with the target alive and >0 requests: the measurement
# itself is valid. A cgroup OOM seen by the wrapper after this marker is a teardown-
# phase kill, not a measurement failure.
mark_run_phase measure_complete

# Summarize target resource samples (and, for a live JVM, augment with heap/NMT
# breakdown via jcmd) while the target is still alive — cleanup kills it on exit.
if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
  echo "[step 7.5/9] Summarizing target resource usage on the SUT host -> $RESOURCE_METRICS_JSON"
  bench_role_sut_agent collect "$TARGET_APP_PID" "$SUT_TRIAL_DIR" || true
  bench_role_pull sut "$SUT_TRIAL_DIR" "$OUTPUT_DIR" \
    || { echo "ERROR: the sampler's files could not be collected from the SUT host" >&2; exit 1; }
  rm -f "$OUTPUT_DIR/.sampler-start" "$OUTPUT_DIR/.target-pid"
elif command -v bench_summarize_resource_samples >/dev/null 2>&1 && [[ -f "$RESOURCE_SAMPLES_CSV" ]]; then
  echo "[step 7.5/9] Summarizing target resource usage -> $RESOURCE_METRICS_JSON"
  bench_summarize_resource_samples "$RESOURCE_SAMPLES_CSV" "$RESOURCE_METRICS_JSON" || true
  if [[ -f "$RESOURCE_METRICS_JSON" ]]; then
    # Footprint decomposition evidence (triad report §5): per-mapping smaps + the NMT
    # heap address range, captured while the target is still serving-warm. Cheap and
    # fail-safe — smaps first, NMT second — and attributed offline by
    # tools/extract-footprint-decomposition.sh. Never derive a heap/non-heap split by
    # subtracting -Xmx from RSS: without AlwaysPreTouch, committed > resident.
    if command -v bench_capture_footprint_snapshot >/dev/null 2>&1 \
       && [[ -n "$RESOURCE_TARGET_PID" && -d "/proc/$RESOURCE_TARGET_PID" ]]; then
      bench_capture_footprint_snapshot \
        "$RESOURCE_TARGET_PID" "$(dirname "$RESOURCE_METRICS_JSON")" "measurement-end" || true
    fi

    if [[ -n "$RESOURCE_TARGET_PID" && -d "/proc/$RESOURCE_TARGET_PID" ]] \
       && command -v bench_augment_resource_metrics_with_jvm_breakdown >/dev/null 2>&1; then
      # Constrained-scope safety now lives in the sampler lib: it escapes jcmd to a
      # sibling slice (benchdiag.slice) or declines and records the reason, so it can
      # never OOM the run the way a bare in-scope jcmd would. The branch that used to
      # skip NMT wholesale under BENCHMARK_CONSTRAINED_SCOPE_ACTIVE is therefore gone —
      # that skip is exactly why the matched-heap campaigns carry no NMT at all, and
      # why §5's composition question could not be answered from existing artifacts.
      bench_augment_resource_metrics_with_jvm_breakdown "$RESOURCE_TARGET_PID" "$RESOURCE_METRICS_JSON" || true
    elif command -v jq >/dev/null 2>&1; then
      # Native image / external target / undetected pid: no jcmd surface for a heap
      # breakdown — record the reason so the sidecar is unambiguous, not silently bare.
      tmp_rm="$(mktemp)"
      if jq '. + {jvm_breakdown_note: "jcmd heap/NMT breakdown unavailable (native image, external target, or pid undetected)"}' \
           "$RESOURCE_METRICS_JSON" > "$tmp_rm" 2>/dev/null; then
        mv "$tmp_rm" "$RESOURCE_METRICS_JSON"
      else
        rm -f "$tmp_rm"
      fi
    fi
  fi
fi

# Dump + stop JFR while the target is still alive (before cleanup kills it).
if [[ "$ENABLE_JFR" == "true" && -n "$JFR_FILE" ]]; then
  echo "[step 7/9] Dumping JFR recording to $JFR_FILE"
  bench_capture_jfr_metadata "$TARGET_APP_PID" "$JFR_LOGS_DIR" "$JFR_FILE" || true
  if [[ -f "$JFR_FILE" ]]; then
    echo "[step 7/9] JFR recording saved: $JFR_FILE ($(du -h "$JFR_FILE" 2>/dev/null | cut -f1))"
  else
    echo "WARN: JFR dump did not produce a file (see $JFR_LOGS_DIR/jfr-*.json)"
  fi
fi

# Capture post-measurement pg_stat_statements snapshot
if [[ -f "$PG_STAT_STATEMENTS_WRAPPER_SCRIPT" ]]; then
  PG_STAT_STATEMENTS_POST_FILE="$BENCH_SCENARIO_DIAGNOSTICS_DIR/pg_stat_statements-post-measurement.json"
  echo "[step 7.5/9] Capturing pg_stat_statements post-measurement snapshot..."
  pg_stat_statements_snapshot "$PG_STAT_STATEMENTS_POST_FILE" "measurement" || true
fi

# Last of all while the target is alive: this load must not reach anything recorded for the measurement.
if [[ "$SYSCALL_WINDOW_SECONDS" != "0" ]]; then
  echo "[step 7.6/9] Counting system calls for ${SYSCALL_WINDOW_SECONDS} s under a separate load"
  count_syscalls_after_measurement || echo "WARN: system calls were not counted, see $OUTPUT_DIR/syscalls-per-request.json" >&2
fi

if [[ "$DRIVER" == "wrk2" ]]; then
  # Metrics from the delegated run-wrk2.sh artifacts: rps + CO-free HdrHistogram
  # percentiles from the JSON; request/error counts from the measurement raw (run-wrk2
  # tees ONLY the wrk2 measurement there, so discovery/warmup do not contaminate them).
  THROUGHPUT_RPS=$(jq -r '.requests_per_sec // empty' "$WRK2_LATENCY_JSON" 2>/dev/null)
  _wrk2_pct() { local pct="$1"; jq -r --arg p "$pct" '(.latency_percentiles[]? | select(.percentile==$p) | .latency_us) // empty' "$WRK2_LATENCY_JSON" 2>/dev/null | head -1; }
  LATENCY_P50_US=$(_wrk2_pct p50)
  LATENCY_P75_US=$(_wrk2_pct p75)
  LATENCY_P90_US=$(_wrk2_pct p90)
  LATENCY_P99_US=$(_wrk2_pct p99)
  LATENCY_P999_US=$(_wrk2_pct p99.9)
  LATENCY_MEAN_US=""   # wrk2 JSON exposes percentiles, not mean/stdev/max
  LATENCY_STDEV_US=""
  LATENCY_MAX_US=""
  TOTAL_REQUESTS=""
  NON2XX_ERRORS=0
  SOCKET_ERRORS=0
  if [[ -f "$WRK2_RAW_FILE" ]]; then
    TOTAL_REQUESTS=$(awk '/requests in/ {gsub(/,/,"",$1); print $1; exit}' "$WRK2_RAW_FILE")
    _n2=$(awk '/Non-2xx or 3xx responses:/ {print $5; exit}' "$WRK2_RAW_FILE"); [[ -n "$_n2" ]] && NON2XX_ERRORS=$_n2
    _se=$(bench_wrk_socket_errors < "$WRK2_RAW_FILE"); [[ -n "$_se" ]] && SOCKET_ERRORS=$_se
  fi
  TOTAL_ERRORS=$((NON2XX_ERRORS + SOCKET_ERRORS))
  echo "[step 7/9] wrk2 latency: $WRK2_LATENCY_JSON (p50=${LATENCY_P50_US:-na}us p99=${LATENCY_P99_US:-na}us p99.9=${LATENCY_P999_US:-na}us; CO-free sub-saturation — check load_fraction/at_saturation in the JSON)"
elif [[ "$DRIVER" == "h2load" ]]; then
  # h2load summary:
  #   finished in 120.05s, 3328.80 req/s, 29.21MB/s
  #   requests: N total, N started, N done, N succeeded, N failed, N errored, N timeout
  #   status codes: N 2xx, N 3xx, N 4xx, N 5xx
  #   <hdr> min max mean sd +/- sd
  #   time for request:  <min> <max> <mean> <sd> <+/-sd>
  # h2load's own summary has NO percentiles; we recover p50/p75/p90/p99/p999 from
  # the --log-file via tools/aggregate-h2load-latency.sh (closed-loop CO caveat
  # recorded in the sidecar). If the log/aggregator is unavailable they stay null.
  THROUGHPUT_RPS=$(sed -nE 's/.*finished in [0-9.]+(m|ms|s|us|h), ([0-9.]+) req\/s,.*/\2/p' <<<"$LOAD_OUT" | head -1)
  H2_TFR_LINE=$(printf '%s\n' "$LOAD_OUT" | awk '/time for request:/ {print; exit}')
  LATENCY_MEAN_US=$(to_us "$(awk '{print $6}' <<<"$H2_TFR_LINE")")
  LATENCY_MAX_US=$(to_us "$(awk '{print $5}' <<<"$H2_TFR_LINE")")
  LATENCY_STDEV_US=$(to_us "$(awk '{print $7}' <<<"$H2_TFR_LINE")")
  LATENCY_P50_US=""
  LATENCY_P75_US=""
  LATENCY_P90_US=""
  LATENCY_P99_US=""
  LATENCY_P999_US=""
  # Offline percentiles from the per-request log. Never fatal; emits valid JSON.
  if [[ -n "${H2LOAD_LOG_FILE:-}" && -f "$H2LOAD_LOG_FILE" ]]; then
    H2LOAD_LATENCY_JSON="$OUTPUT_DIR/h2load-latency.json"
    if "$REPO_ROOT/tools/aggregate-h2load-latency.sh" "$H2LOAD_LOG_FILE" "$H2LOAD_LATENCY_JSON" 2>/dev/null; then
      LATENCY_P50_US=$(jq -r '.latency_p50_us // empty' "$H2LOAD_LATENCY_JSON" 2>/dev/null)
      LATENCY_P75_US=$(jq -r '.latency_p75_us // empty' "$H2LOAD_LATENCY_JSON" 2>/dev/null)
      LATENCY_P90_US=$(jq -r '.latency_p90_us // empty' "$H2LOAD_LATENCY_JSON" 2>/dev/null)
      LATENCY_P99_US=$(jq -r '.latency_p99_us // empty' "$H2LOAD_LATENCY_JSON" 2>/dev/null)
      LATENCY_P999_US=$(jq -r '.latency_p999_us // empty' "$H2LOAD_LATENCY_JSON" 2>/dev/null)
      echo "[step 7/9] h2load latency percentiles: $H2LOAD_LATENCY_JSON (p50=${LATENCY_P50_US:-na}us p99=${LATENCY_P99_US:-na}us, closed-loop/CO caveat applies)"
    fi
  fi
  H2_REQ_LINE=$(printf '%s\n' "$LOAD_OUT" | awk '/^requests:/ {print; exit}')
  TOTAL_REQUESTS=$(sed -nE 's/^requests:[[:space:]]*([0-9]+) total.*/\1/p' <<<"$H2_REQ_LINE")
  H2_FAILED=$(sed -nE 's/.*[, ]([0-9]+) failed,.*/\1/p' <<<"$H2_REQ_LINE")
  H2_ERRORED=$(sed -nE 's/.*[, ]([0-9]+) errored,.*/\1/p' <<<"$H2_REQ_LINE")
  H2_TIMEOUT=$(sed -nE 's/.*[, ]([0-9]+) timeout.*/\1/p' <<<"$H2_REQ_LINE")
  H2_STATUS_LINE=$(printf '%s\n' "$LOAD_OUT" | awk '/^status codes:/ {print; exit}')
  H2_4XX=$(sed -nE 's/.*[, ]([0-9]+) 4xx.*/\1/p' <<<"$H2_STATUS_LINE")
  H2_5XX=$(sed -nE 's/.*[, ]([0-9]+) 5xx.*/\1/p' <<<"$H2_STATUS_LINE")
  for _v in H2_FAILED H2_ERRORED H2_TIMEOUT H2_4XX H2_5XX; do
    [[ -z "${!_v}" ]] && printf -v "$_v" '%s' 0
  done
  # Transport/protocol failures plus non-success status codes, mirroring wrk's
  # Non-2xx + socket-error accounting.
  TOTAL_ERRORS=$((H2_FAILED + H2_ERRORED + H2_TIMEOUT + H2_4XX + H2_5XX))
else
  THROUGHPUT_RPS=$(awk '/Requests\/sec:/ {print $2; exit}' <<<"$LOAD_OUT")
  LATENCY_STATS_LINE=$(printf '%s\n' "$LOAD_OUT" | awk '/Thread Stats/{in_stats=1;next} in_stats && /^[[:space:]]*Latency[[:space:]]/ {print; exit}')
  LATENCY_MEAN_US=$(to_us "$(awk '{print $2}' <<<"$LATENCY_STATS_LINE")")
  LATENCY_STDEV_US=$(to_us "$(awk '{print $3}' <<<"$LATENCY_STATS_LINE")")
  LATENCY_MAX_US=$(to_us "$(awk '{print $4}' <<<"$LATENCY_STATS_LINE")")
  LATENCY_P50_US=$(to_us "$(awk '$1 == "50%" {print $2; exit}' <<<"$LOAD_OUT")")
  LATENCY_P75_US=$(to_us "$(awk '$1 == "75%" {print $2; exit}' <<<"$LOAD_OUT")")
  LATENCY_P90_US=$(to_us "$(awk '$1 == "90%" {print $2; exit}' <<<"$LOAD_OUT")")
  LATENCY_P99_US=$(to_us "$(awk '$1 == "99%" {print $2; exit}' <<<"$LOAD_OUT")")
  LATENCY_P999_US=""   # wrk --latency reports 50/75/90/99 only; p99.9 needs wrk2 (run-wrk2.sh)
  TOTAL_REQUESTS=$(awk '/requests in/ {gsub(/,/, "", $1); print $1; exit}' <<<"$LOAD_OUT")
  NON2XX_ERRORS=$(awk '/Non-2xx or 3xx responses:/ {print $5; exit}' <<<"$LOAD_OUT")
  SOCKET_ERRORS=$(bench_wrk_socket_errors <<<"$LOAD_OUT")

  if [[ -z "$NON2XX_ERRORS" ]]; then
    NON2XX_ERRORS=0
  fi
  if [[ -z "$SOCKET_ERRORS" ]]; then
    SOCKET_ERRORS=0
  fi

  TOTAL_ERRORS=$((NON2XX_ERRORS + SOCKET_ERRORS))
fi
ERROR_RATE_PCT=$(LC_ALL=C awk -v errors="$TOTAL_ERRORS" -v total="${TOTAL_REQUESTS:-0}" 'BEGIN {
  if (total > 0) {
    printf "%.6f", (errors * 100.0) / total
  } else {
    printf "0.000000"
  }
}')

RUN_CONFIG_JSON=$(jq -n \
  --argjson duration_seconds "$DURATION_SECONDS" \
  --argjson warmup_seconds "$WARMUP_SECONDS" \
  --argjson threads "$THREADS" \
  --argjson connections "$CONNECTIONS" \
  --arg backend_network_mode "${BACKEND_NETWORK_MODE:-bridge}" \
  --arg endpoint_path "$ENTITY_READ_ENDPOINT_PATH" \
  '{
    duration_seconds: $duration_seconds,
    warmup_seconds: $warmup_seconds,
    threads: $threads,
    connections: $connections,
    backend_network_mode: $backend_network_mode,
    endpoint_path: $endpoint_path
  }')

METRICS_JSON=$(jq -n \
  --arg throughput_rps "$THROUGHPUT_RPS" \
  --arg latency_mean_us "$LATENCY_MEAN_US" \
  --arg latency_stdev_us "$LATENCY_STDEV_US" \
  --arg latency_max_us "$LATENCY_MAX_US" \
  --arg latency_p50_us "$LATENCY_P50_US" \
  --arg latency_p75_us "$LATENCY_P75_US" \
  --arg latency_p90_us "$LATENCY_P90_US" \
  --arg latency_p99_us "$LATENCY_P99_US" \
  --arg latency_p999_us "$LATENCY_P999_US" \
  --arg total_requests "$TOTAL_REQUESTS" \
  --arg total_errors "$TOTAL_ERRORS" \
  --arg error_rate_pct "$ERROR_RATE_PCT" \
  '
  def num_or_null($v):
    if ($v == null) then null
    else (($v|tostring|gsub(",";".")|gsub("^[[:space:]]+|[[:space:]]+$";"")) as $t
      | if $t=="" then null else (($t|tonumber?) // null) end)
    end;

  {
    throughput_rps: num_or_null($throughput_rps),
    latency_mean_us: num_or_null($latency_mean_us),
    latency_stdev_us: num_or_null($latency_stdev_us),
    latency_max_us: num_or_null($latency_max_us),
    latency_p50_us: num_or_null($latency_p50_us),
    latency_p75_us: num_or_null($latency_p75_us),
    latency_p90_us: num_or_null($latency_p90_us),
    latency_p99_us: num_or_null($latency_p99_us),
    latency_p999_us: num_or_null($latency_p999_us),
    total_requests: num_or_null($total_requests),
    total_errors: num_or_null($total_errors),
    error_rate_pct: num_or_null($error_rate_pct)
  }
  # Drop unmeasured metrics (e.g. h2load has no latency percentiles) rather than
  # emitting null: the schema types these as number, so null would fail and a
  # faked 0 would lie. Absent = honestly not measured by this driver.
  | with_entries(select(.value != null))')

# Step 8: Write result artifact
echo "[step 8/9] Writing result artifact..."
RESULT_FILE="$OUTPUT_DIR/result.json"
COMMIT_SHA=$(git -C . rev-parse HEAD 2>/dev/null || echo "unknown")
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
RUN_ID="entity-read-by-id-$(date +%Y%m%d-%H%M%S)-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"

# Map claim_scope to schema enum value
case "$CLAIM_SCOPE" in
  exploratory)          RESULT_CLAIM_SCOPE="exploratory" ;;
  comparison-eligible)  RESULT_CLAIM_SCOPE="comparison_eligible" ;;
  *)                    RESULT_CLAIM_SCOPE="descriptive_only" ;;
esac

# Map execution_class for reproducibility axis labels.
case "$CLAIM_SCOPE" in
  comparison-eligible) EXECUTION_CLASS="guard" ;;
  exploratory)         EXECUTION_CLASS="exploratory" ;;
  *)                   EXECUTION_CLASS="exploratory" ;;
esac

# TLS provenance: record whether TLS was on and what the wire actually negotiated
# (from the h2load output). Provider is the target's choice and not asserted here.
if [[ "$TLS_ENABLED" == "1" ]]; then
  TLS_JSON=$(jq -n --arg p "$TLS_PROTOCOL" --arg c "$TLS_CIPHER" --arg a "$TLS_ALPN" \
    '{enabled:true}
     + (if $p!="" then {protocol:$p} else {} end)
     + (if $c!="" then {cipher:$c} else {} end)
     + (if $a!="" then {alpn:$a} else {} end)')
else
  TLS_JSON='{"enabled":false}'
fi

cat > "$RESULT_FILE" <<EOF
{
  "schema_version": "1",
  "run_id": "$RUN_ID",
  "timestamp": "$TIMESTAMP",
  "scenario": "entity-read-by-id",
  "tool": "$TOOL_NAME",
  "env_ref": "$OUTPUT_DIR/env.json",
  "claim_scope": "$RESULT_CLAIM_SCOPE",
  "execution_class": "$EXECUTION_CLASS",
  "comparison_axis": "within-tier",
  "runner_status": "success",
  "reproducibility_status": "complete",
  "final_reason": "ok",
  "transport_mode": "$TRANSPORT_MODE",
  "tls": $TLS_JSON,
  "target": {
    "repo": "exeris-benchmarks",
    "version": "$TARGET_APP_NAME",
    "tier": "community",
    "mode": "baseline-db",
    "protocol": "$PROTOCOL",
    "commit_sha": "$COMMIT_SHA"
  },
  "seed_ref": {
    "manifest_version": "1",
    "scenario_id": "entity-read-by-id",
    "schema_migration_version": "V1",
    "entity_count": 1000,
    "verified": true
  },
  "run_config": $RUN_CONFIG_JSON,
  "metrics": $METRICS_JSON,
  "notes": "backendMode=$BACKEND_MODE targetRuntimeEffective=$TARGET_RUNTIME_EFFECTIVE targetBuild=$TARGET_BUILD cpuAffinity=${CPU_AFFINITY:-none} clientCpuAffinity=${CLIENT_CPU_AFFINITY:-none}",
  "tags": ["backend-mode:$BACKEND_MODE", "target-runtime-effective:$TARGET_RUNTIME_EFFECTIVE", "target-build:$TARGET_BUILD"],
  "raw_output": $(echo "$LOAD_OUT" | jq -Rs .)
}
EOF

if [[ -n "$TARGET_ARM" || "$LAB_CONTRACT" == "1" ]]; then
  result_tmp="$(mktemp)"
  jq --argjson arm "${ARM_PROVENANCE_JSON:-null}" \
     --arg contract_id "$([[ "$LAB_CONTRACT" == "1" ]] && echo "$CONTRACT_NAME")" \
     --arg track_id "${BENCHMARK_TRACK_ID:-}" \
     --arg profile "$PROFILE" \
     'if $arm != null then .target.version = $arm.target_id | .target.arm = $arm else . end
      | if $contract_id != "" then
          .run_config.contract_id = $contract_id
          | .run_config.metadata.hardware_profile = $profile
          | (if $track_id != "" then .run_config.track_id = $track_id else . end)
        else . end' "$RESULT_FILE" > "$result_tmp"
  mv "$result_tmp" "$RESULT_FILE"
fi

if [[ "$BENCH_ROLE_MODE" == "1" ]]; then
  # Role placement, the three gates and the runner's own CPU cost. The result carries role_topology; a failed gate lowers its claim_scope.
  ROLE_TOPOLOGY_FILE="$OUTPUT_DIR/role-topology.json"
  ROLE_GATES_FILE="$OUTPUT_DIR/role-gates.json"
  ORCHESTRATOR_COST_FILE="$OUTPUT_DIR/orchestrator-cost.json"
  bench_roles_write_orchestrator_cost "$ORCHESTRATOR_COST_FILE" "${ORCHESTRATOR_EXCLUDED_PID:-}" "$OUTPUT_DIR/resource-sampler-cost.json"
  bench_roles_write_gates "$ROLE_GATES_FILE"
  bench_roles_write_topology "$ROLE_TOPOLOGY_FILE" "$OUTPUT_DIR" "runtime/compose/entity-read-by-id-db.tuned.yml" \
    "$CPU_AFFINITY" "$CLIENT_CPU_AFFINITY" "$DB_PORT" "$TARGET_PORT"
  bench_roles_merge_into_result "$RESULT_FILE" "$ROLE_TOPOLOGY_FILE" "$ROLE_GATES_FILE" "$OUTPUT_DIR"
  # reproducibility-metadata.json carries the same lowered scope as the result.
  [[ "$BENCH_ROLE_GATES_OVERALL" == "pass" ]] || RESULT_CLAIM_SCOPE="descriptive_only"
  echo "[step 8/9] Role gates: $(jq -r '[.gates | to_entries[] | "\(.key)=\(.value.status)"] | join(" ")' "$ROLE_GATES_FILE") overall=$BENCH_ROLE_GATES_OVERALL -> $ROLE_GATES_FILE"
  if [[ "$BENCH_ROLE_SUT_REMOTE" == "1" ]]; then
    echo "[step 8/9] Load-generator CPU over the measurement window: $(jq -r '.host_cpu.roles.loadgen | "\(.busy_pct) % of \(.logical_cpus) CPUs, busiest \(.max_cpu_busy_pct) %"' "$ROLE_GATES_FILE")"
    echo "[step 8/9] Resource sampler CPU on the SUT host: $(jq -r '.sut_side | if .status == "measured" then "\(.cpu_seconds) s over \(.lifetime_seconds) s = \(.share_of_host_cpu_pct) % of \(.host_logical_cpus) CPUs" else .status end' "$ORCHESTRATOR_COST_FILE") -> $ORCHESTRATOR_COST_FILE"
  else
    echo "[step 8/9] Runner CPU on the SUT host over the measurement window: $(jq -r 'if .status == "measured" then "\(.cpu_seconds) s over \(.window.wall_seconds) s = \(.share_of_host_cpu_pct) % of \(.host_logical_cpus) CPUs" else .status end' "$ORCHESTRATOR_COST_FILE") -> $ORCHESTRATOR_COST_FILE"
  fi
fi

REPRO_FILE="$OUTPUT_DIR/reproducibility-metadata.json"
STEADY_STATE_FILE="$OUTPUT_DIR/steady-state-evidence.json"
TOOL_VERSION_LINE="$("$TOOL_NAME" --version 2>&1 | head -1 || true)"
if [[ "$BENCH_ROLE_LOADGEN_REMOTE" == "1" ]]; then
  # The driver that ran is the one on the load-generator host.
  TOOL_VERSION_LINE="${BENCH_ROLE_EVIDENCE[loadgen_tool_version]:-}"
fi
if [[ -z "$TOOL_VERSION_LINE" ]]; then
  TOOL_VERSION_LINE="unknown"
fi

if [[ -f "$OUTPUT_DIR/env.json" ]]; then
  JDK_VENDOR="$(jq -r '.jdk.vendor // "unknown"' "$OUTPUT_DIR/env.json")"
  JDK_VERSION="$(jq -r '.jdk.version // "unknown"' "$OUTPUT_DIR/env.json")"
  HARDWARE_PROFILE_REF="$(jq -r '.hardware_profile // "unknown"' "$OUTPUT_DIR/env.json")"
  JVM_FLAGS_JSON="$(jq -c '.jvm_flags // []' "$OUTPUT_DIR/env.json")"
  # hardware_profile does not pin the kernel/scheduler; surface both into repro metadata.
  KERNEL_VERSION="$(jq -r '.kernel // "unknown"' "$OUTPUT_DIR/env.json")"
  OS_SCHEDULER="$(jq -r '.os_scheduler // "unknown"' "$OUTPUT_DIR/env.json")"
else
  JDK_VENDOR="unknown"
  JDK_VERSION="unknown"
  HARDWARE_PROFILE_REF="$PROFILE"
  JVM_FLAGS_JSON="[]"
  KERNEL_VERSION="unknown"
  OS_SCHEDULER="unknown"
fi

jq -n \
  --arg timestamp "$TIMESTAMP" \
  --arg commit_sha "$COMMIT_SHA" \
  --arg scenario_id "entity-read-by-id" \
  --arg scenario_classification "runtime-baseline-db-read-path" \
  --arg contract "${CONTRACT_NAME:-none}" \
  --arg jdk_vendor "$JDK_VENDOR" \
  --arg jdk_version "$JDK_VERSION" \
  --arg hardware_profile_ref "$HARDWARE_PROFILE_REF" \
  --arg kernel_version "${KERNEL_VERSION:-unknown}" \
  --arg os_scheduler "${OS_SCHEDULER:-unknown}" \
  --arg tool "$TOOL_NAME" \
  --arg tool_version "$TOOL_VERSION_LINE" \
  --arg tier "community" \
  --arg protocol_mode "$PROTOCOL" \
  --arg benchmark_family "$BENCHMARK_FAMILY" \
  --arg transport_mode "$TRANSPORT_MODE" \
  --arg execution_class "$EXECUTION_CLASS" \
  --arg comparison_axis "within-tier" \
  --arg claim_scope "$RESULT_CLAIM_SCOPE" \
  --arg mode "baseline-db" \
  --arg wiring_model "backend-mode:$BACKEND_MODE target-runtime-effective:$TARGET_RUNTIME_EFFECTIVE target-build:$TARGET_BUILD" \
  --arg seed_manifest_ref "$SCENARIO_DIR/seed/seed-manifest.json" \
  --arg seed_manifest_version "1" \
  --argjson jvm_flags "$JVM_FLAGS_JSON" \
  --argjson threads "$THREADS" \
  --argjson connections "$CONNECTIONS" \
  --argjson warmup_seconds "$WARMUP_SECONDS" \
  --argjson duration_seconds "$DURATION_SECONDS" \
  --arg backend_network_mode "${BACKEND_NETWORK_MODE:-bridge}" \
  '{
    timestamp: $timestamp,
    benchmark_commit_sha: $commit_sha,
    target_commit_sha: $commit_sha,
    scenario_id: $scenario_id,
    scenario_classification: $scenario_classification,
    contract: $contract,
    jdk: {
      vendor: $jdk_vendor,
      version: $jdk_version
    },
    jvm_flags: $jvm_flags,
    hardware_profile_ref: $hardware_profile_ref,
    kernel_version: $kernel_version,
    os_scheduler: $os_scheduler,
    tool: {
      name: $tool,
      version: $tool_version
    },
    axis_labels: {
      tier: $tier,
      protocol_mode: $protocol_mode,
      benchmark_family: $benchmark_family,
      transport_mode: $transport_mode,
      execution_class: $execution_class,
      comparison_axis: $comparison_axis,
      claim_scope: $claim_scope
    },
    mode: $mode,
    wiring_model: $wiring_model,
    run_config: {
      threads: $threads,
      connections: $connections,
      warmup_seconds: $warmup_seconds,
      duration_seconds: $duration_seconds,
      backend_network_mode: $backend_network_mode
    },
    seed_manifest_refs: {
      manifest_ref: $seed_manifest_ref,
      manifest_version: $seed_manifest_version
    }
  }' > "$REPRO_FILE"
if [[ "$SYSCALL_WINDOW_SECONDS" != "0" ]]; then
  jq --argjson seconds "$SYSCALL_WINDOW_SECONDS" --arg status "$(jq -r '.status' "$OUTPUT_DIR/syscalls-per-request.json" 2>/dev/null || echo not_measured)" \
    '. + {syscall_count_window: {seconds: $seconds, position: "after_measurement", status: $status}}' "$REPRO_FILE" > "$REPRO_FILE.tmp" \
    && mv "$REPRO_FILE.tmp" "$REPRO_FILE"
fi
if [[ -f "$OUTPUT_DIR/thread-counters-end" && "${_LOAD_COMPLETED_REQUESTS:-}" =~ ^[0-9]+$ ]]; then
  python3 tools/bench/lib/thread-counters.py summary "$OUTPUT_DIR"/thread-counters-{start,end} "$_LOAD_COMPLETED_REQUESTS" \
    > "$OUTPUT_DIR/thread-counters.json" || true
fi

jq -n \
  --arg throughput_rps "${THROUGHPUT_RPS:-}" \
  --arg latency_mean_us "${LATENCY_MEAN_US:-}" \
  --arg latency_p99_us "${LATENCY_P99_US:-}" \
  --arg duration_seconds "$DURATION_SECONDS" \
  --arg warmup_seconds "$WARMUP_SECONDS" \
  --arg note "Window-level evidence derived from measured run window only; warmup is excluded from metric aggregation." \
  '
  def num_or_null($v):
    if ($v == null) then null
    else (($v|tostring|gsub(",";".")|gsub("^[[:space:]]+|[[:space:]]+$";"")) as $t
      | if $t=="" then null else (($t|tonumber?) // null) end)
    end;

  {
    throughput_rps: num_or_null($throughput_rps),
    latency_mean_us: num_or_null($latency_mean_us),
    latency_p99_us: num_or_null($latency_p99_us),
    duration_seconds: num_or_null($duration_seconds),
    warmup_seconds: num_or_null($warmup_seconds),
    note: $note
  }' > "$STEADY_STATE_FILE"

echo "[step 9/9] Validating result artifact against schema..."
SCHEMA_FILE="schemas/benchmark-result.schema.json"
if command -v check-jsonschema >/dev/null 2>&1; then
  check-jsonschema --schemafile "$SCHEMA_FILE" "$RESULT_FILE" \
    && echo "[step 9/9] Schema validation PASSED" \
    || { echo "ERROR: result artifact failed schema validation — see above"; exit 1; } >&2
elif command -v ajv >/dev/null 2>&1; then
  ajv validate -s "$SCHEMA_FILE" -d "$RESULT_FILE" \
    && echo "[step 9/9] Schema validation PASSED" \
    || { echo "ERROR: result artifact failed schema validation"; exit 1; } >&2
elif command -v python3 >/dev/null 2>&1; then
  set +e
  python3 - "$SCHEMA_FILE" "$RESULT_FILE" <<'PY'
import json
import sys

schema_path = sys.argv[1]
data_path = sys.argv[2]

try:
    import jsonschema
except Exception:
    print("ERROR: python3 fallback requires the 'jsonschema' module (install via: python3 -m pip install jsonschema)", file=sys.stderr)
    sys.exit(2)

with open(schema_path, "r", encoding="utf-8") as f:
    schema = json.load(f)

with open(data_path, "r", encoding="utf-8") as f:
    data = json.load(f)

try:
    jsonschema.validate(instance=data, schema=schema)
except jsonschema.exceptions.ValidationError as e:
    instance_path = ".".join(str(p) for p in e.path) if e.path else "$"
    schema_path_str = ".".join(str(p) for p in e.schema_path) if e.schema_path else "$"
    print(f"ERROR: Schema validation failed: {e.message}", file=sys.stderr)
    print(f"  instance path: {instance_path}", file=sys.stderr)
    print(f"  schema path: {schema_path_str}", file=sys.stderr)
    sys.exit(1)

print("Schema validation PASSED (python3+jsonschema)")
sys.exit(0)
PY
  PYTHON_SCHEMA_RC=$?
  set -e

  case "$PYTHON_SCHEMA_RC" in
    0)
      echo "[step 9/9] Schema validation PASSED"
      ;;
    1)
      echo "ERROR: result artifact failed schema validation" >&2
      exit 1
      ;;
    2)
      echo "ERROR: python3 fallback unavailable because the 'jsonschema' module is not installed" >&2
      exit 1
      ;;
    *)
      echo "ERROR: python3 schema validation failed with unexpected exit code: $PYTHON_SCHEMA_RC" >&2
      exit 1
      ;;
  esac
else
  echo "ERROR: No schema validator available. Tried in order: check-jsonschema, ajv, python3+jsonschema" >&2
  exit 1
fi

if [[ -f "$RESOURCE_METRICS_JSON" ]]; then
  echo "Target resource usage (measurement window): $RESOURCE_METRICS_JSON"
fi
if [[ "$BENCH_ROLE_MODE" == "1" && "$BENCH_ROLE_GATES_OVERALL" != "pass" ]]; then
  echo "ERROR: role gate failed ($(jq -r '[.gates | to_entries[] | select(.value.status != "pass") | .key] | join(", ")' "$ROLE_GATES_FILE")); the artefacts are kept in $OUTPUT_DIR with claim_scope=descriptive_only. See $ROLE_GATES_FILE." >&2
  exit 1
fi
echo "Done. claim_scope=$CLAIM_SCOPE -> $RESULT_CLAIM_SCOPE | results in $OUTPUT_DIR"
echo "Done. claim_scope=$CLAIM_SCOPE -- results in $OUTPUT_DIR"
