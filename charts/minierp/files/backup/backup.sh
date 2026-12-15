#!/bin/bash
# Usage: backup.sh full|log|pre-upgrade
set -euo pipefail

TYPE="${1:?usage: backup.sh full|log|pre-upgrade}"
export DB="${DB:-MiniErp}"
export TS="$(date -u +%Y%m%dT%H%M%SZ)"   # UTC timestamp in every file name: sortable, no clashes
# -b: non-zero exit code on SQL errors, so the Job is marked Failed. Password comes from SQLCMDPASSWORD.
SQLCMD=(/opt/mssql-tools18/bin/sqlcmd -S sql,1433 -U sa -C -b -l 15)

# After a cluster start the CronJob can fire before sql-0 is up (alert-tests finding 6).
# Wait up to SQL_WAIT_SECONDS for SQL to accept a login and the database to be ONLINE.
# Must stay well under the 15-minute log schedule: concurrencyPolicy Forbid skips overlapping runs.
deadline=$(( $(date +%s) + ${SQL_WAIT_SECONDS:-600} ))
until out=$("${SQLCMD[@]}" -i /scripts/wait-ready.sql 2>&1); do
  if (( $(date +%s) >= deadline )); then
    echo "$(date -u +%FT%TZ) SQL still not ready, giving up: ${out}" >&2
    exit 1
  fi
  echo "$(date -u +%FT%TZ) SQL not ready yet, retrying in 15s"
  sleep 15
done

echo "$(date -u +%FT%TZ) ${TYPE} backup of ${DB} starting"
"${SQLCMD[@]}" -i /scripts/credential.sql
"${SQLCMD[@]}" -i "/scripts/${TYPE}.sql"
echo "$(date -u +%FT%TZ) ${TYPE} backup of ${DB} finished"