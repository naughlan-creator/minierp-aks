<#
.SYNOPSIS
  Onboard a tenant: Azure resources, secrets, Helm release, first backup.
  Safe to re-run: every step checks first and skips what is already done.
.EXAMPLE
  .\scripts\onboard-tenant.ps1 -Tenant tenant-c
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^tenant-[a-z0-9]{1,10}$')][string]$Tenant,
    [string]$ImageTag,                    # default: the tag the reference tenant runs
    [string]$ReferenceTenant = 'tenant-a',
    [double]$SqlMemoryGi = 3,             # chart: sql.resources.requests.memory
    [double]$ApiMemoryGi = 0.25           # chart: api.resources.requests.memory (per pod, 2 pods)
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$tfvars = 'infra/tenants.auto.tfvars.json'
$valuesFile = "tenants/values-$Tenant.yaml"

function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }

# Native commands don't throw on failure (PowerShell 5.1 and 7): check the exit code every time.
function Invoke-Checked([scriptblock]$Command, [string]$What) {
    $out = & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
    $out
}

# Kubernetes memory quantity -> bytes.
function ConvertFrom-Quantity([string]$Q) {
    if (-not $Q) { return 0 }
    $m = [regex]::Match($Q, '^([0-9.]+)([A-Za-z]*)$')
    $n = [double]$m.Groups[1].Value
    switch -CaseSensitive ($m.Groups[2].Value) {
        'Ki' { return $n * 1KB }
        'Mi' { return $n * 1MB }
        'Gi' { return $n * 1GB }
        'k'  { return $n * 1e3 }
        'M'  { return $n * 1e6 }
        'G'  { return $n * 1e9 }
        ''   { return $n }
        default { throw "Unknown memory unit in '$Q'" }
    }
}

