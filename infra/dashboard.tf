# Per-tenant dashboard: an Azure Monitor workbook over the same workspace and queries as the alerts.
# Workbook names must be GUIDs; random_uuid keeps it stable across applies.
resource "random_uuid" "dashboard" {}

locals {
  workspace_id_lc = lower(azurerm_log_analytics_workspace.main.id) # Azure stores it lower-case

  # Fields every query panel shares: KQL against our Log Analytics workspace.
  wb_query = {
    version                 = "KqlItem/1.0"
    queryType               = 0
    resourceType            = "microsoft.operationalinsights/workspaces"
    crossComponentResources = [local.workspace_id_lc]
    size                    = 0
  }

  # Charts follow the Time range picker; "Health now" always looks back a day.
  wb_time  = { timeContextFromParameter = "TimeRange", timeContext = { durationMs = 86400000 } }
  wb_1day  = { timeContext = { durationMs = 86400000 } }
}

resource "azurerm_application_insights_workbook" "tenants" {
  name                = random_uuid.dashboard.result
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  display_name        = "MiniERP tenant health"
  source_id           = local.workspace_id_lc # shows under the workspace's Workbooks
  category            = "workbook"
  tags                = local.tags

  data_json = jsonencode({
    version             = "Notebook/1.0"
    fallbackResourceIds = [local.workspace_id_lc]
    items = [
      {
        type = 9 # parameters
        name = "parameters"
        content = {
          version = "KqlParameterItem/1.0"
          parameters = [
            merge(local.wb_query, {
              id          = "5d3c1f0e-6a0b-4c55-9d1e-2b7f0c9a1e01"
              version     = "KqlParameterItem/1.0"
              name        = "Tenant"
              type        = 2 # dropdown
              isRequired  = true
              query       = "KubePodInventory | where Namespace startswith 'tenant-' | distinct Namespace | order by Namespace asc"
              value       = var.monitored_namespaces[0]
              timeContext = { durationMs = 604800000 } # tenants seen in the last 7 days
            }),
            {
              id         = "5d3c1f0e-6a0b-4c55-9d1e-2b7f0c9a1e02"
              version    = "KqlParameterItem/1.0"
              name       = "TimeRange"
              label      = "Time range"
              type       = 4
              isRequired = true
              value      = { durationMs = 86400000 }
              typeSettings = {
                allowCustom = true
                selectableValues = [
                  { durationMs = 3600000 }, { durationMs = 14400000 }, { durationMs = 43200000 },
                  { durationMs = 86400000 }, { durationMs = 604800000 }
                ]
              }
            }
          ]
        }
      },

      {
        type        = 3 # query
        name        = "health"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_1day, {
          title         = "Health now ({Tenant})"
          visualization = "table"
          query         = <<-KQL
            let T = "{Tenant}";
            let sqlRow = KubePodInventory | where Namespace == T and Name == "sql-0" | summarize arg_max(TimeGenerated, PodStatus, ContainerStatus) | project Check = "SQL (sql-0)", Value = strcat(PodStatus, " / ", ContainerStatus), Ok = PodStatus == "Running" and ContainerStatus == "running";
            let apiRow = KubePodInventory | where Namespace == T and ControllerKind == "ReplicaSet" and Name startswith "api-" | where TimeGenerated > ago(5m) | summarize arg_max(TimeGenerated, PodStatus, ContainerStatus) by Name | summarize Running = countif(PodStatus == "Running" and ContainerStatus == "running"), Total = count() | project Check = "API pods running", Value = strcat(Running, " of ", Total), Ok = Running > 0;
            let blobs = StorageBlobLogs | where OperationName == "PutBlockList" and StatusText == "Success" | extend p = split(tostring(parse_url(Uri).Path), "/") | where tostring(p[1]) == T | summarize Last = max(TimeGenerated) by Kind = tostring(p[2]);
            let fullRow = blobs | where Kind == "full" | project Check = "Last full backup", Value = strcat(round((now() - Last) / 1h, 1), " h ago"), Ok = Last > ago(25h);
            let logRow = blobs | where Kind == "log" | project Check = "Last log backup", Value = strcat(round((now() - Last) / 1h, 1), " h ago"), Ok = Last > ago(30m);
            let diskRow = InsightsMetrics | where Name == "pvUsedBytes" | extend t = todynamic(Tags) | where tostring(t.pvcNamespace) == T | summarize arg_max(TimeGenerated, Val, Cap = todouble(t.pvCapacityBytes)) by Pvc = tostring(t.pvcName) | extend Pct = round(100.0 * Val / Cap, 1) | project Check = strcat("Disk ", Pvc), Value = strcat(Pct, "%"), Ok = Pct <= 80;
            union sqlRow, apiRow, fullRow, logRow, diskRow
            | project Check, Value, State = iff(Ok, "OK", "Problem")
          KQL
          gridSettings = {
            formatters = [{
              columnMatch = "State"
              formatter   = 18 # thresholds: icon per value
              formatOptions = {
                thresholdsOptions = "icons"
                thresholdsGrid = [
                  { operator = "==", thresholdValue = "OK", representation = "success", text = "{0}" },
                  { operator = "Default", representation = "failed", text = "{0}" }
                ]
              }
            }]
          }
        })
      },

      {
        type        = 3
        name        = "backups"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_time, {
          title         = "Backup files landed per hour (full / log)"
          visualization = "barchart"
          query         = <<-KQL
            StorageBlobLogs
            | where OperationName == "PutBlockList" and StatusText == "Success"
            | extend p = split(tostring(parse_url(Uri).Path), "/")
            | where tostring(p[1]) == "{Tenant}"
            | summarize Files = count() by bin(TimeGenerated, 1h), Kind = tostring(p[2])
          KQL
        })
      },

      {
        type        = 3
        name        = "sql-availability"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_time, {
          title         = "SQL availability (% of minutes running, per 15 min)"
          visualization = "timechart"
          query         = <<-KQL
            KubePodInventory
            | where Namespace == "{Tenant}" and Name == "sql-0"
            | summarize Up = max(toint(PodStatus == "Running" and ContainerStatus == "running")) by bin(TimeGenerated, 1m)
            | summarize UpPct = round(100.0 * avg(Up), 0) by bin(TimeGenerated, 15m)
          KQL
        })
      },

      {
        type        = 3
        name        = "disk"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_time, {
          title         = "Disk usage % (alert at 80)"
          visualization = "timechart"
          query         = <<-KQL
            InsightsMetrics
            | where Name == "pvUsedBytes"
            | extend t = todynamic(Tags)
            | where tostring(t.pvcNamespace) == "{Tenant}"
            | summarize PctUsed = round(max(100.0 * Val / todouble(t.pvCapacityBytes)), 1) by bin(TimeGenerated, 15m), Pvc = tostring(t.pvcName)
          KQL
        })
      },

      {
        type        = 3
        name        = "cpu"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_time, {
          title         = "CPU (millicores) by pod"
          visualization = "timechart"
          query         = <<-KQL
            let pods = KubePodInventory | where Namespace == "{Tenant}" and (Name == "sql-0" or Name startswith "api-") | distinct PodUid, Pod = Name;
            Perf
            | where ObjectName == "K8SContainer" and CounterName == "cpuUsageNanoCores"
            | extend PodUid = tostring(split(InstanceName, "/")[-2])
            | join kind=inner pods on PodUid
            | summarize Millicores = round(avg(CounterValue) / 1000000, 0) by bin(TimeGenerated, 5m), Pod
          KQL
        })
      },

      {
        type        = 3
        name        = "memory"
        customWidth = "50"
        content = merge(local.wb_query, local.wb_time, {
          title         = "Memory working set (MiB) by pod"
          visualization = "timechart"
          query         = <<-KQL
            let pods = KubePodInventory | where Namespace == "{Tenant}" and (Name == "sql-0" or Name startswith "api-") | distinct PodUid, Pod = Name;
            Perf
            | where ObjectName == "K8SContainer" and CounterName == "memoryWorkingSetBytes"
            | extend PodUid = tostring(split(InstanceName, "/")[-2])
            | join kind=inner pods on PodUid
            | summarize MiB = round(avg(CounterValue) / 1048576, 0) by bin(TimeGenerated, 5m), Pod
          KQL
        })
      },

      {
        type = 3
        name = "warnings"
        content = merge(local.wb_query, local.wb_time, {
          title         = "Warning events (most recent first)"
          visualization = "table"
          query         = <<-KQL
            KubeEvents
            | where Namespace == "{Tenant}" and KubeEventType == "Warning"
            | summarize Count = count(), Last = max(TimeGenerated), Message = take_any(Message) by Object = Name, Reason
            | order by Last desc
          KQL
        })
      }
    ]
  })
}

output "dashboard_name" {
  value = azurerm_application_insights_workbook.tenants.display_name
}