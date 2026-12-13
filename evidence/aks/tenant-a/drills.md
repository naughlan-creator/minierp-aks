# Destruction drills: tenant-a

| # | What was destroyed | Recovery method | RTO (detect → verify MATCHES) | RPO (data lost) | Result | Evidence |
|---|---|---|---|---|---|---|
| 1 | `sql-0` pod and both API pods deleted | StatefulSet recreates `sql-0` on the same PVC/disk; Deployment recreates API pods | 2m 15s | 0 | MATCHES (same disk) | drill-1-before.json, drill-1-after.json |
| 2 | Only node in the SQL disk's zone (uksouth-2) drained | Add a node pool pinned to zone 2 (`--zones 2`); restart API (manual) | 8m 59s | 0 | MATCHES (same disk) | drill-2-before.json, drill-2-zone-lock.txt, drill-2-after.json |
| 3 | `sql-0` force-killed (SIGKILL) under write load | SQL crash recovery on restart (automatic) | ~30s (T0 → `sql-0` Ready) | 0: 128 acknowledged, 0 missing | ok=True, no new orphans | drill-3-before.json, drill-3-after.json, drill-3-sql-recovery.txt |
| 4a | SQL PVC `data-sql-0` deleted (disk retained by `Retain`) | Rebind the retained PV: clear `claimRef` UID, scale StatefulSet 0 → 1 | 4m 01s | 0 | MATCHES (same PV/disk) | drill-4a-before.json, drill-4a-after.json |
| 4b | SQL PVC, PV **and Azure disk** deleted | Layer 1: empty SQL instance, credential from backup job, restore `BACKUP TO URL` chain found by listing the container | ~5m 26s | 0 (probe order restored: a scheduled log backup ran after it) | Restored; baseline + probe order | drill-4bc-v2-before.json, drill-4b-v2-after.json |
| 4c | SQL PVC, PV **and Azure disk** deleted | Layer 2 (AKS Backup) **FAILED**: vault said Completed, Velero PartiallyFailed, nothing restored. Fell back to Layer 1. | 29m 37s | 0 (Layer 1 fallback) | **Layer 2 failed**; Layer 1 fallback MATCHES | drill-4c-v2-velero-restore.txt, drill-4c-v2-after.json |
| 4c rerun | Nothing (off the clock): AKS Backup restore of `data-sql-0` into scratch namespace `tenant-a-restoretest` | Layer 2 with corrected config: snapshot types included, namespace mapped | n/a (vault job 3m 37s) | n/a | **Layer 2 proven**: Velero Completed (0 errors); disk `Copy` from snapshot; MiniErp files identical to production | drill-4c-v2-velero-results.json, drill-4c-v3-restoretest.txt, drill-4c-v3-velero-restore.yaml |
| 5 | Whole tenant namespace (`kubectl delete namespace tenant-a`) | AKS Backup (all objects + SQL disk from snapshot) + RSV (documents into a new share); retained volumes deliberately not reused | 24m 07s | SQL: since the AKS snapshot (probe lost; recoverable with Layer 1 up to the 17:30:01 log backup). Documents: 0 | MATCHES (database + every document) | drill-5-before.json, drill-5-after.json, drill-5-inventory-before.txt, drill-5-retained-volumes.txt |
| 6 | Nothing destroyed: clone tenant-a → `tenant-a-clone` (UAT copy) | AKS Backup restore with namespace mapping (CronJobs/Jobs/Pods excluded) + RSV restore into a new share + temporary federated credential | ~21m 30s (trigger → clone verified; ~10m was an unpinned node pool) | n/a | Clone MATCHES source; source still MATCHES after a write to the clone. Connection string unchanged; identity, secrets, backup target and tenant ID **not** clone-safe | drill-6-source-before.json, drill-6-clone-naive.txt, drill-6-clone-after.json |
| 7 | Bad UPDATE (logical corruption): `UPDATE SalesOrderLines SET UnitPrice = 0` with no `WHERE` (841 rows) | Point-in-time restore of a **copy** (`MiniErp_pit`, `STOPAT` = the moment before the UPDATE), then surgical repair of only the damaged rows; production stayed online | 12m 05s (two failed restore attempts; the working restore took 3s) | **0**: the order placed after the mistake (`PITAFTER`) was kept | Repaired: 0 zero-price lines, no invariant violations; after = baseline + `PITAFTER` | drill-7-before.json, drill-7-corrupted.json, drill-7-after.json |
| + | One invoice file deleted | RSV single-file restore | | 0 | MATCHES | after-single-file-restore.json |

