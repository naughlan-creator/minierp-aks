# Per-tenant documents storage: one storage account + one share per tenant, in the data RG.
# The chart's per-tenant StorageClass points the Azure Files CSI driver at this account and share,
# so tenants never share an account (decision 021's open issue). The CSI controller reads the
# account key with the cluster identity (Contributor on the data RG) and stores it as a Secret in
# the tenant's own namespace.

locals {
  # Storage account names allow only lowercase letters and digits: "tenant-b" -> "b".
  tenant_ids = { for t in var.tenants : t => trimprefix(t, "tenant-") }
}

resource "azurerm_storage_account" "documents" {
  for_each = var.tenants

  name                            = "stdoc${local.tenant_ids[each.key]}${local.suffix}"
  resource_group_name             = azurerm_resource_group.data.name
  location                        = azurerm_resource_group.data.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "ZRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  # Shared key access stays enabled: the CSI driver mounts SMB with the account key.

  share_properties {
    retention_policy {
      days = 14 # share soft delete; Azure Backup expects it on
    }
  }

  tags = merge(local.tags, { tenant = each.key })
}

resource "azurerm_storage_share" "documents" {
  for_each = var.tenants

  name               = "documents"
  storage_account_id = azurerm_storage_account.documents[each.key].id
  quota              = 10 # GiB; keep equal to documents.size in the chart
}

# Register the account with the Recovery Services vault, then protect the share with the daily policy.
resource "azurerm_backup_container_storage_account" "documents" {
  for_each = var.tenants

  resource_group_name = azurerm_resource_group.main.name
  recovery_vault_name = azurerm_recovery_services_vault.files.name
  storage_account_id  = azurerm_storage_account.documents[each.key].id
}

resource "azurerm_backup_protected_file_share" "documents" {
  for_each = var.tenants

  resource_group_name       = azurerm_resource_group.main.name
  recovery_vault_name       = azurerm_recovery_services_vault.files.name
  source_storage_account_id = azurerm_backup_container_storage_account.documents[each.key].storage_account_id
  source_file_share_name    = azurerm_storage_share.documents[each.key].name
  backup_policy_id          = azurerm_backup_policy_file_share.daily.id
}