# ============================================================================
# Inputs of the platform stack.
#   terraform.tfvars    values shared by every environment (loaded automatically)
#   envs/<env>.tfvars   what differs per environment (-var-file)
# Every object below has per-attribute defaults, so an environment only states
# what it wants to change.
# ============================================================================

# ---------------------------------------------------------------- identity
variable "env" {
  description = "Environment name; part of every resource name."
  type        = string

  validation {
    condition     = contains(["dev", "staging", "prod"], var.env)
    error_message = "env must be dev, staging or prod."
  }
}

variable "project" {
  description = "Short project name; part of every resource name."
  type        = string
  default     = "shopsphere"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,14}$", var.project))
    error_message = "project must be 2-15 lowercase letters or digits and start with a letter."
  }
}

variable "subscription_id" {
  description = "Subscription this environment deploys to. null = take it from ARM_SUBSCRIPTION_ID."
  type        = string
  default     = null

  validation {
    condition     = var.subscription_id == null || can(regex("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$", var.subscription_id))
    error_message = "subscription_id must be a subscription GUID."
  }
}

variable "location" {
  description = "Azure region of every resource in the environment."
  type        = string
  default     = "westeurope"
}

variable "zones" {
  description = "Availability zones for node pools and the NAT gateway address. Use [] in regions without zones."
  type        = list(string)
  default     = ["1", "2", "3"]
}

variable "unique_suffix" {
  description = "Appended to globally unique names (container registry, Key Vault) when the plain name is taken."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-z0-9]{0,6}$", var.unique_suffix))
    error_message = "unique_suffix must be at most 6 lowercase letters or digits."
  }
}

variable "owner" {
  type    = string
  default = "platform-team"
}

variable "cost_center" {
  type    = string
  default = "ecommerce"
}

variable "repository" {
  description = "GitHub repository that manages these resources (tag only)."
  type        = string
  default     = "ERMIASKENO/gabikujube"
}

variable "extra_tags" {
  description = "Tags added to the standard set on every resource."
  type        = map(string)
  default     = {}
}

# -------------------------------------------------------------- components
variable "components" {
  description = "Which building blocks this environment consists of. Turning one off removes its resources on the next apply."
  type = object({
    network           = optional(bool, true)
    monitoring        = optional(bool, true)
    acr               = optional(bool, true)
    aks               = optional(bool, true)
    keyvault          = optional(bool, false)
    data              = optional(bool, false)
    workload_identity = optional(bool, false)
    jumpbox           = optional(bool, false)
    edge              = optional(bool, false)
    alerts            = optional(bool, true)
    budget            = optional(bool, true)
  })
  default = {}

  validation {
    condition     = var.components.network || !(var.components.aks || var.components.keyvault || var.components.data || var.components.jumpbox)
    error_message = "aks, keyvault, data and jumpbox need the network component."
  }

  validation {
    condition     = var.components.keyvault || !var.components.data
    error_message = "data needs the keyvault component (generated credentials are stored there)."
  }

  validation {
    condition     = var.components.aks || !(var.components.workload_identity || var.components.edge)
    error_message = "workload_identity and edge need the aks component."
  }
}

# --------------------------------------------------------------------- network
variable "address_space" {
  description = "Virtual network range, a /16. Must not overlap the AKS pod and service ranges."
  type        = string
  default     = "10.10.0.0/16"
}

# ------------------------------------------------------------------------- AKS
variable "kubernetes_version" {
  description = "Minor version only (e.g. 1.36). See what a region offers: az aks get-versions --location <region> -o table"
  type        = string
}

variable "service_mesh" {
  description = "Istio-based service mesh add-on. One revision normally, two during a canary upgrade."
  type = object({
    enabled                          = optional(bool, true)
    revisions                        = optional(list(string), [])
    internal_ingress_gateway_enabled = optional(bool, false)
    external_ingress_gateway_enabled = optional(bool, false)
  })
  default = {}
}

