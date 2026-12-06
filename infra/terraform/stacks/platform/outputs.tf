# These outputs are the contract between the infra layer and the GitOps layer.
# scripts/ops/render-platform-values.sh turns them into
# gitops/envs/<env>/ values (non-secret IDs only). Outputs of a component that
# is switched off are null.
output "environment" {
  value = var.env
}

output "subscription_id" {
  value = data.azurerm_client_config.current.subscription_id
}

output "tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "location" {
  value = var.location
}

output "resource_group" {
  value = azurerm_resource_group.this.name
}

output "enabled_components" {
  description = "Names of the components that are switched on in this environment."
  value       = sort([for name, on in local.enabled : name if on])
}

output "log_analytics_workspace_id" {
  value = local.log_analytics_workspace_id
}

output "aks_name" {
  value = one(module.aks[*].name)
}

output "aks_node_resource_group" {
  value = one(module.aks[*].node_resource_group)
}

output "aks_kubernetes_version" {
  value = one(module.aks[*].kubernetes_version)
}

output "aks_node_pools" {
  value = one(module.aks[*].node_pools)
}

output "aks_oidc_issuer_url" {
  value = one(module.aks[*].oidc_issuer_url)
}

output "service_mesh_revisions" {
  description = "Istio add-on revisions. Namespaces join the mesh with the label istio.io/rev=<revision>."
  value       = one(module.aks[*].service_mesh_revisions)
}

output "aks_get_credentials" {
  description = "Command that fetches a kubeconfig for the cluster."
  value       = local.enabled.aks ? "az aks get-credentials --subscription ${data.azurerm_client_config.current.subscription_id} --resource-group ${azurerm_resource_group.this.name} --name aks-${local.name}" : null
}

output "acr_name" {
  value = one(module.acr[*].name)
}

output "acr_login_server" {
  value = one(module.acr[*].login_server)
}

output "key_vault_name" {
  value = one(module.keyvault[*].name)
}

output "key_vault_uri" {
  value = one(module.keyvault[*].vault_uri)
}

output "workload_client_ids" {
  value = one(module.workload_identity[*].client_ids)
}

output "servicebus_fqdn" {
  value = one(module.data[*].servicebus_fqdn)
}

output "redis_host" {
  value = one(module.data[*].redis_host)
}

output "postgres_fqdn" {
  value = one(module.data[*].postgres_fqdn)
}

output "egress_ip" {
  value = one(module.network[*].nat_public_ip)
}

output "frontdoor_endpoint" {
  value = one(module.edge[*].endpoint_host_name)
}
