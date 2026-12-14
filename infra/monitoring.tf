locals {
  # What Container Insights sends. Pod/PV inventory and events drive the alerts;
  # InsightsMetrics has PVC usage; Perf has container CPU/memory; ContainerLogV2 has app logs.
  ci_streams = [
    "Microsoft-ContainerLogV2",
    "Microsoft-KubeEvents",
    "Microsoft-KubePodInventory",
    "Microsoft-KubePVInventory",
    "Microsoft-InsightsMetrics",
    "Microsoft-Perf",
  ]
}

resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-${local.name}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  daily_quota_gb      = 1 # cost guard for a lab; production would not cap ingestion
  tags                = local.tags
}

# With MSI auth, the agent only collects what a data collection rule tells it to.
# The oms_agent block does NOT create this rule (az aks enable-addons does), so without it nothing is ingested.
resource "azurerm_monitor_data_collection_rule" "container_insights" {
  name                = "dcr-ci-${azurerm_kubernetes_cluster.main.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags

  destinations {
    log_analytics {
      name                  = "ciworkspace"
      workspace_resource_id = azurerm_log_analytics_workspace.main.id
    }
  }

  data_flow {
    streams      = local.ci_streams
    destinations = ["ciworkspace"]
  }

  data_sources {
    extension {
      name           = "ContainerInsightsExtension"
      extension_name = "ContainerInsights"
      streams        = local.ci_streams
      extension_json = jsonencode({
        dataCollectionSettings = {
          interval               = "1m"
          namespaceFilteringMode = "Include"
          namespaces             = var.monitored_namespaces
          enableContainerLogV2   = true
        }
      })
    }
  }
}

# Links the rule to the cluster. The name must be exactly "ContainerInsightsExtension".
resource "azurerm_monitor_data_collection_rule_association" "container_insights" {
  name                    = "ContainerInsightsExtension"
  target_resource_id      = azurerm_kubernetes_cluster.main.id
  data_collection_rule_id = azurerm_monitor_data_collection_rule.container_insights.id
}