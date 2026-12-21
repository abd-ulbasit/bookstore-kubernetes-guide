# Entra Workload ID for the catalog ServiceAccount: 10.03 section 2d walks the
# same federation with the az CLI. The subject names exactly one ServiceAccount.
resource "azurerm_user_assigned_identity" "catalog" {
  name                = "id-${var.name}-catalog"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_federated_identity_credential" "catalog" {
  name                      = "catalog-fed"
  user_assigned_identity_id = azurerm_user_assigned_identity.catalog.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject                   = "system:serviceaccount:${var.workload_namespace}:${var.workload_service_account}"
}
