# Control-plane identity. User-assigned so we can grant it rights on the subnet BEFORE the cluster exists.
resource "azurerm_user_assigned_identity" "aks" {
  name                = "id-aks-${local.name}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

resource "azurerm_role_assignment" "aks_network" {
  scope                = azurerm_subnet.aks.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

resource "azurerm_kubernetes_cluster" "main" {
  name                = "aks-${local.name}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  dns_prefix          = "aks-${local.name}"
  node_resource_group = "rg-${local.name}-nodes"
  kubernetes_version  = var.kubernetes_version
  sku_tier            = "Free" # production: "Standard" (uptime SLA)

  automatic_upgrade_channel = "patch"
  node_os_upgrade_channel   = "NodeImage"

  # Identity & access: Entra ID login + Azure RBAC, no shared admin kubeconfig.
  local_account_disabled = true
  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.current.tenant_id
  }

  # Pods get their own Azure identities (used for Key Vault per tenant).
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks.id]
  }

  default_node_pool {
    name                        = "system"
    vm_size                     = var.node_vm_size
    node_count                  = var.node_count
    zones                       = var.zones
    vnet_subnet_id              = azurerm_subnet.aks.id
    os_disk_size_gb             = 64
    temporary_name_for_rotation = "systemtmp"

    upgrade_settings {
      max_surge = "1"
    }
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    pod_cidr            = "10.244.0.0/16"
    service_cidr        = "10.20.0.0/16"
    dns_service_ip      = "10.20.0.10"
    load_balancer_sku   = "standard"
  }

  key_vault_secrets_provider {
    secret_rotation_enabled = true
  }

  oms_agent {
    log_analytics_workspace_id      = azurerm_log_analytics_workspace.main.id
    msi_auth_for_monitoring_enabled = true
  }

  tags = local.tags

  depends_on = [azurerm_role_assignment.aks_network]

  # Node OS / image upgrades only in this window. Otherwise AKS can replace every node
  # the moment the cluster starts (breakage-log Issue 16).
  maintenance_window_node_os {
    frequency   = "Weekly"
    interval    = 1
    day_of_week = "Sunday"
    start_time  = "22:00"
    duration    = 4
    utc_offset  = "+00:00"
  }
}

# You, as cluster admin, via Entra ID.
resource "azurerm_role_assignment" "me_aks_admin" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = local.me
}

# Tenant workloads (SQL, API) run here, away from the system pool's add-ons.
# One node per zone: each tenant's SQL disk is zonal, so its zone must always have a tenant node.
# Tainted so only pods that tolerate workload=tenants (our chart's SQL and API) are scheduled here.
resource "azurerm_kubernetes_cluster_node_pool" "tenants" {
  name                  = "tenants"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main.id
  mode                  = "User"
  vm_size               = var.node_vm_size
  node_count            = length(var.zones) # one per zone
  zones                 = var.zones
  vnet_subnet_id        = azurerm_subnet.aks.id
  os_disk_size_gb       = 64
  node_taints           = ["workload=tenants:NoSchedule"]
  tags                  = local.tags

  upgrade_settings {
    max_surge = "1"
  }
}