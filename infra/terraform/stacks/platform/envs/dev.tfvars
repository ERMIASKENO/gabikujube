# dev - the HeiTest subscription.
# To move this environment to another subscription: change subscription_id here,
# then run scripts/bootstrap/tf-backend.sh and scripts/bootstrap/github-oidc.sh
# for the new subscription (see infra/terraform/README.md).
env             = "dev"
subscription_id = "056836ea-5432-4f01-8fb0-dac190fd9759"
address_space   = "10.10.0.0/16"

# Set when a globally unique name (container registry, Key Vault) is already taken.
unique_suffix = ""

# What this environment consists of. Switch a block on or off as needed:
# keyvault + data + workload_identity are what the shop services need for
# Redis, PostgreSQL and Service Bus.
# jumpbox (ops VM + Bastion) is off: the Azure portal is used instead.
# edge (Front Door + WAF) is the second phase: it needs the cluster's ingress
# gateway and a real public host name first.
components = {
  network           = true
  monitoring        = true
  acr               = true
  aks               = true
  keyvault          = true
  data              = true
  workload_identity = true
  jumpbox           = false
  edge              = false
  alerts            = true
  budget            = true
}

aks = {
  sku_tier                = "Standard"
  private_cluster_enabled = false

  # Who may reach the Kubernetes API (kubectl, helm). Empty = any address.
  # Listed: the addresses that may also open the shop (public_ingress
  # below). The address the cluster's own nodes come from is added by the
  # stack, so it is not repeated here. kubectl from any other address gets no
  # answer, Azure Cloud Shell included (a different address in every session:
  # scripts/ops/aks-ops.sh allow-my-address admits it until the next deploy).
  # az, Terraform and the pipeline do not use this API and work as before.
  # Deploy component aks after a change; see "Who can reach the cluster API"
  # in docs/RUNBOOK.md.
  api_authorized_ip_ranges = ["178.43.242.96/32", "78.11.122.50/32", "78.11.122.82/32"]

  # Gateway API CRDs managed by AKS: the shop is published through a
  # Gateway/HTTPRoute served by the Istio add-on (gitops/cluster-config).
  gateway_api_enabled = true

  # local_kubernetes_rbac | entra_kubernetes_rbac | entra_azure_rbac
  authentication = {
    mode = "local_kubernetes_rbac"
  }

  # The vertical pod autoscaler add-on is off in dev: nothing in this
  # repository uses it, and its pods reserve 50m CPU each on the system nodes
  # (300m and more together). The other add-ons keep their defaults: the shop
  # chart scales with KEDA, and policies assigned above the subscription look
  # into the cluster through the Azure Policy add-on. Deploy component aks
  # after a change; see "CPU reserved on the system nodes" in docs/RUNBOOK.md.
  addons = {
    vertical_pod_autoscaler_enabled = false
  }

  # 4 vCPUs / 16 GiB per node, half of the Standard_D8ds_v5 that staging and
  # prod use, to save cost. AKS requires at least 4 vCPUs for a system pool.
  # The OS disk is on the local disk of the VM (Ephemeral): it is part of the
  # VM price, where a managed premium disk per node is billed separately. Its
  # size has to fit the local disk, 150 GiB for Standard_D4ds_v5.
  # Changing vm_size or the OS disk on a live cluster replaces the nodes
  # through a temporary pool (systemtmp, usertmp): the cluster must be running
  # (resume it first), and the region needs vCPU quota for the old and the new
  # nodes at the same time.
  system_node_pool = {
    vm_size         = "Standard_D4ds_v5"
    node_count      = 2
    os_disk_type    = "Ephemeral"
    os_disk_size_gb = 128
  }

  # The shop chart schedules its pods onto nodes labelled shopsphere.io/pool=apps.
  # Add a map entry to add a pool; use auto_scaling = { min_count = 2, max_count = 5 }
  # instead of node_count to let the cluster autoscaler size it.
  # Standard_D2ls_v5 has no local disk, so its OS disk stays a managed one:
  # 64 GiB instead of the 128 GiB AKS picks by itself.
  user_node_pools = {
    user = {
      vm_size         = "Standard_D2ls_v5"
      node_count      = 2
      os_disk_size_gb = 64
      node_labels     = { "shopsphere.io/pool" = "apps" }
    }
  }
}

