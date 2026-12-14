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
| `backup-job-failed` | `sql-0` held `Pending` (zone-2 node cordoned, pod deleted); the scheduled log backup couldn't reach SQL | 05:15:00 (Job pod `Failed`) | 05:19:47 | ~4m 45s | Pending at 05:34 (expected to resolve once the failed pod is older than 20 min) |
| `sql-not-ready` | Same as above: `sql-0` `Terminating` 05:11, `Pending` 05:12–05:15, `Running` 05:16 | 05:11 | 05:19:00 | ~8m | 05:35:00 (SQL back 05:16, so ~19 min later) |
| `pvc-over-80` | `fallocate -l 13G` on the SQL data volume (84.2% used), removed after the alert | 05:22:36 | 05:26:31 | ~4m | File removed (disk back to 1%); resolution pending at 05:34 |
| `full-backup-stale` | Rule created before any blob logs existed, so no full backup was visible | 04:48 (rule's first run) | 04:48:13 | — | Expected at the next hourly run: a full backup landed at 04:46:13 and the query now returns `Stale = False` |

Earlier the same morning, before the tests, `backup-job-failed` fired on its own at 04:49:50 for a real incident: log backups failing while `sql-0` was Pending after the cluster start ([breakage-log Issue 19](../../../docs/breakage-log.md#issue-19-sql-stuck-pending-after-cluster-start-zone-2-node-full)). It resolved itself at 05:05:51.

## Findings

1. **`sql-not-ready` can fire after the outage has ended.** "5 bad minutes of the last 10", checked every 5 minutes, plus about 2 minutes of ingestion delay, means detection takes about 8 minutes. The first test run (SQL Pending for 1 minute) and a 4-minute run produced no alert; the 05:11 run reached exactly 5 bad minutes and fired 3 minutes after SQL had recovered. That's the plan's "more than 5 minutes" threshold working as specified. For faster detection, shorten the window or alert on API readiness.
2. **Resolution is much slower than firing.** `pod-crash-looping` resolved 25 minutes after the pod was deleted; `sql-not-ready` 19 minutes after SQL recovered. Both resolved at the third clean 5-minute evaluation after the query window stopped containing the problem (05:25, 05:30, 05:35), which is consistent with log alerts needing several clean evaluations before auto-resolving. Practical effect: a "Resolved" email confirms recovery, but 15–25 minutes late; check the system directly rather than waiting for it.
3. **The portal's Alerts page showed nothing** until the `Microsoft.AlertsManagement` provider was registered, although rules were firing and emailing ([Issue 18](../../../docs/breakage-log.md#issue-18-container-insights-enabled-for-days-collected-nothing)).
4. **The credential-failure case isn't tested separately.** `backup-job-failed` was proven with SQL unreachable. A broken SAS (SQL up, backup rejected by storage) produces the same failed Job pod, so the same rule should catch it, but that path hasn't been exercised.
5. **Azure Backup's built-in "Backup Failure" alert** (nightly AKS backup failed: cluster stopped) fires with no action group, so nobody is notified.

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
# Test: PVC over 80%
kubectl exec -n tenant-a sql-0 -- fallocate -l 13G /var/opt/mssql/fill-test.tmp
kubectl exec -n tenant-a sql-0 -- rm /var/opt/mssql/fill-test.tmp
```
