# staging - same shape as dev, spread over zones, with room to scale.
# The subscription id is a placeholder: set it before the first deploy and run
# the bootstrap scripts for that subscription (see infra/terraform/README.md).
env             = "staging"
subscription_id = "66666666-6666-6666-6666-666666666666"
address_space   = "10.20.0.0/16"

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
    node_count = 2
  }

  user_node_pools = {
    user = {
      vm_size      = "Standard_D2ls_v5"
      auto_scaling = { min_count = 2, max_count = 6 }
      node_labels  = { "shopsphere.io/pool" = "apps" }
    }
  }
}

acr = {
  sku = "Standard"
}

monitoring = {
  existing_log_analytics_workspace_id = null
  retention_in_days                   = 30
  daily_quota_gb                      = 5
}

alert_emails   = []
monthly_budget = 1500

# ---------------------------------------------------------------------------
# Used only when the matching component is switched on.
# ---------------------------------------------------------------------------
keyvault = {
  public_network_access_enabled = false
}

data = {
  postgres_sku       = "GP_Standard_D2ds_v5"
  postgres_ha        = true
  redis_sku          = "Balanced_B1"
  redis_ha           = true
  servicebus_premium = true
}

ci_principal_id     = ""
public_host_name    = "staging.shop.example.com"
ingress_internal_ip = "10.20.15.250"
