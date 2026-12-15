## Issue 1: EF Core package incompatible with the target framework (NU1202)
Symptom: NU1202 when adding the EF Core package
Cause: with no version given, the CLI took the latest package (11.0.0), which targets a newer framework
Fix: pinned 10.0.15 to match the LTS target framework
In Production: pin exact versions, and manage them in one place with Directory.Packages.props, so the build doesn't drift

## Issue 2: Valid SQL rejected by sqlcmd (PowerShell 5.1 quoting)
Symptom: Msg 102 Incorrect syntax near 'SELECT' from a query that was valid.
What I checked: the query itself was fine, so the problem was in how the command line reached sqlcmd
Cause: Windows Powershell 5.1 doesn't pass nested double quotes through to native programs correctly
Fix: only single quotes inside the command, with password passed through SQLCMDPASSWORD.
Lesson: keep scripts for the drills in bash files, or use Powershell 7, so they behave the same everywhere.

## Issue 3: Invoice endpoint returned 500 (retry strategy vs user transaction)
Symptom: 500 status code when trying to get the invoice for an order with Docker logs showing: "The configured execution strategy 'SqlServerRetryingExecutionStrategy' does not support user-initiated transactions."
Cause: EnableRetryOnFailure retries an operation when SQL server has a temporary fault. But EF can't safely retry one statement in  the middle of the transaction, because the earlier statements may have been rolled back. So it refuses to run the transaction at all.
Fix: hand EF the whole unit of work so it can retry it from the beginning.

## Issue 4: Documents volume access denied (non-root container)
Symptom: 503 status code when trying to create an order : "Access to the path '/data/documents/local' is denied."
Cause: The directory is owned by root user and the app runs as uid 1654 due to the least privilege rule. So docker created the empty volume as root because nothing in the image said otherwise.
Fix: in the runtime stage of the Dockerfile, before USER $APP_UID i added mkdir command and changed owner of the directory to $APP_UID like this: "RUN mkdir -p /data/documents && chown $APP_UID:$APP_UID /data/documents" 

## Issue 5: AKS create failed (vCPU quota)
AKS create failed: ErrCode_InsufficientVCPUQuota. 
Symptom: 400 on cluster create; every other resource succeeded. Checked: az vm list-usage showed a DSv5 family limit of 0 in uksouth. 
Cause: per-family regional vCPU quotas; new subscriptions start low. Sizing must include surge nodes (max_surge), not just the node count. 
Fix: quota request to 10 vCPUs. 
In production: check quota as part of landing-zone or subscription vending, alert on quota usage, and include upgrade surge in capacity planning.

## Issue 6: CI push failed after a rebuild (stale ACR_NAME)
Symptom: The resource with name '...' ... could not be found on az acr login
Cause: Stale ACR_NAME
Fix: Update the variable : "gh variable set ACR_NAME --body (terraform output -raw acr_name)"

## Issue 7: AKS create failed (zone not supported)
Symptom: AvailabilityZoneNotSupported.
Fix: checked the list vm skus with AZ supported and added returned AZs to var.zones in terraform manifests

## Issue 8: Workflow failed at startup (invalid action ref)
Symptom: a startup failure after 0 seconds. gh run list showed it was the invalid uses: ref.
fix: looked up the release's commit SHA and added it to the workflow

## Issue 9: CI Azure login failed (OIDC subject mismatch)
Symptom: the present subject included the immutable IDs.
Fix: put the new subject in locals instead of the resource
Lesson: read what the plan changes, not just the count

## Issue 10: kubectl: no such host after az aks start
Symptom: kubectl failed with "dial tcp: lookup aks-minierp-dev-qtxd387v.hcp.uksouth.azmk8s.io: no such host".
What I checked: az aks show reported the cluster Running with a different FQDN (kr32eg90). First theory (a cached negative DNS lookup while the cluster was stopped) was wrong; ipconfig /flushdns didn't help.
Cause: kubeconfig pointed at the old cluster's FQDN; the cluster had been replaced (see Issue 11).
Fix: az aks get-credentials --overwrite-existing, then kubelogin convert-kubeconfig -l azurecli.
Lesson: compare the FQDN in kubeconfig with az aks show before debugging DNS. The resume runbook should be: start, wait for provisioningState Succeeded, refresh credentials, check node ages.

