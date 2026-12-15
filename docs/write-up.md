# Running a stateful, single-tenant ERP workload on AKS: what it takes, what broke, and what I'd change

## 1. The problem

Most Kubernetes guidance assumes stateless services: lose a pod, get another, nothing of value was in it. Hosted ERP doesn't look like that. A typical customer installation is a SQL Server database, a folder of generated documents that the application writes to disk, and a nightly batch job, and many hosting providers run one installation per customer. Customers expect their data to be isolated from everyone else's, restorable to a point in time, and untouched by upgrades they didn't ask for.

To find out what running that on Kubernetes really involves, I built a small application in that shape and operated it on Azure Kubernetes Service:
- **The app:** a .NET 10 API for stock, sales orders and invoices, with SQL Server 2022 and invoice files written to `/data/documents`.
- **A batch job:** a nightly period-end export.
- **Tenants:** one isolated copy per tenant.

Then I tried to break it, and wrote down what happened. The constraints that matter:

- **State is local and zonal.** A SQL Server data disk on Azure is tied to one availability zone, so the pod can only run where its disk is.
- **Files are part of the data.** A restore that brings back the database but not the invoice files it points to is not a restore.
- **Isolation has to hold at every layer:** network, cloud identity, the Kubernetes API, and capacity.
- **Upgrades change the schema,** and Helm can roll back the code but never the schema.

Everything here is real and measured: the evidence for every number is in the repository.

## 2. Architecture

Terraform builds one AKS cluster across two availability zones, with Azure CNI overlay and Cilium for NetworkPolicy, and Workload Identity enabled. It has a small system node pool, and a tainted `tenants` pool where only tenant workloads run. Each tenant is a namespace created from the same Helm chart. It contains:
- a SQL Server StatefulSet on a Premium zonal disk
- the API (two replicas, one per zone)
- backup, restore-verify and period-end CronJobs
- a migration hook
- a per-tenant Azure Files account for documents

Shared services are ACR, one Key Vault with per-secret RBAC, Log Analytics, a Backup vault (AKS Backup) and a Recovery Services vault (Azure Files backup). The diagrams are in [architecture.md](architecture.md), and 28 short decision records explain each choice ([decisions.md](decisions.md)).

A few decisions carry most of the design:

- **SQL Server in-cluster rather than Azure SQL Managed Instance** (decision 003). This was deliberate for the project, because running it myself exposes the problems I wanted to learn from: zonal disks, crash recovery, backup chains. **For production I would choose Managed Instance for most ERP hosting.** It brings built-in HA, point-in-time restore, patching, and near-complete SQL Server compatibility (SQL Agent, cross-database queries), which legacy ERPs depend on and Azure SQL Database lacks. In-cluster SQL makes sense when density or licensing per customer matters more than operational effort, or where the platform has to run outside Azure.
- **Tenant data lives in its own resource group, not the AKS-managed node group** (decision 019). That rule came from losing a tenant (section 6).
- **No stored credentials.**
  - CI signs in to Azure with OIDC federation, pinned to the repository's immutable IDs.
  - Each tenant's pods get a managed identity through Workload Identity, with a federated credential that trusts only that namespace's ServiceAccount.
  - Secrets reach pods through the Key Vault CSI driver.
  - The SQL password and backup SAS are generated outside Terraform, so they never sit in state.
- **Deploys are operator-driven Helm upgrades** with the image tag set to the commit SHA that CI built and scanned. GitOps is in section 7.

## 3. Storage and backup

Backups are in two layers, because each fails in ways the other doesn't.

**Layer 1 is application-consistent.**
- CronJobs run `BACKUP TO URL` straight to a per-tenant blob container: a full backup nightly and the transaction log every 15 minutes.
- The SAS they use comes from a stored access policy that allows write and list but not delete. A compromised pod can't erase the backups it writes.
- A nightly **restore-verify** job restores the latest chain into a throwaway SQL instance, runs `DBCC CHECKDB` and the application's own business invariants, and fails loudly if anything is off. It exists because a backup job can "succeed" while producing nothing restorable; the evidence includes a negative test.

