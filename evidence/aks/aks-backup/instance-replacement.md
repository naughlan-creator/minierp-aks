# AKS Backup instance replaced: tenant list → exclude list

Date: 2026-12-14. Decision: [023](../../../docs/decisions.md#023-aks-backup-covers-every-namespace-except-the-platform-ones-exclude-list-so-onboarding-never-edits-the-backup-instance).

## What changed

`infra/aks-backup.tf`, backup instance `aks-minierp-dev-tenants` in vault `bv-minierp-dev`:

| Field | Before | After |
|---|---|---|
| `included_namespaces` | `["tenant-a"]` | `[]` (all) |
| `excluded_namespaces` | `[]` | `kube-system`, `kube-public`, `kube-node-lease`, `default`, `dataprotection-microsoft` |

Every field in `backup_datasource_parameters` is ForceNew, so `terraform apply` destroyed and recreated the instance. Soft delete is off on this vault, so the old instance's 8 recovery points (2026-12-09 to 2026-12-14) were deleted with it. This was expected and accepted.

## Safety net taken first (Layer 1)

A full `BACKUP TO URL` was taken from the nightly CronJob before the replacement:

| Check | Result |
|---|---|
| Job | `backup-full-before-aks-replace` (from `cronjob/sql-backup-full`) |
| Pod logs (ContainerLogV2) | `backup-full-before-aks-replace-rw6md`, 12:13:38–12:13:39 UTC |
| Blob written | `tenant-a/full/MiniErp_20261214T121338Z.bak`, 12:13:38 UTC |
| Log backups after it | every 15 minutes (e.g. 14:24:37, 14:30, 14:45 jobs completed) |

The database had a restore point less than 2.5 hours old for the whole time Layer 2 was empty.

## Verification of the new instance

| Check | Result |
|---|---|
| Protection state | `ProtectionConfigured` |
| Scope as Azure sees it | `includedNamespaces: []`, `excludedNamespaces` = the 5 platform namespaces |
| First backup job (on demand) | `Initial Backup`, Completed, 14:38:31 → 14:43:10 UTC (4 min 40 s) |
| Recovery points | 1, at 14:42:16 UTC (the old 8 are gone) |
| Disk snapshot | `snapshot-61e26fc7-84e3-4f4b-885a-9afd0485bd8b`, created 14:40:00 UTC in `rg-minierp-dev-data`, incremental, Standard_ZRS |
| Snapshot source | `/subscriptions/<subscription-id>/resourceGroups/rg-minierp-dev-data/providers/Microsoft.Compute/disks/pvc-6a9b1708-2577-45b1-9b07-3ba6781a9b2c` (tenant-a's `data-sql-0` disk) |

The snapshot of tenant-a's SQL disk proves tenant-a is inside the new scope without naming it. A future tenant namespace is covered the same way, with no change to the instance.

## Observations

- Job history is kept by the vault, not the instance: the old instance's jobs (02:00 failed while the cluster was stopped, 09:28 completed, 10:22 failed during the alert-routing test) are still listed under the same instance name next to the new `Initial Backup`.
- The manual Job `backup-full-before-aks-replace` was already gone when cleanup was attempted (`NotFound`), even though its pod's logs and its backup file exist. `kubectl create job --from=cronjob/...` makes the CronJob the Job's owner, so manual Jobs count toward the CronJob's `successfulJobsHistoryLimit` and can be cleaned up by it. The evidence for a manual backup is the blob and the logs, not the Job object.

## Commands

```powershell
# Layer 1 full backup before the change
kubectl create job backup-full-before-aks-replace -n tenant-a --from=cronjob/sql-backup-full
$sa = terraform -chdir=infra output -raw backup_storage_account
az storage blob list --account-name $sa --container-name tenant-a --prefix full/ --auth-mode login --query "sort_by([], &properties.creationTime)[-3:].{name:name, created:properties.creationTime}" -o table

# After terraform apply: instance state and scope
az dataprotection backup-instance show -g rg-minierp-dev --vault-name bv-minierp-dev --name aks-minierp-dev-tenants --query "{state:properties.currentProtectionState, inc:properties.policyInfo.policyParameters.backupDatasourceParametersList[0].includedNamespaces, exc:properties.policyInfo.policyParameters.backupDatasourceParametersList[0].excludedNamespaces}" -o json

# Backup on demand, job, recovery point
az dataprotection backup-instance adhoc-backup -g rg-minierp-dev --vault-name bv-minierp-dev --name aks-minierp-dev-tenants --rule-name BackupIntervals --retention-tag-override Default
az dataprotection job list -g rg-minierp-dev --vault-name bv-minierp-dev --query "sort_by([?properties.backupInstanceFriendlyName=='aks-minierp-dev-tenants'], &properties.startTime)[-4:].{op:properties.operation, status:properties.status, start:properties.startTime, end:properties.endTime}" -o table
az dataprotection recovery-point list -g rg-minierp-dev --vault-name bv-minierp-dev --backup-instance-name aks-minierp-dev-tenants --query "[].{id:name, time:properties.recoveryPointTime}" -o table

# Which disk the snapshot came from
az snapshot list -g rg-minierp-dev-data --query "sort_by([], &timeCreated)[-3:].{name:name, created:timeCreated, source:creationData.sourceResourceId}" -o table
```
