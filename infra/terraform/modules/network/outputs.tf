output "vnet_id" {
  value = azurerm_virtual_network.this.id
}

output "subnet_ids" {
  description = "Subnet ids, released only once egress (NAT gateway) and the ops NSG are attached, so nothing is created in a half-configured subnet."
  value = {
    aks_nodes = azurerm_subnet.aks_nodes.id
    pe        = azurerm_subnet.pe.id
    pls       = azurerm_subnet.pls.id
    postgres  = azurerm_subnet.postgres.id
    ops       = azurerm_subnet.ops.id
  }

  depends_on = [
    azurerm_nat_gateway_public_ip_association.this,
    azurerm_subnet_nat_gateway_association.aks,
    azurerm_subnet_nat_gateway_association.ops,
    azurerm_subnet_network_security_group_association.ops,
  ]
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