**Layer 2 is platform snapshots.** Azure Backup for AKS takes the namespace objects plus disk snapshots, and a Recovery Services vault takes the documents shares. The AKS Backup instance uses an exclude list rather than an include list (decision 023), so a new tenant is protected without anyone editing the backup configuration.

**How each drill was checked.** Every drill started from a saved "verify" report: row counts, invariants, every document's SHA-256, and one fingerprint over the business data. Recovery counted only when a new report **matched** it.

| # | Destroyed | Recovery | RTO | Data lost |
|---|---|---|---|---|
| 1 | SQL and API pods | controllers recreate them | 2m 15s | none |
| 2 | the only node in the SQL disk's zone | add a node pool in that zone | 8m 59s | none |
| 3 | SQL killed (SIGKILL) under write load | SQL crash recovery | ~30s | none: 128 acknowledged writes, 0 missing |
| 4a | SQL PVC (disk retained) | rebind the retained volume | 4m 01s | none |
| 4b | PVC, PV **and** the Azure disk | Layer 1 restore | ~5m 26s | none |
| 4c | the same, using Layer 2 | Layer 2 failed silently; fell back to Layer 1 | 29m 37s | none |
| 5 | the whole tenant namespace | AKS Backup + Recovery Services vault | 24m 07s | database since the last snapshot (Layer 1 could have narrowed it to 15 min); documents: none |
| 6 | nothing: clone a tenant into a UAT copy | AKS Backup with namespace mapping | ~21m 30s | n/a |
| 7 | a bad `UPDATE` without `WHERE` (841 rows) | point-in-time restore of a copy, then repair only the damaged rows | 12m 05s | none |

Drill 2 is the lesson most specific to stateful Kubernetes. With locally redundant storage, a zone outage means the database waits for capacity in that exact zone. Zone-redundant disks (`Premium_ZRS`) would turn it into an ordinary reschedule. That's the first change I'd make for production.

## 4. Isolation

The model is single-tenant workloads on shared infrastructure: every customer gets their own database instance, disks, documents share, identity, secrets and backup container, on a shared cluster and node pool. I tested isolation at each layer separately, so a gap in one layer couldn't be hidden by another ([isolation proof](../evidence/aks/isolation/isolation-proof.md)).

- **Network.** Five NetworkPolicies per namespace. Default deny. DNS only to CoreDNS. SQL reachable only from that namespace's own API, job and backup pods. Outbound HTTPS only for the SQL pods, and only to public addresses, so they can reach blob storage but not the instance metadata service or other private addresses. No policy mentions another namespace. **All 13 connection tests** gave the expected result, including from a real `sql-0` pod, not only from probes. Neither tenant A's API nor its SQL pod can reach tenant B's SQL, API or documents account. Even a pod in a namespace with no policies at all is refused by the target tenant's own ingress rules, so one tenant's protection doesn't depend on a neighbour's policies being correct.
- **Cloud identity.** Signed in as each tenant's workload identity, I tried to read every tenant's secrets. Each identity could read its own and got **403 Forbidden** on the other's. While I was signed in as tenant A's identity, Terraform state was also refused.
- **Kubernetes API.** Tenant ServiceAccounts have no RBAC rights. `kubectl auth can-i` returns `no` for everything I checked.
- **Capacity.** Each namespace has a ResourceQuota sized for the worst case of everything the chart runs at once (SQL, a rollout surge, the restore-verify instance, all Jobs), plus a LimitRange. Scaling one tenant's API to 30 replicas stopped at 14 pods with `exceeded quota`, and the other tenant was unaffected. The trap was the existing backup Jobs, which declared no resources: a memory quota rejects such pods, so backups would have stopped silently. Every pod in the chart now declares its own resources.

New tenants are added with one script (`onboard-tenant.ps1`, decision 026). It refuses to start if the pool lacks capacity, refuses to apply any Terraform plan that deletes or replaces something, and can be re-run safely. Both stops were tested: the re-run changed nothing, and a third tenant was refused for lack of capacity before anything was touched.

