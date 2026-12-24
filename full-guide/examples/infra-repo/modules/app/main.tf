# What one environment holds. The namespace itself, its Pod Security labels
# and the two CI identities are bootstrap: the cluster owner applies them
# (bootstrap/), so no pipeline identity can change its own permissions.

variable "namespace" {
  type = string
}

variable "log_level" {
  type    = string
  default = "info"
}

# The lab passes a made-up value. It lands in the state and in every saved
# plan, which is what chapter 10.13 shows.
variable "db_password" {
  type      = string
  sensitive = true
}

resource "kubernetes_config_map_v1" "settings" {
  metadata {
    name      = "settings"
    namespace = var.namespace
  }
  data = {
    log_level = var.log_level
    page_size = "20"
  }
}

resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "db"
    namespace = var.namespace
  }
  data = {
    password = var.db_password
  }
}

resource "kubernetes_persistent_volume_claim_v1" "orders" {
  # kind's default StorageClass binds a claim only when a Pod uses it, so
  # waiting for "Bound" here would wait until the apply times out.
  wait_until_bound = false

  metadata {
    name      = "orders"
    namespace = var.namespace
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "64Mi"
      }
    }
  }
}
