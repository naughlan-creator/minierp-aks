# Rollback rehearsal 2: a migration that fails halfway, on tenant-b

**Date:** 2026-12-15. Times are UTC; the probe and Helm show local time (UTC+2).

**Result:** the pre-upgrade backup was restored and the release was rolled back. The service was back 6 min 3 s after the outage started. **No data was lost**: verify MATCHES the baseline taken before the upgrade.

## Scenario

A v3 release (branch `rehearsal/halfway-migration`, image `minierp:rehearsal-halfway`, built with `az acr build` and never merged) carries **two migrations**:

1. `RenameCustomerReferenceToPoNumber`: `sp_rename` of `SalesOrders.CustomerReference` to `CustomerPoNumber`
2. `UniqueCustomerPoNumber`: a new business rule, "a customer's PO number can be used once". This is a unique index on `(CustomerCode, CustomerPoNumber)`, filtered with `IS NOT NULL`.

Production data already broke the rule: `SO000199` and `SO000200` are both `ACME / PO-2026-0042`, because the customer sent the same PO twice. On an empty dev database the migration passes.

Starting state: revision 9 (v2, `c4b4dd0…`). Baseline `evidence/aks/tenant-b/baseline-pre-r10.json` was taken after the duplicate order and checked again (MATCHES) just before the upgrade, after a cluster stop and start.

## What happened

| UTC | Event | Source |
|---|---|---|
| 10:28:46 | `helm upgrade --set image.tag=rehearsal-halfway --timeout 15m`, revision 10 | helm history |
| 10:28:56–10:29:02 | Pre-upgrade hook: COPY_ONLY backup `pre-upgrade/MiniErp_r10_20261215T102859Z.bak` | job, msdb |
| ~10:29:03 | Migrate hook: takes EF's migration lock (`sp_getapplock __EFMigrationsLock`), applies the **rename and commits it**, then fails on the index (below) | migrate log |
| 10:29:16 | **Outage visible**: the probe (`GET /orders/SO000200` on v2) gets its first failure. The v2 pods query `CustomerReference`, which no longer exists. | probe |
| | The migrate Job retries (`backoffLimit: 6`); a second pod already existed when the log was read | `Found 2 pods` |
| 10:30:02 | The routine log backup runs **during the incident** and captures the renamed schema | msdb |
| | `kubectl delete job migrate` stops the retries. `kubectl scale deployment api --replicas=0` stops the writers. | operator |
| 10:33:44 | `RESTORE DATABASE MiniErp FROM URL … r10 … WITH REPLACE, CHECKSUM`: 650 pages in 0.127 s. Latest migration is `20261215055515_AddCustomerReference` (v2). | restore output, msdb |
| 10:34:48–10:34:54 | `chain-after-restore`: a normal (not copy-only) full backup `full/MiniErp_20261215T103450Z.bak` | job, msdb |
| 10:34:54 | `helm rollback minierp 9`, revision 11. It restores `replicas: 2`. | helm history |
| 10:35:16 → 10:35:19 | Two new v2 pods start, then become Ready: **service restored** | pod conditions |
| 10:35:48 | Probe stopped (after restarting the port-forward): `ok=17 fail=109` | probe |
| 10:43:46 | Helm's background upgrade finally gives up after its full 15 min timeout, and revision 10 becomes `failed` | Receive-Job, helm history |

The migrate failure (trimmed):

```
Applying migration '20261215101534_RenameCustomerReferenceToPoNumber'.
  EXEC sp_rename N'[SalesOrders].[CustomerReference]', N'CustomerPoNumber', 'COLUMN';
  INSERT INTO [__EFMigrationsHistory] … VALUES (N'20261215101534_RenameCustomerReferenceToPoNumber', N'10.0.15');
Applying migration '20261215101813_UniqueCustomerPoNumber'.
fail: CREATE UNIQUE INDEX [IX_SalesOrders_CustomerCode_CustomerPoNumber] ON [SalesOrders] ([CustomerCode], [CustomerPoNumber]) WHERE [CustomerPoNumber] IS NOT NULL;
Migration failed for tenant tenant-b
  SqlException: The CREATE UNIQUE INDEX statement terminated because a duplicate key was found … The duplicate key value is (ACME, PO-2026-0042).
  Error Number:1505,State:1,Class:16
```

