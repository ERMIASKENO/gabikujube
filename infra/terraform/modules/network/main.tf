# Hub-less single-VNet layout per environment (a hub/spoke with Azure Firewall
# is the next step for multi-team estates; see docs/ARCHITECTURE.md).
#
#   10.x.0.0/16
#   ├─ snet-aks-nodes   /20  nodes only (Azure CNI Overlay: pods use 192.168/16)
#   ├─ snet-pe          /24  private endpoints (ACR, KV, Redis, Service Bus)
#   ├─ snet-pls         /24  Private Link Service for Front Door -> internal LB
#   ├─ snet-postgres    /24  delegated to PostgreSQL Flexible Server
#   └─ snet-ops         /24  jumpbox / self-hosted runner VM
locals {
  subnets = {
    aks_nodes = cidrsubnet(var.address_space, 4, 0)  # x.0.0/20
    pe        = cidrsubnet(var.address_space, 8, 16) # x.16.0/24
    pls       = cidrsubnet(var.address_space, 8, 17)
    postgres  = cidrsubnet(var.address_space, 8, 18)
    ops       = cidrsubnet(var.address_space, 8, 19)
  }

  private_dns_zones = toset([
    "privatelink.azurecr.io",
    "privatelink.vaultcore.azure.net",
    "privatelink.servicebus.windows.net",
    "privatelink.redis.azure.net",
    "${var.name}.private.postgres.database.azure.com",
  ])
}

resource "azurerm_virtual_network" "this" {
  name                = "vnet-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  address_space       = [var.address_space]
  tags                = var.tags
}

# Subnets are created in one request each, together with their network security
# group, NAT gateway and delegation. Landing zones commonly deny a subnet that
# has no network security group ("Subnets should have a Network Security
# Group"), which rules out creating the subnet first and associating afterwards.
#
# Adding a subnet: add an entry to local.subnets and local.subnet_bodies, and a
# name to local.default_nsg_subnets (or give it its own NSG like "ops").
locals {
  # subnets that get a plain NSG (Azure default rules only). Add rules to
  # azurerm_network_security_group.subnet with azurerm_network_security_rule.
  default_nsg_subnets = toset(["aks_nodes", "pe", "pls", "postgres"])

  subnet_names = {
    aks_nodes = "snet-aks-nodes"
    pe        = "snet-pe"
    pls       = "snet-pls"
    postgres  = "snet-postgres"
    ops       = "snet-ops"
  }

  subnet_bodies = {
    aks_nodes = {
      properties = {
        addressPrefixes      = [local.subnets.aks_nodes]
        networkSecurityGroup = { id = azurerm_network_security_group.subnet["aks_nodes"].id }
        natGateway           = { id = azurerm_nat_gateway.this.id }
      }
    }
    pe = {
      properties = {
        addressPrefixes                = [local.subnets.pe]
        networkSecurityGroup           = { id = azurerm_network_security_group.subnet["pe"].id }
        privateEndpointNetworkPolicies = "Enabled" # NSGs/UDRs apply to private endpoints
      }
    }
    pls = {
      properties = {
        addressPrefixes                   = [local.subnets.pls]
        networkSecurityGroup              = { id = azurerm_network_security_group.subnet["pls"].id }
        privateLinkServiceNetworkPolicies = "Disabled" # required for PLS NAT IPs
      }
    }
    postgres = {
      properties = {
        addressPrefixes      = [local.subnets.postgres]
        networkSecurityGroup = { id = azurerm_network_security_group.subnet["postgres"].id }
        delegations = [{
          name       = "postgres-flexible"
          properties = { serviceName = "Microsoft.DBforPostgreSQL/flexibleServers" }
        }]
      }
    }
    ops = {
      properties = {
        addressPrefixes      = [local.subnets.ops]
        networkSecurityGroup = { id = azurerm_network_security_group.ops.id }
        natGateway           = { id = azurerm_nat_gateway.this.id }
      }
    }
  }
}

