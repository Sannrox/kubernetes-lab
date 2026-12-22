# Infrastructure layer: only the cluster. Changes rarely; `tofu apply` never touches the apps.
# Platform and apps are installed with Helm on top (see Makefile), so an app deploy or rollback
# never runs an infrastructure plan, and an app failure cannot leave this state out of step.

resource "kind_cluster" "lab" {
  name           = "lab"
  node_image     = "kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
  wait_for_ready = true
  # Own kubeconfig file so ~/.kube/config is never touched. Use: export KUBECONFIG=$PWD/kubeconfig
  kubeconfig_path = abspath("${path.module}/../kubeconfig")

  # kind cannot hand out real load balancer addresses, so the Mac reaches the gateway through
  # fixed ports: Mac 8443/8088 -> node 30443/30080 -> Envoy's NodePort Service (charts/lab-gateway).
  # Port mappings are fixed at creation: changing them replaces the cluster.
  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"
    node {
      role = "control-plane"
      extra_port_mappings {
        container_port = 30443
        host_port      = 8443
      }
      extra_port_mappings {
        container_port = 30080
        host_port      = 8088
      }
    }
  }
}
