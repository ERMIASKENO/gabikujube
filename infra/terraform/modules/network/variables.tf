variable "name" {
  description = "Name suffix, e.g. shopsphere-prod."
  type        = string
}

variable "location" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "address_space" {
  description = "VNet CIDR. Must be a /16 so the cidrsubnet() layout fits."
  type        = string

  validation {
    condition     = can(cidrhost(var.address_space, 0)) && endswith(var.address_space, "/16")
    error_message = "address_space must be a valid /16 CIDR, e.g. 10.20.0.0/16."
  }
}

variable "zones" {
  type    = list(string)
  default = ["1", "2", "3"]
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "public_ingress" {
  description = "Inbound traffic allowed from outside into the AKS node subnet, for a public ingress gateway. No rule is created while ports is empty. source is a single address prefix: Internet, a CIDR or a service tag."
  type = object({
    ports  = optional(list(number), [])
    source = optional(string, "Internet")
  })
  default = {}

  validation {
    condition     = alltrue([for port in var.public_ingress.ports : port >= 1 && port <= 65535 && !contains([22, 3389], port)])
    error_message = "public_ingress.ports must be valid ports and must not include the management ports 22 and 3389."
  }
}
