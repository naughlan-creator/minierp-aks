# Runbook: resume (after stop or destroy)

**Purpose:** bring the environment back to "tenant-a running, backed up and verified", ready for the next task.
**Run from:** the repo root (`C:\Users\naugh\SysPro`), signed in with `az login` and `gh auth login`.
**Pair with:** [teardown.md](teardown.md).

You need three terminals:

| Terminal | Use |
|---|---|
| **T1** | Commands |
| **T2** | `kubectl port-forward svc/api 8080:80 -n tenant-a` (leave running) |
| **T3** | `kubectl get pods -n tenant-a -w` (optional, to watch pods) |

---

## Option 1: After `az aks stop` (about 15 minutes)

**1. Start the cluster** and wait for the command to return (5–10 minutes):

```powershell
az aks start -g rg-minierp-dev -n aks-minierp-dev
```

Confirm (expect `Running` and `Succeeded`):

```powershell
az aks show -g rg-minierp-dev -n aks-minierp-dev --query "{power:powerState.code, state:provisioningState, fqdn:fqdn}" -o table
```

**2. Refresh credentials.** If the FQDN differs from the one in your kubeconfig, the cluster was **replaced**, not restarted. Stop and follow Option 2 (see breakage-log Issue 11).

```powershell
az aks get-credentials -g rg-minierp-dev -n aks-minierp-dev --overwrite-existing
```
```powershell
kubelogin convert-kubeconfig -l azurecli
```

**3. Check the cluster wasn't replaced.** Node ages should match the start time; namespace `tenant-a` must exist and be older than the nodes:

```powershell
kubectl get nodes
```
```powershell
kubectl get ns tenant-a
```
```powershell
kubectl get pods -n tenant-a -o wide
```