## 5. Upgrades and rollback

Every upgrade runs three phases:
1. A Helm pre-upgrade hook takes a **COPY_ONLY** backup, named after the release revision.
2. EF Core migrations run in a second hook.
3. The Deployment rolls out with `maxUnavailable: 0`.

I rehearsed three failures on a live tenant, with a probe hitting the API every two seconds ([rollback runbook](runbooks/rollback.md), [evidence](../evidence/aks/rollback/)).

**1. A crash-looping image.** Users saw nothing: **0 failed requests out of 184**. The new pod never became Ready, so it never got traffic and the old pods were never removed. `helm rollback` took 31 seconds and started no new pods. The surprise was that **Helm reported the broken release as "Upgrade complete"**. I don't use `--wait`, because readiness depends on the migrated schema, so Helm only confirms the manifests were accepted. Checking `rollout status` after every upgrade is now mandatory.

**2. A migration that failed halfway.** The release contained two migrations: a column rename, then a unique index for a new business rule. The index passed on an empty dev database and failed on production data, because a customer had sent the same PO number twice. EF Core runs each migration in its own transaction, so the rename **stayed committed**.
- The old version was still serving, and it immediately started returning 500s, while its readiness check stayed green: it only checks that its own last migration is present.
- `helm rollback` can't undo a schema change. Recovery meant stopping the migration Job, restoring the pre-upgrade backup, taking a fresh full backup to restart the log chain, and rolling back.
- The outage lasted **6 minutes 3 seconds**. The restore itself took 0.13 seconds, and nothing was lost.

Three things surprised me:
- **Deleting the failed hook Job doesn't fail the upgrade.** Helm kept waiting for a Job that no longer existed until its 15-minute timeout.
- **Deleting the Job also deleted the only copy of the error log.**
- **A restore loses more than a probe of reads shows.** In production, writes that didn't touch the renamed column, such as stock changes and invoices, would have succeeded during the incident, and the restore would have erased them.

**3. The fix: expand/contract.** I shipped the same rename again, split into steps that each stay compatible with the release before:
- **Expand** adds the new column and backfills it. The code writes both columns, and reads the new one with the old as a fallback.
- **Contract** drops the old column later.

Then I went v3 → v2 → v3 on the live tenant: **0 application errors, no restore**. Each version read the other's data. One gap showed up: rows written by v2 during the rollback have only the old column, and re-upgrading doesn't re-run the backfill. That's why the contract step must backfill again before it drops anything.

The decision tree that came out of this is short. **If the previous release can run on the current schema, `helm rollback` is the answer.** If it can't, you're choosing between fixing forward and restoring, and a restore always costs every write since the backup. So the rule is that every release's migrations are expand-only (decision 027), which keeps the cheap answer available.

## 6. What broke and how I diagnosed it

The full log has 20 entries ([breakage-log.md](breakage-log.md)). Four that changed the design:

**A tenant lost because `Retain` didn't protect it** (Issue 11)
- **Symptom:** after a resume, kubectl couldn't resolve the API server and Helm said the release didn't exist.
- **Investigation:** the cluster's FQDN had changed. Nodes and namespaces were 44 minutes old, the Key Vault secret was missing, and ACR was empty. The whole resource group had been rebuilt.
- **Cause:** the disks and the file share lived in the AKS-managed node resource group, which is deleted with the cluster. `reclaimPolicy: Retain` only stops *Kubernetes* deleting a volume. No backups existed yet.
- **Fix:** backups before data, and a dedicated data resource group that outlives the cluster (decision 019).

