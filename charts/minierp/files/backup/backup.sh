#!/bin/bash
# Usage: backup.sh full|log
set -euo pipefail

TYPE="${1:?usage: backup.sh full|log}"
export DB="${DB:-MiniErp}"
export TS="$(date -u +%Y%m%dT%H%M%SZ)"   # UTC timestamp in every file name: sortable, no clashes
# -b: non-zero exit code on SQL errors, so the Job is marked Failed. Password comes from SQLCMDPASSWORD.
SQLCMD=(/opt/mssql-tools18/bin/sqlcmd -S sql,1433 -U sa -C -b -l 15)

echo "$(date -u +%FT%TZ) ${TYPE} backup of ${DB} starting"
"${SQLCMD[@]}" -i /scripts/credential.sql
"${SQLCMD[@]}" -i "/scripts/${TYPE}.sql"
echo "$(date -u +%FT%TZ) ${TYPE} backup of ${DB} finished"