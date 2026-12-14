# Alert tests (2026-12-14)

Every alert from [decision 022](../../../docs/decisions.md#022-monitoring-container-insights--log-search-alerts-not-managed-prometheusgrafana-alert-on-outcomes-where-possible) was triggered on purpose, to prove the whole chain: agent → Log Analytics → query → alert rule → action group → email. Times are UTC, from Log Analytics (when the problem first appeared in the data) and from the Alerts Management API (fired/resolved).

## Rules under test

| Rule | Severity | Checks every / over | Fires when |
|---|---|---|---|
| `alert-backup-job-failed` | 1 | 5 min / 15 min | A `sql-*` Job pod in a tenant namespace is `Failed` (created in the last 20 min) |
| `alert-full-backup-stale` | 1 | 1 h / 2 days | No `full/` backup committed to the tenant's blob container (`PutBlockList` in StorageBlobLogs) for more than 25 h, or none at all |
| `alert-pvc-over-80` | 2 | 15 min / 30 min | A tenant PVC is more than 80% full (InsightsMetrics `pvUsedBytes`) |
| `alert-pod-crash-looping` | 2 | 5 min / 10 min | A tenant container is in `CrashLoopBackOff` |
| `alert-sql-not-ready` | 1 | 5 min / 10 min | `sql-0` is not running, or fails its readiness probe, in at least 5 of the last 10 minutes |

## Results

| Alert | How it was triggered | Problem first seen | Fired | Detection delay | Resolved |
|---|---|---|---|---|---|
| `pod-crash-looping` | `kubectl run crashtest --restart=Always --command -- /bin/false` in `tenant-a` | 05:07:33 (`CrashLoopBackOff`) | 05:09:48 | ~2m 15s | 05:35:50 (pod deleted 05:10, so ~25 min later) |
| `backup-job-failed` | `sql-0` held `Pending` (zone-2 node cordoned, pod deleted); the scheduled log backup couldn't reach SQL | 05:15:00 (Job pod `Failed`) | 05:19:47 | ~4m 45s | 05:50:48 (failed pod created 05:15, so ~36 min later) |
| `sql-not-ready` | Same as above: `sql-0` `Terminating` 05:11, `Pending` 05:12–05:15, `Running` 05:16 | 05:11 | 05:19:00 | ~8m | 05:35:00 (SQL back 05:16, so ~19 min later) |
| `pvc-over-80` | `fallocate -l 13G` on the SQL data volume (84.2% used), removed after the alert | 05:22:36 | 05:26:31 | ~4m | 06:12:31 (file removed ~05:30) |
| `full-backup-stale` | Rule created before any blob logs existed, so no full backup was visible | 04:48 (rule's first run) | 04:48:13 | — | 06:49:14 (second hourly run after the 04:46:13 full backup's log arrived) |
| Azure Backup "Backup Failure" (built-in, routed by `apr-backup-vaults-to-ops`) | Cluster stopped, then `az dataprotection backup-instance adhoc-backup` | 10:23:32 (job `Failed`: "Kubernetes cluster is in stopped state") | 10:23:32 | under 1s | Stays open until closed by hand (built-in backup alerts don't auto-resolve) |

The Azure Backup test needed two attempts. The first ad-hoc backup (09:28) **completed**, because the cluster had been started in the meantime, so there was no failure to alert on. A processing rule also only applies to alerts fired after it exists, and Azure Backup merges a new failure into an open alert of the same kind, so the 02:06 alert was closed first (`changestate`, `newState=Closed`).

Earlier the same morning, before the tests, `backup-job-failed` fired on its own at 04:49:50 for a real incident: log backups failing while `sql-0` was Pending after the cluster start ([breakage-log Issue 19](../../../docs/breakage-log.md#issue-19-sql-stuck-pending-after-cluster-start-zone-2-node-full)). It resolved itself at 05:05:51.

Later, at 08:49:45, `backup-job-failed` fired again on its own (resolved 09:20:51): after another cluster start, the 08:45 log backup (`sql-backup-log-29953965`) ran before `sql-0` was up (first seen Running at 08:47:38). The same happened after the 04:05 start. See finding 6.

## Dashboard

The per-tenant workbook "MiniERP tenant health" (`infra/dashboard.tf`) uses the same queries and thresholds as the alerts. Screenshot over the test period: [dashboard-tenant-a.png](dashboard-tenant-a.png) (the disk test's 84% spike and the SQL availability dips are visible).

## Findings

1. **`sql-not-ready` can fire after the outage has ended.** "5 bad minutes of the last 10", checked every 5 minutes, plus about 2 minutes of ingestion delay, means detection takes about 8 minutes. The first test run (SQL Pending for 1 minute) and a 4-minute run produced no alert; the 05:11 run reached exactly 5 bad minutes and fired 3 minutes after SQL had recovered. That's the plan's "more than 5 minutes" threshold working as specified. For faster detection, shorten the window or alert on API readiness.
2. **Resolution is much slower than firing.** `pod-crash-looping` resolved 25 minutes after the pod was deleted; `sql-not-ready` 19 minutes after SQL recovered; `pvc-over-80` about 42 minutes after the file was removed (15-minute schedule). The 5-minute rules resolved at the third clean evaluation after the query window stopped containing the problem (05:25, 05:30, 05:35), which is consistent with log alerts needing several clean evaluations before auto-resolving. Practical effect: a "Resolved" email confirms recovery, but 15–45 minutes late; check the system directly rather than waiting for it.
3. **The portal's Alerts page showed nothing** until the `Microsoft.AlertsManagement` provider was registered, although rules were firing and emailing ([Issue 18](../../../docs/breakage-log.md#issue-18-container-insights-enabled-for-days-collected-nothing)).
4. **The credential-failure case isn't tested separately.** `backup-job-failed` was proven with SQL unreachable. A broken SAS (SQL up, backup rejected by storage) produces the same failed Job pod, so the same rule should catch it, but that path hasn't been exercised.
5. **Azure Backup's built-in alerts had no action group.** The 02:06 "Backup Failure" (nightly AKS backup, cluster stopped) notified nobody. Fixed with an alert processing rule (`apr-backup-vaults-to-ops`) scoped to both vaults, adding `ag-minierp-ops` to every Azure Backup alert; tested above. Side effect: while the cluster is stopped overnight, the 02:00 AKS backup fails and emails every night. That's accurate (no Layer 2 backup is being taken), but expected noise in this lab.
6. **The first log backup after a cluster start can fail.** The CronJob fires on schedule as soon as the node is up, and SQL can take a few minutes longer (twice on 12-14: 04:07 and 08:45). The alert is right to fire, since that backup really is missing, but the cause is ordering, not a broken backup. The next scheduled backup 15 minutes later closed the gap anyway.
   **Fixed (2026-12-14):** `backup.sh` now waits for SQL before backing up. Every 15 seconds it runs `wait-ready.sql` through the `sql` Service; the check fails until a login works **and** the database is `ONLINE`, because SQL accepts logins before recovery has finished. It gives up after 10 minutes, so an outage longer than that still fails the Job and alerts: the limit stays well under the 15-minute log schedule, which `concurrencyPolicy: Forbid` would otherwise skip. Tested with SQL scaled to 0 and a Job created from the CronJob: the log showed "SQL not ready yet, retrying in 15s" (in practice about every 30s, since each failed login takes up to 15s with `sqlcmd -l 15`), then the backup ran and the Job completed once SQL was back. The first version retried with no pause, because the `sleep` had ended up inside the `if` after `exit 1`; the rendered diff showed it before any real outage.
   **Confirmed (2026-12-14, cluster start):** the first log backup after the start (`sql-backup-log-29954295`, created 14:24:37 UTC) began before SQL was up. `sql-0` started at 14:26:31 and became Ready at 14:27:29. The Job logged "SQL not ready yet, retrying in 15s" at 14:27:11 and 14:27:41, then ran the backup at 14:27:56 and finished at 14:27:57 (`BACKUP LOG successfully processed 5 pages`). The Job completed, and no `backup-job-failed` email arrived. The same situation produced a false page at 04:07 and 08:45 before the fix.

## Commands used

```powershell
# List fired alerts (az is a batch file on Windows, so pass the query string with --uri-parameters, not in the URL)
$sub = az account show --query id -o tsv
az rest --method get --url "https://management.azure.com/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts" --uri-parameters api-version=2019-05-05-preview timeRange=1d --query "sort_by(value, &properties.essentials.startDateTime)[].{rule:name, state:properties.essentials.monitorCondition, fired:properties.essentials.startDateTime, resolved:properties.essentials.monitorConditionResolvedDateTime}" -o table
```

```powershell
# Test: crash loop
kubectl run crashtest -n tenant-a --image=mcr.microsoft.com/mssql/server:2022-latest --restart=Always --command -- /bin/false
kubectl delete pod crashtest -n tenant-a
```

```powershell
# Test: SQL not ready + backup job failed (hold until both alerts fire)
kubectl cordon <zone-2 node>
kubectl delete pod sql-0 -n tenant-a
kubectl uncordon <zone-2 node>
```

```powershell
# Test: Azure Backup alert routing (cluster stopped; close any open "Backup Failure" alert first)
az dataprotection backup-instance adhoc-backup -g rg-minierp-dev --vault-name bv-minierp-dev --name aks-minierp-dev-tenants --rule-name BackupIntervals
```

```powershell
# Test: PVC over 80%
kubectl exec -n tenant-a sql-0 -- fallocate -l 13G /var/opt/mssql/fill-test.tmp
kubectl exec -n tenant-a sql-0 -- rm /var/opt/mssql/fill-test.tmp
```
