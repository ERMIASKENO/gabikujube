# AKS cluster, shaped by variables rather than hard-coded choices:
#  * authentication: local accounts with Kubernetes RBAC, or Microsoft Entra ID
#    with Kubernetes RBAC or Azure RBAC
#  * Azure CNI Overlay + Cilium data plane and network policy
#  * one system pool plus any number of user pools (fixed size or autoscaled,
#    regular or spot) - add a map entry to add a pool
#  * Container insights (managed identity) with its data collection rule
#  * Istio-based service mesh add-on, revision-pinned for canary upgrades
#  * optionally the AKS managed Gateway API CRDs (ingress for the add-on)
#  * OIDC issuer + workload identity, KEDA, VPA, Azure Policy, image cleaner
#  * patch auto-upgrade and node image auto-upgrade in maintenance windows
locals {
  cluster_name = "aks-${var.name}"

  entra_enabled          = var.authentication.mode != "local_kubernetes_rbac"
  local_accounts_enabled = coalesce(var.authentication.local_accounts_enabled, !local.entra_enabled)

  system_autoscale = var.system_node_pool.auto_scaling != null
  system_zones     = var.system_node_pool.zones != null ? var.system_node_pool.zones : var.zones

  workspace_location = coalesce(var.log_analytics_workspace_location, var.location)

  # Spot pools must carry the spot label and taint so only tolerant workloads land there.
  spot_labels = tomap({ "kubernetes.azure.com/scalesetpriority" = "spot" })
  spot_taints = tolist(["kubernetes.azure.com/scalesetpriority=spot:NoSchedule"])

  user_node_pools = {
    for name, pool in var.user_node_pools : name => merge(pool, {
      autoscale   = pool.auto_scaling != null
      spot        = pool.priority == "Spot"
      zones       = pool.zones != null ? pool.zones : var.zones
      node_labels = pool.priority == "Spot" ? merge(pool.node_labels, local.spot_labels) : pool.node_labels
      node_taints = pool.priority == "Spot" ? distinct(concat(pool.node_taints, local.spot_taints)) : pool.node_taints
    })
  }
}

