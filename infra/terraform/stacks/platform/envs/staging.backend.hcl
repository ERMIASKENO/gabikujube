# terraform init -backend-config=envs/staging.backend.hcl
#
# Where the Terraform state of this environment lives. The storage account is
# created by scripts/bootstrap/tf-backend.sh, which prints these values; its
# name is globally unique, so change it here if you picked another one.
# If the state storage sits in a different subscription than the environment,
# add: subscription_id = "<state subscription id>"
resource_group_name  = "rg-shopsphere-tfstate"
storage_account_name = "stshopspheretf056836ea"
container_name       = "tfstate"
key                  = "platform/staging.tfstate"
use_azuread_auth     = true # Entra RBAC on blob, no storage keys
# Sign-in: OIDC in CI (ARM_USE_OIDC=true), your az login on a laptop.
