# Destination for SQL Server BACKUP TO URL (Weekend 2).
resource "azurerm_storage_account" "backups" {
  name                            = "stminierpbk${local.suffix}"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  account_tier                    = "Standard"
  account_replication_type        = "ZRS" # survives a zone loss; production: GRS/GZRS
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false

  blob_properties {
    versioning_enabled = true
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }

  tags = local.tags
}

# Delete old backups automatically. Logs older than the oldest full backup are useless anyway.
resource "azurerm_storage_management_policy" "backups" {
  storage_account_id = azurerm_storage_account.backups.id

  rule {
    name    = "expire-sql-backups"
    enabled = true
    filters {
      blob_types = ["blockBlob"]
    }
    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = 14
      }
      version {
        delete_after_days_since_creation = 7
      }
    }
  }
}

# Lets me list and inspect backups with my Entra login (data plane), without using account keys.
resource "azurerm_role_assignment" "me_backup_reader" {
  scope                = azurerm_storage_account.backups.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = local.me
}