Restore (`scripts/rehearsals/restore-pre-upgrade.sql`, run with `sqlcmd -b`, one statement per batch):

```
Changed database context to 'master'.
Processed 648 pages for database 'MiniErp', file 'MiniErp' on file 1.
Processed 2 pages for database 'MiniErp', file 'MiniErp_log' on file 1.
RESTORE DATABASE successfully processed 650 pages in 0.127 seconds (39.954 MB/sec).
MigrationId
20261215055515_AddCustomerReference
```

Helm's background upgrade:

```
Error: UPGRADE FAILED: pre-upgrade hooks failed: resource not ready, name: migrate, kind: Job, status: NotFound
context deadline exceeded
```

Helm history afterwards:

```
9   superseded  Rollback to 7
10  failed      Upgrade "minierp" failed: pre-upgrade hooks failed: resource not ready, name: migrate, kind: Job, status: NotFo...
11  deployed    Rollback to 9
```

Verify after the rollback, against `baseline-pre-r10.json`: **MATCHES**.

## Timings

| Measure | Value |
|---|---|
| Upgrade start to the first failed request | 30 s (the backup took 6 s, then migrations started) |
| Outage, from the first failed request to v2 Ready | **6 min 3 s** (10:29:16 → 10:35:19) |
| Of which, the restore itself | 0.127 s for a 5 MB database |
| Failed probe requests | 109 |
| Data lost | none. The baseline MATCHES. |
| Helm noticing the failure | 15 min, the full `--timeout`. Recovery didn't wait for it. |

## Findings

1. **"Halfway" is real.** EF Core runs each migration in its own transaction. The rename committed (its history row was written) before the index failed. The database matched neither v2 nor v3.
2. **The outage starts during the hook, before anything is "deployed".** Migrations run while v2 is still serving. The rename broke v2's queries 13 seconds into the migration. **Readiness stayed green**: it checks that v2's own last migration is present, which it was. So the Service kept sending traffic to pods that returned 500s. Only an additive (expand) change is safe to run while the old version is serving (rehearsal 3).
3. **`helm rollback` alone couldn't recover from this**, because a rollback runs no hooks and doesn't touch the schema. The data had to go back as well: restore, then rollback.
4. **Deleting the hook Job doesn't fail the upgrade.** Helm kept waiting for a Job that was `NotFound` until the 15 min `--timeout`, while revision 10 stayed `pending-upgrade`. `helm rollback` worked even with that upgrade still pending. **Recovery must not wait for Helm**: stop the migration, restore, roll back, and let the old upgrade time out on its own. A `--timeout` sized for the backup plus the migration (a few minutes) would shorten that wait.
5. **`backoffLimit: 6` retries a deterministic failure.** That's useful for transient errors, such as SQL still starting after a cluster start (breakage log). A schema error fails the same way every time, and each retry holds the migration lock again. Deleting the Job stopped this.
6. **The data-loss window is "from the backup to the restore", not "zero".** Here, nothing was lost, because the only writes were the probe's reads. In production, writes that don't touch the renamed column (`POST /stock`, invoices) would have **succeeded** between 10:29:02 and the scale-down, and the restore would have erased them. The runbook has to make the trade-off explicit: restore (fast and certain, loses that window) or fix forward (no loss, needs a correct fix under pressure). Here, fixing forward would have been either a manual `sp_rename` back plus deleting the history row, or a v3.1 migration that de-duplicates first.
7. **A log backup ran in the middle of the incident** (10:30:02). Taken after the restore, the next log backups would not continue from it. The `chain-after-restore` full backup (normal, not copy-only) gives the log chain and restore-verify a fresh, valid base. `latest-chain.sql` ignores copy-only fulls, so the pre-upgrade backup never becomes that base.
8. **The migrate pod's logs disappeared when the Job was deleted.** The only copy of the error was in the operator's terminal. Before deleting a failed hook Job, save its logs: `kubectl logs job/migrate --all-pods > …`.

## Clean-up

- `git switch main`. The branch `rehearsal/halfway-migration` is kept locally as the record of the v3 code. It's never merged.
- The image tag `minierp:rehearsal-halfway` is deleted from ACR after this evidence is written.
