terraform {
  # A module sets floors, not pins: the root module's lock file pins. The
  # upper bound on the provider is the one the EKS module below requires.
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}
