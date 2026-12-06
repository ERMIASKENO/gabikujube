# Azure Container Registry for any pricing plan:
#  * Basic / Standard: public endpoint, protected by Entra ID and RBAC only
#  * Premium: adds zone redundancy, geo-replication, the retention policy for
#    untagged manifests, dedicated data endpoints and private endpoints
# Premium-only settings are ignored on the other plans, so switching the plan
# is a one-line change. The admin user is always disabled: pushes use the
# GitHub OIDC identity (AcrPush), pulls use the kubelet identity (AcrPull).
locals {
  premium = var.sku == "Premium"
}

resource "azurerm_container_registry" "this" {
  name                          = var.name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  sku                           = var.sku
  admin_enabled                 = false
  anonymous_pull_enabled        = false
  public_network_access_enabled = var.public_network_access_enabled
  zone_redundancy_enabled       = local.premium && var.zone_redundancy_enabled
  data_endpoint_enabled         = local.premium && var.private_endpoint_enabled
  retention_policy_in_days      = local.premium ? var.untagged_retention_days : null
  tags                          = var.tags

  dynamic "georeplications" {
    for_each = local.premium ? var.geo_replication_locations : []
    content {
      location                = georeplications.value
      zone_redundancy_enabled = var.zone_redundancy_enabled
    }
  }

  lifecycle {
    precondition {
      condition     = local.premium || var.public_network_access_enabled
      error_message = "Only the Premium plan can disable public network access: Basic and Standard registries have no private endpoint to fall back on."
    }
    precondition {
      condition     = local.premium || !var.private_endpoint_enabled
      error_message = "Private endpoints need the Premium plan."
    }
    precondition {
      condition     = local.premium || length(var.geo_replication_locations) == 0
      error_message = "Geo-replication needs the Premium plan."
    }
  }
}

resource "azurerm_private_endpoint" "acr" {
  count = var.private_endpoint_enabled ? 1 : 0

  name                = "pe-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "acr"
    private_connection_resource_id = azurerm_container_registry.this.id
    subresource_names              = ["registry"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "acr"
    private_dns_zone_ids = [var.private_dns_zone_id]
  }
}

resource "azurerm_role_assignment" "pull" {
  # map: static keys, values may be unknown at plan
  for_each = var.pull_principal_ids

  scope                = azurerm_container_registry.this.id
  role_definition_name = "AcrPull"
  principal_id         = each.value
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "push" {
  for_each = var.push_principal_ids

  scope                = azurerm_container_registry.this.id
  role_definition_name = "AcrPush"
  principal_id         = each.value
  principal_type       = "ServicePrincipal"
}
