# prod - the same baseline as dev and staging, with three system nodes and an
# autoscaled user pool.
# The subscription id is a placeholder: set it before the first deploy and run
# the bootstrap scripts for that subscription (see infra/terraform/README.md).
#
# Hardening to consider before real production traffic (each is one setting):
#   aks.authentication.mode     = "entra_azure_rbac"  + admin_group_object_ids
#   aks.private_cluster_enabled = true                (needs runners inside the network: jumpbox component)
#   aks.api_authorized_ip_ranges = [...]              (if the API server stays public)
#   acr = { sku = "Premium", private_endpoint_enabled = true, public_network_access_enabled = false }
#   aks.system_node_pool.only_critical_addons_enabled = true  (once a user pool is big enough for the platform add-ons)
env             = "prod"
subscription_id = "33333333-3333-3333-3333-333333333333"
address_space   = "10.30.0.0/16"

unique_suffix = ""

components = {
  network           = true
  monitoring        = true
  acr               = true
  aks               = true
  keyvault          = false
  data              = false
  workload_identity = false
  jumpbox           = false
  edge              = false
  alerts            = true
  budget            = true
}

aks = {
  sku_tier                 = "Standard"
  private_cluster_enabled  = false
  api_authorized_ip_ranges = []

  authentication = {
    mode = "local_kubernetes_rbac"
  }

  system_node_pool = {
    vm_size    = "Standard_D8ds_v5"
    node_count = 3
  }

  user_node_pools = {
    user = {
      vm_size      = "Standard_D2ls_v5"
      auto_scaling = { min_count = 3, max_count = 10 }
      node_labels  = { "shopsphere.io/pool" = "apps" }
    }
  }
}

acr = {
  sku = "Standard"
}

monitoring = {
  existing_log_analytics_workspace_id = null
  retention_in_days                   = 90
  daily_quota_gb                      = -1
}

alert_emails   = []
monthly_budget = 6000

# ---------------------------------------------------------------------------
# Used only when the matching component is switched on.
# ---------------------------------------------------------------------------
keyvault = {
  public_network_access_enabled = false
}

data = {
  postgres_sku       = "GP_Standard_D4ds_v5"
  postgres_ha        = true
  redis_sku          = "Balanced_B5"
  redis_ha           = true
  servicebus_premium = true
}

ci_principal_id     = ""
public_host_name    = "shop.example.com"
ingress_internal_ip = "10.30.15.250"