resource "azurerm_user_assigned_identity" "cluster" {
  name                = "id-aks-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# The cluster identity manages load balancers and private link services in our own virtual network.
resource "azurerm_role_assignment" "cluster_network" {
  scope                = var.vnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.cluster.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = local.cluster_name
  location            = var.location
  resource_group_name = var.resource_group_name
  node_resource_group = "rg-${var.name}-nodes"
  dns_prefix          = var.name
  kubernetes_version  = var.kubernetes_version
  sku_tier            = var.sku_tier
  support_plan        = var.support_plan

  automatic_upgrade_channel = var.automatic_upgrade_channel
  node_os_upgrade_channel   = var.node_os_upgrade_channel

  private_cluster_enabled           = var.private_cluster_enabled
  role_based_access_control_enabled = true
  local_account_disabled            = !local.local_accounts_enabled
  oidc_issuer_enabled               = true
  workload_identity_enabled         = var.addons.workload_identity_enabled
  azure_policy_enabled              = var.addons.azure_policy_enabled
  image_cleaner_enabled             = var.addons.image_cleaner_enabled
  image_cleaner_interval_hours      = var.addons.image_cleaner_enabled ? var.addons.image_cleaner_interval_hours : null
  cost_analysis_enabled             = var.addons.cost_analysis_enabled && var.sku_tier != "Free"

  default_node_pool {
    name                         = var.system_node_pool.name
    vm_size                      = var.system_node_pool.vm_size
    vnet_subnet_id               = var.node_subnet_id
    auto_scaling_enabled         = local.system_autoscale
    node_count                   = local.system_autoscale ? null : var.system_node_pool.node_count
    min_count                    = local.system_autoscale ? var.system_node_pool.auto_scaling.min_count : null
    max_count                    = local.system_autoscale ? var.system_node_pool.auto_scaling.max_count : null
    zones                        = length(local.system_zones) > 0 ? local.system_zones : null
    os_sku                       = var.system_node_pool.os_sku
    os_disk_type                 = var.system_node_pool.os_disk_type
    os_disk_size_gb              = var.system_node_pool.os_disk_size_gb
    max_pods                     = var.system_node_pool.max_pods
    only_critical_addons_enabled = var.system_node_pool.only_critical_addons_enabled
    node_labels                  = var.system_node_pool.node_labels
    temporary_name_for_rotation  = "${var.system_node_pool.name}tmp"

    upgrade_settings {
      max_surge                = var.system_node_pool.max_surge
      drain_timeout_in_minutes = var.system_node_pool.drain_timeout_in_minutes
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.cluster.id]
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    load_balancer_sku   = "standard"
    outbound_type       = var.network.outbound_type
    pod_cidr            = var.network.pod_cidr
    service_cidr        = var.network.service_cidr
    dns_service_ip      = var.network.dns_service_ip
  }

  # Only for the Entra modes. Without this block the cluster uses local accounts with Kubernetes RBAC.
  dynamic "azure_active_directory_role_based_access_control" {
    for_each = local.entra_enabled ? [1] : []
    content {
      azure_rbac_enabled     = var.authentication.mode == "entra_azure_rbac"
      tenant_id              = var.tenant_id
      admin_group_object_ids = var.authentication.admin_group_object_ids
    }
  }

  dynamic "api_server_access_profile" {
    for_each = !var.private_cluster_enabled && length(var.api_authorized_ip_ranges) > 0 ? [1] : []
    content {
      authorized_ip_ranges = var.api_authorized_ip_ranges
    }
  }

  # Container insights. With managed-identity authentication the agent only sends data once the
  # data collection rule below is associated with the cluster.
  dynamic "oms_agent" {
    for_each = var.container_insights.enabled ? [1] : []
    content {
      log_analytics_workspace_id      = var.log_analytics_workspace_id
      msi_auth_for_monitoring_enabled = true
    }
  }

  dynamic "service_mesh_profile" {
    for_each = var.service_mesh.enabled ? [1] : []
    content {
      mode                             = "Istio"
      revisions                        = var.service_mesh.revisions
      internal_ingress_gateway_enabled = var.service_mesh.internal_ingress_gateway_enabled
      external_ingress_gateway_enabled = var.service_mesh.external_ingress_gateway_enabled
    }
  }

  workload_autoscaler_profile {
    keda_enabled                    = var.addons.keda_enabled
    vertical_pod_autoscaler_enabled = var.addons.vertical_pod_autoscaler_enabled
  }

  storage_profile {
    disk_driver_enabled         = true
    file_driver_enabled         = true
    snapshot_controller_enabled = true
    blob_driver_enabled         = var.addons.blob_csi_driver_enabled
  }

  maintenance_window_auto_upgrade {
    frequency   = "Weekly"
    interval    = 1
    duration    = var.maintenance.auto_upgrade.duration
    day_of_week = var.maintenance.auto_upgrade.day_of_week
    start_time  = var.maintenance.auto_upgrade.start_time
    utc_offset  = var.maintenance.auto_upgrade.utc_offset
  }

  maintenance_window_node_os {
    frequency   = "Weekly"
    interval    = 1
    duration    = var.maintenance.node_os.duration
    day_of_week = var.maintenance.node_os.day_of_week
    start_time  = var.maintenance.node_os.start_time
    utc_offset  = var.maintenance.node_os.utc_offset
  }

  tags = var.tags

  lifecycle {
    precondition {
      condition     = !var.container_insights.enabled || var.log_analytics_workspace_id != null
      error_message = "container_insights is enabled but log_analytics_workspace_id is not set."
    }
    precondition {
      condition     = length(var.diagnostic_log_categories) == 0 || var.log_analytics_workspace_id != null
      error_message = "diagnostic_log_categories are set but log_analytics_workspace_id is not set."
    }
    precondition {
      condition     = !local.entra_enabled || local.local_accounts_enabled || length(var.authentication.admin_group_object_ids) > 0
      error_message = "With Entra sign-in and local accounts disabled, authentication.admin_group_object_ids needs at least one group or nobody can administer the cluster."
    }
  }

  depends_on = [azurerm_role_assignment.cluster_network]
}

resource "azurerm_kubernetes_cluster_node_pool" "user" {
  for_each = local.user_node_pools

  name                        = each.key
  kubernetes_cluster_id       = azurerm_kubernetes_cluster.this.id
  mode                        = "User"
  vm_size                     = each.value.vm_size
  vnet_subnet_id              = var.node_subnet_id
  auto_scaling_enabled        = each.value.autoscale
  node_count                  = each.value.autoscale ? null : each.value.node_count
  min_count                   = each.value.autoscale ? each.value.auto_scaling.min_count : null
  max_count                   = each.value.autoscale ? each.value.auto_scaling.max_count : null
  zones                       = length(each.value.zones) > 0 ? each.value.zones : null
  os_sku                      = each.value.os_sku
  os_disk_type                = each.value.os_disk_type
  os_disk_size_gb             = each.value.os_disk_size_gb
  max_pods                    = each.value.max_pods
  priority                    = each.value.priority
  eviction_policy             = each.value.spot ? "Delete" : null
  spot_max_price              = each.value.spot ? each.value.spot_max_price : null
  node_labels                 = each.value.node_labels
  node_taints                 = each.value.node_taints
  temporary_name_for_rotation = "${each.key}tmp"
  tags                        = var.tags

  # Spot pools do not support surge upgrades.
  dynamic "upgrade_settings" {
    for_each = each.value.spot ? [] : [1]
    content {
      max_surge                = each.value.max_surge
      drain_timeout_in_minutes = each.value.drain_timeout_in_minutes
    }
  }
}

# ------------------------------------------------------- Container insights
# What the portal and the CLI create behind the scenes when the monitoring
# add-on uses managed-identity authentication: a data collection rule in the
# region of the workspace, associated with the cluster.
# Managed Gateway API CRDs. The azurerm provider has no argument for this
# setting, so it is set on the existing cluster through the resource manager
# API. Switching the variable off again does not uninstall the CRDs
# (az aks update --disable-gateway-api does).
resource "azapi_update_resource" "gateway_api" {
  count = var.gateway_api_enabled ? 1 : 0

  type        = "Microsoft.ContainerService/managedClusters@2026-08-02-preview"
  resource_id = azurerm_kubernetes_cluster.this.id

  # the provider's built-in schema may not know this API version yet
  schema_validation_enabled = false

  body = {
    properties = {
      ingressProfile = {
        gatewayAPI = {
          installation = "Standard"
        }
      }
    }
  }

  # one cluster operation at a time
  depends_on = [azurerm_kubernetes_cluster_node_pool.user]
}

resource "azurerm_monitor_data_collection_rule" "container_insights" {
  count = var.container_insights.enabled ? 1 : 0

  name                = substr("MSCI-${local.workspace_location}-${local.cluster_name}", 0, 64)
  location            = local.workspace_location
  resource_group_name = var.resource_group_name
  description         = "Data collection rule for Container insights on ${local.cluster_name}."
  tags                = var.tags

  destinations {
    log_analytics {
      name                  = "ciworkspace"
      workspace_resource_id = var.log_analytics_workspace_id
    }
  }

  data_flow {
    streams      = var.container_insights.streams
    destinations = ["ciworkspace"]
  }

  data_sources {
    extension {
      name           = "ContainerInsightsExtension"
      extension_name = "ContainerInsights"
      streams        = var.container_insights.streams
      extension_json = jsonencode({
        dataCollectionSettings = {
          interval               = var.container_insights.data_collection_interval
          namespaceFilteringMode = var.container_insights.namespace_filtering_mode
          namespaces             = var.container_insights.namespaces
          enableContainerLogV2   = var.container_insights.container_log_v2_enabled
        }
      })
    }
  }
}

resource "azurerm_monitor_data_collection_rule_association" "container_insights" {
  count = var.container_insights.enabled ? 1 : 0

  name                    = "ContainerInsightsExtension"
  target_resource_id      = azurerm_kubernetes_cluster.this.id
  data_collection_rule_id = azurerm_monitor_data_collection_rule.container_insights[0].id
  description             = "Container insights data collection. Deleting this association stops log collection for the cluster."
}

# Control-plane logs to Log Analytics: the audit trail of who changed what.
resource "azurerm_monitor_diagnostic_setting" "aks" {
  count = length(var.diagnostic_log_categories) > 0 ? 1 : 0

  name                       = "diag-aks"
  target_resource_id         = azurerm_kubernetes_cluster.this.id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  dynamic "enabled_log" {
    for_each = toset(var.diagnostic_log_categories)
    content {
      category = enabled_log.value
    }
  }
}
