# Identity that GitHub Actions signs in as. No secret: it is trusted via OIDC federation.
resource "azurerm_user_assigned_identity" "github" {
  name                = "id-github-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# Trust tokens from GitHub, but only for workflows running on the main branch of this repo.
resource "azurerm_federated_identity_credential" "github_main" {
  name                = "github-main"
  parent_id           = azurerm_user_assigned_identity.github.id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = "https://token.actions.githubusercontent.com"
  subject             = "repo:${local.github_subject_repo}:ref:refs/heads/main"
}

# Least privilege: CI can push images to this registry, nothing else.
resource "azurerm_role_assignment" "github_acr_push" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPush"
  principal_id         = azurerm_user_assigned_identity.github.principal_id
}

locals {
  github_owner = split("/", var.github_repo)[0]
  github_name  = split("/", var.github_repo)[1]
  # GitHub's OIDC subject pins immutable IDs: owner@ownerId/repo@repoId
  github_subject_repo = "${local.github_owner}@${var.github_owner_id}/${local.github_name}@${var.github_repo_id}"
}