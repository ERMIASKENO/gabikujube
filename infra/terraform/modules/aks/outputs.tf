output "id" {
  value = azurerm_kubernetes_cluster.this.id
}

output "name" {
  value = azurerm_kubernetes_cluster.this.name
}

output "fqdn" {
  description = "API server address (private FQDN for private clusters)."
  value       = var.private_cluster_enabled ? azurerm_kubernetes_cluster.this.private_fqdn : azurerm_kubernetes_cluster.this.fqdn
}

output "kubernetes_version" {
  description = "Version the control plane is running right now, including the patch."
  value       = azurerm_kubernetes_cluster.this.current_kubernetes_version
}

output "oidc_issuer_url" {
  description = "Used as the issuer for every workload federated credential."
  value       = azurerm_kubernetes_cluster.this.oidc_issuer_url
}

output "kubelet_object_id" {
  description = "Kubelet identity; gets AcrPull on the registry."
  value       = one(azurerm_kubernetes_cluster.this.kubelet_identity[*].object_id)
}

output "cluster_identity_principal_id" {
  description = "Control-plane identity (load balancers, private link services)."
  value       = azurerm_user_assigned_identity.cluster.principal_id
}

output "node_resource_group" {
  value = azurerm_kubernetes_cluster.this.node_resource_group
}

output "node_pools" {
  description = "Names of every node pool: the system pool first, then the user pools."
  value       = concat([var.system_node_pool.name], sort(keys(var.user_node_pools)))
}

output "authentication_mode" {
  value = var.authentication.mode
}

output "local_accounts_enabled" {
  value = local.local_accounts_enabled
}

output "service_mesh_revisions" {
  description = "Istio add-on revisions; namespaces opt in with the label istio.io/rev=<revision>."
  value       = var.service_mesh.enabled ? var.service_mesh.revisions : []
}