acr = {
  sku = "Standard"
}

# Container insights. Paste the resource ID of an existing Log Analytics
# workspace to use it; null creates log-shopsphere-dev in this environment.
# If the existing workspace is in another region, also set
# existing_log_analytics_workspace_location.
monitoring = {
  existing_log_analytics_workspace_id = null
  retention_in_days                   = 30
  daily_quota_gb                      = 5
}

# Budget notifications always go to the subscription owners; add addresses
# here to include others. The budget only notifies, it never stops resources:
# a message at 80% of the amount (cost so far this month) and another when the
# forecast for the month passes the amount. The same addresses get the alerts
# of the environment (node CPU). Deploy components `budget` and `alerts` after
# a change. An address written here can be read by everyone who can read the
# repository.
alert_emails   = ["kenoe02@heiway.net"]
monthly_budget = 200

# ---------------------------------------------------------------------------
# Used only when the matching component is switched on.
# ---------------------------------------------------------------------------
keyvault = {
  public_network_access_enabled = true
}

# Who may write secrets into the Key Vault (Key Vault Secrets Officer). Every
# identity that runs Terraform for dev is listed, so the plan is the same
# whoever runs it. These are object ids: identifiers, not credentials.
#   deployer  the account dev was built with (keep the label: it is the
#             assignment that already exists)
#   pipeline  the GitHub Actions identity (terraform-deploy and the plan check)
# A new entry is deployed with component keyvault by an account that may
# assign roles; the pipeline itself cannot.
secret_writer_principal_ids = {
  deployer = "ba1d2e24-4bf8-4580-82e8-25e76b485500"
  pipeline = "e211fdb6-54e7-44e2-b779-c01f84ddf35f"
}

data = {
  postgres_sku       = "B_Standard_B1ms"
  postgres_ha        = false
  redis_sku          = "Balanced_B0"
  redis_ha           = false
  servicebus_premium = false
}

# Bump to give PostgreSQL a new admin password and renew the expiry date of the
# generated Key Vault secrets (deploy component data, then
# scripts/ops/refresh-secrets.sh). 2: the first apply of this environment
# stopped between creating the server and storing its password.
# 3: the user and order services got their own databases; their connection
# secrets can only be written together with a new password.
secret_version = 3

ci_principal_id = ""

# dev publishes the shop gateway directly on a public address (no Front Door):
# https://shopsphere-dev-056836ea.westeurope.cloudapp.azure.com
# This opens HTTPS (443) on the node subnet, and HTTP (80) for one purpose:
# Let's Encrypt checks over port 80 that the name belongs to this gateway
# before it issues or renews the certificate (HTTP-01, see
# gitops/cluster-config/overlays/dev). The gateway serves nothing else there.
#
# Who can open the shop is sources:
#   sources = ["Internet"]          everyone
#   sources = ["203.0.113.7/32"]    only that address (several are allowed)
# A network with more than one internet line has more than one address, and a
# "what is my IP" page shows only the one that request left through: list each
# of them. 78.11.122.50 and 78.11.122.82 are the two lines of one network.
# "Who can reach the dev shop" in docs/RUNBOOK.md tells how to ask the gateway
# which address it sees.
# Change the line, merge, then deploy the network component (terraform-deploy
# workflow: dev, apply, network; or scripts/ops/tf.sh dev apply network). The
# same way back opens the shop again. Nothing in the cluster changes.
# internet_ports keeps port 80 open to everyone while 443 is limited, so the
# certificate keeps renewing. See "Who can reach the dev shop" in docs/RUNBOOK.md.
public_ingress = {
  ports          = [80, 443]
  sources        = ["178.43.242.96/32", "78.11.122.50/32", "78.11.122.82/32"]
  internet_ports = [80]
}

# Only used by the edge component (Front Door in front of an internal gateway).
public_host_name    = ""
ingress_internal_ip = ""
