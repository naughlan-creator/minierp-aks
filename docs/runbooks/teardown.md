# Runbook: teardown (stop or destroy)

**Purpose:** stop paying for the environment between working sessions.
**Run from:** the repo root (`C:\Users\naugh\SysPro`), PowerShell 7 (or 5.1), signed in with `az login`.
**Pair with:** [resume.md](resume.md).

## Choose: stop or destroy

| | Option 1: Stop | Option 2: Destroy |
|---|---|---|
| When | Back within about 2 weeks | Long break, or project finished |
| Idle cost | About £1–1.50/day (load balancer, public IP, disks, ACR, AKS Backup and RSV protected-instance fees, snapshots) | About £0 (state storage plus an empty RSV) |
| Data | Tenant data and all backups kept | Tenant data **and** SQL backups lost; reseed on rebuild |
| Resume effort | About 15 minutes | 1.5–2 hours |

---

## Option 1: Stop

```powershell
az aks stop -g rg-minierp-dev -n aks-minierp-dev
```

Confirm it's stopped (expect `Stopped`):

```powershell
az aks show -g rg-minierp-dev -n aks-minierp-dev --query powerState.code -o tsv
```

Notes:
- Node VMs are deallocated. Disks, the load balancer, the public IP, ACR and backup fees keep billing.
- While stopped, the API server has no DNS record, so kubectl fails with "no such host". That's expected (see breakage-log Issue 10).
- Scheduled CronJobs (backups, restore-verify, period-end) don't run while the cluster is stopped. On start, `startingDeadlineSeconds` decides whether a missed run is caught up.

---

## Option 2: Destroy

Several Azure protections block a plain `terraform destroy`. They're there on purpose (decisions 019 and 021):

- **Recovery Services vault:** soft delete is mandatory. Once its backup items are deleted, the vault can't be deleted for 14 days.
- **Azure Backup lock:** Azure Backup places a delete lock on the storage account of a protected share.
- **`rg-minierp-dev-data`:** contains resources Terraform didn't create (the CSI disk, the documents storage account, snapshots). The azurerm provider refuses to delete a resource group that isn't empty.

### 1. Stop protecting the documents share

Get the share name and its storage account:

```powershell
az backup item list --vault-name rsv-minierp-dev -g rg-minierp-dev --backup-management-type AzureStorage --query "[].{share:properties.friendlyName, container:properties.containerName}" -o table
```

The storage account is the last `;`-separated part of the container name. Use single quotes (PowerShell treats `;` as a statement separator):

```powershell
$docsShare = '<pvc-... share name>'
```
```powershell
$docsAccount = '<storage account name>'
```

Disable protection and delete the backup data. The items stay soft-deleted for 14 days, at no charge:

```powershell
az backup protection disable --vault-name rsv-minierp-dev -g rg-minierp-dev --container-name $docsAccount --item-name $docsShare --backup-management-type AzureStorage --workload-type AzureFileShare --delete-backup-data true --yes
```

Unregister the storage account from the vault:

```powershell
az backup container unregister --vault-name rsv-minierp-dev -g rg-minierp-dev --container-name $docsAccount --backup-management-type AzureStorage --yes
```

### 2. Remove the backup lock (if any)

```powershell
az lock list -g rg-minierp-dev-data -o table
```

If the list isn't empty:

```powershell
az lock delete --ids (az lock list -g rg-minierp-dev-data --query "[].id" -o tsv)
```

### 3. Delete the data resource group

Removes the SQL disk, the documents storage account and share, and the AKS Backup snapshots. **Irreversible: tenant data is gone after this.**

```powershell
az group delete -n rg-minierp-dev-data --yes
```

### 4. Leave the RSV out of the destroy

The vault (and therefore its resource group) can't be deleted for 14 days. Remove them from Terraform state so the destroy skips them. They're imported back on rebuild ([resume.md](resume.md), Option 2 step 1).

```powershell
terraform -chdir=infra state rm azurerm_backup_policy_file_share.daily azurerm_recovery_services_vault.files azurerm_resource_group.main
```

### 5. Destroy

```powershell
terraform -chdir=infra destroy
```

**Read the plan before typing `yes`.** It must not list `azurerm_resource_group.main` or the RSV.

If it stops with "resource group still contains resources", list what's left (usually the `MSCI-...` data collection rule created by Container Insights):

```powershell
az resource list -g rg-minierp-dev -o table
```

Delete the leftover resource, then run `terraform -chdir=infra destroy` again.

### 6. Check what's left

```powershell
az group list -o table
```
```powershell
az resource list -g rg-minierp-dev -o table
```

Expected:
- `rg-minierp-tfstate`: Terraform state (pennies; keep it until the project is finished)
- `rg-minierp-dev`: only `rsv-minierp-dev` (and possibly a DCR)
- possibly `NetworkWatcherRG`: created by Azure automatically, free

Check Cost Management a day later. Costs appear with a delay of up to 24 hours.

### After 14 days (optional)

Once the soft-deleted items have expired, the vault and its resource group can be removed for good:

```powershell
az backup vault delete -n rsv-minierp-dev -g rg-minierp-dev --yes
```
```powershell
az group delete -n rg-minierp-dev --yes
```

If you do this, skip the imports in [resume.md](resume.md) Option 2 step 1. Terraform will create them fresh.

---

## Known follow-ups

- Moving Key Vault, ACR, backup storage, the data RG and both backup vaults into a separate long-lived Terraform stack would reduce teardown to destroying compute only (decision 019 "Revisit").
