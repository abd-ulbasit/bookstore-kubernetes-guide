# Every input set: a public endpoint limited to one documentation range
# (TEST-NET-3), a bigger node group and tags.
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
  region = "eu-west-1"
}

module "cluster" {
  source = "../../"

  cluster_name       = "example-complete"
  region             = "eu-west-1"
  vpc_cidr           = "10.40.0.0/18"
  kubernetes_version = "1.37"

  cluster_endpoint_public_access       = true
  cluster_endpoint_public_access_cidrs = ["203.0.113.0/24"]

  system_node_group = {
    instance_types = ["m6i.large"]
    min_size       = 3
    desired_size   = 3
    max_size       = 6
    disk_size_gb   = 50
  }

  common_tags = {
    owner       = "platform"
    environment = "example"
  }
}

output "region" {
  description = "Region of the cluster."
  value       = module.cluster.region
}

output "vpc_cidr_block" {
  description = "CIDR block of the VPC."
  value       = module.cluster.vpc_cidr_block
}
