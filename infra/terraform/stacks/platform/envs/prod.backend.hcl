# Pre-provision a dedicated backend in the approved production subscription.
# Set this account and production-review.json in the same reviewed change.
resource_group_name  = "rg-shopsphere-tfstate"
storage_account_name = ""
container_name       = "tfstate"
key                  = "platform/prod.tfstate"
use_azuread_auth     = true
