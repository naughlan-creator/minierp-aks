# minierp-aks: a stateful, multi-tenant ERP workload on AKS

A small ERP-shaped application (stock, sales orders, invoices) run the way hosted ERP often is: **one isolated instance per customer**, each with its own SQL Server database, documents share, identity, secrets and backups. It runs on Azure Kubernetes Service, and was then deliberately broken and recovered with every result measured.

**Start here:** the [write-up](docs/write-up.md), with the [architecture](docs/architecture.md) and the [decision log](docs/decisions.md) (28 records).

## What it demonstrates

| Area | What was built | Evidence |
|---|---|---|
| Stateful workloads | SQL Server StatefulSet on zonal Premium disks, documents on Azure Files, tenant data in a resource group that outlives the cluster | [drills](evidence/aks/tenant-a/drills.md) |
| Backup and restore | `BACKUP TO URL` (nightly full, 15-minute logs, delete-proof SAS), nightly restore-verify, Azure Backup for AKS, a Recovery Services vault for the shares | 9 destruction drills with RTO and data loss measured |
| Monitoring | Container Insights with a data collection rule, outcome-based alerts, each one tested by triggering it | [alert tests](evidence/aks/monitoring/alert-tests.md) |
| Isolation | Namespace per tenant, NetworkPolicies (Cilium), Workload Identity per tenant, per-secret Key Vault RBAC, ResourceQuota and LimitRange | [isolation proof](evidence/aks/isolation/isolation-proof.md), [quota tests](evidence/aks/quota/quota-tests.md) |
| Onboarding | One re-runnable script with a capacity check and a "no destructive plan" gate | [runs](evidence/aks/onboarding/onboard-tenant-runs.md) |
| Upgrades and rollback | Pre-upgrade COPY_ONLY backup hook, expand-only migrations, a decision tree | [three rehearsals](evidence/aks/rollback/), [runbook](docs/runbooks/rollback.md) |
| What went wrong | 20 incidents, each as symptom → investigation → cause → fix | [breakage log](docs/breakage-log.md) |

## Repository layout

| Path | Contents |
|---|---|
| `app/` | .NET 10 API (`MiniErp.Api`): modes `web`, `migrate` and `period-end`; EF Core migrations; Dockerfile |
| `infra/` | Terraform (azurerm): network, AKS, ACR, Key Vault, per-tenant identity, storage, backup vaults, monitoring, alerts, budget |
| `platform/` | Cluster-wide objects applied once: StorageClasses, PriorityClasses |
| `charts/minierp/` | Helm chart for one tenant: API, SQL, CronJobs, hooks, NetworkPolicies, quota; backup scripts in `files/backup/` |
| `tenants/` | Per-tenant Helm values |
| `scripts/` | `onboard-tenant.ps1`, `seed.ps1`, `verify.ps1`, rollback rehearsal helpers |
| `.github/workflows/` | CI: build, Trivy scan, push to ACR (OIDC, no secrets) |
| `docs/` | Write-up, architecture, decisions, breakage log, runbooks |
| `evidence/` | Raw outputs and reports behind every claim |

## Deploy it

**Prerequisites:**
- An Azure subscription with quota for Standard_D2s_v5 in a region with availability zones.
- Locally: Terraform, the Azure CLI, kubectl, kubelogin, Helm, the GitHub CLI, the .NET 10 SDK and PowerShell (5.1 or 7). Everything was run from Windows.

**Time:** about 1.5–2 hours from an empty subscription. Most of it is waiting for Azure: AKS, the backup extension, role propagation.

The full, tested procedure is [runbooks/resume.md, Option 2](docs/runbooks/resume.md). In outline:

1. **Secrets that never go in git.** Create `infra/alerts.secret.auto.tfvars` (`alert_email = "..."`) and `infra/budget.secret.auto.tfvars` (`budget_email = "..."`). Both are gitignored.
2. **Infrastructure:**

   ```powershell
   terraform -chdir=infra init
   ```
   ```powershell
   terraform -chdir=infra plan -out tfplan
   ```
   ```powershell
   terraform -chdir=infra apply tfplan
   ```

3. **Cluster access and platform objects:** `az aks get-credentials`, `kubelogin convert-kubeconfig -l azurecli`, then:

   ```powershell
   kubectl apply -f platform/
   ```

4. **CI:** set the GitHub variables from `terraform output`, and push a change under `app/`. CI builds, scans and pushes an image tagged with the commit SHA.
5. **The first tenant:** create its SQL password and backup SAS (runbook step 4), then install the chart with the values from `terraform output`.
6. **Every further tenant:**

   ```powershell
   .\scripts\onboard-tenant.ps1 -Tenant tenant-b
   ```

   This adds the tenant to `infra/tenants.auto.tfvars.json`, applies Terraform (refusing any destructive plan), creates the secrets, deploys, checks, and takes the first backup.
7. **Load and check data:** `scripts/seed.ps1`, then `scripts/verify.ps1 -Out <baseline>.json` through a `kubectl port-forward` to the tenant's `api` Service.

## Operate it

| Task | How |
|---|---|
| Upgrade a tenant | [runbooks/rollback.md](docs/runbooks/rollback.md): baseline, `helm upgrade --set image.tag=<sha>`, then **always** `kubectl rollout status` |
| Check a tenant's data | `scripts/verify.ps1 -Api http://localhost:8081 -Baseline <file>`: counts, invariants, document hashes, one fingerprint |
| Stop for the night | `az aks stop -g rg-minierp-dev -n aks-minierp-dev` ([teardown, Option 1](docs/runbooks/teardown.md)) |
| Resume | [runbooks/resume.md, Option 1](docs/runbooks/resume.md), about 15 minutes |
| Something went wrong after an upgrade | the decision tree in [runbooks/rollback.md](docs/runbooks/rollback.md) |

## Cost

- **Running:** four D2s_v5 nodes (two system, two tenants) plus storage, backups and Log Analytics. A budget with alerts at 50%, 80% and 100% (forecast) is part of the Terraform (`infra/budget.tf`).
- **Stopped** (`az aks stop`): about £1–1.50 a day, for the load balancer, public IP, disks, ACR, backup protected-instance fees and snapshots.
- **Destroyed:** about £0. The Recovery Services vault and state storage are kept.
- **Biggest levers:** stop the cluster when idle; Log Analytics is limited to the tenant namespaces, with a 1 GB daily cap.

## Tear it down

Follow [runbooks/teardown.md, Option 2](docs/runbooks/teardown.md), not a bare `terraform destroy`. Backup protection and resource locks have to be removed first, and the runbook ends with a check for disks, snapshots and vault items that would still be billed.

## Known limitations

These are deliberate in a demonstration environment, and each one is discussed in the write-up:
- SQL is a single replica per tenant, on locally redundant zonal disks.
- The app connects to its own tenant's SQL as `sa` (decision 001).
- There is no ingress controller: the API is reached by port-forward.
- Deploys are operator-run Helm, not GitOps.
