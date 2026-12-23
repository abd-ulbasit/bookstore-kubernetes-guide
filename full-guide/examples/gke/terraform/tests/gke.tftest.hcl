# Offline tests for the GKE root in this directory. Run them with
#
#   terraform init -input=false -lockfile=readonly && terraform test
#
# `mock_provider "google"` replaces the Google provider for the whole file, so
# no run reaches a Google API and no credentials are read. The provider
# plugin is still downloaded by `terraform init`, because the mock needs its
# schema. Every run below sets `command = plan` except the two that need an
# object's computed value, which apply in memory against the mock.
#
# What a pass means: the configuration produces the settings below. It does
# not mean GKE accepts them; only a real cluster shows that.

mock_provider "google" {}

variables {
  project_id       = "example-project"
  authorized_cidrs = ["203.0.113.7/32"]
}

run "cluster_defaults_are_the_hardened_ones" {
  command = plan

  assert {
    condition     = google_container_cluster.lab.workload_identity_config[0].workload_pool == "example-project.svc.id.goog"
    error_message = "Workload Identity must be on, with the project's pool"
  }
  assert {
    condition     = google_container_cluster.lab.datapath_provider == "ADVANCED_DATAPATH"
    error_message = "the cluster must use Dataplane V2"
  }
  assert {
    condition     = google_container_cluster.lab.release_channel[0].channel == "REGULAR"
    error_message = "the cluster must be enrolled in a release channel"
  }
  assert {
    condition     = google_container_cluster.lab.deletion_protection == false
    error_message = "the lab cluster must be destroyable"
  }
  assert {
    condition     = toset(google_container_cluster.lab.logging_config[0].enable_components) == toset(["SYSTEM_COMPONENTS"])
    error_message = "log only system components, workload logs are billed per GiB"
  }
  assert {
    condition     = google_container_cluster.lab.master_authorized_networks_config[0].gcp_public_cidrs_access_enabled == false
    error_message = "Google Cloud public addresses must not reach the control plane"
  }
  assert {
    condition = (
      google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_authenticated == false &&
      google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_unauthenticated == false
    )
    error_message = "system:authenticated and system:unauthenticated must not hold insecure bindings"
  }
}

run "nodes_are_shielded_and_use_the_metadata_server_of_workload_identity" {
  # apply, in memory against the mock: the service account's e-mail address is
  # computed, so a plan cannot compare it with the pool's setting
  command = apply

  assert {
    condition     = google_container_node_pool.primary.node_config[0].workload_metadata_config[0].mode == "GKE_METADATA"
    error_message = "node pods must reach the GKE metadata server, not the VM's"
  }
  assert {
    condition = (
      google_container_node_pool.primary.node_config[0].shielded_instance_config[0].enable_secure_boot &&
      google_container_node_pool.primary.node_config[0].shielded_instance_config[0].enable_integrity_monitoring
    )
    error_message = "nodes must be shielded VMs with secure boot"
  }
  assert {
    condition     = google_container_node_pool.primary.node_config[0].service_account == google_service_account.nodes.email
    error_message = "nodes must run as the dedicated service account, not the Compute Engine default"
  }
}

run "subnet_and_node_image_are_what_the_file_states" {
  command = plan

  assert {
    condition     = google_compute_subnetwork.lab.private_ip_google_access == true
    error_message = "Private Google Access must be stated on the subnet"
  }
  assert {
    condition = (
      length(google_compute_subnetwork.lab.log_config) == 1 &&
      google_compute_subnetwork.lab.log_config[0].flow_sampling == 0.1 &&
      google_compute_subnetwork.lab.log_config[0].aggregation_interval == "INTERVAL_10_MIN"
    )
    error_message = "flow logs must be on, at 10 percent sampling and a 10 minute interval"
  }
  assert {
    condition     = google_container_node_pool.primary.node_config[0].image_type == "COS_CONTAINERD"
    error_message = "the nodes must run Container-Optimized OS with containerd"
  }
}

