# ------------------------------------------------------------------ placement
variable "name" {
  description = "Name suffix, e.g. shopsphere-dev. The cluster is named aks-<name>."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,38}[a-z0-9]$", var.name))
    error_message = "name must be 2-40 characters: lowercase letters, digits and hyphens, starting and ending with a letter or digit."
  }
}

variable "location" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "vnet_id" {
  description = "Virtual network of the node subnet. The cluster identity gets Network Contributor on it."
  type        = string
}

variable "node_subnet_id" {
  description = "Subnet for the nodes of every pool (Azure CNI Overlay: pods do not use subnet addresses)."
  type        = string
}

variable "zones" {
  description = "Availability zones used by pools that do not set their own. Use [] in regions without zones."
  type        = list(string)
  default     = ["1", "2", "3"]
}

# ------------------------------------------------------------- control plane
variable "kubernetes_version" {
  description = "Minor version only (e.g. 1.36). Patch upgrades are automatic."
  type        = string

  validation {
    condition     = can(regex("^1\\.[0-9]{2}$", var.kubernetes_version))
    error_message = "Use a minor version like 1.36 so patch auto-upgrades don't cause drift."
  }
}

variable "sku_tier" {
  description = "AKS pricing tier: Free, Standard (uptime SLA) or Premium (long-term support)."
  type        = string
  default     = "Standard"

  validation {
    condition     = contains(["Free", "Standard", "Premium"], var.sku_tier)
    error_message = "sku_tier must be Free, Standard or Premium."
  }
}

variable "support_plan" {
  type    = string
  default = "KubernetesOfficial"

  validation {
    condition     = contains(["KubernetesOfficial", "AKSLongTermSupport"], var.support_plan)
    error_message = "support_plan must be KubernetesOfficial or AKSLongTermSupport."
  }
}

variable "automatic_upgrade_channel" {
  description = "patch, rapid, node-image or stable. null disables automatic cluster upgrades."
  type        = string
  default     = "patch"
}

variable "node_os_upgrade_channel" {
  description = "Unmanaged, SecurityPatch, NodeImage or None."
  type        = string
  default     = "NodeImage"
}

variable "private_cluster_enabled" {
  description = "true = the API server is reachable only from inside the virtual network."
  type        = bool
  default     = false
}

variable "api_authorized_ip_ranges" {
  description = "Public API server only: CIDRs allowed to reach it. Empty = no restriction."
  type        = list(string)
  default     = []
}

variable "tenant_id" {
  description = "Entra tenant for the Entra authentication modes. null = tenant of the subscription."
  type        = string
  default     = null
}

variable "authentication" {
  # mode (the three choices of the Azure portal):
  #   local_kubernetes_rbac  local accounts with Kubernetes RBAC (certificate kubeconfig)
  #   entra_kubernetes_rbac  Microsoft Entra ID sign-in, authorisation with Kubernetes RBAC
  #   entra_azure_rbac       Microsoft Entra ID sign-in, authorisation with Azure RBAC
  # local_accounts_enabled defaults to true for local_kubernetes_rbac and false for the Entra modes.
  description = "How people and pipelines sign in to the Kubernetes API."
  type = object({
    mode                   = optional(string, "local_kubernetes_rbac")
    local_accounts_enabled = optional(bool)
    admin_group_object_ids = optional(list(string), [])
  })
  default = {}

  validation {
    condition     = contains(["local_kubernetes_rbac", "entra_kubernetes_rbac", "entra_azure_rbac"], var.authentication.mode)
    error_message = "authentication.mode must be local_kubernetes_rbac, entra_kubernetes_rbac or entra_azure_rbac."
  }

  validation {
    condition     = var.authentication.mode != "local_kubernetes_rbac" || var.authentication.local_accounts_enabled != false
    error_message = "local_kubernetes_rbac needs local accounts: remove local_accounts_enabled = false or pick an Entra mode."
  }
}

# ----------------------------------------------------------------- node pools
variable "system_node_pool" {
  # Fixed size by default; set auto_scaling to hand the node count to the cluster autoscaler.
  # AKS requires at least 4 vCPUs and 4 GB of memory for system pools.
  description = "The system pool, which runs the cluster add-ons."
  type = object({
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
  })
  default = {}

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,8}$", var.system_node_pool.name))
    error_message = "system_node_pool.name must be 1-9 lowercase letters or digits and start with a letter."
  }

  validation {
    condition     = var.system_node_pool.auto_scaling != null || var.system_node_pool.node_count >= 1
    error_message = "A system pool needs at least one node."
  }

  validation {
    condition = (
      var.system_node_pool.auto_scaling == null ||
      try(var.system_node_pool.auto_scaling.min_count >= 1 && var.system_node_pool.auto_scaling.max_count >= var.system_node_pool.auto_scaling.min_count, false)
    )
    error_message = "system_node_pool.auto_scaling needs 1 <= min_count <= max_count."
  }
}

variable "user_node_pools" {
  # Add a map entry to add a pool, remove it to delete the pool.
  # A pool with priority "Spot" gets the spot label and taint automatically.
  description = "User pools (application workloads), keyed by pool name."
  type = map(object({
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
  }))
  default = {}

  validation {
    condition     = alltrue([for name in keys(var.user_node_pools) : can(regex("^[a-z][a-z0-9]{0,8}$", name))])
    error_message = "User pool names must be 1-9 lowercase letters or digits and start with a letter."
  }

  validation {
    condition     = alltrue([for pool in values(var.user_node_pools) : contains(["Regular", "Spot"], pool.priority)])
    error_message = "priority must be Regular or Spot."
  }

  validation {
    condition = alltrue([
      for pool in values(var.user_node_pools) :
      pool.auto_scaling == null || try(pool.auto_scaling.min_count >= 0 && pool.auto_scaling.max_count >= pool.auto_scaling.min_count, false)
    ])
    error_message = "auto_scaling needs 0 <= min_count <= max_count."
  }
}

