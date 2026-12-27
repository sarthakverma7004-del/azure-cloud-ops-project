# Offline tests: `terraform test` plans against a mocked azurerm provider,
# so they need no Azure account and create nothing.

mock_provider "azurerm" {
  # Realistic IDs, because the provider validates ID formats during apply.
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev" }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Network/virtualNetworks/vnet-acop-dev" }
  }
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Network/virtualNetworks/vnet-acop-dev/subnets/snet-app" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Network/networkSecurityGroups/nsg-acop-dev-app" }
  }
  mock_resource "azurerm_public_ip" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Network/publicIPAddresses/pip-acop-dev-vm", ip_address = "198.51.100.10" }
  }
  mock_resource "azurerm_network_interface" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Network/networkInterfaces/nic-acop-dev-vm" }
  }
  mock_resource "azurerm_container_registry" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.ContainerRegistry/registries/acopdev123456" }
  }
  mock_resource "azurerm_linux_virtual_machine" {
    defaults = {
      id       = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Compute/virtualMachines/vm-acop-dev"
      identity = { principal_id = "aaaaaaaa-0000-0000-0000-000000000001", tenant_id = "aaaaaaaa-0000-0000-0000-0000000000ff" }
    }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      id           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-acop-dev-github-deploy"
      principal_id = "aaaaaaaa-0000-0000-0000-000000000002"
      client_id    = "aaaaaaaa-0000-0000-0000-000000000003"
    }
  }
  mock_resource "azurerm_monitor_action_group" {
    defaults = { id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-acop-dev/providers/Microsoft.Insights/actionGroups/ag-acop-dev-email" }
  }
}

variables {
  subscription_id       = "11111111-2222-3333-4444-555555555555"
  admin_ssh_public_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIItRtbntv6CSi07In5Tz9gFJEqktn9u0mg38V9k8CP48 test-only@example"
  admin_source_cidr     = "203.0.113.7/32"
  alert_email           = "ops@example.com"
  monthly_budget_amount = 2500
  budget_start_date     = "2027-01-01T00:00:00Z"
}

run "secure_defaults" {
  # apply against the mock provider creates nothing real, but makes
  # computed IDs known so scopes can be compared.
  command = apply

  assert {
    condition     = azurerm_network_security_rule.ssh_admin.source_address_prefix == "203.0.113.7/32"
    error_message = "SSH must only be open to the admin CIDR."
  }

  assert {
    condition     = length([for r in [azurerm_network_security_rule.ssh_admin, azurerm_network_security_rule.api] : r if r.direction == "Inbound"]) == 2
    error_message = "Only SSH and the API may be opened inbound."
  }

  assert {
    condition     = length(azurerm_network_security_rule.api.source_address_prefixes) == 1 && contains(azurerm_network_security_rule.api.source_address_prefixes, "203.0.113.7/32")
    error_message = "With no api_source_cidrs the API must default to the admin CIDR."
  }

  assert {
    condition     = azurerm_network_security_rule.out_deny_internet.access == "Deny" && azurerm_network_security_rule.out_deny_internet.priority > azurerm_network_security_rule.out_web.priority
    error_message = "Outbound internet must be denied after the explicit allow rules."
  }

  assert {
    condition     = azurerm_container_registry.main.admin_enabled == false
    error_message = "ACR admin user must stay disabled."
  }

  assert {
    condition     = azurerm_linux_virtual_machine.main.disable_password_authentication == true
    error_message = "VM must not allow password login."
  }

  assert {
    condition     = azurerm_linux_virtual_machine.main.identity[0].type == "SystemAssigned"
    error_message = "VM needs a managed identity to pull from ACR."
  }

  assert {
    condition     = azurerm_federated_identity_credential.github_environment.subject == "repo:sarthakverma7004-del/azure-cloud-ops-project:environment:production"
    error_message = "OIDC trust must be limited to the protected production environment."
  }

  assert {
    condition     = azurerm_role_assignment.github_vm_operator.scope == azurerm_linux_virtual_machine.main.id
    error_message = "CI may operate only this VM, not the whole subscription."
  }

  assert {
    condition     = can(regex("^[a-z0-9]{5,50}$", azurerm_container_registry.main.name))
    error_message = "ACR name must be 5-50 lowercase alphanumerics."
  }

  assert {
    condition     = strcontains(base64decode(azurerm_linux_virtual_machine.main.custom_data), "ACR_NAME=${azurerm_container_registry.main.name}")
    error_message = "cloud-init must receive the ACR name."
  }
}

run "custom_api_cidrs" {
  command = plan

  variables {
    api_source_cidrs = ["198.51.100.0/24", "192.0.2.10/32"]
  }

  assert {
    condition     = length(azurerm_network_security_rule.api.source_address_prefixes) == 2
    error_message = "api_source_cidrs must be used when given."
  }
}

run "rejects_ssh_open_to_world" {
  command = plan

  variables {
    admin_source_cidr = "0.0.0.0/0"
  }

  expect_failures = [var.admin_source_cidr]
}

run "rejects_password_style_key" {
  command = plan

  variables {
    admin_ssh_public_key = "hunter2"
  }

  expect_failures = [var.admin_ssh_public_key]
}

run "rejects_mid_month_budget_start" {
  command = plan

  variables {
    budget_start_date = "2027-01-15T00:00:00Z"
  }

  expect_failures = [var.budget_start_date]
}