**A restore that reported success and restored nothing** (Issue 15)
- **Symptom:** in drill 4c, the AKS Backup job finished as Completed, but no PVC, PV or disk existed afterwards.
- **Investigation:** the underlying Velero restore said PartiallyFailed. Its results file in the extension's storage account named the error: the VolumeSnapshot for the PVC wasn't found.
- **Cause:** my restore filtered resource types to PVCs and PVs, which excluded the snapshot objects that link a PVC to its data. The vault maps PartiallyFailed to Completed.
- **Fix:** Layer 1 covered it with no data lost. Layer 2 was re-proven with the correct configuration into a scratch namespace. The general rule: a backup tool's status is a claim, not proof. Check what the restore produced before using it. Kept at zero replicas until the restored volume was checked, SQL never started on an empty disk.

**Monitoring that was enabled and collected nothing** (Issue 18)
- **Symptom:** while I was writing alert rules, every Log Analytics table was empty, five days after "enabling" Container Insights.
- **Investigation:** the workspace answered queries, the agents were running without errors, and the daily cap wasn't hit. But no data collection rule existed in the subscription.
- **Cause:** with managed-identity auth, the agent's instructions come from a data collection rule, which the CLI creates and Terraform's `oms_agent` block doesn't.
- **Fix:** the DCR and its association in Terraform, after which every alert was tested by actually triggering it. Green agent pods proved nothing; only recent rows in the destination prove monitoring works.

**The database couldn't come back after a cluster start** (Issue 19)
- **Symptom:** after a routine start, `sql-0` was Pending for about 30 minutes, and log backups failed throughout.
- **Investigation:** the SQL disk is in zone 2, and the one zone-2 node was full of API and add-on pods, which could have run anywhere.
- **Cause:** after a restart, everything reschedules at once, and the scheduler has no reason to favour the pod with the zone constraint. It had happened on two of the last three starts.
- **Fix:** a database PriorityClass, so SQL can evict our own stateless pods (but never cluster add-ons), tested by reproducing the incident on purpose. A follow-up issue appeared later: a hard zone spread for the API could still stack both replicas in one zone during a rollout, because it counted the old ReplicaSet's pods (Issue 20, fixed with `matchLabelKeys`).

The pattern across all four: **a component reporting healthy is not evidence.** A restore job said Completed, monitoring agents were green, Helm said Upgrade complete, and in each case the only reliable check was looking at the result.

## 7. What I'd do differently at production scale

- **Azure SQL Managed Instance for most tenants**, or at least zone-redundant disks, so a zone outage is a reschedule rather than a capacity problem in one zone.
- **GitOps (Flux or Argo CD)** instead of operator-run Helm upgrades: desired state per tenant in git, drift detection, and a review step for every tenant change. Tenant onboarding becomes a pull request.
- **Policy as code** (Azure Policy for AKS, or Gatekeeper): require resources, forbid public Services, enforce image provenance from ACR across the cluster, rather than relying on the chart.
- **Least-privilege SQL logins:** separate `app` and `migrator` logins per tenant, with `sa` used only by onboarding (decision 001 is still open).
- **Ingress with per-tenant hostnames and a WAF**, instead of port-forwarding.
- **Cost per tenant:** quotas already bound what each tenant can reserve; tag-based cost allocation and right-sizing would turn that into a bill.
- **DR to the paired region:** geo-redundant backup storage, and an AKS Backup vault in the other region, tested with a full tenant restore there, not just assumed.
- **Scripted restores everywhere.** Two of my worst drill results (Issues 15 and 17) were manual steps done slightly wrong under time pressure. Every restore path should be a script that refuses to bring a workload online until its checks pass.

## 8. Links

- [README](../README.md): what this is, how to deploy it, cost and teardown
- [Architecture](architecture.md) and [decision log](decisions.md)
- Runbooks: [resume](runbooks/resume.md), [teardown](runbooks/teardown.md), [rollback](runbooks/rollback.md)
- Evidence: [drills](../evidence/aks/tenant-a/drills.md), [alert tests](../evidence/aks/monitoring/alert-tests.md), [isolation](../evidence/aks/isolation/isolation-proof.md), [rollback rehearsals](../evidence/aks/rollback/), [quota tests](../evidence/aks/quota/quota-tests.md), [onboarding](../evidence/aks/onboarding/onboard-tenant-runs.md)
- [Breakage log](breakage-log.md)
