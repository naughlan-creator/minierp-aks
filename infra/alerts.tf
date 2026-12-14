resource "azurerm_monitor_action_group" "ops" {
  name                = "ag-minierp-ops"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = "minierpops" # max 12 characters, shown in SMS/email
  tags                = local.tags

  email_receiver {
    name                    = "owner"
    email_address           = var.alert_email
    use_common_alert_schema = true
  }
}

# Blob write logs for the backup account, so "has a full backup landed?" can be checked
# from the outcome (the file in the container), even while the cluster is stopped.
resource "azurerm_monitor_diagnostic_setting" "backup_blobs" {
  name                       = "backup-blob-writes"
  target_resource_id         = "${azurerm_storage_account.backups.id}/blobServices/default"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id

  enabled_log {
    category = "StorageWrite"
  }
}

locals {
  # Every query returns one row per problem, with a Tenant column used to split alerts per tenant.
  tenant_list = "let tenants = print t = dynamic(${jsonencode(var.monitored_namespaces)}) | mv-expand Tenant = t to typeof(string) | project Tenant;"

  alerts = {
    backup-job-failed = {
      severity    = 1
      frequency   = "PT5M"
      window      = "PT15M"
      description = "A SQL backup or restore-verify Job pod failed."
      query       = <<-KQL
        KubePodInventory
        | where Namespace startswith "tenant-" and ControllerKind == "Job" and ControllerName startswith "sql-"
        | where PodStatus == "Failed"
        | summarize arg_max(TimeGenerated, *) by PodUid
        | where PodCreationTimeStamp > ago(20m)
        | project Tenant = Namespace, Job = ControllerName, Pod = Name
      KQL
    }

    full-backup-stale = {
      severity    = 1
      frequency   = "PT1H"
      window      = "P2D"
      description = "No full backup has landed in the tenant's blob container for more than 25 hours."
      query       = <<-KQL
        ${local.tenant_list}
        let fulls = StorageBlobLogs
        | where OperationName == "PutBlockList" and StatusText == "Success"
        | extend p = split(tostring(parse_url(Uri).Path), "/")
        | where tostring(p[2]) == "full"
        | summarize LastFull = max(TimeGenerated) by Tenant = tostring(p[1]);
        tenants
        | join kind=leftouter fulls on Tenant
        | where isnull(LastFull) or LastFull < ago(25h)
        | project Tenant, LastFull
      KQL
    }

    pvc-over-80 = {
      severity    = 2
      frequency   = "PT15M"
      window      = "PT30M"
      description = "A tenant PVC is more than 80% full."
      query       = <<-KQL
        InsightsMetrics
        | where Name == "pvUsedBytes"
        | extend t = todynamic(Tags)
        | extend Tenant = tostring(t.pvcNamespace), Pvc = tostring(t.pvcName), Capacity = todouble(t.pvCapacityBytes)
        | where Tenant startswith "tenant-"
        | summarize arg_max(TimeGenerated, Val, Capacity) by Tenant, Pvc
        | extend PctUsed = round(100.0 * Val / Capacity, 1)
        | where PctUsed > 80
        | project Tenant, Pvc, PctUsed
      KQL
    }

    pod-crash-looping = {
      severity    = 2
      frequency   = "PT5M"
      window      = "PT10M"
      description = "A container in a tenant namespace is in CrashLoopBackOff."
      query       = <<-KQL
        KubePodInventory
        | where Namespace startswith "tenant-" and ContainerStatusReason == "CrashLoopBackOff"
        | summarize arg_max(TimeGenerated, ContainerRestartCount) by Namespace, Name
        | project Tenant = Namespace, Pod = Name, Restarts = ContainerRestartCount
      KQL
    }

    sql-not-ready = {
      severity    = 1
      frequency   = "PT5M"
      window      = "PT10M"
      description = "sql-0 has not been running and ready for at least 5 of the last 10 minutes."
      query       = <<-KQL
        let notRunning = KubePodInventory
        | where Namespace startswith "tenant-" and Name == "sql-0"
        | where PodStatus != "Running" or ContainerStatus != "running"
        | summarize by Namespace, Minute = bin(TimeGenerated, 1m);
        let unready = KubeEvents
        | where Namespace startswith "tenant-" and Name == "sql-0" and Reason == "Unhealthy"
        | summarize by Namespace, Minute = bin(TimeGenerated, 1m);
        union notRunning, unready
        | summarize BadMinutes = dcount(Minute) by Tenant = Namespace
        | where BadMinutes >= 5
      KQL
    }
  }
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "tenant" {
  for_each = local.alerts

  name                 = "alert-${each.key}"
  resource_group_name  = azurerm_resource_group.main.name
  location             = azurerm_resource_group.main.location
  scopes               = [azurerm_log_analytics_workspace.main.id]
  description          = each.value.description
  severity             = each.value.severity
  evaluation_frequency = each.value.frequency
  window_duration      = each.value.window
  auto_mitigation_enabled = true # resolves itself when the query stops returning rows
  tags                 = local.tags

  criteria {
    query                   = each.value.query
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0

    dimension {
      name     = "Tenant"
      operator = "Include"
      values   = ["*"]
    }

    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.ops.id]
  }

# StorageBlobLogs doesn't exist until the diagnostic setting has sent its first row.
  depends_on = [azurerm_monitor_diagnostic_setting.backup_blobs]
}

# Azure Backup's built-in alerts (job failures, critical operations) fire with no action group.
# This rule attaches ours to every alert from the two vaults, so a failed backup emails someone.
resource "azurerm_monitor_alert_processing_rule_action_group" "backup_vaults" {
  name                 = "apr-backup-vaults-to-ops"
  resource_group_name  = azurerm_resource_group.main.name
  description          = "Route Azure Backup built-in alerts (AKS backup vault, files RSV) to ag-minierp-ops."
  scopes               = [
    azurerm_data_protection_backup_vault.main.id,
    azurerm_recovery_services_vault.files.id,
  ]
  add_action_group_ids = [azurerm_monitor_action_group.ops.id]
  tags                 = local.tags

  condition {
    monitor_service {
      operator = "Equals"
      values   = ["Azure Backup"]
    }
  }
}