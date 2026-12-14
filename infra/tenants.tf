# Per-tenant Azure resources. One entry in var.tenants = one tenant namespace.
# Secrets themselves (SA password, backup SAS) are created outside Terraform (decisions 008, 015),
# so a NEW tenant's role assignments fail on the first apply: create its secrets, then apply again.

locals {
  tenants = sort(tolist(var.tenants)) # stable order for lists (DCR, alert queries, dashboard default)
}

# Identity used by the tenant's pods (via its Kubernetes ServiceAccount) to read its Key Vault secrets.
resource "azurerm_user_assigned_identity" "tenant" {
  for_each = var.tenants

  name                = "id-minierp-${each.key}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = merge(local.tags, { tenant = each.key })
}

# Trust tokens from THIS cluster, for ServiceAccount "minierp" in the tenant's namespace only.
resource "azurerm_federated_identity_credential" "tenant" {
  for_each = var.tenants

  name      = "aks-${each.key}"
  parent_id = azurerm_user_assigned_identity.tenant[each.key].id
  audience  = ["api://AzureADTokenExchange"]
  issuer    = azurerm_kubernetes_cluster.main.oidc_issuer_url
  subject   = "system:serviceaccount:${each.key}:minierp"
}

# Read access to the tenant's OWN secrets, not the whole vault.
resource "azurerm_role_assignment" "tenant_sa_secret" {
  for_each = var.tenants

  scope                = "${azurerm_key_vault.main.id}/secrets/${each.key}-mssql-sa-password"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.tenant[each.key].principal_id
}

resource "azurerm_role_assignment" "tenant_backup_sas_secret" {
  for_each = var.tenants

  scope                = "${azurerm_key_vault.main.id}/secrets/${each.key}-backup-sas"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.tenant[each.key].principal_id
}

# The tenant's own backup container. Private; access only via a SAS tied to a stored access policy.
resource "azurerm_storage_container" "tenant_backups" {
  for_each = var.tenants

  name                  = each.key
  storage_account_id    = azurerm_storage_account.backups.id
  container_access_type = "private"
}

# --- State moves from the single-tenant file (tenant-a.tf). Same objects, new addresses: nothing is recreated.
moved {
  from = azurerm_user_assigned_identity.tenant_a
  to   = azurerm_user_assigned_identity.tenant["tenant-a"]
}

moved {
  from = azurerm_federated_identity_credential.tenant_a
  to   = azurerm_federated_identity_credential.tenant["tenant-a"]
}

moved {
  from = azurerm_role_assignment.tenant_a_sa_secret
  to   = azurerm_role_assignment.tenant_sa_secret["tenant-a"]
}

moved {
  from = azurerm_role_assignment.tenant_a_backup_sas_secret
  to   = azurerm_role_assignment.tenant_backup_sas_secret["tenant-a"]
}

moved {
  from = azurerm_storage_container.tenant_a_backups
  to   = azurerm_storage_container.tenant_backups["tenant-a"]
}