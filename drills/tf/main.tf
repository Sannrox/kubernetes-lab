# A tiny Terraform workspace for the drift and lock drills. It manages one ConfigMap in the
# lab cluster and keeps its state in the cluster too (kubernetes backend: state in a Secret,
# lock in a Lease), so it behaves like shared remote state with locking, at no cost.

terraform {
  backend "kubernetes" {
    secret_suffix = "drills"
    namespace     = "drills"
    config_path   = "../../kubeconfig"
  }
  required_providers {
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 2.36" }
  }
}

provider "kubernetes" {
  config_path = "../../kubeconfig"
}

# What the "platform team" wants, as code. The drift drill changes it by hand.
resource "kubernetes_config_map_v1" "platform_settings" {
  metadata {
    name      = "platform-settings"
    namespace = "drills"
  }
  data = {
    log_level = "info"
    replicas  = "1"
    owner     = "platform-team"
  }
}

# Only used by the lock drill: a slow apply that holds the lock long enough to be killed.
variable "run_id" {
  type    = string
  default = "0"
}
variable "sleep_seconds" {
  type    = number
  default = 0
}

resource "terraform_data" "slow_step" {
  triggers_replace = var.run_id
  provisioner "local-exec" {
    command = "sleep ${var.sleep_seconds}"
  }
}