## Issue 11: Tenant-a lost when the cluster was replaced (Retain didn't protect it)
Symptom: after resuming, kubectl couldn't resolve the API server. helm upgrade said the release didn't exist. No tenant-a namespace and no disks in the node RG.
What I checked: new FQDN (qtxd387v → kr32eg90), node and namespace age about 44 minutes, az disk list empty. The Key Vault had also been recreated (the SA password secret was missing) and ACR was empty ("repository minierp is not found"), so the whole rg-minierp-dev was rebuilt, not just the cluster.
Cause: the resource group's resources were destroyed and recreated between 12-08 and 12-09 (trigger still to be confirmed from the activity log). PV disks and the Files share live in the AKS-owned node resource group, which is deleted with the cluster. reclaimPolicy: Retain only guards against Kubernetes deleting a volume, not against deleting the cluster.
Impact: total loss of tenant-a data (no backups existed yet, RPO = everything). Also lost: the SA password secret, every image in ACR, and two GitHub variables went stale again (AZURE_CLIENT_ID, ACR_NAME; see Issue 6).
Fix: updated the GitHub variables, re-ran CI to push the image (blocked by Issue 12), recreated the SA password, reinstalled the chart, reseeded, took a new baseline and started backups straight away (BACKUP TO URL, decision 014). Then moved tenant data into a dedicated resource group so it outlives the cluster (decision 019).
In production: backups before data; prevent accidental cluster replacement (lifecycle { prevent_destroy = true } on the cluster; review every plan for -/+); put tenant data outside the node resource group (StorageClass resourceGroup parameter) so it outlives the cluster.

## Issue 12: CI blocked by Trivy during tenant recovery (glibc CVE)
Symptom: an image that passed on 12-07 failed the scan on 12-09 with 2 HIGH findings (libc6 / libc-bin, CVE-2026-136270). Push to ACR was skipped, so there was no image to deploy for the recovery.
What I checked: gh run view --log-failed | Select-String 'Total:|CVE-'. Installed 2.39-0ubuntu8.12, fixed in 2.39-0ubuntu8.13: the fix was in Ubuntu's repositories but not yet in the aspnet:10.0 base image.
Cause: a new CVE was published between builds. The base image lags behind OS patches.
Fix: apt-get update && apt-get upgrade -y in the runtime stage of the Dockerfile (see decision 017).
Recovery time added: about 10 minutes.
Lesson: a security gate can block an emergency deploy. Have a documented break-glass process (a time-limited exception with a named owner), and rebuild images on a schedule so OS patches never pile up.

