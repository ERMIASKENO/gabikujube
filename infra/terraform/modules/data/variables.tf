variable "name" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "resource_group_id" { type = string }
variable "tenant_id" { type = string }
variable "key_vault_id" { type = string }
variable "postgres_subnet_id" { type = string }
variable "postgres_dns_zone_id" { type = string }
variable "private_endpoint_subnet_id" { type = string }
variable "redis_dns_zone_id" { type = string }
variable "servicebus_dns_zone_id" { type = string }

variable "secret_version" {
  description = "Bump to rotate generated credentials (write-only attributes)."
  type        = number
  default     = 1
}

variable "secret_validity_days" {
  description = "Days until the generated Key Vault secrets expire. Must not exceed the maximum the landing-zone policy allows."
  type        = number
  default     = 90

  validation {
    condition     = var.secret_validity_days >= 1 && var.secret_validity_days <= 730
    error_message = "secret_validity_days must be between 1 and 730."
  }
}

variable "postgres_sku" {
  type    = string
  default = "B_Standard_B1ms"
}

variable "postgres_storage_mb" {
  type    = number
  default = 32768
}

variable "postgres_ha" {
  type    = bool
  default = false
}

variable "redis_sku" {
  description = "Azure Managed Redis SKU, e.g. Balanced_B0 (dev) / Balanced_B5 (prod)."
  type        = string
  default     = "Balanced_B0"
}

variable "redis_ha" {
  type    = bool
  default = false
}

variable "servicebus_premium" {
  type    = bool
  default = false
}

variable "tags" {
  type    = map(string)
  default = {}
}
