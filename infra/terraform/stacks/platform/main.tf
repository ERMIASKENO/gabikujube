# Root module of one environment. Every building block sits behind a switch in
# var.components, so an environment is composed rather than copied:
#
#   foundation   resource group                      (always)
#   monitoring   Log Analytics workspace
#   network      virtual network, subnets, NAT gateway, private DNS
#   acr          container registry
#   aks          cluster, node pools, Container insights, Istio add-on
#   keyvault     Key Vault
#   data         PostgreSQL, Azure Managed Redis, Service Bus
#   identities   workload identities for the services
#   jumpbox      ops VM + Bastion
#   edge         Front Door + WAF (second phase)
#   alerts       action group and metric alerts
#   budget       cost budget of the resource group
#
# Adding a resource later: create a module (or a resource here), give it a
# switch in var.components, wire its inputs from local.* and add its address to
# scripts/ci/tf-targets.sh so the deploy workflow can select it. See
# infra/terraform/README.md.
data "azurerm_client_config" "current" {}

# ----------------------------------------------------------------- foundation
resource "azurerm_resource_group" "this" {
  name     = "rg-${local.name}"
  location = var.location
  tags     = local.tags

  # Every deployable component references this group, including selective AKS
  # targets. Unlike a check block, this prevents a plan from being applied.
  lifecycle {
    precondition {
      condition     = var.env != "prod" || length(local.production_violations) == 0
      error_message = "Production controls: ${join("; ", local.production_violations)}. See docs/PRODUCTION-CONTROLS.md."
    }
    precondition {
      condition     = var.env == "prod" || local.approved_prod_subscription == "" || lower(data.azurerm_client_config.current.subscription_id) != local.approved_prod_subscription
      error_message = "The approved production subscription cannot be selected by a non-production profile."
    }
  }
}

# ----------------------------------------------------------------- monitoring
# Skipped when var.monitoring.existing_log_analytics_workspace_id points at a
# workspace that already exists.
resource "azurerm_log_analytics_workspace" "this" {
  count = local.create_workspace ? 1 : 0

  name                = "log-${local.name}"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  sku                 = "PerGB2018"
  retention_in_days   = var.monitoring.retention_in_days
  daily_quota_gb      = var.monitoring.daily_quota_gb
  tags                = local.tags
}

# -------------------------------------------------------------------- network
module "network" {
  count  = local.enabled.network ? 1 : 0
  source = "../../modules/network"

  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = var.address_space
  zones               = var.zones
  public_ingress      = var.public_ingress
  tags                = local.tags
}

# ------------------------------------------------------------------------ ACR
module "acr" {
  count  = local.enabled.acr ? 1 : 0
  source = "../../modules/acr"

  name                          = "acr${local.global_unique}"
  location                      = var.location
  resource_group_name           = azurerm_resource_group.this.name
  sku                           = var.acr.sku
  public_network_access_enabled = var.acr.public_network_access_enabled
  zone_redundancy_enabled       = var.acr.zone_redundancy_enabled
  geo_replication_locations     = var.acr.geo_replication_locations
  untagged_retention_days       = var.acr.untagged_retention_days
  private_endpoint_enabled      = var.acr.private_endpoint_enabled
  private_endpoint_subnet_id    = var.acr.private_endpoint_enabled ? module.network[0].subnet_ids.pe : null
  private_dns_zone_id           = var.acr.private_endpoint_enabled ? module.network[0].private_dns_zone_ids["privatelink.azurecr.io"] : null
  push_principal_ids            = var.ci_principal_id == "" ? {} : { github_ci = var.ci_principal_id }
  tags                          = local.tags
}

# ------------------------------------------------------------------------ AKS
module "aks" {
  count  = local.enabled.aks ? 1 : 0
  source = "../../modules/aks"

  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  vnet_id             = module.network[0].vnet_id
  node_subnet_id      = module.network[0].subnet_ids.aks_nodes
  zones               = var.zones
  tenant_id           = data.azurerm_client_config.current.tenant_id

