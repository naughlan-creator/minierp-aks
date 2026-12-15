# Tenant isolation proof: network, cloud identity, Kubernetes API

Date: 2026-12-14. Tenants: `tenant-a`, `tenant-b`, same cluster, same tenant node pool, same Key Vault.

Isolation is tested at three layers, separately, so that a gap in one isn't hidden by another:

| Layer | Mechanism | Tested by |
|---|---|---|
| Network | NetworkPolicy per tenant namespace (chart template `networkpolicies.yaml`), enforced by Cilium | Connection attempts from probe pods and from a real `sql-0` |
| Cloud identity | One managed identity per tenant; federated credential trusts only `system:serviceaccount:<tenant>:minierp`; Key Vault roles scoped to that tenant's individual secrets | Signing in as each tenant's workload identity and reading every tenant's secrets |
| Kubernetes API | Tenant ServiceAccounts have no RBAC rights | `kubectl auth can-i` impersonating the ServiceAccount |

## The policies (per tenant namespace)

| Policy | Selects | Allows |
|---|---|---|
| `default-deny` | every pod | nothing (ingress and egress denied unless another policy allows) |
| `allow-dns` | every pod | egress to CoreDNS in `kube-system`, port 53 UDP/TCP |
| `sql-ingress` | `sql` | ingress on 1433 from this namespace's `api`, `migrate`, `period-end`, `sql-backup`, `sql-restore-verify` |
| `sql-clients-egress` | those five components | egress to this namespace's `sql` on 1433 |
| `storage-egress` | `sql`, `sql-restore-verify` | egress on 443 to any address **except** 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 |

No policy names another namespace, so no cross-tenant path is ever opened.

## Allowed paths still work (after deploying the policies)

Run for each tenant after its upgrade (tenant-b first, then tenant-a). All passed for both:

| Check | Path proven |
|---|---|
| All pods `1/1`, no restarts after a minute | kubelet probes (node → pod) are not blocked |
| `verify.ps1` via `kubectl port-forward` → `MATCHES baseline` | API → SQL, DNS; port-forward works under default deny |
| Manual `sql-backup-log` Job → `BACKUP LOG successfully processed` | backup Job → SQL, SQL → Azure Storage (443) |
| Manual `sql-restore-verify` Job → `RESTORE-VERIFY OK` | restore-verify → production SQL, scratch SQL → Azure Storage (443) |

## Network: denied paths

Method: `timeout 5 bash -c "echo > /dev/tcp/<host>/<port>"` run with `kubectl exec`. Exit code 0 = connected (**OPEN**); 124 = timed out, which is how a Cilium policy drop appears (**DROPPED**); anything else would be inconclusive (none occurred).

Probes (image `mcr.microsoft.com/mssql/server:2022-latest`, for `bash` and `timeout`):
- `tenant-a/probe`: labelled `app.kubernetes.io/component=api`, so it gets exactly tenant-a's API policies (not selected by the API Service, which also needs the release labels).
- `tenant-a/sql-0`: the real tenant-a SQL pod (has the 443 egress rule).
- `netpol-probe/probe`: a namespace with **no** policies, to test tenant-side ingress rules on their own.

Raw output: [network-and-rbac.txt](network-and-rbac.txt) (run 2026-12-14T19:56:28Z).

| # | From | To | Result | Proves |
|---|---|---|---|---|
| 1 | tenant-a app | `sql.tenant-a:1433` | OPEN | control: probe and DNS work |
| 2 | tenant-a app | `sql.tenant-b:1433` | DROPPED | no cross-tenant database access |
| 3 | tenant-a app | `api.tenant-b:80` | DROPPED | no cross-tenant app access |
| 4 | tenant-a app | `169.254.169.254:80` | DROPPED | no route to the instance metadata endpoint (node identity) |
| 5 | tenant-a app | backup storage `:443` | DROPPED | the API has no outbound internet |
| 6 | tenant-a SQL | backup storage `:443` | OPEN | control: backup path works |
| 7 | tenant-a SQL | `sql.tenant-b:1433` | DROPPED | the database pod can't reach another tenant's database |
| 8 | tenant-a SQL | `169.254.169.254:80` | DROPPED | the `except` list works inside the 443 rule's pod |
| 9 | tenant-a SQL | tenant-b documents account `:445` (SMB) | DROPPED | no direct path to another tenant's files |
| 10 | unrestricted pod | `169.254.169.254:80` | OPEN | control: #4 and #8 are the policy, not the network |
| 11 | unrestricted pod | `sql.tenant-b:1433` | DROPPED | tenant-b's ingress rule blocks on its own |
| 12 | unrestricted pod | `api.tenant-b:80` | DROPPED | tenant-b's API accepts no in-cluster traffic |
| 13 | unrestricted pod | `sql.tenant-a:1433` | DROPPED | tenant-a's ingress rule blocks on its own |

Tests 11–13 matter for defence in depth: tests 2 and 7 would already be blocked by tenant-a's **egress** rules, so the unrestricted source shows that the target tenant's **ingress** rules hold even if a neighbour's policies were missing or wrong.

## Cloud identity: Key Vault

