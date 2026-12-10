# Closed until approved subscription, identity, runner and cost inputs are supplied.
# See docs/PRODUCTION-CONTROLS.md. An edge is a second, private-origin phase.
env             = "prod"
subscription_id = null
address_space   = "10.30.0.0/16"

unique_suffix = ""

components = {
  network           = true
  monitoring        = true
  acr               = true
  aks               = true
  keyvault          = true
  data              = true
  workload_identity = true
  jumpbox           = false
  edge              = false
  alerts            = true
  budget            = true
}

aks = {
  sku_tier                 = "Standard"
  private_cluster_enabled  = true
  api_authorized_ip_ranges = []

  gateway_api_enabled = true

  authentication = {
    mode                   = "entra_azure_rbac"
    local_accounts_enabled = false
  }

  system_node_pool = {
    vm_size                      = "Standard_D8ds_v5"
    node_count                   = 3
    only_critical_addons_enabled = true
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
  sku                           = "Premium"
  private_endpoint_enabled      = true
  public_network_access_enabled = false
  zone_redundancy_enabled       = true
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

admin_group_object_ids      = []
secret_writer_principal_ids = {}

ci_principal_id     = ""
public_host_name    = ""
ingress_internal_ip = ""
