################################################################################
# example.tfvars — copy to a private file (NOT committed, see .gitignore) and
# override the values that matter for your account/region. Then:
#
#   terraform plan  -var-file=my.tfvars
#   terraform apply -var-file=my.tfvars
#
# One file per environment (dev.tfvars, prod.tfvars, ...), each paired with
# its OWN state (a separate backend key, and for prod ideally a separate
# bucket in a separate account). Editing variables.tf defaults instead
# would make every environment share one state. See
# docs/adr/0008-state-per-environment-and-region.md for the layout.
################################################################################

# REQUIRED: pick an AWS region close to your users. ap-south-1 matches the
# variable default, backend-s3.tf.example and the breakglass policy's region
# allowlist; if you change it here, change it there too.
region = "ap-south-1"

# Cluster name doubles as the Karpenter discovery tag and the IAM role prefix.
# Must be unique per AWS account+region.
cluster_name = "bookstore-platform"

# Pinned Kubernetes version. The standard-support window for 1.37 ends
# 2027-12-01; see README §3 for the bump procedure.
kubernetes_version = "1.37"

# Network sizing. 3 AZ + /16 VPC is overkill for dev but matches production.
az_count = 3
vpc_cidr = "10.0.0.0/16"

# Cost knob: single NAT saves ~$33/month per omitted NAT. Flip to false in
# production so a single-AZ NAT failure doesn't take down the cluster.
single_nat_gateway = true

# REQUIRED: the addresses that may reach the public EKS API endpoint. There is
# no default. Uncomment the line and put your own egress address in it (find it
# with `curl https://checkip.amazonaws.com`), or export
# TF_VAR_cluster_endpoint_public_access_cidrs instead. 203.0.113.7 is a
# documentation address and reaches nothing. For production, set
# cluster_endpoint_public_access = false.
cluster_endpoint_public_access = true
# cluster_endpoint_public_access_cidrs = ["203.0.113.7/32"]

# System node group — tiny, hosts Karpenter / LB controller / CoreDNS / etc.
# Application pods land on Karpenter-provisioned nodes.
system_node_instance_types = ["t3.medium"]
system_node_desired_size   = 2
system_node_min_size       = 2
system_node_max_size       = 4

# Karpenter NodePools.
enable_spot_pool = true # Set false for steady-state production workloads.

# Extras.
enable_lb_controller  = true
enable_metrics_server = true

# Tags applied on top of locals.common_tags.
tags = {
  Owner       = "platform-team"
  Environment = "dev"
  CostCenter  = "engineering"
}
