# `terraform test` with a mocked provider: no Azure credentials needed.
mock_provider "azurerm" {}

variables {
  name                       = "kv-shopspheretest"
  location                   = "westeurope"
  resource_group_name        = "rg-test"
  tenant_id                  = "00000000-0000-0000-0000-000000000000"
  private_endpoint_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet-test/subnets/snet-pe"
  private_dns_zone_id        = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
  secret_writer_principal_ids = {
    deployer = "11111111-1111-1111-1111-111111111111"
  }
}

run "one_writer" {
  command = plan

  assert {
    condition     = length(azurerm_role_assignment.secret_writers) == 1
    error_message = "One listed identity must get one role assignment."
  }
  assert {
    condition     = azurerm_role_assignment.secret_writers["deployer"].role_definition_name == "Key Vault Secrets Officer"
    error_message = "Writers get Key Vault Secrets Officer."
  }
  assert {
    condition     = azurerm_role_assignment.secret_writers["deployer"].principal_id == "11111111-1111-1111-1111-111111111111"
    error_message = "The assignment must go to the listed object id, not to whoever runs Terraform."
  }
  assert {
    condition     = length(azurerm_role_assignment.readers) == 0
    error_message = "Nobody reads secrets unless secret_reader_principal_ids names them."
  }
}

# an account and a pipeline both run Terraform for the same environment
run "account_and_pipeline" {
  command = plan
  variables {
    secret_writer_principal_ids = {
      deployer = "11111111-1111-1111-1111-111111111111"
      pipeline = "22222222-2222-2222-2222-222222222222"
    }
  }

  assert {
    condition     = length(azurerm_role_assignment.secret_writers) == 2
    error_message = "Each listed identity must get its own role assignment."
  }
  assert {
    condition     = azurerm_role_assignment.secret_writers["pipeline"].principal_id == "22222222-2222-2222-2222-222222222222"
    error_message = "The pipeline must get its own assignment next to the account."
  }
}

run "rejects_nobody" {
  command = plan
  variables {
    secret_writer_principal_ids = {}
  }
  expect_failures = [var.secret_writer_principal_ids]
}

run "rejects_the_same_identity_twice" {
  command = plan
  variables {
    secret_writer_principal_ids = {
      deployer = "11111111-1111-1111-1111-111111111111"
      pipeline = "11111111-1111-1111-1111-111111111111"
    }
  }
  expect_failures = [var.secret_writer_principal_ids]
}
