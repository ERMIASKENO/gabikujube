# Run with -var-file=envs/dev.tfvars. Probe the actual deployment graph, not
# just policy locals: a direct AKS target must still reach the blocking group.
mock_provider "azurerm" {}
mock_provider "azapi" {}
mock_provider "random" {}

run "dev_foundation_plan" {
  command = plan
  plan_options {
    target = [azurerm_resource_group.this]
  }
  assert {
    condition     = azurerm_resource_group.this.name == "rg-shopsphere-dev"
    error_message = "The existing dev profile should plan without production credentials."
  }
}

run "selective_prod_aks_rejects_dev_settings" {
  command = plan
  variables {
    env = "prod"
  }
  plan_options {
    target = [module.aks[0].azurerm_kubernetes_cluster.this]
  }
  expect_failures = [azurerm_resource_group.this]
}
