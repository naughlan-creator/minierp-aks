output "resource_group" { value = azurerm_resource_group.main.name }
output "aks_name" { value = azurerm_kubernetes_cluster.main.name }
output "acr_login_server" { value = azurerm_container_registry.main.login_server }
output "key_vault_name" { value = azurerm_key_vault.main.name }
output "key_vault_uri" { value = azurerm_key_vault.main.vault_uri }
output "backup_storage_account" { value = azurerm_storage_account.backups.name }
output "oidc_issuer_url" { value = azurerm_kubernetes_cluster.main.oidc_issuer_url }
output "acr_name"           { value = azurerm_container_registry.main.name }
output "github_client_id"   { value = azurerm_user_assigned_identity.github.client_id }
output "azure_tenant_id"    { value = data.azurerm_client_config.current.tenant_id }
output "azure_subscription" { value = data.azurerm_subscription.current.subscription_id }
output "tenant_client_ids" { value = { for t, id in azurerm_user_assigned_identity.tenant : t => id.client_id } }
output "backup_blob_endpoint" { value = azurerm_storage_account.backups.primary_blob_endpoint }
output "data_resource_group" { value = azurerm_resource_group.data.name }
output "backup_vault_name" { value = azurerm_data_protection_backup_vault.main.name }
output "files_backup_vault" { value = azurerm_recovery_services_vault.files.name }
output "tenant_documents" {
  description = "Per-tenant documents storage, passed to the chart at deploy time."
  value = {
    for t, sa in azurerm_storage_account.documents : t => {
      storage_account = sa.name
      resource_group  = sa.resource_group_name
      share           = azurerm_storage_share.documents[t].name
    }
  }
}