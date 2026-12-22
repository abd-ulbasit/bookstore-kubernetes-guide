################################################################################
# variables.tf — parent-level inputs for the multi-region instantiation.
################################################################################

variable "regions" {
  description = "List of AWS regions to instantiate the cluster in. Each must support EKS 1.37 and the AL2023 EKS-optimized AMI. Default mirrors a common 3-region active-active footprint. Only regions with provider aliases declared in main.tf are accepted — to add more, extend main.tf AND the validation list below."
  type        = list(string)
  default     = ["us-east-1", "eu-west-1", "ap-southeast-1"]

  validation {
    condition     = length(var.regions) >= 1 && length(var.regions) <= 8
    error_message = "regions must contain between 1 and 8 entries."
  }

  # Static-provider constraint: every region in this list must have a
  # `provider "aws"` block declared in main.tf with a matching alias.
  # main.tf ships with 5 aliases (us-east-1, eu-west-1, ap-southeast-1,
  # us-west-2, ap-south-1). If you need another region, add a provider
  # block + module instance in main.tf, then append the region here.
  validation {
    condition = alltrue([
      for r in var.regions : contains(
        [
          "us-east-1",
          "eu-west-1",
          "ap-southeast-1",
          "us-west-2",
          "ap-south-1",
        ],
        r,
      )
    ])
    error_message = "Only these regions have provider aliases declared in main.tf: us-east-1, eu-west-1, ap-southeast-1, us-west-2, ap-south-1. To support more, add another provider \"aws\" block in main.tf with the appropriate alias, then extend this validation list."
  }
}

variable "cluster_name" {
  description = "Base cluster name. The per-region cluster is named <cluster_name>-<region>."
  type        = string
  default     = "bookstore-platform"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,32}[a-z0-9]$", var.cluster_name))
    error_message = "cluster_name must be 3-34 chars, lowercase alphanumeric or hyphen."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Same across all regions; bump in lockstep."
  type        = string
  default     = "1.37"
}

variable "vpc_cidrs_by_region" {
  description = "Per-region VPC CIDR. MUST NOT overlap if you plan to peer or transit-gateway the VPCs later. Defaults are non-overlapping /16s."
  type        = map(string)
  default = {
    "us-east-1"      = "10.10.0.0/16"
    "eu-west-1"      = "10.20.0.0/16"
    "ap-southeast-1" = "10.30.0.0/16"
    "us-west-2"      = "10.40.0.0/16"
    "ap-south-1"     = "10.50.0.0/16"
  }
}

variable "tags" {
  description = "Tags merged into every resource."
  type        = map(string)
  default = {
    Project = "bookstore-platform"
    Managed = "terraform"
  }
}

variable "cluster_endpoint_public_access" {
  description = "Whether each region's EKS API server is reachable from the public internet. Defaults to true so kubeconfig works from operator laptops, limited to cluster_endpoint_public_access_cidrs; flip to false for production and rely on a bastion/VPN."
  type        = bool
  default     = true
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint in every region. There is no default: give your own egress range, for example [\"203.0.113.7/32\"]. A prefix shorter than /8 (0.0.0.0/0, ::/0, or two /1 halves) is refused unless allow_public_endpoint_from_any_address is true."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.cluster_endpoint_public_access_cidrs : can(cidrhost(c, 0))])
    error_message = "Every entry must be a valid CIDR block, such as 203.0.113.7/32."
  }

  validation {
    condition     = !var.cluster_endpoint_public_access || length(var.cluster_endpoint_public_access_cidrs) > 0
    error_message = "The public EKS endpoint needs your own range. Set cluster_endpoint_public_access_cidrs, for example [\"203.0.113.7/32\"], or set cluster_endpoint_public_access = false."
  }

  validation {
    condition = (
      var.allow_public_endpoint_from_any_address ||
      alltrue([for c in var.cluster_endpoint_public_access_cidrs : try(tonumber(split("/", c)[1]) >= 8, false)])
    )
    error_message = "A prefix shorter than /8 (such as 0.0.0.0/0 or ::/0) opens the API server to much or all of the internet. Give a narrower range, or set allow_public_endpoint_from_any_address = true and accept that."
  }

  # A stack tagged prod or production refuses a prefix shorter than /8 even
  # with the override above set. The length is compared as a number, because
  # cidrhost also accepts spellings such as /00.
  validation {
    condition = !(
      var.cluster_endpoint_public_access &&
      anytrue([for c in var.cluster_endpoint_public_access_cidrs : try(tonumber(split("/", c)[1]) < 8, false)]) &&
      contains(["prod", "production"], lower(lookup(var.tags, "Environment", "")))
    )
    error_message = "tags.Environment is prod/production but the public EKS endpoint allows a prefix shorter than /8. Set cluster_endpoint_public_access = false, or narrow cluster_endpoint_public_access_cidrs to your VPN/office egress ranges."
  }
}

variable "allow_public_endpoint_from_any_address" {
  description = "Lets cluster_endpoint_public_access_cidrs hold a prefix shorter than /8, such as 0.0.0.0/0 or ::/0, which puts the API server in front of the whole internet. Leave it false. It has no effect on a stack tagged prod or production."
  type        = bool
  default     = false
}

variable "enable_vpc_flow_logs" {
  description = "Send VPC Flow Logs to CloudWatch Logs in every region. null (the default) turns them on when tags.Environment is prod or production. They cost money per gigabyte of log data: $0.67/GB in ap-south-1 for the first 10 TB a month (AWS price list published 2026-12-17), plus storage."
  type        = bool
  default     = null
}

variable "vpc_flow_log_retention_in_days" {
  description = "Days to keep VPC Flow Logs in CloudWatch Logs. Must be a retention value CloudWatch accepts, such as 30, 90 or 365."
  type        = number
  default     = 30
}
