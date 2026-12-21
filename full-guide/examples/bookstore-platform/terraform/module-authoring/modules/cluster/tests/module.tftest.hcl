# Tests for the cluster module, runnable with no AWS account. Each mock_provider
# replaces a real provider, so nothing here can reach AWS. The mock_data blocks
# are what the AWS provider would read from an account, written down once; they
# are the one part a module author has to maintain beside the module.
mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"] }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/mock"
      user_id    = "AIDAMOCK"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition          = "aws"
      dns_suffix         = "amazonaws.com"
      reverse_dns_prefix = "com.amazonaws"
    }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  # OpenTofu fills a computed string with random text at plan time, and the
  # provider rejects that as an ARN. Terraform leaves it unknown, so it needs
  # no default; giving one keeps the file working under both.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/mock" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:us-east-1:123456789012:cluster/mock"
      endpoint              = "https://mock.gr7.us-east-1.eks.amazonaws.com"
      certificate_authority = [{ data = "bW9jaw==" }]
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-1.amazonaws.com/id/MOCK" }] }]
    }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "null" {}
mock_provider "cloudinit" {}

# One run per example under examples/: each must plan without an account, and
# asserts what a consumer reads from it.
run "basic_example" {
  command = plan

  module {
    source = "./examples/basic"
  }

  assert {
    condition     = output.cluster_name == "example-basic"
    error_message = "the basic example must name its cluster example-basic"
  }

  assert {
    condition     = startswith(output.kubeconfig_command, "aws eks update-kubeconfig --region us-east-1 --name ")
    error_message = "kubeconfig_command must be an aws eks update-kubeconfig command for the region"
  }
}

run "complete_example" {
  command = plan

  module {
    source = "./examples/complete"
  }

  assert {
    condition     = output.vpc_cidr_block == "10.40.0.0/18" && output.region == "eu-west-1"
    error_message = "the complete example must pass its VPC CIDR and region through"
  }
}

# The module's own interface. The validation basics are 10.07 Part 3; this adds
# the rule that reads two variables at once.
run "defaults_plan" {
  command = plan

  variables {
    cluster_name = "interface-test"
    region       = "us-east-1"
    vpc_cidr     = "10.50.0.0/16"
  }

  assert {
    condition     = output.region == "us-east-1" && output.cluster_name == "interface-test"
    error_message = "the defaults must plan and echo the region and name"
  }
}

run "public_endpoint_without_cidrs_is_refused" {
  command = plan

  variables {
    cluster_name                   = "interface-test"
    region                         = "us-east-1"
    vpc_cidr                       = "10.50.0.0/16"
    cluster_endpoint_public_access = true
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}

run "open_world_cidr_is_refused" {
  command = plan

  variables {
    cluster_name                         = "interface-test"
    region                               = "us-east-1"
    vpc_cidr                             = "10.50.0.0/16"
    cluster_endpoint_public_access       = true
    cluster_endpoint_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}
