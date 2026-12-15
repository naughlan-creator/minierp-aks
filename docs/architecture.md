# Architecture

A stateful, ERP-shaped application (.NET 10 API, SQL Server, documents written to a file share, a nightly batch job) runs on AKS as **one isolated instance per customer**. This page shows how the pieces fit together. The reasons behind each choice are in [decisions.md](decisions.md), referred to below by number (for example, decision 019).

The diagrams are Mermaid, so GitHub renders them.

## 1. Overview

```mermaid
flowchart LR
    subgraph GH[GitHub]
        CI[Actions: build, Trivy scan, push<br/>OIDC to Azure, no secrets]
    end

    subgraph RG[rg-minierp-dev]
        ACR[(ACR<br/>images tagged by git SHA)]
        KV[(Key Vault<br/>per-tenant secrets,<br/>per-secret RBAC)]
        LAW[(Log Analytics<br/>+ data collection rule)]
        ALR[Alert rules + dashboard]
        BV[Backup vault<br/>AKS Backup]
        RSV[Recovery Services vault<br/>Azure Files backup]
        BKSA[(Backup storage account<br/>one blob container per tenant)]

        subgraph AKS[AKS: Azure CNI overlay, Cilium, Workload Identity]
            subgraph SYS[system pool: zones 2 and 3]
                ADDONS[CoreDNS, CSI drivers,<br/>monitoring agents, backup extension]
            end
            subgraph TP[tenants pool: zones 2 and 3, tainted]
                subgraph NSA[namespace tenant-a]
                    A_API[api x2<br/>one per zone]
                    A_SQL[sql-0<br/>StatefulSet]
                end
                subgraph NSB[namespace tenant-b]
                    B_API[api x2]
                    B_SQL[sql-0]
                end
            end
        end
    end

    subgraph DRG[rg-minierp-dev-data: outlives the cluster]
        A_DISK[(tenant-a SQL disk<br/>Premium LRS, zone 2)]
        B_DISK[(tenant-b SQL disk<br/>zone 3)]
        A_DOC[(stdoca...: share documents)]
        B_DOC[(stdocb...: share documents)]
    end

    CI --> ACR
    ACR --> A_API & B_API
    A_SQL --- A_DISK
    B_SQL --- B_DISK
    A_API --- A_DOC
    B_API --- B_DOC
    KV -. CSI driver .-> NSA & NSB
    A_SQL & B_SQL -- BACKUP TO URL --> BKSA
    BV -- snapshots --> DRG
    RSV -- share snapshots --> A_DOC & B_DOC
    AKS -. logs, metrics .-> LAW --> ALR
```

| Layer | What | Decisions |
|---|---|---|
| Infrastructure | Terraform (azurerm). One VNet, AKS with two node pools in two zones. Tenants are a `for_each` over `infra/tenants.auto.tfvars.json`. | 004, 005, 019 |
| Supply chain | GitHub Actions signs in with OIDC federation pinned to immutable IDs. The image is scanned by Trivy and tagged with the commit SHA. Actions are pinned to SHAs. | 006, 007, 017 |
| Workloads | One Helm chart (`charts/minierp`) per tenant namespace, plus `tenants/values-<tenant>.yaml` and infrastructure values passed at deploy time | 012, 013 |
| Data | SQL Server 2022 in a single-replica StatefulSet per tenant, on a zonal Premium disk. Documents on a per-tenant Azure Files account. | 003, 010, 011, 024 |
| Platform | StorageClasses (`platform/storageclasses.yaml`) and a database PriorityClass (`platform/priorityclasses.yaml`), applied once per cluster | 010, 019, breakage log Issue 19 |

## 2. Inside one tenant namespace

```mermaid
flowchart TB
    subgraph NS[namespace tenant-x: ResourceQuota + LimitRange]
        API[Deployment api<br/>2 replicas, hard zone spread,<br/>PDB minAvailable 1]
        SQL[StatefulSet sql<br/>PriorityClass minierp-database]
        PE[CronJob period-end<br/>nightly export]
        BF[CronJob sql-backup-full<br/>01:00 UTC]
        BL[CronJob sql-backup-log<br/>every 15 min]
        RV[CronJob sql-restore-verify<br/>03:00 UTC, throwaway SQL]
        MIG[Hook Job migrate<br/>post-install, pre-upgrade]
        PRE[Hook Job sql-backup-pre-upgrade<br/>COPY_ONLY, before migrate]
        SA[ServiceAccount minierp<br/>federated to the tenant identity]
    end

    API & PE & MIG -- 1433 --> SQL
    BF & BL & PRE & RV -- 1433 --> SQL
    API & PE --> DOCPVC[(PVC documents<br/>StorageClass files-tenant-x)]
    SQL --> DATAPVC[(PVC data-sql-0<br/>disk-premium-retain-data)]
    SQL -- HTTPS 443 --> BLOB[(blob container tenant-x)]
    RV -- HTTPS 443 --> BLOB
    SA -. Workload Identity .-> KVS[(Key Vault:<br/>tenant-x secrets only)]
```

