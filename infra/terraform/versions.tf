terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
    }
  }

  # State is local by default: simplest for a single-person project, and it
  # never contains passwords (the VM uses SSH keys only). To share state or
  # use it from CI, switch to an Azure Storage backend; see docs/deployment.md.
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}
