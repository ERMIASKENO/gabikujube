variable "name" {
  description = "Registry name: globally unique, 5-50 letters and digits."
  type        = string

  validation {
    condition     = can(regex("^[a-zA-Z0-9]{5,50}$", var.name))
    error_message = "The registry name must be 5-50 letters and digits."
  }
}

variable "location" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "sku" {
  description = "Pricing plan: Basic, Standard or Premium."
  type        = string
  default     = "Standard"

  validation {
    condition     = contains(["Basic", "Standard", "Premium"], var.sku)
    error_message = "sku must be Basic, Standard or Premium."
  }
}

variable "public_network_access_enabled" {
  description = "Premium only: set false to make the registry reachable through its private endpoint alone."
  type        = bool
  default     = true
}

variable "private_endpoint_enabled" {
  description = "Premium only: create a private endpoint (needs private_endpoint_subnet_id and private_dns_zone_id)."
  type        = bool
  default     = false
}

variable "private_endpoint_subnet_id" {
  type    = string
  default = null
}

variable "private_dns_zone_id" {
  description = "Id of the privatelink.azurecr.io private DNS zone."
  type        = string
  default     = null
}

variable "zone_redundancy_enabled" {
  description = "Premium only."
  type        = bool
  default     = false
}

variable "geo_replication_locations" {
  description = "Premium only: additional regions that hold a replica."
  type        = list(string)
  default     = []
}

variable "untagged_retention_days" {
  description = "Premium only: days before untagged manifests are deleted. On other plans use scripts/ops/acr-cleanup.sh."
  type        = number
  default     = 14
}

variable "pull_principal_ids" {
  description = "Map of stable name => principal id (map, not list, so for_each keys are known at plan time)."
  type        = map(string)
  default     = {}
}

variable "push_principal_ids" {
  type    = map(string)
  default = {}
}

variable "tags" {
  type    = map(string)
  default = {}
}