## Issue 13: AKS Backup instance in ProtectionError (extension can't list storage keys)
Symptom: after terraform apply, the backup instance showed ProtectionError. protectionErrorDetails: UserErrorExtensionMSIMissingPermissionsOnBackupStorageLocation ("Default BSL is not available"), with a 403 AuthorizationFailed on Microsoft.Storage/storageAccounts/listKeys/action against the SQL backups storage account.
What I checked: az dataprotection backup-instance show --query properties.protectionErrorDetails. The error named the extension's managed identity and the exact action it was denied. That identity had Storage Blob Data Contributor, which doesn't include listKeys. resume-protection was refused ("not allowed on Backup Instance with Protection Status ProtectionError").
Cause: the AKS Backup extension (Velero's Azure plugin) authenticates to its backup storage location with the storage ACCOUNT KEY, not Entra data-plane roles, so it needs listKeys.
Fix: gave the extension a dedicated storage account (stminierpakb...) with Storage Account Contributor scoped to that account only. Waited about 10 minutes for propagation, then recreated the backup instance with terraform apply -replace. Status: ProtectionConfigured.
Lesson: a role that grants key access grants full control of the whole account, including deleting blobs. Granting it on the shared account would have let a compromised extension delete the SQL backups, which were deliberately protected from deletion (decision 015). Separate storage accounts by who may delete, not just by purpose. Also: Terraform depends_on orders creation, not RBAC propagation; a time_sleep between role assignments and dependent resources avoids a second apply.
In production: dedicated backup-staging accounts per blast radius, plus immutability (WORM) on the SQL backup container so even key holders can't delete within the retention period.

## Issue 14: Backup scripts silently excluded from git
Symptom: git status didn't list charts/minierp/files/backup/ even though the scripts were new.
What I checked: git check-ignore -v showed .gitignore:266: Backup*/.
Cause: the Visual Studio .gitignore template's Backup*/ rule matched the chart folder backup/, because git on Windows is case-insensitive.
Fix: a negation rule, !charts/minierp/files/backup/.
Lesson: deploying from a working copy hides missing files. Deploy from a clean clone, or from CI, to catch them. Review a template .gitignore rather than adopting it wholesale.

## Issue 15: AKS Backup restore reported Completed but restored nothing
Symptom: in drill 4c (SQL PVC, PV and Azure disk deleted), the vault restore job finished as Restore / Completed in 3m 37s, but there was no data-sql-0 PVC, no PV, and no new disk in either resource group.
What I checked: kubectl get pvc -A and kubectl get pv (nothing new); az disk list in the data RG and the node RG (no restored disk); the Velero Restore object in dataprotection-microsoft. Velero said PartiallyFailed, with 1 error, 3 warnings and "6 of 6 items restored". The Velero backup it restored from was fine: Completed, 426 items, 1 CSI snapshot completed. validate-for-restore had passed beforehand.
Cause (confirmed): the restore configuration limited included_resource_types to persistentvolumeclaims and persistentvolumes. A CSI-snapshot restore also needs the VolumeSnapshot / VolumeSnapshotContent objects that link the PVC to its snapshot. The Velero restore results file (in the extension's storage account, container aks-backup) gives the error: "Failed to get Volumesnapshot tenant-a/865e0516... to restore PVC tenant-a/data-sql-0: ... not found". The cluster-scoped VolumeSnapshotContent was restored (it was left behind as an orphan), but the namespaced VolumeSnapshot was filtered out, so the PVC had nothing to restore from. The 3 warnings were the documents PV/PVC already existing, which is harmless. Separately, the vault maps Velero's PartiallyFailed to Completed, so the job status hides the failure.
Impact: none on data, because the StatefulSet was kept at 0 replicas until the restored PVC was checked (PVC Bound, disk create option not Empty). Without that gate, SQL would have started on a new empty disk and looked healthy, which is how the first 4c attempt failed silently on 12-10. RTO for the drill: 29m 37s instead of about 10 minutes.
Fix: time limit reached, so I recovered with Layer 1 instead. Empty SQL instance, credential created by running the backup CronJob, restore of the newest full backup found by listing the blob container. Verify MATCHES, RPO 0. Evidence: evidence/aks/tenant-a/drill-4c-v2-velero-restore.txt.
Confirmed fix: on 2026-12-13 I reran the Layer 2 restore off the clock, from a fresh recovery point, into a scratch namespace (namespace_mappings tenant-a → tenant-a-restoretest). included_resource_types was persistentvolumeclaims, volumesnapshots, volumesnapshotcontents. Results:
- Vault job Completed in 3m 37s.
- Velero Restore Completed, with 0 errors and 0 warnings.
- data-sql-0 Bound.
- Disk create option Copy, from an AKS Backup snapshot, in the data RG, zone 2.
- A throwaway pod mounted the disk read-only and found MiniErp.mdf/.ldf with the same size and last-write time as production.

Afterwards I deleted the scratch namespace, PV, disk and the 5 orphan VolumeSnapshotContents (Retain, so the vault's snapshots were untouched). tenant-a was untouched throughout. Evidence: evidence/aks/tenant-a/drill-4c-v2-velero-results.json, drill-4c-v3-restoretest.txt, drill-4c-v3-velero-restore.yaml.
Still to do: script the restore (config, validate, trigger, gate on the Velero phase) so drill 5 and later restores can't repeat either mistake. Also, failed restores leave orphan VolumeSnapshotContents behind, so they need checking and cleaning up afterwards.
Lesson: when you filter an AKS Backup restore by resource type, include volumesnapshots and volumesnapshotcontents along with the PVCs, or don't filter by type at all. And a backup tool's status is a claim, not proof. Check what a restore produced (the object exists, the disk was created from a snapshot, the data verifies) before putting it back in service. Two backup layers aren't redundant: here Layer 2 failed in a way its own status didn't show, and Layer 1 covered it. Also, about 11 minutes of the RTO was a missed manual step (validate ran, trigger didn't), which is the case for scripting the restore.
In production: alert on the Velero Restore phase (not just the vault job status); automated restore tests on a schedule into a scratch namespace with a data check at the end; a scripted runbook that refuses to scale the workload up until the restored volume passes its checks.

## Issue 16: node image upgrade replaced every node right after cluster start
Symptom: on 2026-12-12, after az aks start (15:24–15:29 UTC), the API pods stayed unscheduled for about 20 minutes. Their events, in order:
1. "0/3 nodes are available: 3 node(s) were unschedulable" (every node cordoned).
2. "no nodes available to schedule pods".
3. "2 node(s) had untolerated taint(s)" (new nodes not ready yet).
4. Scheduled onto a new node (vmss00000f), then FailedMount: "driver name secrets-store.csi.k8s.io not found in the list of registered CSI drivers".
What I checked: the event sequence; node names (the VMSS index had jumped from 000002/000003 on 12-10 to 00000e/00000f); the cluster config (node_os_upgrade_channel = NodeImage, upgrade_channel = patch, no maintenance window).
Cause (likely, from the event pattern): an automatic node image upgrade. A new image came out while the cluster was stopped, and with no maintenance window AKS was free to apply it as soon as the cluster started. It surge-upgraded the pool (cordon, drain, delete, create new). The CSI error was transient: the pod landed on a new node before the Key Vault CSI driver's DaemonSet pod had registered there, and the mount retry succeeded.
Impact: about 20 minutes with no schedulable nodes at the start of a working session. Any pod could be moved, including SQL, whose zonal disk must land in the right zone (see drill 2). The API pods were still not ready after the nodes settled, but that was a separate problem: SQL was running on an empty disk left by the failed first 4c attempt (database MiniErp missing, error 4060), fixed with a Layer 1 restore.
Fix: maintenance_window_node_os in infra/aks.tf, weekly on Sunday 22:00 UTC for 4 hours, when the cluster is normally stopped (applied 2026-12-12 16:33 UTC; az aks maintenanceconfiguration list shows aksManagedNodeOSUpgradeSchedule). Node image upgrades now wait for that window, or for a deliberate az aks nodepool upgrade --node-image-only, which can be run as a planned drill.
Check afterwards: on the 2026-12-13 start (09:35–09:39 UTC), the new nodes (vmss00000h and vmss00000i, image AKSUbuntu-2404gen2containerd-202612.02.0) were created during the start operation itself, with no cordon/drain afterwards. Note that the VMSS index changes on every start anyway, so new node names alone don't mean an upgrade ran. The sign of an upgrade is cordoned nodes and drain events after the start has finished.
Still to do: upgrade_channel = patch has no window of its own (maintenance_window_auto_upgrade), so Kubernetes patch upgrades can still run at any time. Add that window too, or accept the risk for a dev cluster.
Lesson: auto-upgrade channels without maintenance windows mean "upgrade whenever Azure decides", and for a cluster that is stopped most of the time that means "the moment you start it". Upgrades are planned disruption: schedule them, then treat each one as a drill (PDBs, zone placement, readiness).
In production: maintenance windows for both channels, set outside business hours and tenant SLAs; PodDisruptionBudgets so a drain can't take all API replicas at once; planned-maintenance notifications and alerts on node NotReady; node image upgrades rolled through dev, then staging, then production.

## Issue 17: point-in-time restore applied no logs, and the copy came online at the wrong point
Symptom: in drill 7 (bad UPDATE, then a point-in-time restore of a copy, MiniErp_pit), the copy came online but had no PITBEFORE order, which was created 22 seconds before the mistake. The surgical repair then fixed 840 of 841 damaged rows; one stayed at price 0. A second attempt printed "Msg 3217: Invalid value specified for STOPAT parameter" for every RESTORE LOG, and still ended with "RESTORE DATABASE successfully processed".
What I checked:
- msdb.dbo.restorehistory for MiniErp_pit: attempts 1 and 2 restored only the full backup (type D); no log rows.
- The SQL error log: no log restore errors. The statements failed before SQL tried to apply anything.
- The value passed to STOPAT.
Cause: two things together.
1. The incident time T_bad was taken from SYSUTCDATETIME(), which returns datetime2 with 7 decimal places (2026-12-13 17:17:36.8671872). RESTORE ... STOPAT takes datetime, which allows at most 3, so the conversion failed and every RESTORE LOG was rejected.
2. The restore was one multi-statement sqlcmd -Q batch. A severity-16 error doesn't stop the batch, so after the failed log restores the final RESTORE DATABASE MiniErp_pit WITH RECOVERY still ran, bringing the copy online at the full backup's point (18:04 local) instead of the moment before the mistake.
Impact: none on production. The copy was a separate database, and the repair only copies back prices that differ. The first repair's 840 rows happened to be correct, because line prices are snapshots taken at order time and never change afterwards; with mutable data, repairing from the wrong point would have overwritten good values with old ones. The gate (the copy must contain PITBEFORE and not PITAFTER) failed both times, and the repair ran anyway. RTO for the drill was 12m 05s instead of about 3 minutes.
Fix: cut T_bad to milliseconds (2026-12-13 17:17:36.867) and rebuild the restore. Full backup plus 6 logs, each with STOPAT, then RECOVERY, in 3 seconds. The copy passed the gate; the repair fixed the remaining row; verify showed 0 zero-price lines and no violations, with the order written after the mistake kept (RPO 0).
Still to do: script the point-in-time restore:
- Accept T_bad only as datetime (or take it from GETUTCDATE()).
- Run each RESTORE as its own step, with sqlcmd -b so an error stops it.
- Refuse WITH RECOVERY unless every log applied (check restorehistory).
- Refuse the repair unless the gate passes.
Lesson: a restore script that carries on after an error is worse than one that stops. It produces a database that looks restored and is at the wrong point in time. Check what was restored (restorehistory, a known row before and after the incident) before using the result. The gate only works if a failed gate stops the next step.
In production: point-in-time restores scripted and rehearsed, with the time format in the runbook; sqlcmd -b (or a client that stops on error) for any multi-step restore; a "known row" probe, or the application's audit trail, to prove which point a restored copy represents; repairs done in a transaction from a copy that has passed its checks.

## Issue 18: Container Insights enabled for days, collected nothing
Symptom: on 2026-12-13, while designing alerts, every query on the Log Analytics workspace returned no rows. KubePodInventory, KubeEvents, InsightsMetrics and Perf were all empty, and `search *` over 7 days found nothing. The cluster had shown Container Insights as enabled since it was built on 12-09.
What I checked:
- The workspace answered queries (`print ok=1` returned a row), so access wasn't the problem.
- The daily cap (1 GB) wasn't hit.
- The agent pods (ama-logs DaemonSet and ama-logs-rs) were Running, with no errors in their logs.
- The add-on config pointed at the right workspace, with useAADAuth = true.
- No data collection rule existed anywhere in the subscription, and no data collection rule association existed on the cluster.
Cause: with managed-identity authentication, the agent gets its instructions (what to collect, where to send it) from a data collection rule (DCR) associated with the cluster. `az aks enable-addons` creates that DCR and its association; Terraform's oms_agent block doesn't. So the agents ran, had nothing to do, and sent nothing.
Impact: no monitoring data at all for the first five days, including drills 1–7. Nothing would have alerted. That includes the morning of 12-14, when SQL was Pending for about 25 minutes and log backups failed (Issue 19).
Fix: a DCR (azurerm_monitor_data_collection_rule) with the Container Insights extension: streams ContainerLogV2, KubeEvents, KubePodInventory, KubePVInventory, InsightsMetrics and Perf; a 1-minute interval; only the tenant namespaces (var.monitored_namespaces), to stay under the daily cap. Plus its association with the cluster, which must be named exactly ContainerInsightsExtension. Data appeared within about 10 minutes of the apply.
A related silent gap: once the alerts existed, the portal's Monitor → Alerts page failed with "Failed to get alerts". The Microsoft.AlertsManagement resource provider wasn't registered on the subscription. The alert rules (Microsoft.Insights) evaluated, fired and emailed all along; only the page that lists fired alerts depends on the second provider, and no resource of mine had registered it. Fixed with `az provider register -n Microsoft.AlertsManagement`; it also needs to be in the azurerm provider's registration list, so a rebuild doesn't lose it.
Lesson: enabling monitoring isn't the same as having it. The only proof is querying the destination for recent data; green agent pods proved nothing. Same idea as Issue 15: a component reporting healthy while producing nothing.
In production: a "monitoring is alive" check, e.g. an alert when KubePodInventory has no rows for a cluster for 15 minutes (with no data, every other alert is silent); provider registration in the landing zone; DCRs managed in code alongside the cluster.

## Issue 19: SQL stuck Pending after cluster start (zone-2 node full)
Symptom: on 2026-12-14 the cluster was started at 04:05 UTC. sql-0 stayed Pending ("1 Insufficient cpu, 1 Insufficient memory, 1 node(s) didn't match PersistentVolume's node affinity"), the API pods were 0/1 (readiness 503), and every log backup from 04:07 failed with "Login timeout expired … sql,1433".
What I checked: the PV's node affinity (uksouth-2) and the nodes' zones; the zone-2 node's requested resources (1821m of 1900m CPU, not enough memory left for SQL's 3Gi); which pods were on it (both API replicas and cluster add-ons); the activity log (a user start, no upgrade).
Cause: the same as the 12-13 incident. After a start, all pods are rescheduled at once. The SQL disk is zonal, so sql-0 can only run on the single zone-2 node, but the API pods and add-ons, which could run anywhere, got there first. The scheduler has no reason to prefer the pod with the zone constraint. It's now happened on 2 of the last 3 starts.
Impact: tenant-a down for about 30 minutes after start (04:08 to about 04:40), and the log backups in that period failed, so the RPO window grew while it lasted. Found by accident while testing alert queries; the alerts didn't exist yet (Issue 18).
Fix (manual): cordon the zone-2 node, delete the API pods (they rescheduled to zone 3), uncordon; sql-0 scheduled within a minute. Verify MATCHES, then a manual log backup.
Fix (permanent, 2026-12-14): a cluster-wide PriorityClass, minierp-database (value 100000, PreemptLowerPriority), in platform/priorityclasses.yaml, used only by the SQL StatefulSet (sql.priorityClassName in the chart). It sits above our priority-0 app pods and far below system-cluster-critical / system-node-critical (2,000,000,000+), so a tenant database can evict our own pods but never cluster add-ons. The restore-verify SQL instance stays at priority 0: it's a throwaway and must never evict the API. Deployed as release revision 2 (`helm upgrade --reset-then-reuse-values`, so the original --set values were kept and the new default picked up); the rendered diff showed only the new line.
Test: reproduced the incident on purpose. With SQL scaled to 0, zone 3 cordoned and the API pods deleted, both API pods landed on the zone-2 node; zone 3 was uncordoned and SQL scaled back to 1. Events: FailedScheduling (zone 2 short of CPU and memory), then "preemption: not eligible due to a terminating pod on the nominated node" (normal: the evicted pods were still shutting down), then both API pods "Preempted by pod … on node vmss00000l", and sql-0 scheduled on vmss00000l within about a second. Both API pods came back on the zone-3 node.
What it doesn't fix: (1) it evicted both API replicas, not one, because freeing SQL's 3Gi of memory needed both, so the API was fully down until SQL was ready. Harmless here (the API can't serve without SQL), but preemption treats a PodDisruptionBudget as best effort only. (2) If system pods alone fill the zone-2 node, nothing of ours can be evicted and SQL still waits. That remains the decision 010 revisit: Premium_ZRS for the SQL disk (no zone lock) or more headroom per zone.
Order matters: the PriorityClass must exist before the chart is installed, or the StatefulSet's pod is rejected. The resume runbook applies platform/priorityclasses.yaml in step 3, before the Helm install.
Lesson: on a small cluster with a zonal disk, the scheduling order after a restart decides whether the database comes back. "It worked last time" isn't a property of the system.
In production: PriorityClasses (database above stateless services, now in place); capacity headroom per zone, or zone-redundant storage; an alert on the database not being ready (now in place, alert-sql-not-ready).
## Issue 20: a hard zone spread for the API still put both replicas in one zone
Symptom: on 2026-12-15 the API's topology spread was changed from a preference (`ScheduleAnyway`) to a rule (`whenUnsatisfiable: DoNotSchedule`, `minDomains: 2`), because after two cluster starts all four API pods (both tenants) had stacked on the zone-3 node. After the upgrade, tenant-a had one replica per zone, but tenant-b had **both** on the zone-2 node (`aks-tenants-…000006`), with the new constraint visibly in the pod spec.
What I checked: the pod spec (constraint present, exactly as written); the ReplicaSets (one new, old one scaled to 0); the start times of the new pods (05:19:22 and 05:19:29 UTC, i.e. one rolling update); where the old pods had been (both zone 3).
Cause: the spread's `labelSelector` (name, instance, component) also matched the **old** ReplicaSet's pods while the rollout replaced them one at a time (`maxSurge: 1`, `maxUnavailable: 0`). New pod 1: zone 3 already had the 2 old pods, so it had to go to zone 2 (2 = 1, 3 = 2). One old pod removed (1/1). New pod 2: both zones equal, both legal, and the scheduler picked zone 2 (the emptier node): 2/1. Last old pod removed: **2/0**. Every scheduling decision obeyed the rule; the end state didn't. tenant-a ended correct only because of the order its decisions happened in. Kubernetes never rebalances running pods, so the skew would have stayed until the next rollout.
Impact: none in practice (found right after the deploy, nothing failed), but tenant-b's API would have gone fully down with zone 2, which is exactly what the change was meant to prevent.
Fix (2026-12-15): `matchLabelKeys: ["pod-template-hash"]` on the constraint. The scheduler adds the pod's own ReplicaSet hash to the selector, so during a rollout only the new revision's pods are counted: the first goes to either zone, the second to the other, whatever the old pods looked like. Adding it changed the pod template, so the upgrade itself triggered a new rollout: both tenants now run one API pod on each tenants node (tenant-b 05:25:31/05:25:35, tenant-a 05:26:00/05:26:02).
Also added in the same change: a PodDisruptionBudget (`minAvailable: 1`) per tenant API, so a node drain (AKS upgrade, `kubectl drain`) can evict only one replica at a time.
Trade-off accepted: while a zone has no usable tenants node (cluster start, a drain, a zone outage), the second replica stays Pending and the tenant runs on one replica, instead of two in one zone.
Lesson: a scheduling rule is checked one decision at a time against the pods that exist at that moment, including pods that are about to be removed. Check the actual placement after a rollout, not just that the rule is in the spec.
In production: `matchLabelKeys: ["pod-template-hash"]` on every topology spread for a Deployment; a placement check after deploys (or the descheduler to correct drift); and one replica per zone as a minimum for anything that must survive a zone loss.
