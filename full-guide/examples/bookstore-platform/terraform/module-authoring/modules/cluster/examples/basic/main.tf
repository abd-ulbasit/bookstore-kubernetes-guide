# The smallest call: three required inputs, private endpoint, default nodes.
terraform {
  required_version = ">= 1.9.0, < 2.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

module "cluster" {
  source = "../../"

  cluster_name = "example-basic"
  region       = "us-east-1"
  vpc_cidr     = "10.30.0.0/16"
}

output "cluster_name" {
  description = "Name of the cluster the example creates."
  value       = module.cluster.cluster_name
}

output "kubeconfig_command" {
  description = "How to reach the cluster."
  value       = module.cluster.kubeconfig_command
}