Five NetworkPolicies in each namespace (decision 025):
1. `default-deny`.
2. DNS to CoreDNS only.
3. SQL ingress on 1433, only from this namespace's API, migrate, period-end, backup and restore-verify pods.
4. The matching egress from those pods.
5. HTTPS out to public addresses, for the SQL pods only, so they can reach blob storage. Private ranges and the instance metadata address are excluded.

No policy names another namespace.

Every pod declares its own requests and limits. The quota is sized for the worst case of everything running at once (decision 028).

## 3. Backup and restore layers

```mermaid
flowchart LR
    subgraph L1[Layer 1: application-consistent]
        F[full nightly] --> C[(blob: tenant-x/full, log, pre-upgrade)]
        L[log every 15 min] --> C
        P[pre-upgrade COPY_ONLY] --> C
        C --> RVJ[restore-verify nightly:<br/>restore into a throwaway SQL,<br/>DBCC CHECKDB, invariants]
    end
    subgraph L2[Layer 2: platform]
        AKB[AKS Backup:<br/>namespace objects + disk snapshots] --> SNAP[(snapshots in the data RG)]
        RSVB[Recovery Services vault:<br/>documents share snapshots] --> SS[(share snapshots)]
    end
```

| Layer | Protects against | Restore used in |
|---|---|---|
| `BACKUP TO URL` full + log (decision 014), SAS write/list only, so it can't delete (015) | lost disk, logical corruption (point-in-time restore), failed upgrade | drills 4b, 4c fallback, 7; rollback rehearsal 2 |
| Nightly restore-verify (018) | a backup that "succeeds" but can't be restored | every night; negative test in the evidence |
| AKS Backup (020, 023): every namespace except the platform ones | deleted namespace, cluster loss, cloning a tenant | drills 5, 6 |
| Recovery Services vault on each documents share (021, 024) | deleted or corrupted documents | drill 5, single-file restore |

## 4. Identity

```mermaid
flowchart LR
    POD[pod in tenant-x<br/>ServiceAccount minierp] -- projected token --> ENTRA[Entra ID]
    ENTRA -- federated credential trusts only<br/>system:serviceaccount:tenant-x:minierp --> MI[managed identity id-minierp-tenant-x]
    MI -- Key Vault Secrets User<br/>on tenant-x secrets only --> KV[(Key Vault)]
    CI[GitHub Actions] -- OIDC, subject pinned to<br/>immutable repo and owner IDs --> ENTRA2[Entra ID] --> ACRP[AcrPush on ACR only]
```

- **No stored credentials anywhere in the pipeline or the pods.** CI and the tenant workloads both use federation.
- **Secrets generated outside Terraform:** the SQL `sa` password and the backup SAS are created outside Terraform and never appear in state (decisions 008, 015).
- **No Kubernetes API rights for tenant ServiceAccounts.** Proven with `kubectl auth can-i` ([isolation proof](../evidence/aks/isolation/isolation-proof.md)).

## 5. Upgrade flow

```mermaid
sequenceDiagram
    participant Op as Operator
    participant H as Helm
    participant B as pre-upgrade backup Job
    participant M as migrate Job
    participant D as Deployment api
    Op->>H: helm upgrade (image tag = git SHA)
    H->>B: weight -10: COPY_ONLY full backup + VERIFYONLY
    B-->>H: done (or the upgrade stops, nothing changed)
    H->>M: weight 0: EF Core migrations (expand-only)
    M-->>H: done
    H->>D: apply manifests (no --wait)
    D->>D: maxSurge 1, maxUnavailable 0: old pods serve until new ones are Ready
    Op->>D: kubectl rollout status (mandatory)
```

The rollback decision tree is in [runbooks/rollback.md](runbooks/rollback.md) (decision 027).

## Not in scope, deliberately

- **Ingress:** the API is a ClusterIP Service, reached with `kubectl port-forward`. The quota sets `services.loadbalancers: 0`, so a tenant can't create a public endpoint by accident. In production, a shared ingress controller (or Application Gateway for Containers) with per-tenant hostnames and WAF would sit in front.
- **High availability for SQL:** one replica per tenant, recovering by rescheduling. The drills measure what that costs.
- **A least-privilege SQL login for the app:** the app still uses `sa`, within one tenant's own instance (decision 001).