Method: for each tenant, `kubectl create token minierp -n <tenant> --audience api://AzureADTokenExchange` (the same kind of token the workload identity webhook projects into the pods), exchanged with `az login --service-principal --federated-token` in a separate `AZURE_CONFIG_DIR`, then `az keyvault secret show` on all four tenant secrets. Only `attributes.enabled` was printed, never a secret value.

Raw output: [key-vault.txt](key-vault.txt) (run 2026-12-14T19:59:28Z).

| Identity | tenant-a SA password | tenant-a backup SAS | tenant-b SA password | tenant-b backup SAS |
|---|---|---|---|---|
| tenant-a | READ | READ | **Forbidden** | **Forbidden** |
| tenant-b | **Forbidden** | **Forbidden** | READ | READ |

Both tenants share one Key Vault; the boundary is the role assignment scope (`Key Vault Secrets User` on each individual secret), not separate vaults.

### Terraform state

Observed by chance on 2026-12-15 04:39 UTC, in a terminal still signed in as tenant-a's workload identity: `terraform -chdir=infra output` failed because the backend reads the state blob with the current Azure CLI login.

```
Error: Failed to load state: executing request: unexpected status 403 (403 This request is not authorized
to perform this operation using this permission.) with AuthorizationPermissionMismatch
```

| Identity | Terraform state (blob in the state storage account) |
|---|---|
| tenant-a | **Denied** (`AuthorizationPermissionMismatch`) |

The state holds every tenant's resource IDs and outputs, so a tenant identity being unable to read it closes another cross-tenant path. tenant-a's identity only has `Key Vault Secrets User` on its own two secrets, so the same applies to tenant-b's identity by construction; it wasn't run separately.

## Kubernetes API

```
kubectl auth can-i get secrets -n tenant-b --as=system:serviceaccount:tenant-a:minierp   -> no
kubectl auth can-i get secrets -n tenant-a --as=system:serviceaccount:tenant-a:minierp   -> no
```

The tenant ServiceAccount can't read Secrets even in its own namespace. Secrets (SQL password, backup SAS, documents account key) reach pods only as mounted files or environment variables declared in the chart.

## Findings

1. **Port-forward and probes are unaffected by default deny.** `kubectl port-forward` enters through the pod's loopback interface, and kubelet probes come from the node, which Cilium allows. No extra rules were needed for either.
2. **Storage egress is "any public IP on 443", not "the storage account".** NetworkPolicy matches IP addresses, and Azure Storage endpoints are public and shared. A compromised SQL pod could send data to any HTTPS endpoint. Narrowing it needs Cilium FQDN policies (a paid AKS add-on) or private endpoints with a private-range rule.
3. **Test-method pitfall:** `kubectl` (through `kubelogin`) and Terraform's state backend both use the current Azure CLI login. While `AZURE_CONFIG_DIR` points at a tenant identity's session, `kubectl create token` fails (it only worked for the first tenant because kubelogin had a cached token) and `terraform output` gets a 403. Read every value you need (`terraform output`, `kubectl create token`) first, then switch, and run `az logout` and remove `AZURE_CONFIG_DIR` straight after the test.
4. **What this proof doesn't cover:** tenants share nodes (no kernel or noisy-neighbour isolation), one Key Vault, one AKS Backup policy and one Recovery Services vault. Node-level traffic (the SMB mount of each tenant's share, made by the node with that tenant's key) is outside NetworkPolicy's reach by design.

## Commands

```powershell
kubectl run probe -n tenant-a --image=mcr.microsoft.com/mssql/server:2022-latest --labels=app.kubernetes.io/component=api --restart=Never --command -- sleep 3600
kubectl create namespace netpol-probe
kubectl run probe -n netpol-probe --image=mcr.microsoft.com/mssql/server:2022-latest --restart=Never --command -- sleep 3600

function Test-Reach([string]$Ns, [string]$Pod, [string]$Target, [int]$Port) {
  kubectl exec -n $Ns $Pod -- timeout 5 bash -c "echo > /dev/tcp/$Target/$Port" 2>&1 | Out-Null
  $code = $LASTEXITCODE
  $result = if ($code -eq 0) { 'OPEN' } elseif ($code -eq 124) { 'DROPPED' } else { "FAILED (exit $code)" }
  '{0,-13} {1,-6} -> {2}:{3}  {4}' -f $Ns, $Pod, $Target, $Port, $result
}

# Key Vault, per tenant: token FIRST, then switch the CLI config dir
$tok = kubectl create token minierp -n tenant-a --audience api://AzureADTokenExchange
$env:AZURE_CONFIG_DIR = Join-Path $env:TEMP 'az-tenant-a-probe'
az login --service-principal -u <tenant-a client id> --tenant <entra tenant id> --federated-token $tok --allow-no-subscriptions -o none
az keyvault secret show --vault-name <key vault> --name tenant-b-mssql-sa-password --query attributes.enabled -o tsv
az logout; Remove-Item Env:AZURE_CONFIG_DIR

kubectl auth can-i get secrets -n tenant-b --as=system:serviceaccount:tenant-a:minierp

# Cleanup
kubectl delete pod probe -n tenant-a
kubectl delete namespace netpol-probe
```
