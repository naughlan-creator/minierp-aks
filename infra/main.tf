data "azurerm_client_config" "current" {}
data "azurerm_subscription" "current" {}

# Registry, Key Vault and storage names must be globally unique.
resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

locals {
  name   = "minierp-${var.environment}"
  suffix = random_string.suffix.result
  me     = data.azurerm_client_config.current.object_id

  tags = {
    project     = "minierp"
    environment = var.environment
    managed_by  = "terraform"
  }
}

resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = var.location
  tags     = local.tags
}