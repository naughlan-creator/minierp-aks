# Onboarding script: idempotency and safety stop

Script: `scripts/onboard-tenant.ps1`. Decision: [026](../../../docs/decisions.md#026-tenant-onboarding-as-one-re-runnable-script-with-two-safety-stops).

The script was proven without paying for a third tenant node:

| Run | What it tests | Result |
|---|---|---|
| `-Tenant tenant-b` (already onboarded by hand) | Every step is re-runnable and changes nothing that's already right | Pass: no Terraform changes, no pod restarts, checks passed, backup job completed |
| `-Tenant tenant-c` (doesn't fit on the tenants pool) | The capacity check stops the run before any change | Pass: stopped at step 1, no file or Azure resource changed |

## Run 1: re-run on tenant-b (2026-12-15 05:07 UTC)

Output, with Terraform's output values removed (they include the subscription and tenant IDs; the script now prints only the `Apply complete` line):

```
== 0. Signed in as a user, not a workload identity

== 1. Capacity on the tenants node pool
tenant-b already runs SQL: skipping the capacity check

== 2. Add tenant-b to infra/tenants.auto.tfvars.json
already listed

== 3. SQL sa password in Key Vault
tenant-b-mssql-sa-password already exists

== 4. Terraform: plan, refuse anything destructive, apply
[plan: No changes]
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.

== 5. Backup SAS in Key Vault (write/list only, from a stored access policy)
tenant-b-backup-sas already exists

== 6. Values file tenants/values-tenant-b.yaml
already exists

== 7. Deploy
Release "minierp" has been upgraded. Happy Helming!
NAMESPACE: tenant-b
STATUS: deployed
REVISION: 3
partitioned roll out complete: 1 new pods have been updated...
deployment "api" successfully rolled out

== 8. Checks
documents on stdocb25rw2/documents
5 NetworkPolicies

== 9. First full backup
job.batch/backup-full-onboard-202612150507 created
job.batch/backup-full-onboard-202612150507 condition met

tenant-b is onboarded.
```

Checked afterwards that the re-run disturbed nothing:

| Check | Result |
|---|---|
| Pod start times | `sql-0` and both API pods unchanged (04:21:12–04:21:14 UTC, the cluster start). New pods: only the `migrate` hook (05:07:17, no pending migrations) and the backup Job (05:07:55) |
| StatefulSet `sql` | `currentRevision` = `updateRevision` = `sql-7f55bdd75b`: nothing rolled. "partitioned roll out complete" is `kubectl rollout status` wording for `partition: 0` |
| Helm history | Revision 3, "Upgrade complete", same values as revision 2 |

The first attempt at this run stopped at step 4 with `No value for required variable alert_email`: the address had only been set as `TF_VAR_alert_email` in an earlier terminal, and the script runs Terraform with `-input=false`, so it fails instead of prompting. Nothing was applied. Fixed by moving the address to the gitignored `infra/alerts.secret.auto.tfvars`, like `budget_email`.

## Run 2: tenant-c, capacity stop (2026-12-15 05:12 UTC)

```
Node                            Zone      FreeGi
----                            ----      ------
aks-tenants-40447402-vmss000006 uksouth-2   1.47
aks-tenants-40447402-vmss000007 uksouth-3   0.47

Exception: C:\Users\naugh\SysPro\scripts\onboard-tenant.ps1:73
     | No tenants node has 3 GiB free for SQL. Add a node to the tenants pool first. Nothing was changed.
```

Afterwards: `infra/tenants.auto.tfvars.json` still lists only `tenant-a` and `tenant-b`, `tenants/values-tenant-c.yaml` doesn't exist, and no Key Vault secret or Azure resource was created (the run stopped before step 2).

## Findings

1. **"Free" depends on where the API pods landed.** At the time of run 2, all four API pods (both tenants) were on the zone-3 node, next to tenant-b's SQL, so that node had 0.47 GiB free and the zone-2 node 1.47 GiB. The total (1.94 GiB) is the real constraint either way: a third tenant needs 3.5 GiB, and one node's worth of SQL in a single place. The lopsided placement is the soft zone spread on the API (`ScheduleAnyway`) after a cluster start, and it's also an availability risk: losing zone 3 would take both tenants' APIs down.
2. **The capacity check counts container requests of running pods only.** It ignores init containers and pods that are Pending. It's a guard against an obvious misfit, not a scheduler simulation.
3. **A script must not depend on terminal state.** Both failures found while building it came from the session, not the code: a missing `TF_VAR_alert_email`, and (during the isolation tests) a leftover `AZURE_CONFIG_DIR`. Step 0 now refuses to run with `AZURE_CONFIG_DIR` set or as a non-user identity; secrets Terraform needs live in gitignored `*.secret.auto.tfvars` files.
