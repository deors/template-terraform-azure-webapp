terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    # azapi is used for preview Azure attributes that hashicorp/azurerm
    # doesn't expose yet (currently: App Service end-to-end encryption,
    # tracked at hashicorp/terraform-provider-azurerm#25126).
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
    # azuread manages the Entra app registrations behind App Service
    # authentication. Authenticates like azurerm (az login locally, OIDC in CI).
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
    # acme and tls issue the custom hostname certificate when main_domain is
    # set; with it unset they make no calls.
    acme = {
      source  = "vancluever/acme"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # All other backend values are injected at init time via -backend-config flags.
  # Run scripts/bootstrap-tfstate-azure.sh from the workshop-platform-eng repository first.
  backend "azurerm" {
    # The state storage account is created with shared-key access disabled, so
    # the backend must authenticate against the blob data plane with Azure AD
    # (locally: the az login identity; in CI: OIDC via ARM_USE_AZUREAD). Needs
    # the Storage Blob Data Contributor role on the state storage account.
    use_azuread_auth = true
  }
}

provider "azurerm" {
  subscription_id = var.subscription_id
  features {
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_key_vaults = true
    }
    # Azure adds resources Terraform does not manage (the Application Insights
    # smart detection alert rule and action group), so `tofu destroy` must be
    # able to delete the group with them inside.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

provider "azapi" {
  subscription_id = var.subscription_id
}

provider "azuread" {}

provider "acme" {
  server_url = var.acme_server_url
}
