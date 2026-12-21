terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.16.0"
    }
  }
}

# Nothing in this root is applied by the guide. The lab runs `terraform
# validate` and `terraform test` against a mock provider, so no Azure
# credential is read. The subscription ID below is required by the provider
# when a plan is made for real; the tests give it a placeholder.
provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}
