output "vnet_id" {
  value = azurerm_virtual_network.this.id
}

output "subnet_ids" {
  description = "Subnet ids. Each subnet is created complete: network security group, and NAT gateway egress where it applies."
  value       = { for key, subnet in azapi_resource.subnet : key => subnet.id }
}

output "network_security_group_ids" {
  description = "Network security group of each subnet, to attach rules from outside the module."
  value = merge(
    { for key, nsg in azurerm_network_security_group.subnet : key => nsg.id },
    { ops = azurerm_network_security_group.ops.id },
  )
}

output "private_dns_zone_ids" {
  description = "Map of private DNS zone name => id, released once the zones are linked to the virtual network."
  value       = { for k, z in azurerm_private_dns_zone.this : k => z.id }

  depends_on = [azurerm_private_dns_zone_virtual_network_link.this]
}

output "postgres_dns_zone_id" {
  value = azurerm_private_dns_zone.this["${var.name}.private.postgres.database.azure.com"].id
}

output "nat_public_ip" {
  description = "Stable egress IP for partner allow-lists."
  value       = azurerm_public_ip.nat.ip_address
}
