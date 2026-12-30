#!/usr/bin/env bash
# provision.sh — prepare the packaged PostgreSQL 16 of a database host for the benchmark.
#
# Run once on the database host, in the checkout: sudo runtime/db/native/provision.sh
# Safe to run again. It touches only the benchmark database, its role, one conf.d file and one
# marked line in pg_hba.conf, and restarts the cluster.
#
# The benchmark role owns its database and is not a superuser (in the container image it is): the
# server listens on the network, and a superuser with a published password could run commands on
# the host. Logins are accepted from the host's own subnets only.
set -euo pipefail

VERSION=16
CLUSTER=main
DB=benchmark_db
ROLE=benchmark
PASSWORD=benchmark
LOCALE=en_US.utf8
MARK="# exeris-benchmark"

[[ "$(id -u)" == "0" ]] || { echo "ERROR: run as root (sudo $0)" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."

ETC="/etc/postgresql/${VERSION}/${CLUSTER}"
[[ -d "$ETC" ]] || { echo "ERROR: no cluster ${VERSION}/${CLUSTER}: install postgresql-${VERSION} first" >&2; exit 1; }

install -o postgres -g postgres -m 0644 runtime/db/native/entity-read-by-id.conf "$ETC/conf.d/exeris-benchmark.conf"
if ! grep -qF "$MARK" "$ETC/pg_hba.conf"; then
  echo "host ${DB} ${ROLE} samenet scram-sha-256 ${MARK}" >> "$ETC/pg_hba.conf"
fi
systemctl restart "postgresql@${VERSION}-${CLUSTER}"

as_postgres() { (cd / && runuser -u postgres -- psql -X -q -v ON_ERROR_STOP=1 "$@"); }

if [[ "$(as_postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname = '${ROLE}'")" != "1" ]]; then
  as_postgres -c "CREATE ROLE ${ROLE} LOGIN PASSWORD '${PASSWORD}'"
fi
as_postgres -c "GRANT pg_monitor TO ${ROLE}"
if [[ "$(as_postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '${DB}'")" != "1" ]]; then
  as_postgres -c "CREATE DATABASE ${DB} OWNER ${ROLE} TEMPLATE template0 ENCODING 'UTF8' LOCALE '${LOCALE}'"
fi
as_postgres -d "$DB" < runtime/compose/entity-read-by-id-init.sql >/dev/null

echo "provisioned: PostgreSQL $(as_postgres -tAc 'SHOW server_version'), database ${DB}, role ${ROLE}"
