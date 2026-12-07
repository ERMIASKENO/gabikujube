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
  description = "Inbound traffic allowed from outside into the AKS node subnet, for a public ingress gateway. No rule is created while ports is empty. sources says who may reach the ports: [\"Internet\"] for everyone, or your own IPv4 addresses and ranges, e.g. [\"203.0.113.7/32\"] (a service tag can only stand alone). internet_ports are the ports that stay open to everyone while the others are limited to sources; they have no effect while sources is Internet."
  type = object({
    ports          = optional(list(number), [])
    sources        = optional(list(string), ["Internet"])
    internet_ports = optional(list(number), [])
    source         = optional(string)
  })
  default = {}

  validation {
    condition     = alltrue([for port in var.public_ingress.ports : port >= 1 && port <= 65535 && !contains([22, 3389], port)])
    error_message = "public_ingress.ports must be valid ports and must not include the management ports 22 and 3389."
  }

  # Kept in the type only to be refused: left out of it, an old
  # `source = "<range>"` would be dropped without a word and the ports would
  # be open to everyone.
  validation {
    condition     = var.public_ingress.source == null
    error_message = "public_ingress.source was replaced by public_ingress.sources, a list: write sources = [\"<address or range>\"]."
  }

  validation {
    condition     = length(var.public_ingress.sources) > 0
    error_message = "public_ingress.sources must name at least one source. To admit nobody, leave ports empty."
  }

  validation {
    condition     = length(var.public_ingress.sources) == 1 || alltrue([for entry in var.public_ingress.sources : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?$", entry))])
    error_message = "With more than one entry, public_ingress.sources must be IPv4 addresses or ranges such as 203.0.113.7/32. Internet or a service tag can only be the single entry."
  }

  validation {
    condition     = alltrue([for port in var.public_ingress.internet_ports : contains(var.public_ingress.ports, port)])
    error_message = "public_ingress.internet_ports must be among public_ingress.ports."
  }
}
