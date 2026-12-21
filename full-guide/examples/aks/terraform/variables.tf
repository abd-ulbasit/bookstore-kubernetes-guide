variable "subscription_id" {
  type        = string
  description = "The Azure subscription the plan is made against."
}

variable "name" {
  type        = string
  description = "Prefix for every resource name."
  default     = "bookstore"
}

variable "location" {
  type    = string
  default = "westeurope"
}

variable "kubernetes_version" {
  type        = string
  description = "Minor version, for example 1.37. AKS picks the latest GA patch."
  default     = "1.37"
}

variable "cluster_admin_group_id" {
  type        = string
  description = "Object ID of the Entra group that gets the Azure Kubernetes Service RBAC Cluster Admin role."
  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.cluster_admin_group_id))
    error_message = "cluster_admin_group_id must be the object ID (a GUID) of an Entra group."
  }
}

# --- Address plan --------------------------------------------------------

variable "vnet_cidr" {
  type    = string
  default = "10.40.0.0/16"
}

variable "node_subnet_cidr" {
  type        = string
  description = "Node subnet. Azure reserves five addresses in every subnet."
  default     = "10.40.0.0/24"
  validation {
    condition     = pow(2, 32 - tonumber(split("/", var.node_subnet_cidr)[1])) - 5 >= var.system_max_count + var.user_max_count + var.upgrade_headroom_nodes
    error_message = "node_subnet_cidr cannot hold the largest node count plus the upgrade headroom."
  }
}

variable "pod_cidr" {
  type        = string
  description = "Azure CNI Overlay gives every node one /24 of this range."
  default     = "10.244.0.0/16"
  validation {
    condition     = pow(2, 24 - tonumber(split("/", var.pod_cidr)[1])) >= var.system_max_count + var.user_max_count + var.upgrade_headroom_nodes
    error_message = "pod_cidr has fewer /24 blocks than the largest node count plus the upgrade headroom."
  }
}

variable "service_cidr" {
  type        = string
  description = "Smaller than a /12, and not overlapping the pod, node or peered ranges."
  default     = "10.96.0.0/16"
  validation {
    condition     = tonumber(split("/", var.service_cidr)[1]) > 12
    error_message = "service_cidr must be smaller than a /12."
  }
}

variable "upgrade_headroom_nodes" {
  type        = number
  description = "Extra nodes the address plan must hold while an upgrade surges."
  default     = 10
}

# --- Egress ----------------------------------------------------------------

variable "outbound_type" {
  type        = string
  description = "How nodes reach the internet."
  default     = "loadBalancer"
  validation {
    condition     = contains(["loadBalancer", "userAssignedNATGateway", "userDefinedRouting"], var.outbound_type)
    error_message = "outbound_type must be loadBalancer, userAssignedNATGateway or userDefinedRouting for a bring-your-own subnet."
  }
}

variable "route_table_id" {
  type        = string
  description = "Route table with the default route to your firewall. Only for userDefinedRouting."
  default     = null
  validation {
    condition     = var.outbound_type != "userDefinedRouting" || var.route_table_id != null
    error_message = "userDefinedRouting needs a route_table_id: AKS does not build the egress path."
  }
}

# --- API server and upgrades -----------------------------------------------

variable "private_cluster_enabled" {
  type        = bool
  description = "Give the API server a private address only. Set false, with api_authorized_ip_ranges, for a public one."
  default     = true
}

variable "api_authorized_ip_ranges" {
  type        = list(string)
  description = "Source ranges allowed to reach a public API server."
  default     = []
  validation {
    condition     = var.private_cluster_enabled || length(var.api_authorized_ip_ranges) > 0
    error_message = "A public API server needs api_authorized_ip_ranges; otherwise set private_cluster_enabled."
  }
}

variable "upgrade_channel" {
  type        = string
  description = "Cluster auto-upgrade channel. stable keeps the cluster on a supported minor version; patch never moves the minor version. node-image is the legacy channel and is refused."
  default     = "stable"
  validation {
    condition     = contains(["none", "patch", "stable", "rapid"], var.upgrade_channel)
    error_message = "upgrade_channel must be none, patch, stable or rapid."
  }
}

variable "node_os_upgrade_channel" {
  type    = string
  default = "NodeImage"
  validation {
    condition     = contains(["NodeImage", "SecurityPatch"], var.node_os_upgrade_channel)
    error_message = "node_os_upgrade_channel must be NodeImage or SecurityPatch, so nodes keep receiving patches."
  }
}

# --- Node pools ------------------------------------------------------------

variable "node_auto_provisioning" {
  type        = bool
  description = "Let node auto-provisioning (Karpenter) manage nodes instead of the user pool."
  default     = false
}

variable "zones" {
  type    = list(string)
  default = ["1", "2", "3"]
}

variable "system_vm_size" {
  type    = string
  default = "Standard_D4ds_v5"
}

variable "system_max_count" {
  type    = number
  default = 5
}

variable "user_vm_size" {
  type    = string
  default = "Standard_D4ds_v5"
}

variable "user_max_count" {
  type    = number
  default = 20
}

# --- Workload ID ------------------------------------------------------------

variable "workload_namespace" {
  type    = string
  default = "bookstore"
}

variable "workload_service_account" {
  type    = string
  default = "catalog-sa"
}
