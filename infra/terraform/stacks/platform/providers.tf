# Auth comes from the environment.
#   CI:     ARM_USE_OIDC=true ARM_CLIENT_ID ARM_TENANT_ID ARM_SUBSCRIPTION_ID
#           (GitHub's OIDC token is exchanged for an Entra token; no client secret)
#   laptop: az login, then scripts/ops/tf.sh <env> plan
#
# The subscription is an input (envs/<env>.tfvars), never hard-coded here:
# moving an environment to another subscription is a tfvars change plus the
# bootstrap scripts for that subscription.
provider "azurerm" {
  subscription_id     = var.subscription_id
  storage_use_azuread = true
  # Only register the resource providers we use (least privilege for the CI identity)
  resource_provider_registrations = "none"
  resource_providers_to_register = var.register_resource_providers ? [
    "Microsoft.ContainerService",
    "Microsoft.ContainerRegistry",
    "Microsoft.KeyVault",
    "Microsoft.DBforPostgreSQL",
    "Microsoft.Cache",
    "Microsoft.ServiceBus",
    "Microsoft.Cdn",
    "Microsoft.Network",
    "Microsoft.OperationalInsights",
    "Microsoft.Insights",
    "Microsoft.ManagedIdentity",
    "Microsoft.Compute",
    "Microsoft.Consumption",
    "Microsoft.PolicyInsights",
  ] : []

  features {
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_key_vaults = true
    }
    resource_group {
      prevent_deletion_if_contains_resources = true
    }
  }
}

provider "azapi" {
  subscription_id            = var.subscription_id
  skip_provider_registration = var.register_resource_providers ? null : true
}
