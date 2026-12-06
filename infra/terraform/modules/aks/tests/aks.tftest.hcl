# `terraform test` with a mocked provider: runs in CI in seconds, no Azure
# credentials, and catches regressions in the module's input handling.
mock_provider "azurerm" {}
mock_provider "azapi" {}

variables {
  name                       = "shopsphere-test"
  location                   = "westeurope"
  resource_group_name        = "rg-test"
  vnet_id                    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet-test"
  node_subnet_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet-test/subnets/snet-aks-nodes"
  log_analytics_workspace_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test"
  kubernetes_version         = "1.36"

  user_node_pools = {
    user = {
      vm_size = "Standard_D2ls_v5"
    }
  }

  service_mesh = {
    enabled   = true
    revisions = ["asm-1-31"]
  }
}

run "requested_baseline" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.sku_tier == "Standard"
    error_message = "The pricing tier must default to Standard."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.local_account_disabled == false
    error_message = "Local accounts must stay enabled in local_kubernetes_rbac mode."
  }
  assert {
    condition     = length(azurerm_kubernetes_cluster.this.azure_active_directory_role_based_access_control) == 0
    error_message = "local_kubernetes_rbac must not configure Entra integration."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.default_node_pool[0].vm_size == "Standard_D8ds_v5" && azurerm_kubernetes_cluster.this.default_node_pool[0].node_count == 2
    error_message = "The system pool must default to 2 x Standard_D8ds_v5."
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.user["user"].node_count == 2
    error_message = "User pools must default to 2 nodes."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.network_profile[0].network_plugin_mode == "overlay" && azurerm_kubernetes_cluster.this.network_profile[0].network_policy == "cilium"
    error_message = "Networking must be Azure CNI Overlay with Cilium network policy."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.service_mesh_profile[0].revisions[0] == "asm-1-31"
    error_message = "The Istio add-on must be enabled with the requested revision."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.oms_agent[0].msi_auth_for_monitoring_enabled == true
    error_message = "Container insights must use managed-identity authentication."
  }
  assert {
    condition     = length(azurerm_monitor_data_collection_rule_association.container_insights) == 1
    error_message = "Container insights needs its data collection rule association."
  }
}

run "entra_azure_rbac_disables_local_accounts" {
  command = plan

  variables {
    authentication = {
      mode                   = "entra_azure_rbac"
      admin_group_object_ids = ["11111111-1111-1111-1111-111111111111"]
    }
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.local_account_disabled == true
    error_message = "Entra modes must disable local accounts by default."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.azure_active_directory_role_based_access_control[0].azure_rbac_enabled == true
    error_message = "entra_azure_rbac must turn on Azure RBAC."
  }
}

run "autoscaled_pool_hands_node_count_to_the_autoscaler" {
  command = plan

  variables {
    user_node_pools = {
      user = {
        vm_size      = "Standard_D2ls_v5"
        auto_scaling = { min_count = 2, max_count = 5 }
      }
    }
  }

  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.user["user"].auto_scaling_enabled == true
    error_message = "auto_scaling must enable the cluster autoscaler for the pool."
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.user["user"].min_count == 2 && azurerm_kubernetes_cluster_node_pool.user["user"].max_count == 5
    error_message = "auto_scaling bounds must reach the pool."
  }
}

run "monitoring_can_be_switched_off" {
  command = plan

  variables {
    log_analytics_workspace_id = null
    diagnostic_log_categories  = []
    container_insights = {
      enabled = false
    }
  }

  assert {
    condition     = length(azurerm_kubernetes_cluster.this.oms_agent) == 0 && length(azurerm_monitor_data_collection_rule.container_insights) == 0
    error_message = "Disabling Container insights must remove the add-on and its data collection rule."
  }
}

run "rejects_local_mode_without_local_accounts" {
  command = plan

  variables {
    authentication = {
      mode                   = "local_kubernetes_rbac"
      local_accounts_enabled = false
    }
  }

  expect_failures = [var.authentication]
}

run "rejects_malformed_mesh_revision" {
  command = plan

  variables {
    service_mesh = {
      enabled   = true
      revisions = ["1.31"]
    }
  }

  expect_failures = [var.service_mesh]
}

run "gateway_api_is_opt_in" {
  command = plan

  assert {
    condition     = length(azapi_update_resource.gateway_api) == 0
    error_message = "The managed Gateway API must stay off unless gateway_api_enabled is set."
  }
}

run "gateway_api_enabled" {
  command = plan

  variables {
    gateway_api_enabled = true
  }

  assert {
    condition     = length(azapi_update_resource.gateway_api) == 1
    error_message = "gateway_api_enabled must add the managed Gateway API installation."
  }
}