## Drill details

### Drill 1: SQL and API pods deleted (2026-12-13)

| | |
|---|---|
| T0 (pods deleted) | 2026-12-13T12:41:27+02:00 |
| T1 (verify MATCHES) | 2026-12-13T12:43:42+02:00 |
| RTO | 2m 15s |
| RPO | 0: verify MATCHES `drill-1-before.json` |
| Disk | Same PV (`pvc-baf916ef-bbc1-4da5-b3bf-ad8359ed4de9`) bound to `data-sql-0` before and after |
| Recovery | Automatic: StatefulSet and Deployment controllers recreated the pods; no manual steps apart from restarting the port-forward |
| Surprises | None |
| Evidence | `drill-1-before.json`, `drill-1-after.json` |

### Drill 2: zone-2 node drained (2026-12-13)

| | |
|---|---|
| T0 (drain started) | 2026-12-13T12:56:09+02:00 |
| `sql-0` Ready on the `z2rescue` node | 2026-12-13T13:02:38+02:00 (T0 + 6m 29s) |
| T1 (verify MATCHES, after API restart) | 2026-12-13T13:05:08+02:00 (T0 + 8m 59s) |
| Back to normal layout | 2026-12-13T13:08:17+02:00 (T1 + 3m 09s: uncordon, rescue pool deleted, `sql-0` back on the original zone-2 node) |
| RTO | 8m 59s. About 6m 30s was the pinned node pool being created; the remaining 2m 30s was the API restart and verify. |
| RPO | 0: verify MATCHES `drill-2-before.json` |
| Disk | Same PV; the disk stayed in uksouth-2 and was reattached to a node in that zone |
| Symptom | `sql-0` Pending: `didn't match PersistentVolume's node affinity` (zone-3 node) and `unschedulable` (drained node). API pods moved to zone 3 and ran, but weren't ready (`/readyz` fails without SQL). |
| Manual steps | 1. Diagnose from the pod events. 2. `az aks nodepool add --zones 2` (pinned rescue pool). 3. `kubectl rollout restart deployment api`: the API pods stayed not-ready after SQL returned (cached connection-pool failure, as in the 2026-12-13 incident). |
| Surprises | The API needed a manual restart to recover after SQL came back. Its readiness doesn't recover by itself after a long SQL outage. |
| Follow-ups | Make the API recover by itself, e.g. clear the SqlClient pool on failure or let the liveness probe restart it. `Premium_ZRS` for the SQL disk would turn this drill into an ordinary reschedule (decision 010 revisit). |
| Evidence | `drill-2-before.json`, `drill-2-zone-lock.txt`, `drill-2-after.json` |

### Drill 3: SQL killed mid-write (2026-12-13)

| | |
|---|---|
| T0 (`kubectl delete pod sql-0 --grace-period=0 --force`) | 2026-12-13T13:27:28+02:00 |
| `sql-0` Ready | 2026-12-13T13:27:58+02:00 (T0 + 30s) |
| SQL recovery (errorlog, UTC) | `MiniErp` started 11:27:55.54; recovery complete 11:27:56.09 (about 0.5s for MiniErp) |
| RTO | ~30s to `sql-0` Ready; writes resumed by themselves, no API restart needed |
| RPO | 0: 128 orders acknowledged during the run, 0 missing afterwards |
| Crash recovery | `MiniErp`: **101 transactions rolled forward, 0 rolled back**. Committed work whose data pages weren't yet on disk was redone from the log; nothing was in flight at the kill. `master`: 19 rolled forward, 0 rolled back. |
| Integrity | verify `ok=True` (invariants hold); no new orphan documents, so no invoice was mid-write at the kill |
| Backup chain | Unbroken: the next scheduled log backup succeeded at 11:30:02 UTC (`log/MiniErp_20261213T113001Z.trn`, first LSN 44:1192:1) |
| Manual steps | None |
| Surprises | 1. **First attempt invalid:** load SKU `SEED-001` was out of stock, so every order was rejected with 409 (business rule) and nothing was acknowledged. Fix: a dedicated `DRILL-001` item with 100k stock, a new baseline, and the loop now prints the response body. 2. During the first attempt's kill, the in-flight request hung for about 42s instead of failing fast (no client timeout). |
| Evidence | `drill-3-before.json`, `drill-3-after.json`, `drill-3-sql-recovery.txt` |

