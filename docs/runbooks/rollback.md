# Runbook: upgrades and rollback

How to upgrade one tenant's release safely, and what to do when an upgrade goes wrong. Every procedure here was rehearsed on tenant-b. The evidence is in `evidence/aks/rollback/`.

Each tenant is one Helm release, `minierp`, in its own namespace. All commands below use `$t` for the tenant namespace:

```powershell
$t = 'tenant-b'
```

## How an upgrade runs

`helm upgrade` runs three phases in order. Helm waits for each hook Job to finish:

| Order | What | Fails → |
|---|---|---|
| 1 | **Pre-upgrade backup** (hook Job `sql-backup-pre-upgrade`, weight -10): a COPY_ONLY full backup to `pre-upgrade/MiniErp_r<revision>_<UTC>.bak`, then `RESTORE VERIFYONLY` | The upgrade stops. Nothing has changed. |
| 2 | **Migrations** (hook Job `migrate`, weight 0): EF Core applies the pending migrations, **each in its own transaction** | The schema may be **partly migrated**, while the old pods are still serving (procedure B) |
| 3 | **App rollout**: the Deployment replaces pods one at a time (`maxSurge: 1`, `maxUnavailable: 0`, PDB `minAvailable: 1`) | New pods never become Ready, and the old pods keep serving (procedure A) |

Two things that aren't obvious:

- **Helm can report a broken release as successful.** We don't use `--wait`, because API readiness requires the migrated schema (decision 012). So "Upgrade complete" means only that Kubernetes accepted the manifests. **Always** follow an upgrade with `kubectl rollout status`.
- **`helm rollback` runs no hooks.** It takes no backup and runs no migration. It changes manifests, never the schema or the data.

## Before every upgrade

1. **Review the migrations in the release.** Every migration must be **expand-only**: the release currently running must still work on the new schema. That means adding nullable columns, tables and indexes that existing data satisfies. Renames, drops, type changes and new constraints go through expand/contract (see "Making schema changes rollback-safe" below).
2. **Check new constraints against production data, not just dev.** Rehearsal 2's unique index passed on an empty database and failed on a real duplicate.
3. **Check the image exists for the commit.** CI builds an image only for commits that change `app/`, so take the last such commit, not `HEAD` (a docs or chart commit has no image):

```powershell
$tag = git log -1 --format=%H origin/main -- app
```
```powershell
az acr repository show-tags --name acrminierp25rw2 --repository minierp --query "[?@=='$tag']" -o tsv
```

4. **Take a baseline**, with a port-forward to the tenant's API on 8081:

```powershell
.\scripts\verify.ps1 -Api http://localhost:8081 -Out evidence\aks\$t\baseline-pre-upgrade.json
```

5. **Note the current revision.** It's your rollback target:

```powershell
helm history minierp -n $t --max 1
```

## Upgrade

```powershell
helm upgrade minierp charts/minierp -n $t --reset-then-reuse-values --set image.tag=$tag --timeout 5m
```
```powershell
kubectl rollout status deployment/api -n $t --timeout 3m
```
```powershell
kubectl get jobs -n $t sql-backup-pre-upgrade migrate -o custom-columns=JOB:.metadata.name,START:.status.startTime,DONE:.status.completionTime
```

Done when:
- `rollout status` succeeds
- the backup finished before `migrate` started
- the migrate log ends with `Migrations complete`
- verify shows `ok=True`

## Decision tree

```mermaid
flowchart TD
    S[Upgrade looks wrong] --> Q1{Did the migrate hook fail?}
    Q1 -- yes --> B[B. Failed migration]
    Q1 -- no --> Q2{Are new pods failing to become Ready?<br/>rollout status times out, CrashLoopBackOff}
    Q2 -- yes --> A[A. Bad image: helm rollback]
    Q2 -- "no: release is live, behaviour is wrong" --> Q3{Can the previous release run<br/>on the new schema?<br/>were all migrations expand-only?}
    Q3 -- yes --> A
    Q3 -- no --> Q4{Is a correct fix quick and certain?}
    Q4 -- yes --> F[Fix forward: new release]
    Q4 -- "no, and losing writes since<br/>the upgrade is acceptable" --> R[B2. Restore the pre-upgrade backup + rollback]
    Q4 -- "no, and writes can't be lost" --> P[Point-in-time restore to a copy,<br/>repair from it, then fix forward]

    B --> B1[Stop the migration first]
    B1 --> Q5{Which migrations committed?<br/>__EFMigrationsHistory}
    Q5 -- none --> A
    Q5 -- "some, all expand-only" --> A
    Q5 -- "some, and they break<br/>the previous release" --> Q4
```

