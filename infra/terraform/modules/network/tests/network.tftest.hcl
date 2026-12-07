# `terraform test` with a mocked provider: runs in CI in seconds, no Azure
# credentials, and catches CIDR-math / validation regressions in the module.
mock_provider "azurerm" {}
mock_provider "azapi" {}

variables {
  name                = "shopsphere-test"
  location            = "westeurope"
  resource_group_name = "rg-test"
  address_space       = "10.99.0.0/16"
}

run "subnet_layout" {
  command = plan

  assert {
    condition     = local.subnets.aks_nodes == "10.99.0.0/20"
    error_message = "AKS node subnet must be the first /20."
  }
  assert {
    condition     = local.subnet_bodies.pls.properties.privateLinkServiceNetworkPolicies == "Disabled"
    error_message = "PLS subnet must disable private link service network policies."
  }
  assert {
    condition     = length(azapi_resource.subnet) == 5 && length(azurerm_network_security_group.subnet) == 4
    error_message = "Expected 5 subnets, each with a network security group (4 default ones plus ops)."
  }
  assert {
    condition     = length(azurerm_private_dns_zone.this) == 5
    error_message = "Expected 5 private DNS zones."
  }
  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress) == 0
    error_message = "No inbound rule may exist unless public_ingress.ports is set."
  }
}

run "public_ingress_rule" {
  command = plan
  variables {
    public_ingress = { ports = [443] }
  }

  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress) == 1
    error_message = "public_ingress.ports must create one inbound rule on the node subnet."
  }
  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].source_address_prefix == "Internet"
    error_message = "The source defaults to Internet."
  }
  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress_internet) == 0
    error_message = "Open to everyone needs one rule only."
  }
}

# dev as it is while the shop is open: internet_ports changes nothing
run "public_ingress_open_to_everyone" {
  command = plan
  variables {
    public_ingress = { ports = [80, 443], sources = ["Internet"], internet_ports = [80] }
  }

  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].destination_port_ranges == toset(["80", "443"])
    error_message = "With Internet as the source one rule carries every port."
  }
  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress_internet) == 0
    error_message = "internet_ports must not add a rule while the source is Internet."
  }
}

run "public_ingress_limited_to_one_address" {
  command = plan
  variables {
    public_ingress = { ports = [80, 443], sources = ["203.0.113.7/32"], internet_ports = [80] }
  }

  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].source_address_prefix == "203.0.113.7/32"
    error_message = "A single source must be the source of the rule."
  }
  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].destination_port_ranges == toset(["443"])
    error_message = "The listed address gets the ports that are not internet_ports: 443 only."
  }
  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress_internet[0].source_address_prefix == "Internet"
    error_message = "internet_ports must stay open to everyone."
  }
  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress_internet[0].destination_port_ranges == toset(["80"])
    error_message = "Only port 80 may stay open to everyone."
  }
  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].priority != azurerm_network_security_rule.aks_public_ingress_internet[0].priority
    error_message = "Two rules of one security group need different priorities."
  }
}

run "public_ingress_limited_to_several_addresses" {
  command = plan
  variables {
    public_ingress = { ports = [443], sources = ["203.0.113.7", "198.51.100.0/24"] }
  }

  assert {
    condition     = azurerm_network_security_rule.aks_public_ingress[0].source_address_prefixes == toset(["203.0.113.7", "198.51.100.0/24"])
    error_message = "Several sources must all be admitted."
  }
  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress_internet) == 0
    error_message = "Without internet_ports nothing stays open to everyone."
  }
}

# every opened port is an internet port: the listed address needs no rule
run "public_ingress_only_internet_ports" {
  command = plan
  variables {
    public_ingress = { ports = [80], sources = ["203.0.113.7/32"], internet_ports = [80] }
  }

  assert {
    condition     = length(azurerm_network_security_rule.aks_public_ingress) == 0 && length(azurerm_network_security_rule.aks_public_ingress_internet) == 1
    error_message = "Expected the rule for everyone only."
  }
}

# the attribute that sources replaced: accepted silently it would open the ports to everyone
run "rejects_the_old_source_attribute" {
  command = plan
  variables {
    public_ingress = { ports = [443], source = "203.0.113.0/24" }
  }
  expect_failures = [var.public_ingress]
}

run "rejects_internet_next_to_addresses" {
  command = plan
  variables {
    public_ingress = { ports = [443], sources = ["Internet", "203.0.113.7/32"] }
  }
  expect_failures = [var.public_ingress]
}

run "rejects_no_source" {
  command = plan
  variables {
    public_ingress = { ports = [443], sources = [] }
  }
  expect_failures = [var.public_ingress]
}

run "rejects_internet_port_that_is_not_opened" {
  command = plan
  variables {
    public_ingress = { ports = [443], sources = ["203.0.113.7/32"], internet_ports = [80] }
  }
  expect_failures = [var.public_ingress]
}

run "rejects_management_ports" {
  command = plan
  variables {
    public_ingress = { ports = [22] }
  }
  expect_failures = [var.public_ingress]
}

run "rejects_non_slash16" {
  command = plan
  variables {
    address_space = "10.99.0.0/24"
  }
  expect_failures = [var.address_space]
}