variable "aks" {
  description = "Cluster settings. The defaults are the baseline: Standard tier, local accounts with Kubernetes RBAC, 2 system + 2 user nodes."
  type = object({
    sku_tier                  = optional(string, "Standard")
    automatic_upgrade_channel = optional(string, "patch")
    node_os_upgrade_channel   = optional(string, "NodeImage")
    private_cluster_enabled   = optional(bool, false)
    api_authorized_ip_ranges  = optional(list(string), [])

    # AKS managed Gateway API CRDs: needed when the shop is exposed through a
    # Gateway/HTTPRoute served by the Istio add-on (gitops/cluster-config).
    gateway_api_enabled = optional(bool, false)

    authentication = optional(object({
      mode                   = optional(string, "local_kubernetes_rbac")
      local_accounts_enabled = optional(bool)
    }), {})

    system_node_pool = optional(object({
      name                         = optional(string, "system")
      vm_size                      = optional(string, "Standard_D8ds_v5")
      node_count                   = optional(number, 2)
      auto_scaling                 = optional(object({ min_count = number, max_count = number }))
      zones                        = optional(list(string))
      os_sku                       = optional(string, "AzureLinux")
      os_disk_type                 = optional(string)
      os_disk_size_gb              = optional(number)
      max_pods                     = optional(number)
      only_critical_addons_enabled = optional(bool, false)
      node_labels                  = optional(map(string), {})
      max_surge                    = optional(string, "10%")
      drain_timeout_in_minutes     = optional(number, 30)
    }), {})

    user_node_pools = optional(map(object({
      vm_size                  = string
      node_count               = optional(number, 2)
      auto_scaling             = optional(object({ min_count = number, max_count = number }))
      zones                    = optional(list(string))
      os_sku                   = optional(string, "AzureLinux")
      os_disk_type             = optional(string)
      os_disk_size_gb          = optional(number)
      max_pods                 = optional(number)
      priority                 = optional(string, "Regular")
      spot_max_price           = optional(number, -1)
      node_labels              = optional(map(string), {})
      node_taints              = optional(list(string), [])
      max_surge                = optional(string, "10%")
      drain_timeout_in_minutes = optional(number, 30)
      })), {
      user = {
        vm_size     = "Standard_D2ls_v5"
        node_count  = 2
        node_labels = { "shopsphere.io/pool" = "apps" }
      }
    })

    network = optional(object({
      outbound_type  = optional(string, "userAssignedNATGateway")
      pod_cidr       = optional(string, "192.168.0.0/16")
      service_cidr   = optional(string, "10.240.0.0/16")
      dns_service_ip = optional(string, "10.240.0.10")
    }), {})

    addons = optional(object({
      azure_policy_enabled            = optional(bool, true)
      workload_identity_enabled       = optional(bool, true)
      keda_enabled                    = optional(bool, true)
      vertical_pod_autoscaler_enabled = optional(bool, true)
      image_cleaner_enabled           = optional(bool, true)
      image_cleaner_interval_hours    = optional(number, 48)
      cost_analysis_enabled           = optional(bool, true)
      blob_csi_driver_enabled         = optional(bool, false)
    }), {})

    maintenance = optional(object({
      auto_upgrade = optional(object({
        day_of_week = optional(string, "Sunday")
        start_time  = optional(string, "02:00")
        duration    = optional(number, 4)
        utc_offset  = optional(string, "+00:00")
      }), {})
      node_os = optional(object({
        day_of_week = optional(string, "Saturday")
        start_time  = optional(string, "02:00")
        duration    = optional(number, 4)
        utc_offset  = optional(string, "+00:00")
      }), {})
    }), {})
  })
  default = {}
}

variable "admin_group_object_ids" {
  description = "Entra groups that administer the cluster (Entra authentication modes) and may sign in to the ops VM."
  type        = list(string)
  default     = []
}

# ------------------------------------------------------------------------- ACR
variable "acr" {
  description = "Container registry. Private endpoint, zone redundancy, geo-replication and the retention policy need the Premium plan."
  type = object({
    sku                           = optional(string, "Standard")
    public_network_access_enabled = optional(bool, true)
    private_endpoint_enabled      = optional(bool, false)
    zone_redundancy_enabled       = optional(bool, false)
    geo_replication_locations     = optional(list(string), [])
    untagged_retention_days       = optional(number, 14)
  })
  default = {}

  validation {
    condition     = !var.acr.private_endpoint_enabled || var.components.network
    error_message = "acr.private_endpoint_enabled needs the network component."
  }
}

variable "ci_principal_id" {
  description = "Object id of the GitHub Actions identity that pushes images (scripts/bootstrap/github-oidc.sh). Empty = nobody gets AcrPush."
  type        = string
  default     = ""
}

# ------------------------------------------------------------------ monitoring
variable "monitoring" {
  description = "Log Analytics, Container insights and control-plane logs. Leave existing_log_analytics_workspace_id null to create a workspace."
  type = object({
    existing_log_analytics_workspace_id       = optional(string)
    existing_log_analytics_workspace_location = optional(string)
    retention_in_days                         = optional(number, 30)
    daily_quota_gb                            = optional(number, 5)
    diagnostic_log_categories                 = optional(list(string), ["kube-audit-admin", "kube-apiserver", "cluster-autoscaler", "guard"])

    container_insights = optional(object({
      enabled                  = optional(bool, true)
      streams                  = optional(list(string), ["Microsoft-ContainerInsights-Group-Default"])
      data_collection_interval = optional(string, "1m")
      namespace_filtering_mode = optional(string, "Off")
      namespaces               = optional(list(string), [])
      container_log_v2_enabled = optional(bool, true)
    }), {})
  })
  default = {}

  validation {
    condition = (
      var.monitoring.existing_log_analytics_workspace_id == null ||
      can(regex("(?i)^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/Microsoft\\.OperationalInsights/workspaces/[^/]+$", var.monitoring.existing_log_analytics_workspace_id))
    )
    error_message = "existing_log_analytics_workspace_id must look like /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>."
  }
}

