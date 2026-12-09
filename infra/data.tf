# Tenant data (SQL disks, documents shares, backup snapshots) lives here, NOT in the AKS-managed
# node resource group, so it survives the cluster being deleted or replaced (breakage-log Issue 11).
resource "azurerm_resource_group" "data" {
  name     = "rg-${local.name}-data"
  location = var.location
  tags     = local.tags
}

# The CSI drivers act as the cluster's control-plane identity. They need rights to create
# disks, storage accounts and shares here (Storage Account Contributor alone doesn't cover disks).
resource "azurerm_role_assignment" "aks_data_contributor" {
  scope                = azurerm_resource_group.data.id
  role_definition_name = "Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}