# ------------------------------------------------------------------- network
variable "network" {
  description = "Azure CNI Overlay with the Cilium data plane. The pod and service ranges must not overlap the virtual network or anything connected to it."
  type = object({
    outbound_type  = optional(string, "userAssignedNATGateway")
    pod_cidr       = optional(string, "192.168.0.0/16")
    service_cidr   = optional(string, "10.240.0.0/16")
    dns_service_ip = optional(string, "10.240.0.10")
  })
  default = {}

  validation {
    condition     = contains(["loadBalancer", "userDefinedRouting", "managedNATGateway", "userAssignedNATGateway", "none"], var.network.outbound_type)
    error_message = "network.outbound_type must be loadBalancer, userDefinedRouting, managedNATGateway, userAssignedNATGateway or none."
  }

  validation {
    condition     = can(cidrhost(var.network.pod_cidr, 0)) && can(cidrhost(var.network.service_cidr, 0))
    error_message = "network.pod_cidr and network.service_cidr must be valid CIDR blocks."
  }

  validation {
    condition = try(
      cidrhost("${var.network.dns_service_ip}/${split("/", var.network.service_cidr)[1]}", 0) == cidrhost(var.network.service_cidr, 0) &&
      var.network.dns_service_ip != cidrhost(var.network.service_cidr, 0) &&
      var.network.dns_service_ip != cidrhost(var.network.service_cidr, 1),
      false
    )
    error_message = "network.dns_service_ip must be inside service_cidr and must not be its first address (reserved for the kubernetes service)."
  }
}

# ---------------------------------------------------------------- monitoring
variable "log_analytics_workspace_id" {
  description = "Workspace for Container insights and control-plane logs. Required when either is enabled."
  type        = string
  default     = null
}

variable "log_analytics_workspace_location" {
  description = "Region of the workspace (the Container insights data collection rule must live there). null = cluster region."
  type        = string
  default     = null
}

variable "container_insights" {
  description = "Container insights with managed-identity authentication: monitoring add-on, data collection rule and its association."
  type = object({
    enabled                  = optional(bool, true)
    streams                  = optional(list(string), ["Microsoft-ContainerInsights-Group-Default"])
    data_collection_interval = optional(string, "1m")
    namespace_filtering_mode = optional(string, "Off")
    namespaces               = optional(list(string), [])
    container_log_v2_enabled = optional(bool, true)
  })
  default = {}

  validation {
    condition     = contains(["Off", "Include", "Exclude"], var.container_insights.namespace_filtering_mode)
    error_message = "container_insights.namespace_filtering_mode must be Off, Include or Exclude."
  }
}

variable "diagnostic_log_categories" {
  description = "Control-plane log categories sent to the workspace. [] disables the diagnostic setting."
  type        = list(string)
  default     = ["kube-audit-admin", "kube-apiserver", "cluster-autoscaler", "guard"]
}

# -------------------------------------------------------------- service mesh
variable "service_mesh" {
  # revisions holds one revision in normal operation and two during a canary upgrade.
  # What a region offers: az aks mesh get-revisions --location <region> -o table
  description = "Istio-based service mesh add-on."
  type = object({
    enabled                          = optional(bool, false)
    revisions                        = optional(list(string), [])
    internal_ingress_gateway_enabled = optional(bool, false)
    external_ingress_gateway_enabled = optional(bool, false)
  })
  default = {}

  validation {
    condition     = !var.service_mesh.enabled || contains([1, 2], length(var.service_mesh.revisions))
    error_message = "service_mesh.revisions needs one revision (two during a canary upgrade) when the mesh is enabled."
  }

  validation {
    condition     = alltrue([for revision in var.service_mesh.revisions : can(regex("^asm-[0-9]+-[0-9]+$", revision))])
    error_message = "Mesh revisions look like asm-1-31."
  }
}

variable "gateway_api_enabled" {
  description = "Install the AKS managed Gateway API CRDs (standard channel). Required for Gateway/HTTPRoute ingress with the Istio add-on; AKS upgrades the CRDs with the cluster. Same as: az aks update --enable-gateway-api"
  type        = bool
  default     = false
}

# -------------------------------------------------------------------- add-ons
variable "addons" {
  type = object({
    azure_policy_enabled            = optional(bool, true)
    workload_identity_enabled       = optional(bool, true)
    keda_enabled                    = optional(bool, true)
    vertical_pod_autoscaler_enabled = optional(bool, true)
    image_cleaner_enabled           = optional(bool, true)
    image_cleaner_interval_hours    = optional(number, 48)
    cost_analysis_enabled           = optional(bool, true)
    blob_csi_driver_enabled         = optional(bool, false)
  })
  default = {}
}

variable "maintenance" {
  description = "Weekly windows for automatic cluster upgrades and node image upgrades (start_time in utc_offset)."
  type = object({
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
  })
  default = {}
}

variable "tags" {
  type    = map(string)
  default = {}
}
