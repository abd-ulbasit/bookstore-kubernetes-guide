# terraform test against a mock azurerm provider: every run is a plan, in
# memory, with no Azure credential and no network call. The mock supplies the
# computed values the plan needs; the provider block of versions.tf is not used.
mock_provider "azurerm" {
  # The provider validates a tenant ID as a UUID, and the mock's random string
  # is not one. Give the one data source the plan reads a real-looking value.
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "22222222-2222-2222-2222-222222222222"
    }
  }
}

variables {
  subscription_id        = "00000000-0000-0000-0000-000000000000"
  cluster_admin_group_id = "11111111-1111-1111-1111-111111111111"
}

run "secure_defaults" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.local_account_disabled == true
    error_message = "local accounts must be disabled: the admin kubeconfig is a credential nobody audits"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.azure_active_directory_role_based_access_control[0].azure_rbac_enabled == true
    error_message = "Azure RBAC for Kubernetes authorisation must be on"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.oidc_issuer_enabled == true && azurerm_kubernetes_cluster.this.workload_identity_enabled == true
    error_message = "the OIDC issuer and Workload ID must both be on"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.network_profile[0].network_plugin == "azure" && azurerm_kubernetes_cluster.this.network_profile[0].network_plugin_mode == "overlay"
    error_message = "the network plugin must be Azure CNI in overlay mode, never kubenet"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.network_profile[0].network_data_plane == "cilium" && azurerm_kubernetes_cluster.this.network_profile[0].network_policy == "cilium"
    error_message = "the Cilium data plane must enforce network policy"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.private_cluster_enabled == true
    error_message = "the API server must be private by default"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.automatic_upgrade_channel == "stable" && azurerm_kubernetes_cluster.this.node_os_upgrade_channel == "NodeImage"
    error_message = "both upgrade channels must be set, with stable for the cluster"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.default_node_pool[0].only_critical_addons_enabled == true
    error_message = "the system pool must carry the CriticalAddonsOnly taint"
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.user.mode == "User"
    error_message = "the second pool must be a user pool"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.node_provisioning_profile[0].mode == "Manual"
    error_message = "node auto-provisioning must be off unless asked for"
  }
  assert {
    condition     = azurerm_federated_identity_credential.catalog.subject == "system:serviceaccount:bookstore:catalog-sa"
    error_message = "the federated credential must trust exactly one ServiceAccount"
  }
  assert {
    condition     = output.pod_ip_blocks == 256
    error_message = "a /16 pod range holds 256 node blocks of /24"
  }
}

run "nat_gateway_egress" {
  command = plan
  variables {
    outbound_type = "userAssignedNATGateway"
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.network_profile[0].outbound_type == "userAssignedNATGateway"
    error_message = "the cluster must use the NAT gateway for egress"
  }
  assert {
    condition     = length(azurerm_subnet_nat_gateway_association.this) == 1
    error_message = "the node subnet must be attached to the NAT gateway, and the cluster depends on that association"
  }
}

run "node_auto_provisioning_on" {
  command = plan
  variables {
    node_auto_provisioning = true
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.node_provisioning_profile[0].mode == "Auto"
    error_message = "node auto-provisioning mode must follow the variable"
  }
}

# Each run below must be refused by a validation block. expect_failures makes
# the refusal the pass condition.

run "refuse_legacy_node_image_channel" {
  command = plan
  variables {
    upgrade_channel = "node-image"
  }
  expect_failures = [var.upgrade_channel]
}

run "refuse_a_pod_range_too_small" {
  command = plan
  variables {
    pod_cidr = "10.244.0.0/22"
  }
  expect_failures = [var.pod_cidr]
}

run "refuse_a_node_subnet_too_small" {
  command = plan
  variables {
    node_subnet_cidr = "10.40.0.0/27"
  }
  expect_failures = [var.node_subnet_cidr]
}

run "refuse_a_public_api_server_with_no_allow_list" {
  command = plan
  variables {
    private_cluster_enabled = false
  }
  expect_failures = [var.api_authorized_ip_ranges]
}

run "refuse_user_defined_routing_without_a_route_table" {
  command = plan
  variables {
    outbound_type = "userDefinedRouting"
  }
  expect_failures = [var.route_table_id]
}

run "public_api_server_with_an_allow_list" {
  command = plan
  variables {
    private_cluster_enabled  = false
    api_authorized_ip_ranges = ["198.51.100.0/24"]
  }
  assert {
    condition     = one(azurerm_kubernetes_cluster.this.api_server_access_profile[*].authorized_ip_ranges) == toset(["198.51.100.0/24"])
    error_message = "the allow list must reach the API server profile"
  }
}
