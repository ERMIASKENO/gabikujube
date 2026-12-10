# Inputs only: CI evaluates this same policy without a backend, providers or
# Azure credentials before production sign-in. Terraform evaluates it again on
# the foundation resource, with the actual resolved variables for this plan.
locals {
  production_review          = jsondecode(file("${path.module}/envs/production-review.json"))
  approved_prod_subscription = try(lower(trimspace(local.production_review.subscription_id)), "")
  selected_subscription      = try(lower(trimspace(var.subscription_id)), "")
  heitest_subscription       = "056836ea-5432-4f01-8fb0-dac190fd9759"
  guid_pattern               = "(?i)^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"

  prod_principals = concat(var.admin_group_object_ids, values(var.secret_writer_principal_ids))
  prod_system     = var.aks.system_node_pool
  prod_sys_zones  = local.prod_system.zones == null ? var.zones : local.prod_system.zones
  prod_zone_set   = toset(["1", "2", "3"])
  prod_app_floor = anytrue([
    for pool in values(var.aks.user_node_pools) : (
      lookup(pool.node_labels, "shopsphere.io/pool", "") == "apps" &&
      pool.priority == "Regular" && length(pool.node_taints) == 0 &&
      try(pool.auto_scaling.min_count, pool.node_count) >= 3 &&
      toset(pool.zones == null ? var.zones : pool.zones) == local.prod_zone_set
    )
  ])

  prod_origin_host_ok = alltrue([
    for host in [var.public_host_name, var.frontdoor_origin_tls_name] : (
      can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", host)) &&
      !can(regex("(^|\\.)(example\\.(com|net|org)|example|invalid|localhost|test)$", host))
    )
  ])
  prod_internal_origin = try(
    cidrhost("${var.ingress_internal_ip}/20", 0) == cidrhost(cidrsubnet(var.address_space, 4, 0), 0), false
  )

  production_violations = compact([
    can(regex(local.guid_pattern, local.selected_subscription)) && length(toset(split("", replace(local.selected_subscription, "-", "")))) > 1 && local.selected_subscription != local.heitest_subscription && local.selected_subscription == local.approved_prod_subscription ? "" : "pin a real, approved production subscription, never HeiTest",
    try(can(regex("^[a-z0-9]{3,24}$", local.production_review.state_storage_account)) && local.production_review.state_storage_account != "stshopspheretf056836ea" && length(trimspace(local.production_review.private_runner_label)) > 0, false) ? "" : "review a dedicated state account and private runner before targeting production resources",
    alltrue([var.components.network, var.components.monitoring, var.components.acr, var.components.aks, var.components.keyvault, var.components.data, var.components.workload_identity, var.components.alerts, var.components.budget]) ? "" : "keep core components enabled; stage provisioning with targets instead",
    var.aks.private_cluster_enabled && length(var.aks.api_authorized_ip_ranges) == 0 && var.aks.authentication.mode == "entra_azure_rbac" && var.aks.authentication.local_accounts_enabled != true ? "" : "require a private AKS API, managed Entra Azure RBAC and disabled local accounts",
    length(var.admin_group_object_ids) > 0 && length(var.secret_writer_principal_ids) > 0 && alltrue([for id in local.prod_principals : can(regex(local.guid_pattern, id)) && length(toset(split("", replace(lower(id), "-", "")))) > 1]) ? "" : "list real Entra administrator groups and stable Key Vault secret-writer object IDs",
    contains(["Standard", "Premium"], var.aks.sku_tier) && try(local.prod_system.auto_scaling.min_count, local.prod_system.node_count) >= 3 && toset(local.prod_sys_zones) == local.prod_zone_set && local.prod_app_floor ? "" : "require Standard or Premium AKS and three nodes across zones 1/2/3 for system and at least one regular schedulable apps pool",
    var.aks.addons.workload_identity_enabled && var.aks.addons.azure_policy_enabled && var.aks.addons.keda_enabled && var.aks.gateway_api_enabled && var.service_mesh.enabled && !var.service_mesh.external_ingress_gateway_enabled ? "" : "enable policy, workload identity, KEDA, managed Gateway API and the mesh; no external add-on gateway",
    var.acr.sku == "Premium" && var.acr.private_endpoint_enabled && !var.acr.public_network_access_enabled && var.acr.zone_redundancy_enabled && !var.keyvault.public_network_access_enabled ? "" : "use a private zone-redundant Premium registry and private Key Vault",
    var.data.postgres_ha && !startswith(var.data.postgres_sku, "B_") && var.data.redis_ha && var.data.servicebus_premium ? "" : "require zone-redundant non-burstable PostgreSQL, HA Redis and Premium private Service Bus",
    length(var.public_ingress.ports) == 0 && length(var.public_ingress.internet_ports) == 0 && (!var.components.edge || (local.prod_origin_host_ok && local.prod_internal_origin && trimspace(var.frontdoor_pls_name) != "")) ? "" : "disallow public node ingress; edge needs real TLS hostnames, an internal gateway IP and its PLS",
    var.monitoring.container_insights.enabled && contains(var.monitoring.diagnostic_log_categories, "kube-audit-admin") && length(var.alert_emails) > 0 && alltrue([for address in var.alert_emails : can(regex("^[^@ ]+@[^@ ]+\\.[^@ ]+$", address))]) ? "" : "enable Container Insights, AKS audit logs and a monitored alert recipient",
    try(tonumber(local.production_review.estimated_monthly_cost) > 0 && tonumber(local.production_review.estimated_monthly_cost) <= var.monthly_budget && length(trimspace(local.production_review.review_reference)) > 0, false) ? "" : "record a capacity/cost review with a positive estimate no higher than the budget",
  ])
}