Push-Location $repo
try {
    Write-Step "0. Signed in as a user, not a workload identity"
    if ($env:AZURE_CONFIG_DIR) { throw "AZURE_CONFIG_DIR is set ($env:AZURE_CONFIG_DIR). Remove it so az, kubectl and terraform use your own login." }
    $who = Invoke-Checked { az account show --query user.type -o tsv } 'az account show'
    if ($who -ne 'user') { throw "Signed in as '$who'. Run az login as yourself." }

    Write-Step "1. Capacity on the tenants node pool"
    $existing = Invoke-Checked { kubectl get statefulset -n $Tenant --ignore-not-found -o name } 'kubectl get statefulset'
    if ($existing) {
        Write-Host "$Tenant already runs SQL: skipping the capacity check"
    } else {
        $nodes = (Invoke-Checked { kubectl get nodes -l kubernetes.azure.com/agentpool=tenants -o json } 'kubectl get nodes' | Out-String | ConvertFrom-Json).items
        $pods  = (Invoke-Checked { kubectl get pods -A --field-selector status.phase=Running -o json } 'kubectl get pods' | Out-String | ConvertFrom-Json).items
        $free = foreach ($n in $nodes) {
            $used = 0
            foreach ($p in ($pods | Where-Object { $_.spec.nodeName -eq $n.metadata.name })) {
                foreach ($c in $p.spec.containers) { $used += ConvertFrom-Quantity $c.resources.requests.memory }
            }
            [pscustomobject]@{
                Node   = $n.metadata.name
                Zone   = $n.metadata.labels.'topology.kubernetes.io/zone'
                FreeGi = [math]::Round(((ConvertFrom-Quantity $n.status.allocatable.memory) - $used) / 1GB, 2)
            }
        }
        $free | Format-Table | Out-Host
        if (-not ($free | Where-Object { $_.FreeGi -ge $SqlMemoryGi })) {
            throw "No tenants node has $SqlMemoryGi GiB free for SQL. Add a node to the tenants pool first. Nothing was changed."
        }
        $total = ($free | Measure-Object -Property FreeGi -Sum).Sum
        if ($total -lt ($SqlMemoryGi + 2 * $ApiMemoryGi)) {
            throw "The tenants pool has $total GiB free; $Tenant needs $($SqlMemoryGi + 2 * $ApiMemoryGi). Nothing was changed."
        }
    }

    Write-Step "2. Add $Tenant to $tfvars"
    $list = @((Get-Content $tfvars -Raw | ConvertFrom-Json).tenants)
    if ($list -contains $Tenant) {
        Write-Host "already listed"
    } else {
        $list = @(@($list) + $Tenant | Sort-Object)
        ConvertTo-Json -InputObject @{ tenants = $list } | Set-Content -Path $tfvars -Encoding ascii
        Write-Host "added (commit this file with the onboarding)"
    }

    Write-Step "3. SQL sa password in Key Vault"
    $kv = Invoke-Checked { terraform -chdir=infra output -raw key_vault_name } 'terraform output'
    $secrets = @(Invoke-Checked { az keyvault secret list --vault-name $kv --query '[].name' -o tsv } 'list Key Vault secrets')
    $pwName = "$Tenant-mssql-sa-password"
    if ($secrets -contains $pwName) {
        Write-Host "$pwName already exists"
    } else {
        # Letters, digits and -_ only: az.cmd mangles ! ^ % (resume runbook, step 4).
        $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_'
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
        Invoke-Checked { az keyvault secret set --vault-name $kv --name $pwName --value $pw --output none } 'set SQL password' | Out-Null
        Remove-Variable pw, bytes
        Write-Host "$pwName created"
    }

    Write-Step "4. Terraform: plan, refuse anything destructive, apply"
    Invoke-Checked { terraform -chdir=infra plan -input=false -out tfplan } 'terraform plan' | Out-Host
    $plan = Invoke-Checked { terraform -chdir=infra show -json tfplan } 'terraform show' | Out-String | ConvertFrom-Json
    $destructive = @($plan.resource_changes | Where-Object { $_.change.actions -contains 'delete' })
    if ($destructive.Count -gt 0) {
        $destructive | ForEach-Object { Write-Host "  would delete/replace: $($_.address)" -ForegroundColor Red }
        throw "The plan deletes or replaces resources. Nothing was applied; review it by hand."
    }
    Invoke-Checked { terraform -chdir=infra apply -input=false tfplan } 'terraform apply' |
        Where-Object { $_ -match '^Apply complete' } | Out-Host

    Write-Step "5. Backup SAS in Key Vault (write/list only, from a stored access policy)"
    $sasName = "$Tenant-backup-sas"
    if ($secrets -contains $sasName) {
        Write-Host "$sasName already exists"
    } else {
        $sa = Invoke-Checked { terraform -chdir=infra output -raw backup_storage_account } 'terraform output'
        $f = $null
        try {
            $env:AZURE_STORAGE_KEY = Invoke-Checked { az storage account keys list -g rg-minierp-dev -n $sa --query '[0].value' -o tsv } 'list storage keys'
            $expiry = [DateTime]::UtcNow.AddDays(90).ToString('yyyy-MM-ddTHH:mmZ')
            $policies = Invoke-Checked { az storage container policy list --account-name $sa --container-name $Tenant -o json } 'list access policies' | Out-String
            $verb = if ($policies -match '"sql-backup"') { 'update' } else { 'create' }
            Invoke-Checked { az storage container policy $verb --account-name $sa --container-name $Tenant --name sql-backup --permissions rwl --expiry $expiry -o none } "policy $verb" | Out-Null
            $sas = Invoke-Checked { az storage container generate-sas --account-name $sa --name $Tenant --policy-name sql-backup --https-only -o tsv } 'generate SAS'
            # A SAS contains & and %, so it goes to Key Vault from a file, never as an argument.
            $f = New-TemporaryFile
            [IO.File]::WriteAllText($f.FullName, $sas)
            Invoke-Checked { az keyvault secret set --vault-name $kv --name $sasName --file $f.FullName --output none } 'set SAS secret' | Out-Null
            Remove-Variable sas
            Write-Host "$sasName created (expires $expiry)"
        } finally {
            if ($f) { Remove-Item $f.FullName -ErrorAction SilentlyContinue }
            Remove-Item Env:AZURE_STORAGE_KEY -ErrorAction SilentlyContinue
        }
    }

    Write-Step "6. Values file $valuesFile"
    if (Test-Path $valuesFile) {
        Write-Host "already exists"
    } else {
        @("tenant: $Tenant", 'keyVault:', "  saPasswordSecret: $pwName", 'backup:', "  sasSecret: $sasName") |
            Set-Content -Path $valuesFile -Encoding ascii
        Write-Host "created (commit this file with the onboarding)"
    }

    Write-Step "7. Deploy"
    $o = Invoke-Checked { terraform -chdir=infra output -json } 'terraform output' | Out-String | ConvertFrom-Json
    $clientId = $o.tenant_client_ids.value.$Tenant
    $docs = $o.tenant_documents.value.$Tenant
    $backupUrl = $o.backup_blob_endpoint.value + $Tenant
    if (-not $ImageTag) {
        $ImageTag = (Invoke-Checked { helm get values minierp -n $ReferenceTenant -o json } 'helm get values' | Out-String | ConvertFrom-Json).image.tag
    }
    foreach ($v in @($clientId, $docs.storage_account, $docs.resource_group, $ImageTag)) {
        if (-not $v) { throw "A deploy value is empty (client ID, documents account or image tag). Check the Terraform outputs." }
    }
    # No --wait: API readiness needs the schema, and the migrate hook only runs after install (decision 012).
    $helmArgs = @(
        'upgrade', '--install', 'minierp', 'charts/minierp', '-n', $Tenant, '--create-namespace',
        '-f', $valuesFile,
        '--set', "workloadIdentity.clientId=$clientId",
        '--set', "keyVault.name=$kv",
        '--set', "keyVault.tenantId=$($o.azure_tenant_id.value)",
        '--set', "image.repository=$($o.acr_login_server.value)/minierp",
        '--set', "image.tag=$ImageTag",
        '--set', "backup.containerUrl=$backupUrl",
        '--set', "documents.storageAccount=$($docs.storage_account)",
        '--set', "documents.resourceGroup=$($docs.resource_group)",
        '--timeout', '15m'
    )
    Invoke-Checked { helm @helmArgs } 'helm upgrade' | Out-Host
    Invoke-Checked { kubectl rollout status statefulset/sql -n $Tenant --timeout=10m } 'SQL rollout' | Out-Host
    Invoke-Checked { kubectl rollout status deployment/api -n $Tenant --timeout=10m } 'API rollout' | Out-Host

    Write-Step "8. Checks"
    $pv = Invoke-Checked { kubectl get pvc documents -n $Tenant -o jsonpath='{.spec.volumeName}' } 'get documents PVC'
    $handle = Invoke-Checked { kubectl get pv $pv -o jsonpath='{.spec.csi.volumeHandle}' } 'get documents PV'
    if ($handle -notlike "*#$($docs.storage_account)#documents#*") { throw "Documents volume is not on $Tenant's own account: $handle" }
    Write-Host "documents on $($docs.storage_account)/documents"
    $netpols = @(Invoke-Checked { kubectl get networkpolicy -n $Tenant -o name } 'get NetworkPolicies')
    if ($netpols.Count -lt 5) { throw "Expected 5 NetworkPolicies in $Tenant, found $($netpols.Count)" }
    Write-Host "$($netpols.Count) NetworkPolicies"

    Write-Step "9. First full backup"
    $job = 'backup-full-onboard-' + [DateTime]::UtcNow.ToString('yyyyMMddHHmm')
    Invoke-Checked { kubectl create job $job --from=cronjob/sql-backup-full -n $Tenant } 'create backup job' | Out-Host
    Invoke-Checked { kubectl wait --for=condition=complete job/$job -n $Tenant --timeout=15m } 'backup job' | Out-Host

    Write-Host "`n$Tenant is onboarded." -ForegroundColor Green
    Write-Host "Covered automatically: AKS Backup (next 02:00), documents share backup (02:30), monitoring, alerts, dashboard."
    Write-Host "Next: commit $tfvars and $valuesFile; load data; take a baseline with verify.ps1."
} finally {
    Pop-Location
}