resource "azurerm_network_security_group" "subnet" {
  for_each = local.default_nsg_subnets

  name                = "nsg-${replace(each.key, "_", "-")}-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# A public ingress gateway is a Kubernetes LoadBalancer service with a public
# address. Azure delivers that traffic to the nodes with the original client
# address, so the node subnet's NSG has to allow it; the default rules only
# admit the virtual network and the Azure load balancer probes.
#
# Who is admitted is public_ingress.sources: everyone ("Internet"), or a list
# of addresses. With a list, the ports named in internet_ports get a rule of
# their own that still admits everyone (port 80, where Let's Encrypt checks
# the name before it renews the certificate); the other ports are for the
# listed addresses only.
locals {
  ingress_for_everyone   = anytrue([for entry in var.public_ingress.sources : contains(["internet", "*", "0.0.0.0/0"], lower(entry))])
  ingress_internet_ports = [for port in var.public_ingress.ports : port if !local.ingress_for_everyone && contains(var.public_ingress.internet_ports, port)]
  ingress_source_ports   = [for port in var.public_ingress.ports : port if !contains(local.ingress_internet_ports, port)]
}

resource "azurerm_network_security_rule" "aks_public_ingress" {
  count = length(local.ingress_source_ports) > 0 ? 1 : 0

  name                        = "allow-public-ingress"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.subnet["aks_nodes"].name
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_address_prefix       = length(var.public_ingress.sources) == 1 ? var.public_ingress.sources[0] : null
  source_address_prefixes     = length(var.public_ingress.sources) > 1 ? var.public_ingress.sources : null
  source_port_range           = "*"
  destination_address_prefix  = "*"
  destination_port_ranges     = [for port in local.ingress_source_ports : tostring(port)]
  description                 = "Public ingress gateway of the AKS cluster"
}

resource "azurerm_network_security_rule" "aks_public_ingress_internet" {
  count = length(local.ingress_internet_ports) > 0 ? 1 : 0

  name                        = "allow-public-ingress-internet"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.subnet["aks_nodes"].name
  priority                    = 210
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_address_prefix       = "Internet"
  source_port_range           = "*"
  destination_address_prefix  = "*"
  destination_port_ranges     = [for port in local.ingress_internet_ports : tostring(port)]
  description                 = "Ports of the public ingress gateway that stay open to everyone"
}

resource "azapi_resource" "subnet" {
  for_each = local.subnet_names

  type      = "Microsoft.Network/virtualNetworks/subnets@2024-05-01"
  name      = each.value
  parent_id = azurerm_virtual_network.this.id
  body      = local.subnet_bodies[each.key]

  # Azure changes one subnet of a virtual network at a time.
  locks = [azurerm_virtual_network.this.id]

  # the NAT gateway must have its address before a subnet uses it for egress
  depends_on = [azurerm_nat_gateway_public_ip_association.this]
}

# ---------------------------------------------------------------------------
# Egress: NAT Gateway instead of LB outbound rules -> predictable egress IP
# (allow-listable by partners) and no SNAT port exhaustion under load.
# ---------------------------------------------------------------------------
resource "azurerm_public_ip" "nat" {
  name                = "pip-nat-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = var.zones
  tags                = var.tags
}

resource "azurerm_nat_gateway" "this" {
  name                    = "ng-${var.name}"
  location                = var.location
  resource_group_name     = var.resource_group_name
  sku_name                = "Standard"
  idle_timeout_in_minutes = 10
  tags                    = var.tags
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  nat_gateway_id       = azurerm_nat_gateway.this.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

# ---------------------------------------------------------------------------
# NSG for the ops subnet: nothing inbound from the internet. Access is via
# Azure Bastion + Entra ID SSH login (no keys handed out, no public IP).
# ---------------------------------------------------------------------------
resource "azurerm_network_security_group" "ops" {
  name                = "nsg-ops-${var.name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags

  security_rule {
    name                       = "allow-ssh-from-vnet"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "deny-all-inbound"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

# ---------------------------------------------------------------------------
# Private DNS so PaaS FQDNs resolve to private endpoint IPs inside the VNet
# ---------------------------------------------------------------------------
resource "azurerm_private_dns_zone" "this" {
  for_each            = local.private_dns_zones
  name                = each.value
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "this" {
  for_each              = local.private_dns_zones
  name                  = "link-${var.name}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.this[each.key].name
  virtual_network_id    = azurerm_virtual_network.this.id
  registration_enabled  = false
  tags                  = var.tags
}