run "flow_logs_can_be_left_off_a_new_subnet" {
  command = plan

  variables {
    enable_flow_logs = false
  }

  assert {
    condition     = length(google_compute_subnetwork.lab.log_config) == 0
    error_message = "enable_flow_logs = false must send no log_config"
  }
}

run "default_is_a_public_node_cluster_with_no_nat_and_no_extras" {
  command = plan

  assert {
    condition     = length(google_compute_router_nat.nat) == 0 && length(google_compute_router.nat) == 0
    error_message = "no NAT without private nodes"
  }
  assert {
    condition     = length(google_container_cluster.lab.private_cluster_config) == 0
    error_message = "private nodes are off by default"
  }
  assert {
    condition     = length(google_container_cluster.lab.binary_authorization) == 0 && length(google_container_cluster.lab.database_encryption) == 0
    error_message = "Binary Authorization and application-layer Secret encryption are opt-in"
  }
  assert {
    condition     = length(google_container_node_pool.gpu) == 0 && length(google_billing_budget.lab) == 0
    error_message = "no GPU pool and no budget unless asked for"
  }
}

run "private_nodes_bring_cloud_nat_with_them" {
  command = plan

  variables {
    private_nodes = true
  }

  assert {
    condition     = google_container_cluster.lab.private_cluster_config[0].enable_private_nodes
    error_message = "the cluster must create private nodes"
  }
  assert {
    condition     = google_container_node_pool.primary.network_config[0].enable_private_nodes
    error_message = "the node pool must create private nodes"
  }
  assert {
    condition     = length(google_compute_router_nat.nat) == 1 && google_compute_router_nat.nat[0].nat_ip_allocate_option == "AUTO_ONLY"
    error_message = "private nodes need one Cloud NAT gateway or they cannot pull images"
  }
}

run "binary_authorization_and_kms_when_asked_for" {
  command = plan

  variables {
    enable_binauthz = true
    secrets_kms_key = "projects/example-project/locations/asia-south1/keyRings/lab/cryptoKeys/secrets"
  }

  assert {
    condition     = google_container_cluster.lab.binary_authorization[0].evaluation_mode == "PROJECT_SINGLETON_POLICY_ENFORCE"
    error_message = "Binary Authorization must enforce the project policy"
  }
  assert {
    condition     = google_container_cluster.lab.database_encryption[0].state == "ENCRYPTED"
    error_message = "Secrets must be encrypted with the key"
  }
}

run "gpu_pool_scales_from_zero_and_is_tainted" {
  command = plan

  variables {
    enable_gpu_pool = true
  }

  assert {
    condition     = google_container_node_pool.gpu[0].autoscaling[0].min_node_count == 0
    error_message = "the GPU pool must scale to zero"
  }
  assert {
    condition     = anytrue([for t in google_container_node_pool.gpu[0].node_config[0].taint : t.key == "nvidia.com/gpu" && t.effect == "NO_SCHEDULE"])
    error_message = "GPU nodes must repel Pods that do not ask for a GPU"
  }
  assert {
    condition     = google_container_node_pool.gpu[0].node_config[0].image_type == "COS_CONTAINERD"
    error_message = "the GPU nodes must run Container-Optimized OS with containerd"
  }
}

run "budget_has_three_thresholds_and_reads_the_project_number" {
  command = apply

  variables {
    billing_account_id = "000000-000000-000000"
  }

  assert {
    condition     = length(google_billing_budget.lab) == 1 && length(google_billing_budget.lab[0].threshold_rules) == 3
    error_message = "the budget alerts at 50, 90 and 100 percent"
  }
  assert {
    condition     = length(google_billing_budget.lab[0].budget_filter[0].projects) == 1
    error_message = "the budget is filtered to one project"
  }
}

run "an_empty_authorized_networks_list_is_refused_before_planning" {
  command = plan

  variables {
    authorized_cidrs = []
  }

  expect_failures = [var.authorized_cidrs]
}

run "a_cluster_name_that_breaks_the_service_account_id_limit_is_refused" {
  command = plan

  variables {
    cluster_name = "a-cluster-name-that-is-far-too-long"
  }

  expect_failures = [var.cluster_name]
}