### Drill 4a: SQL PVC deleted, disk retained (2026-12-13)

| | |
|---|---|
| T0 (StatefulSet scaled to 0, PVC deleted) | 2026-12-13T13:38:14+02:00 |
| `sql-0` Ready on the rebound disk | 2026-12-13T13:41:09+02:00 (T0 + 2m 55s) |
| T1 (verify MATCHES) | 2026-12-13T13:42:15+02:00 (T0 + 4m 01s) |
| RTO | 4m 01s |
| RPO | 0: verify MATCHES `drill-4a-before.json` |
| What Retain did | After the PVC was deleted, the PV went to `Released` and the Azure disk stayed, `Unattached`. No data was deleted. |
| Recovery | 1. JSON patch removed `claimRef.uid` and `claimRef.resourceVersion`, so the PV became `Available` and was reserved for `tenant-a/data-sql-0`. 2. Scaled the StatefulSet to 1. The new PVC bound to the **same PV** (`same=True`), and `MiniErp` was `ONLINE`. |
| Race avoided | The StatefulSet was at 0 replicas before the PVC was deleted and stayed there until the PV was `Available`. Without that, the StatefulSet would have created a new PVC with an **empty disk**, the failure behind the invalid 4c run. |
| Manual steps | Scale down, delete the PVC, patch the PV, scale up. No API restart needed. |
| Surprises | None |
| Evidence | `drill-4a-before.json`, `drill-4a-after.json` |

### Drills 4b/4c shared setup (2026-12-13)

| | |
|---|---|
| Baseline | `drill-4bc-v2-before.json` at 14:24:21+02:00 (532 orders) |
| Layer 1 restore point | Log backup job `backup-log-4bc-v2`, 14:24:31–14:24:35 |
| Layer 2 restore point | AKS Backup ad-hoc job 14:24:56–14:29:05 (Velero backup at 14:26:21: 426 items, 1 CSI snapshot of `data-sql-0`) |
| RPO probe | Order `SO000576` (customer `RPOPROBE`), created after the AKS backup completed, about 14:29 |
| Side effect | The **scheduled** log backup at 14:30:00 ran before the 4b T0, so it captured the probe. Layer 1's real restore point was therefore 14:30:04, not the setup backup. |

### Drill 4b: SQL disk lost → Layer 1 restore (2026-12-13)

| | |
|---|---|
| T0 (disk delete started, from the Azure activity log; the StatefulSet was scaled to 0 just before) | 2026-12-13T14:32:04+02:00 |
| New empty disk created (StatefulSet scaled to 1) | 14:32:41 |
| Credential job `cred-4b-v2` (fails by design, after creating the credential) | 14:33:44 |
| T1 (verify after restore) | 2026-12-13T14:37:30+02:00 |
| RTO | ~5m 26s (T0 = disk delete start) |
| RPO | **0**: the probe `SO000576` was restored. The last log backup (14:30:04) came after the probe and before T0. |
| Result | `ok=True`; 533 orders = the 532 from the baseline + the probe, so the fingerprint differs from the baseline by exactly the probe. The data is the state at the last log backup, which is the correct Layer 1 result. |
| Chain | Found by listing the blob container (`msdb` was lost with the disk): full `full/MiniErp_20261213T101059Z.bak` + every later log up to `14:30`. Application-consistent, so no crash recovery. |
| Manual steps | Scale 0, delete PVC/PV/disk, scale 1, run credential job, list chain, build and run RESTORE |
| Afterwards | New chain: `backup-full-after-4b-v2` at 14:38:17 (`full/MiniErp_20261213T123814Z.bak`) |
| Surprises | The probe survived, because a scheduled log backup ran in the gap. It shows the real RPO is "time since the last log backup" (at most 15 minutes), not "time since a chosen restore point". |
| Evidence | `drill-4bc-v2-before.json`, `drill-4b-v2-after.json` |