**In short:**
- If the schema is compatible with the previous release, `helm rollback` is enough.
- If it isn't, the choice is between fixing forward and restoring. Restoring loses every write since the pre-upgrade backup.

## A. Bad image: `helm rollback`

**Symptoms:**
- `rollout status` times out.
- New pods are in `CrashLoopBackOff` or never Ready.
- The old pods are still Running, so users see no errors.

Rehearsal 1: 0 failed requests out of 184. The rollback took 31 s.

```powershell
kubectl get pods -n $t -l app.kubernetes.io/component=api -o wide
```
```powershell
kubectl logs -n $t -l app.kubernetes.io/component=api --tail 20 --prefix
```
```powershell
helm rollback minierp <last good revision> -n $t
```
```powershell
kubectl rollout status deployment/api -n $t --timeout 3m
```
```powershell
.\scripts\verify.ps1 -Api http://localhost:8081 -Baseline evidence\aks\$t\baseline-pre-upgrade.json
```

**Expect:**
- The history shows `Rollback to <n>`.
- The old pods are unchanged (same names, 0 restarts). The Deployment reuses the old ReplicaSet, so nothing new starts.
- Verify `MATCHES`.

Use an explicit revision number. `helm rollback minierp` with no revision goes to the previous one, and after a rollback that may not be the one you mean.

## B. Failed migration

**Symptoms:**
- The migrate Job's pods fail.
- The upgrade is `pending-upgrade`.
- If a committed migration broke the running release, **the old pods start returning errors while staying Ready**, because readiness only checks that their own last migration is present.

Rehearsal 2: outage of 6 min 3 s, no data lost.

### B1. Stop the migration and find out where it stopped

**Save the logs first.** Deleting the Job deletes its pods and their logs.

```powershell
kubectl logs -n $t job/migrate --all-pods > migrate-failure.log
```

**Stop the retries.** `backoffLimit: 6` re-runs a failing migration for about 10 minutes.

```powershell
kubectl delete job migrate -n $t
```

**See which migrations committed:**

```powershell
kubectl exec -n $t sql-0 -- /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -Q "SELECT MigrationId FROM MiniErp.dbo.__EFMigrationsHistory ORDER BY MigrationId"
```

**Don't wait for Helm.** Deleting the hook Job doesn't fail the upgrade. Helm keeps waiting for a Job that no longer exists until `--timeout` runs out, and the revision stays `pending-upgrade`. `helm rollback` works while that upgrade is still pending. Let the old upgrade time out on its own; it then shows as `failed`.

Then:
- **No new migration committed, or only expand-only ones did:** `helm rollback minierp <last good revision> -n $t`, then check rollout and verify as in A.
- **A committed migration breaks the running release:** go to "Fix forward or restore".

### Fix forward or restore

| | Fix forward | B2. Restore the pre-upgrade backup |
|---|---|---|
| What | A new release whose migration repairs the state, for example de-duplicating data and then adding the index. Or, in an emergency, reversing the committed migration by hand and deleting its history row. | Put the database back to `pre-upgrade/MiniErp_r<failed revision>_*.bak`, then roll back |
| Data loss | none | **every write between the pre-upgrade backup and the scale-down**. Writes that don't touch the broken objects (stock, invoices) succeed during the incident, and the restore erases them. |
| Speed and risk | needs a correct change written under pressure | rehearsed and quick: the restore itself took 0.13 s for this database |
| Pick when | the fix is small and certain, or the writes since the upgrade can't be lost | the state is unclear, or the fix isn't, and losing the window is acceptable |

### B2. Restore the pre-upgrade backup, then roll back

1. Stop the writers:

```powershell
kubectl scale deployment api -n $t --replicas=0
```

