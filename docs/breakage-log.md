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
Cause (likely, not yet confirmed from the Velero error text): the restore configuration limited included_resource_types to persistentvolumeclaims and persistentvolumes. A CSI-snapshot restore also needs the VolumeSnapshot / VolumeSnapshotContent objects that link the PVC to its snapshot. The filter excluded them, so the PVC couldn't be rebuilt from the snapshot. Separately, the vault maps Velero's PartiallyFailed to Completed, so the job status hides the failure.
Impact: none on data, because the StatefulSet was kept at 0 replicas until the restored PVC was checked (PVC Bound, disk create option not Empty). Without that gate, SQL would have started on a new empty disk and looked healthy, which is how the first 4c attempt failed silently on 12-10. RTO for the drill: 29m 37s instead of about 10 minutes.
Fix: time limit reached, so I recovered with Layer 1 instead. Empty SQL instance, credential created by running the backup CronJob, restore of the newest full backup found by listing the blob container. Verify MATCHES, RPO 0. Evidence: evidence/aks/tenant-a/drill-4c-v2-velero-restore.txt.
Still to do: rerun the Layer 2 restore off the clock with the snapshot types included (or a label selector instead of a type filter), and read the Velero error text to confirm the cause.
Lesson: a backup tool's status is a claim, not proof. Check what a restore produced (the object exists, the disk was created from a snapshot, the data verifies) before putting it back in service. Two backup layers aren't redundant: here Layer 2 failed in a way its own status didn't show, and Layer 1 covered it. Also, about 11 minutes of the RTO was a missed manual step (validate ran, trigger didn't), which is the case for scripting the restore.
In production: alert on the Velero Restore phase (not just the vault job status); automated restore tests on a schedule into a scratch namespace with a data check at the end; a scripted runbook that refuses to scale the workload up until the restored volume passes its checks.