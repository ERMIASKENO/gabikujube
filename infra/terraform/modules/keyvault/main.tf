# Key Vault: RBAC mode (no access policies), purge protection, private by
# default. Apps never read it directly: External Secrets Operator (workload
# identity, "Key Vault Secrets User") syncs selected secrets into Kubernetes
# Secrets.
#
# Network access:
#   public_network_access_enabled = false       private endpoint only
#   public access + allowed_ip_ranges            only those addresses
#   public access without allowed_ip_ranges      any network (still Entra ID + RBAC);
#                                                what a pipeline on GitHub-hosted
#                                                runners needs to write secrets
locals {
  network_default_action = var.public_network_access_enabled && length(var.allowed_ip_ranges) == 0 ? "Allow" : "Deny"
}

resource "azurerm_key_vault" "this" {
  name                          = var.name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  tenant_id                     = var.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  purge_protection_enabled      = true
  soft_delete_retention_days    = 90
  public_network_access_enabled = var.public_network_access_enabled
  tags                          = var.tags

  network_acls {
    default_action = local.network_default_action
    bypass         = "AzureServices"
    ip_rules       = var.allowed_ip_ranges
  }

  lifecycle {
    prevent_destroy = true # deleting the vault loses every secret (purge protection keeps the name for 90 days)
  }
}

resource "azurerm_private_endpoint" "kv" {
  name                = "pe-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "kv"
    private_connection_resource_id = azurerm_key_vault.this.id
    subresource_names              = ["vault"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "kv"
    private_dns_zone_ids = [var.private_dns_zone_id]
  }
}

# Who may write secrets (DB DSN, Redis key): a fixed list, so that the plan is
# the same whoever runs it. Every identity that runs Terraform must be on it.
resource "azurerm_role_assignment" "secret_writers" {
  for_each             = var.secret_writer_principal_ids
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = each.value
}

# Until this list existed the right went to whoever ran Terraform. That
# assignment continues under the label "deployer" instead of being recreated.
moved {
  from = azurerm_role_assignment.deployer
  to   = azurerm_role_assignment.secret_writers["deployer"]
}

resource "azurerm_role_assignment" "readers" {
  for_each             = var.secret_reader_principal_ids
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = each.value
}