2. Find the pre-upgrade backup for the failed revision:

```powershell
$sa = terraform -chdir=infra output -raw backup_storage_account
```
```powershell
$bak = az storage blob list --account-name $sa --container-name $t --prefix pre-upgrade/MiniErp_r<failed revision>_ --auth-mode login --query "[0].name" -o tsv
```
```powershell
$url = "https://$sa.blob.core.windows.net/$t/$bak"
```

3. Restore. The script runs each statement as its own batch, with `sqlcmd -b`, so an error stops it:

```powershell
Get-Content scripts\rehearsals\restore-pre-upgrade.sql -Raw | kubectl exec -i -n $t sql-0 -- /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -b -v BACKUP=$url -i /dev/stdin
```

The last line printed must be the **previous release's** last migration.

4. Restart the backup chain with a normal full backup:

```powershell
kubectl create job -n $t chain-after-restore --from=cronjob/sql-backup-full
```

The restore moved the database back to an earlier point, so log backups taken during the incident don't continue from it. restore-verify ignores copy-only backups, so the pre-upgrade backup can't serve as its base.

5. Roll back. This also restores `replicas: 2`:

```powershell
helm rollback minierp <last good revision> -n $t
```
```powershell
kubectl rollout status deployment/api -n $t --timeout 5m
```
```powershell
.\scripts\verify.ps1 -Api http://localhost:8081 -Baseline evidence\aks\$t\baseline-pre-upgrade.json
```

A `MATCHES` means nothing written before the upgrade was lost. Anything written during the incident is gone, so record that window in the incident notes.

## C. Release is live, behaviour is wrong

The migration succeeded, the pods are Ready, and the new version does something wrong.

- **All migrations in the release were expand-only:** `helm rollback` as in A. The previous release runs on the expanded schema. Rehearsal 3: v3 → v2 → v3 with 0 application errors and no restore.
- **A migration wasn't expand-only** (a rename, a drop, a type change): the previous release breaks on the new schema, so `helm rollback` alone makes things worse. Fix forward, or restore and accept that every write since the upgrade is lost. A day after the upgrade, that may be a day of orders. Making sure this case never happens is the reason for the next section.

## Making schema changes rollback-safe: expand/contract

Split a breaking change into steps that each stay compatible with the release before them:

| Step | Schema | Code | Rollback is safe to |
|---|---|---|---|
| **Expand** | add the new structure, plus an idempotent backfill | write **both** old and new; read new, falling back to old | the previous release |
| (wait) | | every tenant runs the expand release long enough that nobody will roll back past it | |
| **Contract** | backfill again (rows written by the old release during a rollback have only the old value), then drop the old structure | new only | the expand release |

The API follows the same pattern: accept both field names, and return both, until the contract step.

Example: the `CustomerReference` → `CustomerPoNumber` rename. v3 is the expand step (rehearsal 3), and the contract step is still to come.

## After any rollback

- `helm history minierp -n $t`: the last revision is `deployed`. Old `pending-upgrade` or `failed` entries are harmless once a newer revision is `deployed`.
- The `api` pods match the intended image:

```powershell
kubectl get deployment api -n $t -o jsonpath='{.spec.template.spec.containers[0].image}'
```

- No `migrate` Job is left running.
- The next scheduled backups succeed: the log backup within 15 minutes, restore-verify overnight.
- Record the timeline, the data-loss window (if there was a restore) and the cause, and log anything new in `docs/breakage-log.md`.
- Delete any temporary image tags from ACR (`az acr repository delete --name acrminierp25rw2 --image minierp:<tag> --yes`).

## Rehearsal results

| Rehearsal | Failure | Recovery | User impact | Data lost |
|---|---|---|---|---|
| 1 | crash-looping image | `helm rollback`, 31 s | 0 of 184 requests failed | none |
| 2 | migration failed after a committed rename | stop migration, restore the pre-upgrade backup, `helm rollback` | 6 min 3 s of errors (109 failed probes) | none here; in production, the window from the backup to the scale-down |
| 3 | v3 "misbehaves" after an expand migration | `helm rollback`, then upgrade again | 0 application errors (177 ok) | none |