### Drill 4c: SQL disk lost → Layer 2 (AKS Backup) restore: FAILED, recovered with Layer 1 (2026-12-13)

| | |
|---|---|
| T0 (disk delete started, from the Azure activity log) | 2026-12-13T14:42:01+02:00 |
| State at T0 | Equal to `drill-4b-v2-after.json` (533 orders, including the probe); no writes after 4b |
| Restore validated | `validate-for-restore` passed (14:53:18) |
| Restore triggered | Vault job started 14:53:06 (about 11 minutes after T0; the trigger step was missed at first) |
| Vault job | **Restore: Completed**, 14:53:06–14:56:44 (3m 37s) |
| Velero restore (in cluster) | `res.20fb580f-...`: **PartiallyFailed**, 1 error, 3 warnings, "6 of 6 items restored", 14:53:52–14:53:55. Config: namespace `tenant-a`, included resources `persistentvolumeclaims`, `persistentvolumes`, cluster resources on, `RestoreWithVolumeData`. |
| Gate check | **No `data-sql-0` PVC, no PV, no new disk in either RG.** The StatefulSet stayed at 0, so no empty disk was created and SQL wasn't started on one. |
| Decision | Time limit reached; stopped debugging Layer 2 and recovered with Layer 1 |
| Fallback | Empty disk 15:05:21 → credential job `cred-4c-v2` 15:05:38 → `RESTORE DATABASE` from `full/MiniErp_20261213T123814Z.bak` (0 logs after it) 15:10:41–15:10:44 (about 3s) → API ready **by itself** at 15:11:23 |
| T1 (verify MATCHES `drill-4b-v2-after.json`) | 2026-12-13T15:11:38+02:00 |
| RTO | **29m 37s**: ~11m before the restore was triggered (missed step), ~4m vault job, ~9m to discover nothing was restored and decide, ~6m Layer 1 fallback |
| RPO | **0**: `MATCHES`; the probe `SO000576` is present |
| Layer 2 result | **Failed.** Cause (confirmed from the Velero results file, see the 4c rerun): the type filter allowed only PVCs/PVs and **excluded the `VolumeSnapshot` object** that links the PVC to its CSI snapshot. Error: `Failed to get Volumesnapshot tenant-a/865e0516... to restore PVC tenant-a/data-sql-0: ... not found`. |
| Key finding | **The vault reported `Completed` for a restore Velero reported as `PartiallyFailed`, which restored no volume.** Only the gate (PVC Bound, disk create option not `Empty`) caught it. Never trust a restore status; check the result. |
| Afterwards | New chain: `backup-full-after-4c-v2` at 15:11:55 |
| Follow-ups | 1. ~~Rerun 4c off the clock with the snapshot types included~~: done, see the 4c rerun below. 2. ~~Read the Velero error text~~: done (`drill-4c-v2-velero-results.json`). 3. Breakage log: see [Issue 15](../../../docs/breakage-log.md#issue-15-aks-backup-restore-reported-completed-but-restored-nothing). 4. Script the restore procedure, since the missed trigger alone cost about 11 minutes. |
| Evidence | `drill-4c-v2-velero-restore.txt` (controller log + Restore object), `drill-4c-v2-velero-results.json` (Velero error and warnings), `drill-4c-v2-after.json` |

### Drill 4c rerun: Layer 2 restore into a scratch namespace (2026-12-13, off the clock)

| | |
|---|---|
| Purpose | Prove the corrected AKS Backup restore config without touching tenant-a |
| Why 4c failed | Velero results file: `Failed to get Volumesnapshot tenant-a/865e0516... to restore PVC tenant-a/data-sql-0: ... not found`. The 3 warnings were the documents PV/PVC already existing (harmless). The cluster-scoped `VolumeSnapshotContent` had been restored, but the namespaced `VolumeSnapshot` was filtered out. |
| Recovery point | Ad-hoc AKS backup, job 16:44:56–16:49:06 (4m 10s), recovery point `08ae44ec` at 16:48:15 |
| Restore config | `included_namespaces` `tenant-a`; `namespace_mappings` `tenant-a` → `tenant-a-restoretest`; `included_resource_types` `persistentvolumeclaims`, **`volumesnapshots`, `volumesnapshotcontents`**; cluster resources on; `RestoreWithVolumeData`; conflict policy Skip |
| Vault job | `a87ef139`: Restore **Completed**, 16:50:43–16:54:20 (3m 37s) |
| Velero restore | `res.8ed15603-...`: **Completed**, 0 errors, 0 warnings, 7 items |
| Gate | `data-sql-0` **Bound** to `pvc-a5f7f819`; disk create option **`Copy`** from an AKS Backup snapshot; `rg-minierp-dev-data`, zone 2, Premium_LRS, `Retain` |
| Data check | A throwaway pod mounted the PVC read-only. `MiniErp.mdf` and `MiniErp_log.ldf` (8 MiB each), last write 14:45:01.783Z, **identical to production to the nanosecond** (the snapshot moment). |
| Side effect | `documents` PVC restored `Pending` in the scratch namespace: AKS Backup doesn't snapshot Azure Files, and its PV is still bound to tenant-a. Expected; the documents share is covered by the RSV. |
| Clean-up | Deleted the scratch namespace, PV `pvc-a5f7f819`, its disk, and 5 orphan `VolumeSnapshotContent`s (2 from the failed runs, 3 from this one; `Retain`, so the vault's snapshots were untouched). tenant-a's SQL and API pods were never restarted. |
| Conclusion | Layer 2 works. A type-filtered restore must include `volumesnapshots` and `volumesnapshotcontents`; gate on the Velero Restore phase, not the vault job. |
| Follow-ups | Script the restore (config → validate → trigger → wait → Velero phase gate); check for orphan VSCs after any restore. |
| Evidence | `drill-4c-v2-velero-results.json`, `drill-4c-v3-restoretest.txt`, `drill-4c-v3-velero-restore.yaml` |

### Drill 5: whole tenant namespace deleted → rebuilt from backups (2026-12-13)

| | |
|---|---|
| Scenario | `kubectl delete namespace tenant-a`: Deployments, StatefulSet, Services, CronJobs, Secrets, SecretProviderClass, Helm release record and both PVCs gone in one command |
| Rule for this drill | Rebuild **from backups only**. The retained SQL disk and documents share (`Retain`) were left untouched and not reused. |
| Setup | Old one-off Jobs deleted; baseline `drill-5-before.json`. Log backup `backup-log-drill5` at 17:23:18; AKS ad-hoc backup 17:23:32–17:27:42 (Velero: 413 items, 1 CSI snapshot); RSV backup-now of the documents share 17:23:43–17:23:46 (recovery point 17:23:44). RPO probe order (customer `RPOPROBE`) created after the AKS backup completed. |
| T0 (namespace delete) | 2026-12-13T17:30:38+02:00 |
| AKS restore | Config: namespace `tenant-a`, **all types**, cluster resources on, `RestoreWithVolumeData`, conflict policy Skip. Triggered 17:35:58 (T0 + 5m 20s). Vault job **Completed** 17:35:58–17:39:35 (3m 37s). Velero restore **Completed**: 0 errors, 47 warnings (objects that already exist), 405 items, 17:36:44–17:36:56. |
| SQL | `data-sql-0` restored from the snapshot onto a **new** disk (`pvc-6a9b1708`, create option `Copy`, `rg-minierp-dev-data`, zone 2, created 17:36:47). Crash recovery complete 17:37:18. No API involvement needed for SQL. |
| Documents | The restored `documents` PVC came back **Pending**, pinned to the old retained PV (AKS Backup doesn't snapshot Azure Files; the PV's `claimRef` holds the old PVC's UID). Deleted it and recreated it from the restored Helm release's own manifest (`helm get manifest`), giving a new, empty share (`pvc-fc247fbc`). RSV restore of the 17:23:44 recovery point into the new share (alternate location): 17:53:21–17:53:54 (33s). |
| T1 (verify MATCHES `drill-5-before.json`, database + every document checksum) | 2026-12-13T17:54:45+02:00 |
| RTO | **24m 07s**: ~5m to the restore trigger, ~4m AKS restore (Velero itself took 12s; SQL ready at T0 + 6m 40s), ~14m on documents (find the PVC problem, recreate the PVC, a failed first RSV restore command, then 33s of actual restore), ~1m API restart and verify. The data restores took under 5 minutes; the rest was human steps. |
| RPO | Documents: **0** (no documents written after the RSV backup). SQL: the AKS snapshot time, so the probe order was **lost**. The scheduled log backup at 17:30:01 (37s before T0) contains it, so Layer 1 can bring the database forward to that point. |
| Restored automatically | Namespace, StatefulSet, Deployment, Services, CronJobs, ConfigMap, Secrets (including the synced SQL/backup secrets and the Azure Files account key), SecretProviderClass, ServiceAccount (workload identity worked unchanged), and the Helm release record (`helm list` showed revision 1 as if nothing happened) |
| Surprises | 1. **Restored Jobs ran again**: three old failed `sql-backup-log-*` Jobs (kept by the CronJob's failed-jobs history) came back and ran; the pre-drill clean-up only removed the one-off Jobs. One completed (log backup 17:37:21) on the restored database. 2. **The log chain forked**: `17:30:01` belongs to the old database; `17:37:21` and `17:45:01` to the restored one. The 4b method ("full + every later log by name") would fail at the fork. 3. **`az backup restore restore-azurefiles`** looks up `--target-storage-account` in the vault's resource group; the account is in the data RG, so it needs the storage account's **resource ID**. 4. Secrets were restored from the backup, so AKS Backup holds a copy of the SA password (see follow-ups). |
| Manual steps | Pick the recovery point; build, validate and trigger the restore; gate on the Velero phase; recreate the documents PVC; find the new share; RSV restore with the account ID; restart the API; verify |
| Follow-ups | 1. Optional Layer 1 step: restore the latest full + logs up to `17:30:01` (stop at the fork) to recover the probe. 2. New full backup straight after any snapshot restore, to close the fork. 3. Enrol the new documents share in the RSV; disable protection on the old one (keep its recovery points). 4. Clean up: restored failed Jobs, orphan VolumeSnapshotContents, the retained old SQL PV/disk and documents PV. 5. Decide whether to exclude Secrets from AKS Backup (SecretProviderClass recreates them from Key Vault; the Helm release record is also a Secret). 6. Clear failed Job history before backups, or set `failedJobsHistoryLimit` lower. 7. Script the whole sequence; the human steps were about 80% of the RTO. |
| Evidence | `drill-5-before.json`, `drill-5-after.json`, `drill-5-inventory-before.txt`, `drill-5-retained-volumes.txt` |

### Drill 6: clone tenant-a into a new namespace (2026-12-13)

| | |
|---|---|
| Scenario | A customer asks for a copy of production as a UAT environment. Restore tenant-a's backup into `tenant-a-clone`, and answer: did connection strings or secrets need changing? |
| Setup | Temporary node pool (a second SQL doesn't fit on the two system nodes). Source baseline `drill-6-source-before.json` at 18:21:58. AKS ad-hoc backup 18:26:44–18:30:53; RSV backup of tenant-a's documents share 18:26:54–18:26:57. |
| Restore config | Namespace `tenant-a` mapped to `tenant-a-clone`; all types **except `cronjobs`, `jobs`, `pods`**; cluster resources on; `RestoreWithVolumeData`. The exclusions are a safety decision: in drill 5, restored Job pods ran again and wrote to the backup container. |
| AKS restore | Triggered 18:38:08. Vault job **Completed** 18:38:08–18:41:46 (3m 37s). Velero **Completed**: 0 errors, 133 warnings (objects that already exist), 404 items. |
| Phase A: naive clone | 1. **Key Vault mount failed**: `ClientAssertionCredential authentication failed` for `tenant-a-mssql-sa-password`. Tenant-a's federated credential trusts only `system:serviceaccount:tenant-a:minierp`, so the clone's ServiceAccount (`tenant-a-clone/minierp`) is refused. Isolation works. 2. **Secrets leaked through the backup**: `minierp-backup` (tenant-a's backup SAS), `minierp-sql` (SA password) and the Azure Files account key were restored into the clone namespace from the backup, without Key Vault being involved. 3. **Still tenant-a's configuration**: `Tenant__Id=tenant-a`, label `minierp/tenant: tenant-a`, Helm values with `containerUrl` `…/tenant-a` and `sasSecret` `tenant-a-backup-sas`. Had the CronJobs been restored, the clone would have written log backups into tenant-a's chain. 4. `documents` Pending, pinned to tenant-a's live PV. 5. **Connection string**: `Server=sql,1433`, a namespace-relative name, so the clone's API reaches the clone's SQL. No change needed. |
| Zone surprise | The restored disk was created **in the source disk's zone** (zone 2, create option `Copy`) and bound straight away, rather than waiting for the pod. The first temporary node pool wasn't zone-pinned (zone `0`), and the zone-2 system node lacked memory, so `sql-0` was Pending. Fixed with a pool pinned to zone 2 (`--zones 2`), about 10 minutes lost. |
| Phase B: minimum to run | 1. **Temporary federated credential** `drill6-clone-temp` on tenant-a's identity for `system:serviceaccount:tenant-a-clone:minierp`. The clone then reads tenant-a's SA password, which it needs anyway because the restored `master` holds it, and also the backup SAS, acceptable only because no CronJobs were restored. 2. Documents PVC recreated from the restored Helm manifest (new share); RSV restore of tenant-a's latest recovery point into it, 18:58:53–18:59:28 (35s). |
| T1 (clone verify MATCHES `drill-6-source-before.json`) | 2026-12-13T18:59:38+02:00 |
| RTO | ~21m 30s from the restore trigger to a verified clone. About 10m was the unpinned node pool; the data restores took about 4m (AKS) and 35s (RSV). |
| Isolation check | An order written to the clone (port 8081); tenant-a (port 8080) still **MATCHES** the source baseline. No CronJobs or Jobs in the clone, so nothing wrote to tenant-a's backup container. |
| Answer to the plan's question | **Connection strings: no change**, because `Server=sql` resolves within each namespace. **Secrets and identity: yes.** The restore copies tenant-a's identity binding, credentials, backup destination and tenant ID unchanged; only the federated credential stopped the clone from using them silently. A production clone must be onboarded as its own tenant: own identity and federated credential, own Key Vault secrets, own backup container and SAS, `Tenant__Id` and labels set to the clone's name, and the SA password rotated straight after the restore. |
| Clean-up | Clone namespace, its disk and PVs, the orphan VolumeSnapshotContents, the temporary federated credential (only `aks-tenant-a` remains) and both temporary node pools deleted. The clone's share was blocked by **`AzureBackupProtectionLock`** (auto-created by Azure Backup on the storage account): the lock was removed, the share deleted, and the lock re-created straight away. |
| Surprises | 1. The restored disk is zone-locked to the source's zone, so clone capacity must exist in that zone. 2. The Azure Backup lock blocks deleting **any** share in the account, not just protected ones. 3. Locks only cover the management plane: anyone holding the storage account key (restored into the clone namespace) could delete shares through the data plane. |
| Follow-ups | 1. Exclude Secrets from AKS Backup, or accept and document the copy (decision; same as drill 5). 2. Clone/onboarding script: new tenant values, identity, secrets, backup container, password rotation, restore with CronJobs/Jobs/Pods excluded (Weekend 3 onboarding work). 3. Pin temporary node pools to the disk's zone. 4. Exclude `pods` and `jobs` from every namespace restore, not just clones. |
| Evidence | `drill-6-source-before.json`, `drill-6-clone-naive.txt`, `drill-6-clone-after.json` |

### Drill 7: bad UPDATE → point-in-time restore of a copy, surgical repair (2026-12-13)

| | |
|---|---|
| Scenario | A support engineer means to fix one order line's price and forgets the `WHERE`. SQL Server is healthy and every backup succeeds; the data is wrong. |
| Approach | Restore a **copy** of the database to the moment before the mistake, then copy back only the damaged rows. A restore over production with `STOPAT` would also rewind every legitimate write since the mistake, need downtime and start a new backup chain. |
| Setup | Order `SO000626` (`PITBEFORE`) created 19:17:14. Baseline `drill-7-before.json` at 19:17:23 (534 orders, 841 lines). |
| Incident (`T_bad`) | 2026-12-13T19:17:36.867+02:00 (SQL: `2026-12-13 17:17:36.8671872` UTC). `UPDATE MiniErp.dbo.SalesOrderLines SET UnitPrice = 0`: **841 rows damaged** (every line). |
| Work after the mistake | Order `SO000627` (`PITAFTER`) created 19:18:09, priced correctly |
| T0 (detected: verify DIFFERS) | 2026-12-13T19:18:20+02:00 (`drill-7-corrupted.json`). Detected by the **fingerprint only**: invariant violations stayed at 0, because no invariant compares invoice totals or line prices. |
| Log backup with the mistake | `backup-log-drill7`: `log/MiniErp_20261213T171858Z.trn` at 19:18:58 |
| Restore attempt 1 (19:22:58) | **Only the full backup was restored; no logs applied.** The copy came online at the 18:04 state. The gate check showed no `PITBEFORE` in the copy, but the repair ran anyway: 840 rows repaired from the older copy. These were correct by luck, because line prices are snapshots taken at order time and never change afterwards. `PITBEFORE`'s line (created after 18:04) stayed at 0. |
| Restore attempt 2 (19:27:16) | Every `RESTORE LOG` failed: **Msg 3217, "Invalid value specified for STOPAT parameter"**. `T_bad` came from `SYSUTCDATETIME()` (`datetime2`, 7 decimal places), but `STOPAT` takes `datetime` (3). The same cause explains attempt 1. The repair ran again (0 rows). |
| Restore attempt 3 (19:29:44–19:29:47) | `T_bad` cut to milliseconds. Full backup `full/MiniErp_20261213T160439Z.bak` + 6 logs, each `STOPAT = '2026-12-13 17:17:36.867'`, then `RECOVERY`. **3 seconds.** The copy had `PITBEFORE`, no `PITAFTER`, 0 zero-price lines. Repair: **1 row** (`PITBEFORE`'s line). |
| T1 (verify after repair) | 2026-12-13T19:30:25+02:00 (`drill-7-after.json`): 535 orders, 842 lines = baseline + `PITAFTER`; 0 invariant violations; 0 zero-price lines. Copy dropped. |
| RTO | **12m 05s** from detection. The restore itself took 3s and the repair under a second; the rest was the forced log backup and two failed attempts. |
| RPO | **0**: the mistake was undone to the millisecond, and `PITAFTER` (written after the mistake) was kept. A restore over production with `STOPAT` would have lost it. |
| What stayed intact | Production online throughout; backup chain unbroken (nothing restored over `MiniErp`), so no new full backup needed |
| Surprises | 1. **`STOPAT` takes `datetime`, not `datetime2`**: a 7-decimal timestamp fails with Msg 3217. 2. **Errors from a multi-statement `sqlcmd -Q` batch don't stop it**: failed `RESTORE LOG`s were followed by a successful `RESTORE … WITH RECOVERY`, which brought the copy online at the wrong point. 3. **The gate was skipped twice**: the repair ran although the copy lacked `PITBEFORE`. 4. Invariants didn't catch the corruption; only the fingerprint did. |
| Follow-ups | 1. Script the point-in-time restore: take `T_bad` as `datetime`, stop on the first error, refuse `RECOVERY` unless every log applied, and refuse the repair unless the gate passes. 2. Add an invariant that invoice totals equal the sum of their lines, so this kind of corruption shows up as a violation, not just a fingerprint change. 3. In a real incident `T_bad` is unknown: estimate it from the report or app logs, or find the transaction in the log, and restore the copy slightly earlier. |
| Evidence | `drill-7-before.json`, `drill-7-corrupted.json`, `drill-7-after.json` |