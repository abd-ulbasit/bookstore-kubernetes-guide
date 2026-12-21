variable "cluster_name" {
  description = "Name of the EKS cluster, unique per account and region. Also the prefix of the VPC name and the value of the karpenter.sh/discovery tag."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$", var.cluster_name))
    error_message = "cluster_name must be 1 to 100 characters of letters, digits, hyphens and underscores, and start with a letter or digit."
  }
}

variable "region" {
  description = "AWS region of the cluster. The caller passes the matching provider; this value only feeds the region and kubeconfig_command outputs."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like us-east-1 or ap-southeast-2."
  }
}

variable "vpc_cidr" {
  description = "CIDR block of the VPC, a /16 to /20. It is split into three public, three private and three intra subnets, so it must not overlap a network you will peer later."
  type        = string

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && try(tonumber(split("/", var.vpc_cidr)[1]) >= 16 && tonumber(split("/", var.vpc_cidr)[1]) <= 20, false)
    error_message = "vpc_cidr must be a valid IPv4 CIDR block with a prefix length from /16 to /20."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version, as MAJOR.MINOR."
  type        = string
  default     = "1.37"

  validation {
    condition     = can(regex("^1\\.[0-9]{2}$", var.kubernetes_version))
    error_message = "kubernetes_version must be a minor version such as 1.37, not a patch version."
  }
}

variable "cluster_endpoint_public_access" {
  description = "Whether the API server has a public endpoint. Private by default: a consumer opts in, and must then say which CIDRs may reach it."
  type        = bool
  default     = false
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public endpoint. Required when cluster_endpoint_public_access is true, and 0.0.0.0/0 is refused."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.cluster_endpoint_public_access_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "Every entry must be a valid CIDR block, and 0.0.0.0/0 is not accepted."
  }

  validation {
    condition     = !var.cluster_endpoint_public_access || length(var.cluster_endpoint_public_access_cidrs) > 0
    error_message = "cluster_endpoint_public_access = true needs at least one entry in cluster_endpoint_public_access_cidrs."
  }
}

variable "system_node_group" {
  description = "Size and shape of the managed node group that runs cluster add-ons. Every attribute is optional and has the default shown."
  type = object({
    instance_types = optional(list(string), ["t3.medium"])
    min_size       = optional(number, 2)
    max_size       = optional(number, 4)
    desired_size   = optional(number, 2)
    disk_size_gb   = optional(number, 30)
  })
  default = {}

  validation {
    condition     = var.system_node_group.min_size <= var.system_node_group.desired_size && var.system_node_group.desired_size <= var.system_node_group.max_size
    error_message = "system_node_group needs min_size <= desired_size <= max_size."
  }
}

variable "common_tags" {
  description = "Tags applied to every resource the module creates."
  type        = map(string)
  default     = {}
}
