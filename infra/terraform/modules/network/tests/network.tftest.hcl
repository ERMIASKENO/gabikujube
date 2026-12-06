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
}

run "rejects_non_slash16" {
  command = plan
  variables {
    address_space = "10.99.0.0/24"
  }
  expect_failures = [var.address_space]
}
