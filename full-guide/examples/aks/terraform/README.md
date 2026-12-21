# AKS root for chapter 10.12

An azurerm root for a Standard-tier AKS cluster: Entra ID with Azure RBAC and
local accounts off, Workload ID, Azure CNI Overlay with the Cilium data plane,
a private API server, upgrade channels with maintenance windows, a system pool
and a user pool across three zones, and one federated credential.

The guide never applies it. `labs/10-12.sh` validates it, runs
`tests/aks.tftest.hcl` against a mock `azurerm` provider (no Azure credential)
and scans it with Trivy; see chapter 10.12. To plan it for real, set
`subscription_id` and `cluster_admin_group_id` and sign in with the Azure CLI.