  kubernetes_version        = var.kubernetes_version
  sku_tier                  = var.aks.sku_tier
  automatic_upgrade_channel = var.aks.automatic_upgrade_channel
  node_os_upgrade_channel   = var.aks.node_os_upgrade_channel
  private_cluster_enabled   = var.aks.private_cluster_enabled
  api_authorized_ip_ranges  = local.api_authorized_ip_ranges
  system_node_pool          = var.aks.system_node_pool
  user_node_pools           = var.aks.user_node_pools
  network                   = var.aks.network
  addons                    = var.aks.addons
  maintenance               = var.aks.maintenance
  service_mesh              = var.service_mesh
  gateway_api_enabled       = var.aks.gateway_api_enabled

  authentication = {
    mode                   = var.aks.authentication.mode
    local_accounts_enabled = var.aks.authentication.local_accounts_enabled
    admin_group_object_ids = var.admin_group_object_ids
  }

  log_analytics_workspace_id       = local.log_analytics_workspace_id
  log_analytics_workspace_location = local.log_analytics_workspace_location
  diagnostic_log_categories        = local.enabled.monitoring ? var.monitoring.diagnostic_log_categories : []

  container_insights = {
    enabled                  = local.enabled.monitoring && var.monitoring.container_insights.enabled
    streams                  = var.monitoring.container_insights.streams
    data_collection_interval = var.monitoring.container_insights.data_collection_interval
    namespace_filtering_mode = var.monitoring.container_insights.namespace_filtering_mode
    namespaces               = var.monitoring.container_insights.namespaces
    container_log_v2_enabled = var.monitoring.container_insights.container_log_v2_enabled
  }

  tags = local.tags
}

# Nodes pull images from the registry with the kubelet identity. Kept outside
# both modules so that the registry does not depend on the cluster.
resource "azurerm_role_assignment" "aks_acr_pull" {
  count = local.enabled.aks && local.enabled.acr ? 1 : 0

  scope                = module.acr[0].id
  role_definition_name = "AcrPull"
  principal_id         = module.aks[0].kubelet_object_id
  principal_type       = "ServicePrincipal"
}

# ------------------------------------------------------------------ Key Vault
module "keyvault" {
  count  = local.enabled.keyvault ? 1 : 0
  source = "../../modules/keyvault"

  name                          = "kv-${substr(local.global_unique, 0, 20)}"
  location                      = var.location
  resource_group_name           = azurerm_resource_group.this.name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  private_endpoint_subnet_id    = module.network[0].subnet_ids.pe
  private_dns_zone_id           = module.network[0].private_dns_zone_ids["privatelink.vaultcore.azure.net"]
  secret_writer_principal_ids   = local.secret_writer_principal_ids
  public_network_access_enabled = var.keyvault.public_network_access_enabled
  allowed_ip_ranges             = var.keyvault.allowed_ip_ranges
  tags                          = local.tags
}

# ----------------------------------------------------------------------- data
module "data" {
  count  = local.enabled.data ? 1 : 0
  source = "../../modules/data"

  name                       = local.name
  location                   = var.location
  resource_group_name        = azurerm_resource_group.this.name
  resource_group_id          = azurerm_resource_group.this.id
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  key_vault_id               = module.keyvault[0].id
  postgres_subnet_id         = module.network[0].subnet_ids.postgres
  postgres_dns_zone_id       = module.network[0].postgres_dns_zone_id
  private_endpoint_subnet_id = module.network[0].subnet_ids.pe
  redis_dns_zone_id          = module.network[0].private_dns_zone_ids["privatelink.redis.azure.net"]
  servicebus_dns_zone_id     = module.network[0].private_dns_zone_ids["privatelink.servicebus.windows.net"]
  secret_version             = var.secret_version
  postgres_sku               = var.data.postgres_sku
  postgres_ha                = var.data.postgres_ha
  redis_sku                  = var.data.redis_sku
  redis_ha                   = var.data.redis_ha
  servicebus_premium         = var.data.servicebus_premium
  tags                       = local.tags

  # the right to write into the vault must exist before secrets are written
  depends_on = [module.keyvault]
}

# ------------------------------------------------------------------ identities
module "workload_identity" {
  count  = local.enabled.workload_identity ? 1 : 0
  source = "../../modules/workload-identity"

  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  oidc_issuer_url     = module.aks[0].oidc_issuer_url
  workloads           = local.workloads
  tags                = local.tags
}

