# The prod environment: its own root, its own state, its own identities.
terraform {
  required_version = "1.14.8"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }

  # State is a Secret, the lock a Lease, both in a namespace that holds nothing
  # else: reading state needs "list secrets", which RBAC grants for a whole
  # namespace. No credential is written here. Each CI job points
  # KUBE_CONFIG_PATH at its own identity, so the same code plans and applies.
  backend "kubernetes" {
    secret_suffix = "bookstore"
    namespace     = "p10-13-state-prod"
  }
}

provider "kubernetes" {}

variable "db_password" {
  type      = string
  sensitive = true
}

module "app" {
  source      = "../../modules/app"
  namespace   = "p10-13-prod"
  db_password = var.db_password
}
