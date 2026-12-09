#!/bin/bash
set -euo pipefail

export DB="${DB:-MiniErp}"
PROD=(/opt/mssql-tools18/bin/sqlcmd -S sql,1433 -U sa -C -b -l 15)
SCRATCH=(/opt/mssql-tools18/bin/sqlcmd -S localhost,1433 -U sa -C -b -l 15)
log() { echo "$(date -u +%FT%TZ) $*"; }
start=$(date +%s)

log "Waiting for the scratch SQL Server"
for i in $(seq 1 60); do
  "${SCRATCH[@]}" -Q "SELECT 1" >/dev/null 2>&1 && break
  [ "$i" -eq 60 ] && { log "ERROR: scratch SQL Server never accepted logins"; exit 1; }
  sleep 2
done

log "Reading the latest backup chain from production msdb"
# -h -1: no column headers. -W: trim trailing spaces.
mapfile -t chain < <("${PROD[@]}" -h -1 -W -i /scripts/latest-chain.sql | sed '/^$/d')
[ "${#chain[@]}" -gt 0 ] || { log "ERROR: no full backup found for ${DB} in ${BACKUP_URL}"; exit 1; }
log "Chain has ${#chain[@]} file(s)"

"${SCRATCH[@]}" -i /scripts/credential.sql

restore_start=$(date +%s)
for entry in "${chain[@]}"; do
  type="${entry%%|*}"
  url="${entry#*|}"
  if [ "$type" = "FULL" ]; then
    log "RESTORE DATABASE from ${url}"
    "${SCRATCH[@]}" -Q "RESTORE DATABASE [${DB}] FROM URL = N'${url}' WITH NORECOVERY, REPLACE, CHECKSUM"
  else
    log "RESTORE LOG from ${url}"
    "${SCRATCH[@]}" -Q "RESTORE LOG [${DB}] FROM URL = N'${url}' WITH NORECOVERY, CHECKSUM"
  fi
done
"${SCRATCH[@]}" -Q "RESTORE DATABASE [${DB}] WITH RECOVERY"
log "Restore took $(( $(date +%s) - restore_start ))s"

log "DBCC CHECKDB"
"${SCRATCH[@]}" -Q "DBCC CHECKDB ([${DB}]) WITH NO_INFOMSGS, ALL_ERRORMSGS"

log "Data checks"
"${SCRATCH[@]}" -d "${DB}" -i /scripts/restore-checks.sql

log "RESTORE-VERIFY OK (total $(( $(date +%s) - start ))s)"