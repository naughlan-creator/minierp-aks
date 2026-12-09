# Identity used by tenant-a's pods (via its Kubernetes ServiceAccount) to read its Key Vault secret.
resource "azurerm_user_assigned_identity" "tenant_a" {
  name                = "id-minierp-tenant-a"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# Trust tokens from THIS cluster, for ServiceAccount "minierp" in namespace "tenant-a" only.
resource "azurerm_federated_identity_credential" "tenant_a" {
  name      = "aks-tenant-a"
  parent_id = azurerm_user_assigned_identity.tenant_a.id
  audience  = ["api://AzureADTokenExchange"]
  issuer    = azurerm_kubernetes_cluster.main.oidc_issuer_url
  subject   = "system:serviceaccount:tenant-a:minierp"
}

# Read access to ONE secret, not the whole vault.
resource "azurerm_role_assignment" "tenant_a_sa_secret" {
  scope                = "${azurerm_key_vault.main.id}/secrets/tenant-a-mssql-sa-password"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.tenant_a.principal_id
}

# Tenant-a's own backup container. Private; access only via a SAS tied to a stored access policy.
resource "azurerm_storage_container" "tenant_a_backups" {
  name                  = "tenant-a"
  storage_account_id    = azurerm_storage_account.backups.id
  container_access_type = "private"
}

resource "azurerm_role_assignment" "tenant_a_backup_sas_secret" {
  scope                = "${azurerm_key_vault.main.id}/secrets/tenant-a-backup-sas"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.tenant_a.principal_id
}