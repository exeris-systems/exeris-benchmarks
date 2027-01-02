#!/usr/bin/env bash
# Counters run on all guest CPUs, not per process: per-process counting halves the throughput in this guest.
# Diagnostic, non_eligible: cycles, instructions and cache misses per request of Exeris 0.13.2 at
# saturation, bridge against LAN, and LAN while idle exb-db and exb-gen on the SUT's host run a CPU-only load.
set -euo pipefail
cd ~/exeris-benchmarks; export JDK25_HOME=/opt/jdk25 JAVA_HOME=/opt/jdk25
source tools/bench/lib/target-arm.sh
OUT=results/diagnostic/lan-sut-cost/20270101-why-2; [[ ! -e $OUT ]]; mkdir -p $OUT; cp ~/why2.sh ~/duty.py $OUT/
echo '{"status":"non_eligible","reason":"diagnostic: cost of one server by topology"}' > $OUT/claim-status.json
WARM=240 LOAD=62 WIN=25 PID="" PORT=9030
EV=cycles:u,cycles:k,instructions:u,instructions:k,cache-references,cache-misses
sudo -n perf stat -x, -e $EV -a sleep 1 2> $OUT/pmu-check.csv
! grep -q 'not supported\|not counted' $OUT/pmu-check.csv || { echo "PMU counters missing"; exit 1; }
on(){ local h=$1; shift; ssh -n -o BatchMode=yes $h "$@"; }
cleanup(){ [[ -z $PID ]] || bench_arm_stop $PID; PID=""; for h in exb-db exb-lan-db; do on $h 'sudo -n systemctl stop postgresql@16-main' || true; done; }
trap cleanup EXIT
start(){ # db host
  local db=$1 a; cleanup
  on $db 'sudo -n systemctl set-property --runtime postgresql@16-main AllowedCPUs=0-7; sudo -n systemctl restart postgresql@16-main'
  a=$(getent ahostsv4 "$(ssh -G $db | sed -n 's/^hostname //p')" | awk '{print $1;exit}'); ME=$(ip -4 route get $a | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  for _ in {1..30}; do pg_isready -q -h $a && break; sleep 1; done
  PGPASSWORD=benchmark PGHOST=$a bash runtime/db/seed/seed-apply.sh > $OUT/seed.log 2>&1
  PGPASSWORD=benchmark PGHOST=$a bash scenarios/entity-read-by-id/seed/verify-seed.sh >> $OUT/seed.log 2>&1
  ( set +u; export EXERIS_DB_JDBC_URL="jdbc:postgresql://$a:5432/benchmark_db?preferQueryMode=extended&prepareThreshold=1&defaultRowFetchSize=0&adaptiveFetch=false"
    export EXERIS_DB_USERNAME=benchmark EXERIS_DB_PASSWORD=benchmark EXERIS_DB_POOL_MIN_SIZE=16 EXERIS_DB_POOL_MAX_SIZE=256 SERVER_CPU_AFFINITY=0-3 EXERIS_HTTP_BIND_HOST=$ME
    source runtime/drivers/env/exeris-k0132-j25.env; EXTERNAL_PID_FILE=/tmp/why.pid; rm -f /tmp/why.pid
    [[ -z "$(ss -ltnH "sport = :$PORT")" ]]; eval "$EXTERNAL_START_CMD" )
  PID=$(cat /tmp/why.pid); for _ in {1..60}; do curl -fsS "http://$ME:$PORT/api/v1/user?id=1" >/dev/null 2>&1 && break; sleep 1; done
  tr '\0' ' ' < /proc/$PID/cmdline > $OUT/cmdline-$db.txt
  printf 'GET /api/v1/user?id=1 HTTP/1.1\r\nHost: %s:%s\r\n\r\n' $ME $PORT | wc -c > $OUT/request-bytes
}
drive(){ on $1 "cd ~/exeris-benchmarks && WRK_REQUEST_PATH='/api/v1/user?id=1' wrk -t 4 -c 128 -d ${2}s --script scenarios/entity-read-by-id/wrk.lua --latency 'http://$ME:$PORT/api/v1/user?id=1'"; }
# time, process, guest CPUs, bytes received by the server's connections
snap(){ { echo $EPOCHREALTIME; cat /proc/$PID/stat; head -1 /proc/stat; ss -tinHO state established "sport = :$PORT" | grep -o 'bytes_received:[0-9]*' | awk -F: '{s+=$2;n++}END{print s,n}'; } > $1; }
idle(){ for h in exb-db exb-gen; do on $h "echo $h \$(head -1 /proc/stat)"; done; }
window(){ # name generator load(0|1)
  local d=$OUT/$1 w; mkdir $d; echo "$(date -u +%T) $1"
  if [[ $3 == 1 ]]; then
    on exb-db "nohup python3 ~/duty.py ${DB_BUSY:-0.485} $((LOAD+12)) >/dev/null 2>&1 &"; on exb-gen "nohup python3 ~/duty.py ${GEN_BUSY:-0.131} $((LOAD+12)) >/dev/null 2>&1 &"; sleep 3
  fi
  drive $2 $LOAD > $d/wrk.log 2>&1 & w=$!
  sleep 5; idle > $d/neighbours-start; snap $d/plain-start; sleep $WIN; snap $d/plain-end
  snap $d/perf-start; sudo -n perf stat -x, -o $d/perf.csv -e $EV -a sleep $WIN; snap $d/perf-end; idle > $d/neighbours-end
  wait $w; sleep 12
}
bridge(){ start exb-db; drive exb-gen $WARM > $OUT/warm-$1.log; for i in 1 2 3; do window $1-$i exb-gen 0; done; }
bridge bridge-a
start exb-lan-db; drive exb-lan-gen $WARM > $OUT/warm-lan.log
window lan-1-off exb-lan-gen 0; window lan-2-on exb-lan-gen 1; window lan-3-off exb-lan-gen 0; window lan-4-on exb-lan-gen 1; window lan-5-off exb-lan-gen 0
bridge bridge-b
echo "done $(date -u +%T)"
