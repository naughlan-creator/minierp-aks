# Azure Files backup for tenant documents shares. AKS Backup skips Azure Files volumes unless
# enabled through the portal (which Terraform can't manage), so the shares are protected here instead.
resource "azurerm_recovery_services_vault" "files" {
  name                = "rsv-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Standard"
  storage_mode_type   = "LocallyRedundant"
  tags                = local.tags
  monitoring {
    alerts_for_all_job_failures_enabled            = true # built-in Azure Monitor alert per failed job
    alerts_for_critical_operation_failures_enabled = true # e.g. backup data deleted, soft delete disabled
  }
}

resource "azurerm_backup_policy_file_share" "daily" {
  name                = "files-daily-14d"
  resource_group_name = azurerm_resource_group.main.name
  recovery_vault_name = azurerm_recovery_services_vault.files.name
  timezone            = "UTC"

  backup {
    frequency = "Daily"
    time      = "02:30" # after the AKS snapshot (02:00), before restore-verify (03:00)
  }

  retention_daily {
    count = 14
  }
}