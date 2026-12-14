# --- Backup vault ---------------------------------------------------------------------------
resource "azurerm_data_protection_backup_vault" "main" {
  name                = "bv-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  datastore_type      = "VaultStore"
  redundancy          = "LocallyRedundant"
  soft_delete         = "Off" # lab only: lets terraform destroy remove the vault. Production: "On" or "AlwaysOn".

  identity {
    type = "SystemAssigned"
  }

  tags = local.tags
}

# Dedicated account for the AKS Backup extension. The extension uses the ACCOUNT KEY (listKeys),
# which grants full control of every container in the account, so it must never share an account
# with the SQL backups (whose SAS deliberately has no delete permission). See breakage-log Issue 13.
resource "azurerm_storage_account" "aks_backup" {
  name                            = "stminierpakb${local.suffix}"
  resource_group_name             = azurerm_resource_group.main.name
  location                        = azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_replication_type        = "ZRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  tags                            = local.tags
}

resource "azurerm_storage_container" "aks_backup" {
  name                  = "aks-backup"
  storage_account_id    = azurerm_storage_account.aks_backup.id
  container_access_type = "private"
}

# --- Backup extension, installed into the cluster --------------------------------------------
resource "azurerm_kubernetes_cluster_extension" "backup" {
  name           = "azure-aks-backup"
  cluster_id     = azurerm_kubernetes_cluster.main.id
  extension_type = "microsoft.dataprotection.kubernetes"
  release_train  = "stable"

  configuration_settings = {
    "configuration.backupStorageLocation.bucket"                = azurerm_storage_container.aks_backup.name
    "configuration.backupStorageLocation.config.resourceGroup"  = azurerm_resource_group.main.name
    "configuration.backupStorageLocation.config.storageAccount" = azurerm_storage_account.aks_backup.name
    "configuration.backupStorageLocation.config.subscriptionId" = data.azurerm_client_config.current.subscription_id
    "credentials.tenantId"                                      = data.azurerm_client_config.current.tenant_id
  }
}

# The extension lists the account key, so it needs Storage Account Contributor (includes listKeys).
# Scoped to its own dedicated account only.
resource "azurerm_role_assignment" "backup_ext_storage" {
  scope                = azurerm_storage_account.aks_backup.id
  role_definition_name = "Storage Account Contributor"
  principal_id         = azurerm_kubernetes_cluster_extension.backup.aks_assigned_identity[0].principal_id
}

# --- Let the vault talk to the cluster API, with no kubeconfig or credentials ----------------
resource "azurerm_kubernetes_cluster_trusted_access_role_binding" "backup" {
  name                  = "backup-vault"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main.id
  roles                 = ["Microsoft.DataProtection/backupVaults/backup-operator"]
  source_resource_id    = azurerm_data_protection_backup_vault.main.id
}

# --- Vault permissions -----------------------------------------------------------------------
resource "azurerm_role_assignment" "vault_reader_on_cluster" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Reader"
  principal_id         = azurerm_data_protection_backup_vault.main.identity[0].principal_id
}

resource "azurerm_role_assignment" "vault_reader_on_data_rg" {
  scope                = azurerm_resource_group.data.id
  role_definition_name = "Reader"
  principal_id         = azurerm_data_protection_backup_vault.main.identity[0].principal_id
}
# (The cluster identity's Contributor on the data RG, from 4a, lets it create the snapshots there.)

# --- Policy: daily 02:00 UTC, keep snapshots 7 days -----------------------------------------
resource "azurerm_data_protection_backup_policy_kubernetes_cluster" "daily" {
  name                            = "aks-daily-7d"
  resource_group_name             = azurerm_resource_group.main.name
  vault_name                      = azurerm_data_protection_backup_vault.main.name
  backup_repeating_time_intervals = ["R/2026-12-10T02:00:00+00:00/P1D"]

  default_retention_rule {
    life_cycle {
      duration        = "P7D"
      data_store_type = "OperationalStore"
    }
  }
}

# --- What to protect --------------------------------------------------------------------------
resource "azurerm_data_protection_backup_instance_kubernetes_cluster" "tenants" {
  name                         = "aks-${local.name}-tenants"
  location                     = azurerm_resource_group.main.location
  vault_id                     = azurerm_data_protection_backup_vault.main.id
  kubernetes_cluster_id        = azurerm_kubernetes_cluster.main.id
  snapshot_resource_group_name = azurerm_resource_group.data.name
  backup_policy_id             = azurerm_data_protection_backup_policy_kubernetes_cluster.daily.id

  backup_datasource_parameters {
    # Every namespace except the platform ones: a new tenant is covered automatically, and onboarding
    # never edits this block. Every field here is ForceNew, so any edit replaces the instance and
    # DELETES its recovery points (soft delete is off on this vault).
    included_namespaces              = []
    excluded_namespaces              = ["kube-system", "kube-public", "kube-node-lease", "default", "dataprotection-microsoft"]
    included_resource_types          = []
    excluded_resource_types          = []
    label_selectors                  = []
    cluster_scoped_resources_enabled = true # StorageClasses etc., needed to restore into a fresh cluster
    volume_snapshot_enabled          = true
  }

  depends_on = [
    azurerm_kubernetes_cluster_extension.backup,
    azurerm_kubernetes_cluster_trusted_access_role_binding.backup,
    azurerm_role_assignment.backup_ext_storage,
    azurerm_role_assignment.vault_reader_on_cluster,
    azurerm_role_assignment.vault_reader_on_data_rg,
    azurerm_role_assignment.aks_data_contributor,
  ]
}