Wait until `sql-0` and both `api-...` pods are `1/1 Running`. If `sql-0` is `Pending`, run `kubectl describe pod sql-0 -n tenant-a`. `volume node affinity conflict` means the zone-locked disk has no node in its zone (drill #2 territory; log it).

**4. Verify the data survived.** In T2:

```powershell
kubectl port-forward svc/api 8080:80 -n tenant-a
```

In T1, using the latest baseline file:

```powershell
.\scripts\verify.ps1 -Baseline evidence/aks/tenant-a/baseline-data-rg.json
```

Expect **MATCHES**. If it differs, check whether a legitimate write (for example a scheduled period-end run) happened since the baseline before assuming data loss.

**5. Set the deploy variables** (only needed if you'll run Helm):

```powershell
$clientId = (terraform -chdir=infra output -json tenant_client_ids | ConvertFrom-Json).'tenant-a'
```
```powershell
$kv        = terraform -chdir=infra output -raw key_vault_name
```
```powershell
$tenantId  = terraform -chdir=infra output -raw azure_tenant_id
```
```powershell
$acr       = terraform -chdir=infra output -raw acr_login_server
```
```powershell
$acrName   = terraform -chdir=infra output -raw acr_name
```
```powershell
$tag       = az acr repository show-tags --name $acrName --repository minierp --orderby time_desc --top 1 -o tsv
```
```powershell
$backupUrl = (terraform -chdir=infra output -raw backup_blob_endpoint) + 'tenant-a'
```

Check none are empty:

```powershell
"clientId=$clientId | kv=$kv | tenantId=$tenantId | acr=$acr | tag=$tag | backupUrl=$backupUrl"
```

Ready.

---

## Option 2: After `terraform destroy` (1.5–2 hours)

### 1. Re-import what the teardown kept

The teardown removes the RSV, its policy and `rg-minierp-dev` from state, because the vault can't be deleted for 14 days. Import them back. Skip this step if you deleted the vault and resource group after the 14 days.

```powershell
$sub = az account show --query id -o tsv
```
```powershell
terraform -chdir=infra import azurerm_resource_group.main "/subscriptions/$sub/resourceGroups/rg-minierp-dev"
```
```powershell
terraform -chdir=infra import azurerm_recovery_services_vault.files "/subscriptions/$sub/resourceGroups/rg-minierp-dev/providers/Microsoft.RecoveryServices/vaults/rsv-minierp-dev"
```
```powershell
terraform -chdir=infra import azurerm_backup_policy_file_share.daily "/subscriptions/$sub/resourceGroups/rg-minierp-dev/providers/Microsoft.RecoveryServices/vaults/rsv-minierp-dev/backupPolicies/files-daily-14d"
```

### 2. Apply the infrastructure

The cluster takes 5–10 minutes; the AKS Backup extension adds 5–10 more.

```powershell
terraform -chdir=infra plan -out tfplan
```
```powershell
terraform -chdir=infra apply tfplan
```

Possible problems on this first apply:

| Error | Cause | Action |
|---|---|---|
| Role assignment fails on `.../secrets/tenant-a-...` | The secret doesn't exist yet | Do step 4, then apply again |
| AKS Backup policy rejected (start time) | The start date in `backup_repeating_time_intervals` is in the past | Set it to tomorrow's date in `infra/aks-backup.tf`, then apply again |
| `AvailabilityZoneNotSupported` / `InsufficientVCPUQuota` | Region capacity or quota changed | See breakage-log Issues 5 and 7 |

### 3. Cluster access, storage classes and priority classes

```powershell
az aks get-credentials -g rg-minierp-dev -n aks-minierp-dev --overwrite-existing
```
```powershell
kubelogin convert-kubeconfig -l azurecli
```
```powershell
kubectl apply -f platform/storageclasses.yaml
```

The SQL pod names the `minierp-database` PriorityClass, so it has to exist **before** the chart is installed (step 7), or `sql-0` is rejected (breakage-log Issue 19):

```powershell
kubectl apply -f platform/priorityclasses.yaml
```
```powershell
kubectl get priorityclass minierp-database
```

### 4. Secrets (generated outside Terraform, decisions 008 and 015)

```powershell
$kv = terraform -chdir=infra output -raw key_vault_name
```

**SA password.** Letters, digits and `-_` only, because `az.cmd` mangles `! ^ %`:

```powershell
$chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_'
```
```powershell
$bytes = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
```
```powershell
$pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
```
```powershell
az keyvault secret set --vault-name $kv --name tenant-a-mssql-sa-password --value $pw --output none
```
```powershell
Remove-Variable pw, bytes
```

**Backup SAS.** It references a stored access policy: write and list, no delete, 90 days. Stored from a file because a SAS contains `&` and `%`.

```powershell
$sa = terraform -chdir=infra output -raw backup_storage_account
```
```powershell
$env:AZURE_STORAGE_KEY = az storage account keys list -g rg-minierp-dev -n $sa --query "[0].value" -o tsv
```
```powershell
$expiry = (Get-Date).ToUniversalTime().AddDays(90).ToString('yyyy-MM-ddTHH:mmZ')
```
```powershell
az storage container policy create --account-name $sa --container-name tenant-a --name sql-backup --permissions rwl --expiry $expiry
```
```powershell
$sas = az storage container generate-sas --account-name $sa --name tenant-a --policy-name sql-backup --https-only -o tsv
```
```powershell
$f = New-TemporaryFile; [IO.File]::WriteAllText($f.FullName, $sas)
```
```powershell
az keyvault secret set --vault-name $kv --name tenant-a-backup-sas --file $f.FullName --output none
```
```powershell
Remove-Item $f; Remove-Variable sas; Remove-Item Env:AZURE_STORAGE_KEY
```

If step 2 failed on the secret role assignments, apply again now, then **wait 5 minutes** for role propagation before deploying:

```powershell
terraform -chdir=infra apply
```

### 5. AKS Backup instance health

```powershell
az dataprotection backup-instance list -g rg-minierp-dev --vault-name bv-minierp-dev --query "[].{name:name, state:properties.protectionStatus.status}" -o table
```

If it shows `ProtectionError` (role propagation, breakage-log Issue 13), wait 10 minutes, then:

```powershell
terraform -chdir=infra apply -replace="azurerm_data_protection_backup_instance_kubernetes_cluster.tenants"
```

### 6. CI: put an image in the new registry

The CI identity and ACR are new, so update the GitHub variables (breakage-log Issue 6):

```powershell
gh variable set AZURE_CLIENT_ID --body (terraform -chdir=infra output -raw github_client_id)
```
```powershell
gh variable set ACR_NAME --body (terraform -chdir=infra output -raw acr_name)
```
```powershell
gh workflow run app
```
```powershell
gh run watch
```

If the Trivy scan fails, see breakage-log Issue 12 and decision 017. If the push says unauthorized, wait a few minutes for AcrPush to propagate and run the workflow again.

### 7. Deploy tenant-a

Set the seven variables from Option 1 step 5 and check none are empty. Then install. Installing is correct here, because the release is genuinely new:

```powershell
helm upgrade --install minierp charts/minierp -n tenant-a --create-namespace -f tenants/values-tenant-a.yaml --set workloadIdentity.clientId=$clientId --set keyVault.name=$kv --set keyVault.tenantId=$tenantId --set image.repository=$acr/minierp --set image.tag=$tag --set backup.containerUrl=$backupUrl --timeout 10m
```

Wait for `sql-0`, both `api-...` pods (`1/1`) and `migrate-...` (`Completed`):

```powershell
kubectl get pods -n tenant-a -w
```

Check both PVCs are bound and the data is in the data RG:

```powershell
kubectl get pvc -n tenant-a
```
```powershell
az disk list -g rg-minierp-dev-data -o table
```

### 8. Data, baseline and Layer 1 backups

Start the port-forward in T2, then in T1:

```powershell
.\scripts\seed.ps1
```
```powershell
.\scripts\verify.ps1 -Out evidence/aks/tenant-a/baseline-<yyyy-mm-dd>.json
```

Take a full backup straight away, so the new data is protected:

```powershell
kubectl create job backup-full-manual-1 --from=cronjob/sql-backup-full -n tenant-a
```
```powershell
kubectl logs -n tenant-a job/backup-full-manual-1 -f
```

Prove the backup restores:

```powershell
kubectl create job restore-verify-manual-1 --from=cronjob/sql-restore-verify -n tenant-a
```
```powershell
kubectl logs -n tenant-a job/restore-verify-manual-1 -c restore-verify -f
```

Expect `RESTORE-VERIFY OK`.

### 9. Enrol the documents share (decision 021)

```powershell
$pv = kubectl get pvc documents -n tenant-a -o jsonpath='{.spec.volumeName}'
```
```powershell
$handle = kubectl get pv $pv -o jsonpath='{.spec.csi.volumeHandle}'
```
```powershell
$parts = $handle.Split('#'); $docsAccount = $parts[1]; $docsShare = $parts[2]
```
```powershell
az backup protection enable-for-azurefileshare --vault-name rsv-minierp-dev -g rg-minierp-dev --policy-name files-daily-14d --storage-account $docsAccount --azure-file-share $docsShare
```
```powershell
az backup protection backup-now --vault-name rsv-minierp-dev -g rg-minierp-dev --backup-management-type AzureStorage --workload-type AzureFileShare --container-name $docsAccount --item-name $docsShare --retain-until <dd-mm-yyyy, 14 days ahead>
```

Ready: tenant-a running, all three backup layers in place, and a fresh baseline for the next task.

---

## Known follow-ups

- `scripts/deploy-tenant.ps1` should read all Terraform outputs itself and use `helm upgrade` without `--install` for routine deploys, so a missing release fails loudly instead of installing an empty tenant (breakage-log Issue 11).
- `scripts/onboard-tenant.ps1` should cover Option 2 steps 4, 7, 8 and 9 for any tenant.
- A long-lived Terraform stack (Key Vault, ACR, backup storage, data RG, both vaults) would make Option 2 almost as short as Option 1 (decision 019).
