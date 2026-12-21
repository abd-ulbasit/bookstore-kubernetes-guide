output "oidc_issuer_url" {
  value = azurerm_kubernetes_cluster.this.oidc_issuer_url
}

output "catalog_client_id" {
  description = "Goes in the azure.workload.identity/client-id annotation of catalog-sa."
  value       = azurerm_user_assigned_identity.catalog.client_id
}

output "pod_ip_blocks" {
  description = "How many /24 blocks the pod range holds, which is the node limit of the overlay."
  value       = pow(2, 24 - tonumber(split("/", var.pod_cidr)[1]))
}