variable "alert_emails" {
  description = "Recipients of platform alerts and budget notifications."
  type        = list(string)
  default     = []
}

variable "monthly_budget" {
  description = "Monthly budget of the resource group in the subscription's currency. Notification only: nothing is stopped."
  type        = number
  default     = 0

  validation {
    condition     = !var.components.budget || var.monthly_budget > 0
    error_message = "Set monthly_budget, or turn the budget component off."
  }
}

variable "budget_start_date" {
  description = "First day of a month, RFC3339. null = the month of the first apply."
  type        = string
  default     = null
}

# ------------------------------------------------------- Key Vault and data
variable "keyvault" {
  description = "Key Vault network access. With public access and no allowed_ip_ranges, any network can reach it (Entra ID and RBAC still apply)."
  type = object({
    public_network_access_enabled = optional(bool, false)
    allowed_ip_ranges             = optional(list(string), [])
  })
  default = {}
}

variable "secret_writer_principal_ids" {
  description = "Who may write Key Vault secrets (Key Vault Secrets Officer): label => object id. List every identity that runs Terraform for this environment (an account, the pipeline). Empty = whoever runs Terraform, under the label deployer; keep that label for the identity an existing environment was built with."
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([
      for id in values(var.secret_writer_principal_ids) : can(regex("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$", id))
    ])
    error_message = "secret_writer_principal_ids takes object ids (GUIDs), not names or application ids."
  }
}

variable "data" {
  description = "PostgreSQL, Azure Managed Redis and Service Bus sizing."
  type = object({
    postgres_sku       = optional(string, "B_Standard_B1ms")
    postgres_ha        = optional(bool, false)
    redis_sku          = optional(string, "Balanced_B0")
    redis_ha           = optional(bool, false)
    servicebus_premium = optional(bool, false)
  })
  default = {}
}

variable "secret_version" {
  description = "Bump to rotate generated DB credentials."
  type        = number
  default     = 1
}

# ---------------------------------------------------------- ops VM and edge
variable "ops_ssh_public_key" {
  description = "Break-glass SSH key of the ops VM. Required by the jumpbox component."
  type        = string
  default     = ""

  validation {
    condition     = !var.components.jumpbox || var.ops_ssh_public_key != ""
    error_message = "The jumpbox component needs ops_ssh_public_key."
  }
}

variable "public_host_name" {
  description = "Public host served by Front Door, e.g. shop.example.com. Required by the edge component."
  type        = string
  default     = ""

  validation {
    condition     = !var.components.edge || var.public_host_name != ""
    error_message = "The edge component needs public_host_name."
  }
}

variable "public_ingress" {
  description = "Opens the AKS node subnet to inbound traffic for a PUBLIC ingress gateway (a Kubernetes LoadBalancer service with a public address). Leave ports empty when the gateway is internal and published through Front Door (the edge component). sources says who may reach the ports: [\"Internet\"] for everyone, or your own IPv4 addresses and ranges such as [\"203.0.113.7/32\"]. internet_ports stay open to everyone while the other ports are limited to sources. The network module checks the values; source (one prefix) was replaced by sources and is refused."
  type = object({
    ports          = optional(list(number), [])
    sources        = optional(list(string), ["Internet"])
    internet_ports = optional(list(number), [])
    source         = optional(string)
  })
  default = {}
}

variable "ingress_internal_ip" {
  description = "Static IP pinned on the ingress internal load balancer (inside the AKS node subnet). Required by the edge component."
  type        = string
  default     = ""
}

variable "frontdoor_pls_name" {
  description = "Name of the private link service AKS creates for the ingress gateway. Required by the edge component, which is a second phase after the gateway exists."
  type        = string
  default     = ""

  validation {
    condition     = !var.components.edge || var.frontdoor_pls_name != ""
    error_message = "The edge component needs frontdoor_pls_name (deploy the ingress gateway first)."
  }
}

variable "public_dns_zone_id" {
  description = "Optional Azure DNS zone for cert-manager DNS-01."
  type        = string
  default     = ""
}

variable "register_resource_providers" {
  description = "Allow deployment-time Azure resource-provider registration. Cloud PR plans explicitly disable this."
  type        = bool
  default     = true
}

variable "frontdoor_origin_tls_name" {
  description = "DNS SAN of the origin certificate. Required for production edge; distinct from the private IP used to provision the internal LB."
  type        = string
  default     = ""
}
