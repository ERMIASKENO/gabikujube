variable "name" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "tenant_id" { type = string }
variable "private_endpoint_subnet_id" { type = string }
variable "private_dns_zone_id" { type = string }

variable "secret_writer_principal_ids" {
  description = "Who may write secrets (Key Vault Secrets Officer): label => object id. Every identity that runs Terraform for this vault must be listed, or it cannot store the generated secrets."
  type        = map(string)

  validation {
    condition     = length(var.secret_writer_principal_ids) > 0
    error_message = "secret_writer_principal_ids is empty: nobody could write the generated secrets into the vault."
  }

  validation {
    condition     = length(distinct(values(var.secret_writer_principal_ids))) == length(var.secret_writer_principal_ids)
    error_message = "secret_writer_principal_ids lists the same object id under two labels: Azure refuses a second identical role assignment."
  }
}

variable "public_network_access_enabled" {
  description = "false = reachable through the private endpoint only."
  type        = bool
  default     = false
}

variable "allowed_ip_ranges" {
  description = "With public access: the only addresses allowed in. Empty = any network."
  type        = list(string)
  default     = []
}

variable "secret_reader_principal_ids" {
  type    = map(string)
  default = {}
}

variable "tags" {
  type    = map(string)
  default = {}
}
