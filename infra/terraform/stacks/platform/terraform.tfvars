# Values shared by every environment. Terraform loads this file automatically;
# envs/<env>.tfvars is passed with -var-file and wins where both set a value.

project     = "shopsphere"
owner       = "platform-team"
cost_center = "ecommerce"
repository  = "ERMIASKENO/gabikujube"

# Region of every resource. Change it here for all environments, or set
# location in one envs/<env>.tfvars to move a single environment.
# Check a region before the first deploy: scripts/ops/aks-preflight.sh
location = "westeurope"

# Availability zones for node pools and the NAT gateway address.
# Use [] in a region without zones.
zones = ["1", "2", "3"]

# Minor version only; patch upgrades are automatic in the maintenance window.
#   az aks get-versions --location <region> -o table
kubernetes_version = "1.36"

# Istio-based service mesh add-on. Keep exactly one revision; a second one is
# added only for the duration of a canary upgrade (scripts/ops/istio-revision.sh).
#   az aks mesh get-revisions --location <region> -o table
service_mesh = {
  enabled                          = true
  revisions                        = ["asm-1-31"]
  internal_ingress_gateway_enabled = false
  external_ingress_gateway_enabled = false
}
