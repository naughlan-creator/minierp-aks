terraform {
  required_version = ">= 1.9"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  backend "azurerm" {
    resource_group_name  = "rg-minierp-tfstate"
    storage_account_name = "sttfstate55004"
    container_name       = "tfstate"
    key                  = "platform/dev.tfstate"
    use_azuread_auth     = true
  }
}

provider "azurerm" {
  # subscription comes from the ARM_SUBSCRIPTION_ID environment variable
  features {
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
  }
}
