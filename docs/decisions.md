# Decision log

Lightweight architecture decision records (ADRs). Each entry says what was chosen, why it made sense given the constraints at the time, what it costs, and when to revisit it. Incidents that led to a decision are linked to [breakage-log.md](breakage-log.md).

| # | Decision | Status |
|---|---|---|
| 001 | App connects to SQL as `sa` (temporary) | Accepted, to be superseded in onboarding step |
| 002 | .NET 10 LTS with EF Core pinned to 10.0.x | Accepted |
| 003 | SQL Server in-cluster (StatefulSet) rather than Azure SQL MI | Accepted (deliberate for this project) |
| 004 | Terraform (azurerm) over Bicep | Accepted |
| 005 | Region uksouth, Standard_D2s_v5, zones 2 and 3 | Accepted |
| 006 | CI signs in to Azure with OIDC federation, subject pinned to immutable IDs | Accepted |
| 007 | Third-party GitHub Actions pinned to a commit SHA | Accepted |
| 008 | SQL `sa` password generated outside Terraform | Accepted |
| 009 | Key Vault CSI driver with sync to a Kubernetes Secret | Accepted |
| 010 | SQL disk storage class: Premium_LRS, Retain, WaitForFirstConsumer | Accepted (LRS revisited after drill #2) |
| 011 | Documents on Azure Files (RWX) with uid/gid mount options | Accepted |
| 012 | Migrations as a Helm hook (post-install, pre-upgrade), without `--wait` | Accepted |
| 013 | Infrastructure-derived values passed at deploy time, not committed | Accepted |
| 014 | App-consistent SQL backups with `BACKUP TO URL` (full nightly, log every 15 min) | Accepted |
| 015 | Backup SAS from a stored access policy (write/list only), stored in Key Vault | Accepted |
| 016 | Backups run as Kubernetes CronJobs, not SQL Agent | Accepted |
| 017 | Apply OS security updates in the runtime image | Accepted |
| 018 | Nightly restore-verify into a throwaway SQL instance | Accepted |
| 019 | Tenant data in a dedicated resource group, not the AKS node RG | Accepted |
| 020 | Layer 2: Azure Backup for AKS (namespace objects + disk snapshots) | Accepted (scope widened by 023) |
| 021 | Documents shares protected by a Recovery Services vault, not AKS Backup | Accepted (open issue resolved by 024) |
| 022 | Monitoring: Container Insights + log search alerts, not managed Prometheus/Grafana; alert on outcomes where possible | Accepted (dashboard and backup-alert routing added) |
| 023 | AKS Backup covers every namespace except the platform ones (exclude list), so onboarding never edits the backup instance | Accepted |
| 024 | Per-tenant documents storage account and share in Terraform, used through a per-tenant StorageClass | Accepted |
| 025 | Per-tenant NetworkPolicies in the chart: default deny, SQL reachable only in-namespace, public HTTPS only for the SQL pods | Accepted |
| 026 | Tenant onboarding as one re-runnable script with two safety stops | Accepted |
| 027 | Upgrades: pre-upgrade COPY_ONLY backup before migrations; every release's migrations are expand-only | Accepted |
| 028 | Per-tenant ResourceQuota and LimitRange in the chart, sized for the worst case; every chart pod declares its own resources | Accepted |

---

## 001: App connects to SQL as `sa` (temporary)

- **Date:** 2026-12-08
- **Status:** Accepted. Will be superseded by a least-privilege login (later).
- **Context:** Getting the first tenant running on AKS end to end. A separate SQL login per
  tenant needs an onboarding step that doesn't exist yet.
- **Decision:** The API, migrate Job and period-end CronJob use the `sa` password from Key Vault.
- **Consequences:** A compromised app pod would have sysadmin on the tenant's SQL instance
  (could drop databases, create logins, run `xp_cmdshell` if enabled). Blast radius is one tenant,
  because each tenant has its own SQL instance.
- **Alternatives considered:** Create the app login now with a manual sqlcmd step. Rejected because
  a manual step isn't repeatable. It belongs in the onboarding script.
- **Revisit:** onboarding. Create a per-tenant `app` login (db_datareader + db_datawriter)
  and a `migrator` login (DDL). `sa` is used only by the onboarding script.

## 002: .NET 10 LTS with EF Core pinned to 10.0.x

- **Date:** 2026-12-03
- **Status:** Accepted
- **Context:** ERP customers upgrade slowly and value long support windows. When no version was given, the package manager installed EF Core 11, which only targets .NET 11 (see [breakage-log Issue 1](breakage-log.md#issue-1-ef-core-package-incompatible-with-the-target-framework-nu1202)).
- **Decision:** Target `net10.0` (LTS, supported until Nov 2028). Pin EF Core and the `dotnet-ef` tool to 10.0.15.
- **Consequences:** No .NET 11 features. Version bumps are deliberate changes, not drift.
- **Alternatives considered:** .NET 11 (STS, shorter support). Rejected for an ERP-shaped workload.
- **Revisit:** Move package versions into `Directory.Packages.props` when a second project (tests) is added.

## 003: SQL Server in-cluster (StatefulSet) rather than Azure SQL MI

- **Date:** 2026-12-03
- **Status:** Accepted (deliberate for this project)
- **Context:** The point of the project is to show how a stateful, legacy-shaped workload runs on Kubernetes: disks, zones, backups, restores and crash recovery.
- **Decision:** Run SQL Server 2022 (Linux container) as a single-replica StatefulSet per tenant, on Azure Disk.
- **Consequences:** I own backups, patching (image updates), HA and restore drills. A single replica means downtime during pod moves; the drills measure how long.
- **Alternatives considered:** Azure SQL Managed Instance: the right production choice for most ERP hosting (built-in HA, point-in-time backups, patching, near-full SQL Server compatibility), but it hides the problems this project sets out to show. Azure SQL Database: compatibility gaps for legacy ERP features (cross-database queries, SQL Agent).
- **Revisit:** The write-up explains when I'd choose MI in production.

## 004: Terraform (azurerm) over Bicep

- **Date:** 2026-12-07
- **Status:** Accepted
- **Context:** Infrastructure must be reproducible, so it can be destroyed between sessions and rebuilt.
- **Decision:** Terraform with azurerm `~> 4.0`. Remote state lives in a separately bootstrapped storage account (`rg-minierp-tfstate`), uses Entra ID auth (`use_azuread_auth`, no storage keys) and has state locking.
- **Consequences:** The state storage is created by hand once and outlives `terraform destroy` on purpose. Terraform skills carry over to non-Azure platform roles.
- **Alternatives considered:** Bicep: first-party and needs no state file, but Azure-only.
- **Revisit:** If the target organisation is all-Azure and standardised on Bicep.

## 005: Region uksouth, Standard_D2s_v5, zones 2 and 3

- **Date:** 2026-12-07
- **Status:** Accepted
- **Context:** Three platform constraints turned up only at `terraform apply`. Zone 1 isn't offered for D2s_v5 in uksouth (see [breakage-log Issue 7](breakage-log.md#issue-7-aks-create-failed-zone-not-supported)). The DSv5 family quota was 0 (see [breakage-log Issue 5](breakage-log.md#issue-5-aks-create-failed-vcpu-quota)). D2s_v4, which had quota, is `NotAvailableForSubscription` in uksouth.
- **Decision:** uksouth, 2 × Standard_D2s_v5 nodes in zones 2 and 3 (`var.zones`), after a DSv5 quota increase.
- **Consequences:** Nodes are spread across 2 zones, which is enough for the zone-locked disk drill. Total regional quota (10 vCPUs) leaves little headroom beyond nodes + upgrade surge.
- **Alternatives considered:** southafricanorth (data-residency story for SA customers, about 20% more expensive, availability of services to be checked). D2s_v4 (blocked for the subscription). Dropping zones (would break drill #2).
- **Revisit:** Raise Total Regional vCPUs before adding another node pool. Lesson: check availability for the subscription, family quota and zone support together before choosing a VM size.

## 006: CI signs in to Azure with OIDC federation, subject pinned to immutable IDs

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** GitHub Actions must push images to ACR. Stored service principal secrets leak, expire and need rotating.
- **Decision:** A user-assigned managed identity with a federated credential trusting GitHub's OIDC issuer for `repo:<owner>@<ownerId>/<repo>@<repoId>:ref:refs/heads/main`. Its only role is AcrPush on the registry. The client, tenant and subscription IDs are stored as GitHub *variables*, not secrets.
- **Consequences:** No secret exists anywhere. PRs, forks and other branches can't sign in. Pinning the immutable owner and repo IDs means a re-created repo with the same name can't inherit trust. The subject format caused a failed login first (see [breakage-log Issue 9](breakage-log.md#issue-9-ci-azure-login-failed-oidc-subject-mismatch)).
- **Alternatives considered:** A service principal with a client secret in GitHub secrets. Rejected: long-lived credential.
- **Revisit:** Deploying from CI gets its own namespace-scoped identity. The push identity stays push-only.

## 007: Third-party GitHub Actions pinned to a commit SHA

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** Action tags can be moved to point at different code. Compromised third-party actions have been used to dump CI secrets.
- **Decision:** Third-party actions (`aquasecurity/trivy-action`) are pinned to a full commit SHA, with the version in a comment. First-party `actions/*` and `azure/*` are pinned to a major version.
- **Consequences:** Updates are manual (or via Dependabot). A placeholder SHA caused a workflow startup failure once (see [breakage-log Issue 8](breakage-log.md#issue-8-workflow-failed-at-startup-invalid-action-ref)).
- **Alternatives considered:** Pinning everything to a SHA (strictest, more maintenance). Pinning to tags only (convenient, exposes CI to moved tags).
- **Revisit:** Enable Dependabot for `github-actions`. Bump the first-party actions to their Node 24 majors.

## 008: SQL `sa` password generated outside Terraform

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** A `random_password` + `azurerm_key_vault_secret` in Terraform would store the plaintext password in the state file.
- **Decision:** Generate the password in PowerShell with a cryptographic RNG (32 characters: letters, digits and `-_` only) and write it straight to Key Vault with `az keyvault secret set`. Terraform only grants access to it.
- **Consequences:** The password never appears in state, Git or Helm values. Characters like `!^%` are avoided because `az` on Windows is a `.cmd` file and cmd would change them. A `terraform destroy` deletes the vault, so the secret is recreated on rebuild.
- **Alternatives considered:** Terraform-generated password (simpler, but the secret ends up in state). Terraform ephemeral resources / write-only attributes (newer feature, worth evaluating).
- **Revisit:** Becomes a step in the tenant onboarding script.

## 009: Key Vault CSI driver with sync to a Kubernetes Secret

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** Pods need the SQL password. No plain Kubernetes Secret may be committed anywhere.
- **Decision:** Each tenant has a user-assigned identity federated to `system:serviceaccount:<tenant>:minierp`, with Key Vault Secrets User on **one secret**, not the whole vault. A SecretProviderClass mounts it and syncs it into a Kubernetes Secret, because SQL Server reads `MSSQL_SA_PASSWORD` from an env var. Every pod that uses the synced Secret also mounts the CSI volume, so the Secret exists no matter which pod starts first.
- **Consequences:** The synced Secret is stored in etcd (encrypted at rest by AKS). Rotation in Key Vault reaches the Secret, but env vars only change when pods restart.
- **Alternatives considered:** Read the password from the mounted file only (keeps it out of etcd, but SQL Server needs the env var). A plain Kubernetes Secret created by hand (not reproducible, not auditable).
- **Revisit:** Production: KMS etcd encryption with a customer-managed key, and restart pods on rotation (e.g. Reloader).

## 010: SQL disk storage class: Premium_LRS, Retain, WaitForFirstConsumer

- **Date:** 2026-12-08
- **Status:** Accepted (LRS revisited after drill #2)
- **Context:** The built-in storage classes use `reclaimPolicy: Delete`, so deleting a PVC or namespace would delete the tenant's database disk.
- **Decision:** Custom class `managed-premium-retain`: Premium SSD, `Retain`, `WaitForFirstConsumer` (the disk is created in the zone where the pod is scheduled), volume expansion allowed. Defined in `platform/`, not the tenant chart, because StorageClasses are cluster-wide.
- **Consequences:** Released disks must be cleaned up by hand (orphaned disks cost money; check at teardown). LRS disks are locked to one zone, so SQL can't move to a node in another zone. This is expected and is tested in drill #2.
- **Alternatives considered:** Premium_ZRS: survives a zone loss and lets the pod move zones, at higher cost and write latency. This is the likely fix after drill #2.
- **Revisit:** After drill #2. Record the measured result and whether to switch to ZRS.

## 011: Documents on Azure Files (RWX) with uid/gid mount options

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** The legacy-shaped app writes invoice files to disk, and several API replicas plus the period-end job need the same folder.
- **Decision:** Azure Files (SMB, Standard_ZRS) through a custom `files-retain` class with `Retain`. The PVC also has `helm.sh/resource-policy: keep`. Ownership is set with mount options `uid=1654,gid=1654,dir_mode=0770,file_mode=0660`, because SMB ignores the pod's `fsGroup`.
- **Consequences:** Mount options are copied into the PV when it's created, so changing the class later doesn't fix existing PVs. SMB semantics (rename, locking, latency) differ from a local disk, so the temp-file-then-rename write must be tested on it. `Retain` and `keep` protect against two different mistakes (PVC deletion vs `helm uninstall`).
- **Alternatives considered:** Azure Files NFS (POSIX semantics, but needs Premium and private networking). Blob storage via the SDK (the cloud-native answer, but needs app changes, which goes against the legacy-shaped premise).
- **Revisit:** If SMB rename or latency causes problems in the drills.

## 012: Migrations as a Helm hook (post-install, pre-upgrade), without `--wait`

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** With 2+ API replicas, migrating at app startup would make the replicas race each other. The schema must be applied once per release, in a known order.
- **Decision:** The same image runs in `migrate` mode as a Job with the hooks `post-install` (SQL doesn't exist before first install) and `pre-upgrade` (new schema before new pods). `before-hook-creation` keeps the last run's logs. `backoffLimit: 6` covers SQL still starting on first install. Releases are deployed **without `--wait`**.
- **Consequences:** `--wait` would deadlock first install: it waits for the Deployment to become ready, readiness needs the schema, and the `post-install` hook only runs after the wait. Old pods run against the new schema during a rollout, so migrations must be backward-compatible (expand, then contract).
- **Alternatives considered:** Migrate at app startup (races, and a failed migration crash-loops every replica). A manual migrate step (not repeatable).
- **Revisit:** Add a `COPY_ONLY` backup hook before the migration, and rehearse a migration that fails halfway.

## 013: Infrastructure-derived values passed at deploy time, not committed

- **Date:** 2026-12-08
- **Status:** Accepted
- **Context:** Resource names include a random suffix that changes on every destroy/apply. A registry name copied into a GitHub variable went stale after a rebuild and broke the pipeline (see [breakage-log Issue 6](breakage-log.md#issue-6-ci-push-failed-after-a-rebuild-stale-acr_name)).
- **Decision:** Tenant values files hold only stable values (tenant name, secret name). Infrastructure values (client ID, Key Vault name, ACR, image tag) are read from `terraform output` and passed with `--set` at deploy time.
- **Consequences:** Rebuilds can't leave committed values stale. The deploy command is long, so it will be wrapped in a script / pipeline job.
- **Alternatives considered:** Commit the values per environment (goes stale). Fix the random suffix (stable names, but less safe if a name collides globally).
- **Revisit:** When the deploy moves into CI, read the values from Terraform outputs in the pipeline instead of from GitHub variables set by hand.

## 014: App-consistent SQL backups with `BACKUP TO URL` (full nightly, log every 15 min)

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** The tenant database needs point-in-time recovery, with backups held outside the cluster. Losing the whole cluster, node resource group included, wiped tenant-a when no backups existed (see [breakage-log Issue 11](breakage-log.md#issue-11-tenant-a-lost-when-the-cluster-was-replaced-retain-didnt-protect-it)).
- **Decision:** SQL Server streams backups straight to Blob storage (ZRS, versioning, soft delete): a full backup at 01:00 UTC with `COMPRESSION, CHECKSUM`, followed by `RESTORE VERIFYONLY`, and a log backup every 15 minutes. The database is kept in the FULL recovery model. If the log chain is missing (new database), the log job takes a full backup instead of failing. A lifecycle policy deletes backups after 14 days.
- **Consequences:** RPO of about 15 minutes, and restore to any minute within the retention window. Backups live outside the cluster and its node resource group. `VERIFYONLY` proves the file is readable but not that it restores into a working database, which a separate restore-verify job is for. Log backups older than the oldest full backup are useless, so 14 days is the real recovery window.
- **Alternatives considered:** Volume snapshots only (crash-consistent, no point-in-time recovery; kept as the second layer). Backup to a local PVC (lost together with the cluster).
- **Revisit:** Production: GZRS or a copy to a paired region, an immutability (WORM) policy, and retention driven by customer contract.

## 015: Backup SAS from a stored access policy (write/list only), stored in Key Vault

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** SQL Server 2022 in a container can't use managed identity for `BACKUP TO URL` (that needs Arc or an Azure VM), so it needs a SAS token.
- **Decision:** Each tenant gets its own container with a stored access policy `sql-backup`: read, write and list, **no delete**, 90-day expiry. The SAS references the policy, is signed once by an operator with the account key (held in an environment variable, never in history), and is stored in Key Vault via `--file` (az.cmd would mangle `&` and `%`). Pods receive it through CSI and workload identity. Each backup run re-creates the SQL credential from the current SAS.
- **Consequences:** Revocable per tenant by deleting the policy, without rotating account keys. SQL Server can't delete its own backups, so a compromised sysadmin can't wipe them. Rotation needs no SQL change. Trade-off: shared-key access stays enabled on the storage account so the SAS can be signed.
- **Alternatives considered:** A user-delegation SAS (signed by Entra, no account key, but valid for at most 7 days, so it needs an automated rotation job). An account-level SAS (too broad). Managed identity (not supported for SQL Server in a container).
- **Revisit:** Move SAS issuance into the tenant onboarding script, then consider a user-delegation SAS with automated rotation and disabling shared keys.

## 016: Backups run as Kubernetes CronJobs, not SQL Agent

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** Backup failures must be visible to the platform's monitoring, not only from inside SQL Server.
- **Decision:** Two CronJobs (`sql-backup-full`, `sql-backup-log`), generated from one template, run `sqlcmd` from the SQL image against the `sql` Service. The scripts are real files in the chart (`files/backup/`), packaged as a ConfigMap. `concurrencyPolicy: Forbid` and `sqlcmd -b` make a SQL error fail the Job.
- **Consequences:** A failed backup is a failed Job, which cluster monitoring can alert on. Ad-hoc runs use `kubectl create job --from=cronjob/...`. The SQL image is large (about 1.5 GB), so a node's first backup pulls it.
- **Alternatives considered:** SQL Agent jobs (failures are invisible outside SQL). A separate small sqlcmd image (smaller, but one more image to patch).
- **Revisit:** When monitoring is added: alert on Job failure and on "no successful backup for more than 25h".

## 017: Apply OS security updates in the runtime image

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** The Trivy gate blocked the build during a tenant recovery. A glibc CVE was fixed in Ubuntu's repositories but not yet in the `aspnet:10.0` base image (see [breakage-log Issue 12](breakage-log.md#issue-12-ci-blocked-by-trivy-during-tenant-recovery-glibc-cve)).
- **Decision:** The runtime stage runs `apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*` before switching to the non-root user. The scan gate stays at CRITICAL and HIGH with fixes available.
- **Consequences:** Patches land as soon as Ubuntu releases them, without waiting for Microsoft's rebuild. The image contents now depend on the build date, so two builds of the same commit can differ. That's acceptable because deployments use the immutable commit-SHA tag. The image is slightly larger.
- **Alternatives considered:** Upgrade only the affected packages (smaller, but every future CVE needs a commit). `.trivyignore` (not justified when a fix exists). Turning the gate off during recovery (rejected: a documented break-glass exception with an owner and expiry is the right tool for real emergencies).
- **Revisit:** Add a scheduled weekly rebuild and Dependabot/Renovate for base image digests. Write the break-glass procedure into the runbooks.

## 018: Nightly restore-verify into a throwaway SQL instance

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** `CHECKSUM` and `RESTORE VERIFYONLY` prove a backup file is readable, not that it restores into a working database with correct data. A backup job can "succeed" while producing something useless.
- **Decision:** A CronJob (`sql-restore-verify`, 03:00 UTC) runs a throwaway SQL Server as a native sidecar (`initContainer` with `restartPolicy: Always`, `emptyDir` storage). It reads the latest chain (newest full backup plus all later log backups) from production's `msdb`, restores it from Blob storage, then runs `DBCC CHECKDB` and the same business invariants as `/verify` (allocated stock equals open demand, every invoiced order has an invoice, data isn't empty). It logs the restore duration. `backoffLimit: 0`, so a failure is never retried into a pass.
- **Consequences:** Every night produces either proof that the backups restore, together with a database-layer RTO measurement, or a failed Job to alert on. Production SQL is never touched. Proven both ways: a clean run passed, and a deliberately broken invariant (backed up, then restored) failed the Job. The throwaway instance needs about 2.5 GiB of memory, which is significant on a 2-node cluster.
- **Limitations:** The chain is read from production's `msdb`. If production SQL is lost, the chain has to be found by listing the backup container instead (drill runbook). Only the database is verified; the documents share is covered by the volume-level backup.
- **Alternatives considered:** Restore into a second database on the production instance (competes for memory and I/O, and risks the production instance). Rely on `VERIFYONLY` only (doesn't prove a working restore). Manual restore tests (they stop happening).
- **Revisit:** Read the chain from the container listing so the job works without production. Compare the restored counts against a `verify` snapshot taken at backup time.

## 019: Tenant data in a dedicated resource group, not the AKS node RG

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** The SQL disk and the documents share were created in `rg-minierp-dev-nodes`, which AKS owns and deletes with the cluster. `reclaimPolicy: Retain` didn't help when the cluster was replaced: tenant-a's data was lost (see [breakage-log Issue 11](breakage-log.md#issue-11-tenant-a-lost-when-the-cluster-was-replaced-retain-didnt-protect-it)). Azure Backup for AKS also keeps snapshots next to the data (disk snapshots in a chosen RG, Azure Files snapshots inside the storage account), so snapshots in the node RG would be lost in the same incident.
- **Decision:** A Terraform-managed `rg-minierp-dev-data` (no random suffix, so its name is stable and safe to commit). New StorageClasses `disk-premium-retain-data` and `files-retain-data` set `resourceGroup: rg-minierp-dev-data`; the Files driver creates and reuses a storage account there. The cluster's control-plane identity has Contributor on the data RG (needed for disks; covers Storage Account Contributor for Files). Tenant-a was moved by uninstalling, deleting the namespace, cleaning up the retained volumes by hand, reinstalling and reseeding.
- **Consequences:** Disks, shares and their snapshots survive cluster deletion or replacement. The cluster identity has broad rights on one RG. StorageClass parameters are immutable, so moving storage always means new volumes plus a data migration (here a reseed; for a real customer a restore or copy). `Retain` leaves released volumes behind, which must be cleaned up by hand.
- **Alternatives considered:** Pre-create the storage account in Terraform and reference it in the StorageClass (more control, but the suffixed name would go stale in committed YAML). Keep data in the node RG and rely only on `BACKUP TO URL` (covers the database but not the documents share).
- **Revisit:** Move the data RG, Key Vault, ACR and backup storage into a separate Terraform stack, so a routine `terraform destroy` of compute can't touch them. Narrow the Contributor grant to specific roles once the exact set the CSI drivers need is confirmed.

## 020: Layer 2: Azure Backup for AKS (namespace objects + disk snapshots)

- **Date:** 2026-12-09
- **Status:** Accepted. Scope changed from `tenant-a` only to an exclude list by decision 023.
- **Context:** `BACKUP TO URL` (decision 014) covers only the database. Rebuilding a tenant also needs its Kubernetes objects (Deployments, Services, CronJobs, SecretProviderClass, PVC definitions) and its volumes, restorable together into the same or a new namespace or cluster.
- **Decision:** Azure Backup for AKS, all in Terraform: a backup vault (system-assigned identity), the backup extension installed in the cluster, a trusted access role binding (`backup-operator`) so the vault reaches the API with no kubeconfig, a daily 02:00 UTC policy keeping Operational-tier snapshots for 7 days, and one backup instance covering namespace `tenant-a` with volume snapshots and cluster-scoped resources. Snapshots are written to `rg-minierp-dev-data` (decision 019). The extension has a **dedicated storage account** with Storage Account Contributor scoped to it, because it authenticates with the account key (see [breakage-log Issue 13](breakage-log.md#issue-13-aks-backup-instance-in-protectionerror-extension-cant-list-storage-keys)).
- **Consequences:** The first backup (about 20 minutes) produced a restore point with a CSI snapshot of `data-sql-0`. The snapshot is **crash-consistent**, so Layer 1 stays the authoritative copy of the database; Layer 2 restores everything around it. The Azure Files documents volume was **skipped** (see decision 021). Limits: one backup instance per cluster per vault, so tenants share a policy; no Vault-tier copy, so no protection against snapshot deletion and no cross-region restore. A protected-instance fee applies per namespace.
- **Alternatives considered:** Velero installed and managed by hand (more control, but I'd own upgrades, credentials and storage wiring). Granting the extension key access to the SQL backups account (rejected: key access includes deleting the SQL backups, which decision 015 deliberately prevents).
- **Revisit:** Add a Vault-tier retention rule for the disk (protection against snapshot deletion, cross-region restore) once costs are measured. Add a `time_sleep` between role assignments and the backup instance so one apply is enough. One backup instance per tenant if per-tenant policies are needed.

## 021: Documents shares protected by a Recovery Services vault, not AKS Backup

- **Date:** 2026-12-09
- **Status:** Accepted
- **Context:** AKS Backup skipped the Azure Files documents volume. Microsoft supports Azure Files volumes in AKS Backup on the Operational tier only (max 30 days), and documents enabling it through the Azure portal only, which would drift from the Terraform-managed backup instance. Until this decision, invoice files had no backup at all.
- **Decision:** A Recovery Services vault and a file share policy (daily 02:30 UTC, kept 14 days) in Terraform. Each tenant's share is enrolled by a script that reads the storage account and share names from the PV's `volumeHandle` (`resourceGroup#account#share#...`), because the CSI driver chose those names. That script will become a step in tenant onboarding. Soft delete on the vault is mandatory (Azure "secure by default") and stays on.
- **Consequences:** Single-file restore works and is proven: an invoice file was deleted, `verify` reported it missing, the file was restored from a recovery point to its original location, and `verify` matched the baseline again (stored SHA-256 identical). Share snapshots live in the documents storage account in the data RG, so they survive cluster deletion. Costs: a second backup system to run and monitor. Mandatory soft delete means a vault whose items were deleted can't be removed for 14 days, so routine `terraform destroy` must leave the vault alone (teardown runbook: `terraform state rm` the vault and policy, or keep the vault in a long-lived stack).
- **Alternatives considered:** Enable Azure Files in AKS Backup through the portal (one system, but configured outside Terraform and limited to 30 days). A statically provisioned share created by Terraform and protected there (fully in code, but needs a documents migration, and the kubelet identity would need the account key, which any pod can reach through the node's metadata endpoint).
- **Open issue (resolved by decision 024):** the CSI driver reuses one storage account for every share created from the same StorageClass, so another tenant's documents would land in tenant-a's storage account. Per-tenant isolation needs a storage account per tenant.
- **Revisit:** Tenant onboarding: per-tenant storage account and automatic share enrolment. Move both backup vaults into the long-lived Terraform stack.

## 022: Monitoring: Container Insights + log search alerts, not managed Prometheus/Grafana; alert on outcomes where possible

- **Date:** 2026-12-14
- **Status:** Accepted
- **Context:** The plan's alerts:
  - a backup job failed, or no backup for more than 25 hours
  - a PVC more than 80% full
  - a pod crash-looping
  - SQL not ready for more than 5 minutes

  The plan also lists a per-tenant dashboard and suggests managed Prometheus + Managed Grafana. Constraints: a £30–50 monthly budget, two D2s_v5 nodes already at 85–90% of requested CPU/memory, a cluster that is stopped most of the time, and a Log Analytics workspace (1 GB/day cap) already in Terraform. Container Insights had been enabled since day 1 but was collecting nothing ([breakage-log Issue 18](breakage-log.md#issue-18-container-insights-enabled-for-days-collected-nothing)).
- **Decision:**
  1. **Container Insights → Log Analytics** as the only telemetry pipeline, with a data collection rule in Terraform: 1-minute interval, tenant namespaces only, streams for pod/PV inventory, events, InsightsMetrics (PVC usage), Perf and ContainerLogV2.
  2. **Five log search alert rules** from one `for_each` map, each KQL query returning one row per problem with a `Tenant` column used as the alert dimension, so tenant-b gets per-tenant alerts without new rules: `backup-job-failed`, `full-backup-stale`, `pvc-over-80`, `pod-crash-looping`, `sql-not-ready` (5 bad minutes of the last 10, from pod status and readiness-probe events). One email action group; the address comes from `TF_VAR_alert_email` and is never committed.
  3. **Backup staleness is measured from the outcome, not the Job.** Blob write logs from the backup storage account (diagnostic setting → StorageBlobLogs) show when a `full/` backup file was last committed to each tenant's container (`PutBlockList`), compared against the list of tenants that should exist. Kubernetes data was tried first and was wrong: a successful full backup existed, but its Job pod had been cleaned up, so the backup looked missing.
  4. **A per-tenant dashboard as an Azure Monitor workbook in Terraform** (`infra/dashboard.tf`): a Tenant dropdown filled from the namespaces, a time range picker, and seven panels (health now, backup files landed, SQL availability, disk usage, CPU, memory, warning events). The health panel uses the alert thresholds, so the dashboard and the alerts agree.
  5. **Azure Backup's built-in alerts routed to the same action group** with an alert processing rule scoped to both vaults. These alerts are created by Azure with no action group, so without the rule a failed vault backup notified nobody.
  6. **Defer** managed Prometheus, Managed Grafana and the SQL exporter sidecar.
- **Consequences:**
  - Every alert was triggered on purpose and fired (`evidence/aks/monitoring/alert-tests.md`). Measured detection delays: about 2–5 minutes for most, about 8 minutes for `sql-not-ready`, which can fire after a short outage has already ended; under a second for the vault's own backup alert. Resolution takes 15–45 minutes after recovery.
  - While the cluster is stopped, the nightly AKS backup fails and emails every night. That's accurate, and acceptable noise for a lab.
  - Alerts exposed a false page: after a cluster start the first log backup ran before SQL was up and failed. Backup Jobs now wait up to 10 minutes for the database to be online (alert-tests finding 6), so the alert only fires for a real outage. Confirmed on the next cluster start: the first log backup retried until SQL was online, then completed, and no alert fired.
  - The staleness alert works while the cluster is stopped (no backups really are happening), which Kubernetes-based alerts can't: with the cluster stopped they see no rows and stay silent.
  - Pod-level alerts depend on the agent: if Container Insights stops sending, they go quiet rather than fire.
  - Costs: a small per-rule charge, storage log ingestion, and container logs against the 1 GB/day cap (watch the Usage table).
- **Alternatives considered:** Managed Prometheus + Managed Grafana (richer metrics and dashboards, but a monthly Grafana charge and extra agent pods on full nodes). Container Insights' recommended metric alerts (Prometheus-based, so they need managed Prometheus). Alerting on Job success for staleness (rejected: it depends on Job history being kept, and it's silent while the cluster is stopped).
- **Revisit:**
  - A "monitoring is alive" alert (no KubePodInventory rows for 15 minutes). Left out deliberately for now: with a cluster that's stopped most of the time it would fire on every stop. In production, where the cluster always runs, it's essential, because without data every other pod-level alert is silent.
  - Faster SQL detection (shorter window, or alert on API readiness).
  - Managed Prometheus/Grafana when there's a node pool with headroom or a customer asks for dashboards.

## 023: AKS Backup covers every namespace except the platform ones (exclude list), so onboarding never edits the backup instance

- **Date:** 2026-12-14
- **Status:** Accepted
- **Context:** The AKS backup instance (decision 020) listed `included_namespaces = ["tenant-a"]`, so onboarding tenant-b would have meant editing it. In the azurerm provider (4.81.0) every field of `backup_datasource_parameters` is ForceNew, and the resource has no update function: any edit destroys and recreates the instance. The vault has soft delete off (lab setting), so destroying the instance also deletes its recovery points. With a tenant list in the instance, every onboarding would have wiped the Layer 2 history of every existing tenant.
- **Decision:** Change the scope once, before tenant-b:
  - `included_namespaces = []` and `excluded_namespaces` = the platform namespaces (`kube-system`, `kube-public`, `kube-node-lease`, `default`, `dataprotection-microsoft`). Every other namespace is backed up, so a new tenant is covered as soon as its namespace exists, and onboarding never touches the vault.
  - Before replacing the instance, take a fresh Layer 1 full backup, so the database has a recent restore point while Layer 2 is empty.
  - Verify the new instance with a backup run on demand: the job completes, a recovery point exists, and a disk snapshot of tenant-a's SQL volume was taken.
- **Consequences:**
  - One-time loss of the 8 Layer 2 recovery points (2026-12-09 to 2026-12-14). The gap was covered by a Layer 1 full backup at 12:13 UTC, with log backups every 15 minutes after it. The new instance's first recovery point was at 14:42 UTC, with a snapshot of `data-sql-0`'s disk ([evidence](../evidence/aks/aks-backup/instance-replacement.md)).
  - Any namespace that isn't on the exclude list is backed up and charged as a protected namespace, including test namespaces and future platform add-ons (ingress controller, cert-manager). Adding one to the exclude list is itself ForceNew, so it costs the recovery points again.
  - All tenants still share one policy (daily, 7 days). One backup instance per cluster per vault is an Azure limit, so per-tenant policies would need a vault per tenant.
- **Alternatives considered:**
  - Keep a tenant list and add each tenant to it (rejected: every onboarding deletes every tenant's Layer 2 history).
  - Label selectors (`label_selectors`), so the instance never names a tenant (rejected for now: they select resources, not namespaces, and any object without the label, such as a hook-created Job or a PVC from a volume claim template, would silently be left out of the backup).
  - A vault per tenant (per-tenant policies and isolation, but another vault, role set and trusted access binding per tenant, and more onboarding steps).
- **Revisit:**
  - Add `lifecycle { prevent_destroy = true }` to the backup instance, so a plan that would replace it fails instead of deleting recovery points.
  - Production: soft delete on the vault, so a replaced instance's recovery points stay recoverable for the soft-delete period.
  - Decide the platform add-on namespaces before installing any, so the exclude list changes at most once more.

## 024: Per-tenant documents storage account and share in Terraform, used through a per-tenant StorageClass

- **Date:** 2026-12-14
- **Status:** Accepted
- **Context:** Decision 021's open issue: with one shared StorageClass (`files-retain-data`), the Azure Files CSI driver creates one storage account and reuses it for every share from that class. tenant-b's documents would have landed in tenant-a's account, and one account key would have opened both tenants' files. The share was also enrolled in the Recovery Services vault by a script, because only the driver knew its name. A StorageClass can name an existing account (`storageAccount`) and share (`shareName`), but the account name can't be templated per namespace, so isolation needs one StorageClass per tenant.
- **Decision:**
  - **Terraform** (`infra/documents.tf`, `for_each` over `var.tenants`): per tenant, a storage account `stdoc<id><suffix>` in `rg-minierp-dev-data` (Standard ZRS, TLS 1.2, no public blob access, 14-day share soft delete), a share `documents` (10 GiB), and the account's registration and the share's protection in the Recovery Services vault with the daily policy. Output `tenant_documents` gives the chart the account and resource group.
  - **Chart:** when `documents.storageAccount` is set, it renders StorageClass `files-<tenant>` (`storageAccount`, `resourceGroup`, `shareName: documents`, Retain, `resource-policy: keep`), and the `documents` PVC uses it. With the value empty, the chart renders exactly as before.
  - **Dynamic provisioning is kept**, even though the share already exists: the CSI controller reads the account key with the cluster identity (Contributor on the data RG) and stores it as a Secret in the PVC's namespace. The kubelet identity never needs the key (decision 021's reason for rejecting static provisioning).
  - Tenant names are limited to `tenant-` + 1 to 10 lowercase letters/digits, so the account name fits in 24 characters.
  - **tenant-a migrated** to the new pattern, so every tenant follows it. The PVC's `storageClassName` can't be changed, so the migration was: baseline, API scaled to 0, server-side copy of the old share to the new one, delete the PVC (its Retain PV keeps the old share), `helm upgrade` with the new values, verify against the baseline.
- **Consequences:**
  - The cutover cost tenant-a under 14 minutes of downtime. `verify` fingerprints before and after are identical. The driver accepted the existing share (PV volume handle `rg-minierp-dev-data#stdoca25rw2#documents#…`), and `terraform plan` showed no drift on the share afterwards. Evidence: [documents-cutover.md](../evidence/aks/tenant-a/documents-cutover.md).
  - Each tenant's mount key exists only as a Secret in its own namespace, and unlocks only its own account. Keeping other tenants from reading that Secret is left to RBAC and NetworkPolicy work.
  - Documents vault protection moves from a script into Terraform, so onboarding has one step fewer. Protection puts a `CanNotDelete` lock on each tenant's account: teardown must stop protection and remove the lock first, and destroying the protected-share resource disables protection.
  - A tenant release now creates a cluster-scoped object (its StorageClass). That's acceptable while one operator deploys every tenant.
  - One storage account per tenant: a little more management overhead, and Azure's per-subscription limit on storage accounts caps tenants per subscription (far above this project's needs).
  - Until it is cleaned up, the old share (`fb1173ac079dc4825a9a6cf/pvc-fc247fbc…`) is kept with its Released PV, vault protection and the old key Secret in `tenant-a`. It goes after the new share has a recovery point and a restore from it has been tested.
- **Alternatives considered:**
  - Let the driver create per-tenant accounts by giving each tenant's StorageClass different tags (`matchTags`). One step simpler, but the account name is random and unknown to Terraform, so vault enrolment would stay a script.
  - Static provisioning (Terraform creates a PV pointing at the share): fully in code, but the mount key would have to be fetched by the kubelet identity or copied into a Secret by hand.
  - The StorageClass created by Terraform's Kubernetes provider or by the onboarding script instead of the chart: cleaner ownership of cluster-scoped objects, but it adds a provider (or script step) for one object per tenant.
  - Keep tenant-a on the driver-created account, and use the new pattern for new tenants only: no downtime, but two patterns to run and document.
- **Revisit:**
  - Mount with a managed identity instead of the account key (the driver supports SMB OAuth mounts), then turn off shared key access on each account.
  - A private endpoint per account, with public network access disabled.
  - Move StorageClass creation into the onboarding script if tenant deploys ever become self-service.

## 025: Per-tenant NetworkPolicies in the chart: default deny, SQL reachable only in-namespace, public HTTPS only for the SQL pods

- **Date:** 2026-12-14
- **Status:** Accepted
- **Context:** With two tenants on the same nodes, any pod could reach any other pod: a tenant-a pod could open `sql.tenant-b:1433` and try the `sa` login, and every pod could reach the instance metadata endpoint (`169.254.169.254`), which hands out tokens for the node's managed identity. The cluster's network policy engine is Cilium, which enforces standard Kubernetes NetworkPolicy. Mapping the chart's traffic showed fewer paths than expected:
  - the app components (`api`, `migrate`, `period-end`, `sql-backup`, `sql-restore-verify`) only need their own tenant's SQL on 1433, plus DNS
  - Azure Storage is reached by **SQL Server itself** (`BACKUP TO URL` in `sql-0`, `RESTORE FROM URL` in the restore-verify pod's scratch SQL), not by the backup Job pods, which only run `sqlcmd`
  - nothing in the cluster calls the API (it's reached with `kubectl port-forward`)
  - the documents SMB mount, the Key Vault secret mount and AKS Backup snapshots are done by node-level drivers, not from inside the pods
- **Decision:** Five NetworkPolicies per tenant namespace, rendered by the chart (`templates/networkpolicies.yaml`, on by default with `networkPolicy.enabled`):
  1. `default-deny`: every pod, ingress and egress.
  2. `allow-dns`: egress to CoreDNS in `kube-system` on port 53.
  3. `sql-ingress`: SQL accepts 1433 only from the five app components in its own namespace.
  4. `sql-clients-egress`: those components may connect only to their own SQL on 1433.
  5. `storage-egress`: `sql` and `sql-restore-verify` may reach port 443 on any address except the private ranges and `169.254.0.0/16` (`networkPolicy.publicEgressExcept`).

  No policy names another namespace. The SQL rule is enforced at both ends (ingress on SQL, egress on its clients), so one tenant's policies being wrong or missing doesn't open another tenant's database. Rolled out to tenant-b first, then tenant-a, with functional checks after each (probes, `verify` against the baseline, a log backup, a restore-verify).
- **Consequences:**
  - The isolation proof passed at all three layers: 13 network tests, including controls and tests from a namespace with no policies; Key Vault access per identity in both directions; and RBAC ([evidence](../evidence/aks/isolation/isolation-proof.md)).
  - kubelet probes and `kubectl port-forward` still work under default deny, with no rules for them: probes come from the node, which Cilium allows, and port-forward enters through the pod's loopback interface.
  - Tenant pods can no longer reach the metadata endpoint, which closes a route from a compromised pod to the node's identity. Workload identity doesn't need it (federated tokens are exchanged with Entra ID instead).
  - The API has no outbound internet at all.
  - **The storage rule is broad:** any public IP on 443, because NetworkPolicy matches IP addresses and Azure Storage's are public and shared. A compromised SQL pod could still send data to any HTTPS endpoint.
  - Every new traffic need is now a chart change: for example, an ingress controller in front of the API needs an ingress rule, and a new component needs adding to the SQL clients list. A missing rule shows up as a timeout, not a clear error. `cilium-dbg monitor --type drop` shows what was dropped.
- **Alternatives considered:**
  - CiliumNetworkPolicy with FQDN rules (`*.blob.core.windows.net`): the precise fix for the broad storage rule, but on AKS it needs Advanced Container Networking Services, a paid add-on.
  - Private endpoints for the storage accounts, plus egress only to the private endpoint subnet: precise and free of FQDN matching, but adds a private DNS zone and endpoints per account.
  - Policies applied by the platform (onboarding script or a policy engine) instead of the chart: stronger, because a tenant's release couldn't remove its own policies, but with one operator deploying every tenant the chart is enough for now.
  - Namespace-level isolation only (one rule allowing all traffic within the namespace): simpler, but would let the API reach the internet and every pod reach storage.
- **Revisit:**
  - Private endpoints for the backup and documents storage accounts, then narrow `storage-egress` to the private endpoint subnet.
  - Move the default-deny policy to the platform layer (applied at onboarding, or enforced by Azure Policy / Gatekeeper), so it can't be disabled by a chart value.
  - An ingress rule for the API when an ingress controller is added.

## 026: Tenant onboarding as one re-runnable script with two safety stops

- **Date:** 2026-12-15
- **Status:** Accepted
- **Context:** tenant-b was onboarded by hand in about ten steps across Terraform, Key Vault, Azure Storage, Helm and kubectl. Several facts were learned only by doing it:
  - a secret's role assignment can be created before the secret exists
  - the backup SAS needs the tenant's blob container, which Terraform creates
  - the first `migrate` attempt can time out on a brand-new SQL instance (the Job's retries cover it)
  - memory on the tenants pool, not anything in Terraform or the chart, decides whether a tenant fits

  By hand, a forgotten step fails late and quietly, for example a missing `documents.storageAccount` value puts a tenant's files on the shared class.
- **Decision:** `scripts/onboard-tenant.ps1 -Tenant <name>` runs the whole onboarding in order:
  1. Refuse to run unless signed in to the Azure CLI as a user and with no `AZURE_CONFIG_DIR` override, because `az`, `kubectl` (through kubelogin) and Terraform's state backend all use that login.
  2. Capacity check: free memory per tenants node (allocatable minus running pods' requests) must fit SQL's request on one node and the whole tenant in total. Skipped if the tenant already runs SQL.
  3. Add the tenant to `infra/tenants.auto.tfvars.json`. The list moved from HCL to JSON so the script edits it with `ConvertFrom-Json`/`ConvertTo-Json`, not text matching.
  4. Create the SQL password in Key Vault if missing.
  5. `terraform plan`, then **refuse to apply** if any resource would be deleted or replaced (read from `terraform show -json`), then apply.
  6. Create the stored access policy and backup SAS if missing; the SAS goes to Key Vault through a temporary file.
  7. Write `tenants/values-<tenant>.yaml` if missing.
  8. `helm upgrade --install` with every infrastructure value read from `terraform output -json`; image tag from the reference tenant unless given. No `--wait` (decision 012): `kubectl rollout status` afterwards.
  9. Check that the documents volume is on the tenant's own account and that its 5 NetworkPolicies exist.
  10. Take a first full backup and wait for it.

  Every step checks state first, so a failed run is fixed by fixing the cause and running it again. The script works in Windows PowerShell 5.1 and PowerShell 7 and checks every native command's exit code.
- **Consequences:**
  - Proven without a third node: a re-run on tenant-b changed nothing (no Terraform changes, no pod restarts, same StatefulSet revision); a run for tenant-c stopped at the capacity check with nothing changed ([evidence](../evidence/aks/onboarding/onboard-tenant-runs.md)).
  - Both stops happen before damage: the capacity check before any file or Azure change, the plan gate before any apply. Onboarding should only ever add resources, so a destructive plan always means something else is wrong (for example a tenant missing from the list, which would plan to destroy that tenant).
  - The script needs no terminal state: `alert_email` and `budget_email` live in gitignored `*.secret.auto.tfvars` files, because `-input=false` makes a missing variable a hard error instead of a prompt.
  - Terraform output values (which include the subscription and tenant IDs) are not printed, so a run's output can go into evidence as it is.
  - Left out on purpose: loading data and the baseline (the tenant's job, not the platform's), the first documents share backup (the share is empty until the app writes), and rolling back a half-finished run (re-running is the recovery path).
  - The capacity check is approximate: it counts running pods' container requests, not init containers or Pending pods.
- **Alternatives considered:**
  - A CI pipeline (GitHub Actions) for onboarding: auditable and repeatable, but needs the pipeline identity to have Key Vault write, Terraform state access and cluster admin, a much larger standing grant than an operator signing in when needed.
  - Terraform for the secrets too (`random_password` + `azurerm_key_vault_secret`): one tool, but the password and SAS would sit in Terraform state in plain text (decisions 008, 015).
  - Offboarding in the same script: left for later, because removing a tenant has to deal with the Retain PVs, the vault's soft delete and the backup lock, and needs a decision on how long to keep a departed tenant's backups.
- **Revisit:**
  - A matching `scripts/offboard-tenant.ps1`.
  - A third tenants node, or a bigger VM size, before the next tenant; the capacity check will say when.
  - Make the API's zone spread a hard rule (`DoNotSchedule`), or rebalance after a cluster start, so capacity and availability don't depend on where pods landed.

## 027: Upgrades: a pre-upgrade COPY_ONLY backup before migrations; every release's migrations are expand-only

- **Date:** 2026-12-15
- **Status:** Accepted
- **Context:** an upgrade changes two things with very different rollback costs:
  - **The image** is in the Deployment. `helm rollback` restores it in seconds.
  - **The schema** changes in the `migrate` hook, before the rollout, while the previous release is still serving. Nothing in Helm undoes it: `helm rollback` runs no hooks.

  Three rehearsals on tenant-b ([runbook](runbooks/rollback.md), [evidence](../evidence/aks/rollback/)) measured what that means:
  - A crash-looping image was harmless: 0 failed requests out of 184, and a 31 s `helm rollback`.
  - A release whose second migration failed after the first (an in-place column rename) had committed broke the running v2 straight away. v2 returned 500s **while staying Ready**, because readiness only checks that its own last migration is present. Recovery needed a restore: 6 min 3 s of errors.
  - The same rename done as expand/contract went v3 → v2 → v3 with 0 application errors and no restore.

  Before this decision, the newest restorable point at upgrade time was up to 15 minutes old. It was also a chain to replay: last night's full backup plus up to 96 log backups.
- **Decision:**
  1. **A pre-upgrade backup hook** (`templates/pre-upgrade-backup.yaml`).
     - A `pre-upgrade` Job at weight -10 runs before `migrate` at weight 0. It takes a **COPY_ONLY** full backup to `pre-upgrade/MiniErp_r<release revision>_<UTC>.bak`, then `RESTORE VERIFYONLY`.
     - If the backup fails, the upgrade stops before any schema change.
     - The Job reuses the backup CronJob's pod spec and its `sql-backup` component label, so the existing NetworkPolicies already allow it.
     - Its scripts come from a **hook ConfigMap** (weight -20) rendered from the same `files/backup/*`. Helm runs pre-upgrade hooks before it updates the release's normal resources, so the release's own `sql-backup-scripts` ConfigMap would still hold the previous version's scripts.
     - Not on install: there's no database yet.
  2. **COPY_ONLY, and restore-verify ignores it.**
     - A copy-only full doesn't reset the differential base and doesn't affect the routine chain.
     - `latest-chain.sql` filters `is_copy_only = 0`, so restore-verify keeps proving the nightly full and 15-minute logs, not the last upgrade's backup.
  3. **Every release's migrations are expand-only.**
     - The release currently running must work on the new schema. That means nullable columns, new tables, and indexes and constraints that existing production data already satisfies.
     - Renames, drops, type changes and tightening constraints go through **expand/contract**:
       - The **expand** release adds the new structure, backfills it idempotently, writes both old and new, and reads new with old as a fallback.
       - Once no tenant will roll back past it, a **contract** release backfills again (rows written by an older release during a rollback have only the old value), then drops the old structure.
     - The API follows the same pattern, accepting and returning both field names until the contract release.
  4. **Recovery follows the decision tree in [`runbooks/rollback.md`](runbooks/rollback.md).**
     - If the previous release runs on the current schema: `helm rollback`.
     - Otherwise, fix forward, or restore the pre-upgrade backup and roll back, accepting the loss of every write since that backup.
     - Every upgrade is followed by `kubectl rollout status`, because without `--wait` (decision 012) Helm reported a crash-looping release as `Upgrade complete`.
- **Consequences:**
  - Every upgrade has a single-file restore point taken seconds before its migrations, named by the revision it belongs to. It costs about 6 s per upgrade at this database size. In rehearsal 2, the restore from it took 0.13 s.
  - Because of the expand-only rule, `helm rollback` is the normal recovery for any release. A restore is only needed when the rule was broken or a migration failed halfway.
  - Renames and removals take two releases and a waiting period, with duplicated data in between. The contract release moves the rollback boundary: after it, only the expand release, or newer, can run.
  - Restoring the pre-upgrade backup loses every write between the backup and the scale-down, **including writes that kept working during the incident**, such as stock changes and invoices. The runbook makes that an explicit choice against fixing forward.
  - After a restore, a normal (not copy-only) full backup must be taken. Log backups from during the incident don't continue from the restored database, and restore-verify needs a valid base.
  - Pre-upgrade backups accumulate in `pre-upgrade/` with no clean-up of their own yet.
  - Gaps found in the rehearsals, recorded in the runbook:
    - Deleting a failed hook Job doesn't fail the upgrade: Helm waits for the full `--timeout`, and the revision stays `pending-upgrade` until then. `helm rollback` works anyway.
    - Deleting the Job also deletes the only copy of the migration error, so the logs must be saved first.
    - `backoffLimit: 6`, meant for SQL still starting, retries deterministic schema errors for about 10 minutes.
- **Alternatives considered:**
  - **Rely on the nightly full backup and the log chain:** no extra step, but the restore point is up to 15 minutes stale, and a point-in-time restore means replaying many files under pressure, which drill 7 showed is error-prone.
  - **A normal (not copy-only) full backup in the hook:** it would become the differential base and restore-verify's base after every upgrade, mixing upgrade backups into the routine chain.
  - **Take the backup inside the migrate Job:** one fewer Job, but the app image would need backup tooling and SAS access, and a failed backup would look like a failed migration.
  - **`Down` migrations for rollback** (`dotnet ef database update <previous>`): they undo schema, not data. A `Down` for a dropped column can't bring its values back. They also don't exist for hand-written SQL steps, and they're run less often than the code they protect.
  - **All migrations in one transaction:** a failure would leave nothing half-applied, but some DDL can't run in a user transaction. It also only fixes the failed-migration case, not a migration that succeeds and breaks the previous release (rehearsal 3).
  - **Blue/green databases per release:** a clean switch-back, but double the storage and a data-sync problem, which is too heavy for one SQL instance per tenant.
- **Revisit:**
  - A retention rule for `pre-upgrade/`, for example a lifecycle policy deleting blobs older than 30 days, as long as that's longer than the rollback window.
  - A shorter migrate `backoffLimit`, or a separate one for upgrades, so deterministic failures surface in seconds.
  - A CI check that flags non-additive operations (`RenameColumn`, `DropColumn`, `AlterColumn`, new unique indexes) in new migrations for review.
  - The contract release for `CustomerPoNumber`, once tenant-a has run v3 too.

## 028: Per-tenant ResourceQuota and LimitRange in the chart, sized for the worst case; every chart pod declares its own resources

- **Date:** 2026-12-15
- **Status:** Accepted
- **Context:** all tenants share the `tenants` node pool (two D2s_v5 nodes). Nothing limited what one namespace could reserve. A values-file mistake, a scaled-up API or a debug pod could take the pool, and the other tenant's SQL (3Gi request, zonal disk) would then have nowhere to reschedule after a node restart. The onboarding capacity check (decision 026) only checks the pool before a tenant is added; it says nothing about what a tenant does afterwards.

  Five of the chart's pods declared no resources: the full and log backup CronJobs, `migrate`, `period-end`, and the pre-upgrade backup hook.
- **Decision:**
  1. The chart renders a **ResourceQuota** `tenant-quota` and a **LimitRange** `tenant-defaults` into each tenant namespace (`templates/resource-limits.yaml`, `quota.enabled`, values under `quota:`).
  2. **The quota is sized for the worst case of everything the chart runs at once, plus headroom.** That worst case is SQL, the API with its rollout surge pod, restore-verify's scratch SQL, `migrate`, `period-end` and every backup Job: about 7Gi of requests and 9Gi of limits. The quota is:
     - requests: 2 CPU, 8Gi memory
     - limits: 10Gi memory
     - 20 running pods
     - 4 PVCs, 64Gi of storage
     - **0 LoadBalancer and 0 NodePort Services**, so no values file can give a tenant a public IP.
     - **No `limits.cpu`:** the chart sets no CPU limits on purpose, and a CPU-limit quota would force every pod to declare one.
  3. **The LimitRange is the safety net, not the plan.**
     - It gives a container that declares nothing a 64Mi/50m request and a 256Mi limit.
     - It refuses any container over 3Gi, which is SQL's size.
     - **Every pod the chart creates declares its own resources.** The app-image Jobs use `api.resources`; the sqlcmd-only Jobs use the new `backup.resources`.
- **Consequences:**
  - **Tested on both tenants** ([evidence](../evidence/aks/quota/quota-tests.md)):
    - Scaling the API to 30 replicas stopped at 14 pods, with `exceeded quota: tenant-quota`.
    - A bare pod got the defaults.
    - A 4Gi container was refused.
    - Hooks and scheduled log backups ran with their declared resources under the quota.
  - **A memory quota refuses pods that declare no memory request.** Without explicit resources, the backup Jobs would have been created and their pods refused, so backups would have stopped silently until the backup alert fired. The next upgrade would also have failed at its first hook. Explicit resources make the quota safe to apply. The LimitRange covers what the chart doesn't control, such as debug pods or a future template that forgets resources.
  - **Hooks see a new LimitRange or quota one upgrade late,** because pre-upgrade hooks run before Helm applies the release's normal resources. Any change that hooks depend on needs a second upgrade to be tested. (Decision 027's hook ConfigMap exists for the same reason.)
  - **For the API, the limits budget runs out before the requests budget.** Its limit is twice its request, and the limits budget is only 1.25× the requests budget. A scale-up of the API stops on `limits.memory`.
  - The quota caps what a tenant can **reserve**, not where its pods land or how much CPU it uses. Node placement is still the scheduler's job. The tenants pool must still be sized for the sum of all tenants' quotas, which it isn't: two tenants × 8Gi is more than the pool's allocatable memory. That's acceptable while real use is about 3.5Gi per tenant.
  - Changing a tenant's ceiling is a values change (`quota.hard`) in `tenants/values-<tenant>.yaml`. Onboarding gets the quota automatically, because it's part of the chart.
  - The nightly restore-verify, the largest pod at 2624Mi, hasn't run under the quota yet. The sizing allows for it; the next run confirms it.
- **Alternatives considered:**
  - **Quota and LimitRange in Terraform or the onboarding script:** kept apart from the workloads they have to fit. A chart change that adds a pod could exceed a quota defined somewhere else, and nobody would see it in review. In the chart, the sizing and the pods change in the same pull request.
  - **A LimitRange only:** every container is bounded, but a tenant can still run any number of them.
  - **Quota sized for steady state (about 4Gi):** tight, but restore-verify, an upgrade's surge pod and the hooks would be refused. The first nightly restore-verify would fail.
  - **CPU limits plus a `limits.cpu` quota:** hard CPU isolation, but CPU throttling slows SQL and the API under bursts even when the node has spare CPU. The chart's choice is requests only, so spare CPU can be used.
  - **Azure Policy or Gatekeeper requiring resources on every pod:** stronger, because it's cluster-wide and also covers non-chart workloads. It's another component to run; the LimitRange gives the same guarantee within tenant namespaces.
- **Revisit:**
  - Check the first restore-verify run under the quota.
  - A pool sized for the sum of quotas, or a quota alert (used/hard over 80%) in the monitoring set, once more tenants are added.
  - A "premium" tier with its own node pool (taints and tolerations) and a larger quota, for tenants who need real noisy-neighbour isolation.