# --------------------------------------------------------------------- jumpbox
module "jumpbox" {
  count  = local.enabled.jumpbox ? 1 : 0
  source = "../../modules/jumpbox"

  name                   = local.name
  location               = var.location
  resource_group_name    = azurerm_resource_group.this.name
  subnet_id              = module.network[0].subnet_ids.ops
  vnet_id                = module.network[0].vnet_id
  admin_ssh_public_key   = var.ops_ssh_public_key
  admin_group_object_ids = var.admin_group_object_ids
  harden_script          = file("${path.root}/../../../../scripts/linux/harden-server.sh")
  runner_script          = file("${path.root}/../../../../scripts/linux/install-runner.sh")
  health_script          = file("${path.root}/../../../../scripts/linux/health-check.sh")
  tags                   = local.tags
}

# ------------------------------------------------------------------------ edge
# Second phase: after the ingress gateway exists and AKS has created its private
# link service, switch the edge component on, set frontdoor_pls_name and apply.
# Then approve the private endpoint connection: scripts/ops/approve-frontdoor-pls.sh
data "azurerm_private_link_service" "ingress" {
  count = local.enabled.edge ? 1 : 0

  name                = var.frontdoor_pls_name
  resource_group_name = module.aks[0].node_resource_group
}

module "edge" {
  count  = local.enabled.edge ? 1 : 0
  source = "../../modules/edge"

  name                    = local.name
  location                = var.location
  resource_group_name     = azurerm_resource_group.this.name
  private_link_service_id = data.azurerm_private_link_service.ingress[0].id
  origin_private_ip       = var.ingress_internal_ip
  origin_tls_name         = var.frontdoor_origin_tls_name
  public_host_name        = var.public_host_name
  waf_mode                = var.env == "prod" ? "Prevention" : "Detection"
  tags                    = local.tags
}

# ---------------------------------------------------------------------- alerts
resource "azurerm_monitor_action_group" "platform" {
  count = local.enabled.alerts ? 1 : 0

  name                = "ag-${local.name}"
  resource_group_name = azurerm_resource_group.this.name
  short_name          = "platform"
  tags                = local.tags

  dynamic "email_receiver" {
    for_each = var.alert_emails
    content {
      name                    = "email-${email_receiver.key}"
      email_address           = email_receiver.value
      use_common_alert_schema = true
    }
  }
}

resource "azurerm_monitor_metric_alert" "aks_node_cpu" {
  count = local.enabled.alerts && local.enabled.aks ? 1 : 0

  name                = "alert-aks-node-cpu-${local.name}"
  resource_group_name = azurerm_resource_group.this.name
  scopes              = [module.aks[0].id]
  description         = "Sustained node CPU > 85% - add nodes or enable autoscaling for the pool."
  severity            = 2
  frequency           = "PT5M"
  window_size         = "PT15M"
  tags                = local.tags

  criteria {
    metric_namespace = "Microsoft.ContainerService/managedClusters"
    metric_name      = "node_cpu_usage_percentage"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 85
  }

  action {
    action_group_id = azurerm_monitor_action_group.platform[0].id
  }
}

# ---------------------------------------------------------------------- budget
# FinOps guard-rail: notify at 80% of the monthly budget and when the forecast
# passes 100%. Subscription owners are always notified, alert_emails in addition.
resource "azurerm_consumption_budget_resource_group" "this" {
  count = local.enabled.budget ? 1 : 0

  name              = "budget-${local.name}"
  resource_group_id = azurerm_resource_group.this.id
  amount            = var.monthly_budget
  time_grain        = "Monthly"

  time_period {
    start_date = coalesce(var.budget_start_date, formatdate("YYYY-MM-01'T'00:00:00'Z'", plantimestamp()))
  }

  notification {
    enabled        = true
    threshold      = 80
    operator       = "GreaterThan"
    contact_emails = var.alert_emails
    contact_roles  = ["Owner"]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThan"
    threshold_type = "Forecasted"
    contact_emails = var.alert_emails
    contact_roles  = ["Owner"]
  }

  lifecycle {
    ignore_changes = [time_period]
  }
}
