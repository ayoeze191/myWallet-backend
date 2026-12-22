terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.14"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }

  # Remote state lives in an Azure Storage blob so CI and your laptop share
  # one source of truth, and Azure's blob lease stops two applies running at
  # once. The values are deliberately absent here ("partial configuration")
  # and come from envs/<env>.backend.hcl at `terraform init` time.
  backend "azurerm" {}
}

# No credentials here. Authentication comes from the environment:
#   - in GitHub Actions: OIDC (ARM_USE_OIDC, ARM_CLIENT_ID, ARM_TENANT_ID,
#     ARM_SUBSCRIPTION_ID are set by the workflow)
#   - on your laptop: your `az login` session (set ARM_SUBSCRIPTION_ID)
provider "azurerm" {
  features {
    resource_group {
      # Azure itself adds a few resources to our resource group that
      # Terraform never created (e.g. the Container Insights data collection
      # rule). With this set to true, `terraform destroy` would refuse to
      # delete the group and the environment would keep costing money. For
      # a dev environment, reliably tearing down beats that safety check.
      prevent_deletion_if_contains_resources = false
    }
  }
}
