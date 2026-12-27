output "resource_group_name" {
  value = azurerm_resource_group.main.name
}

output "vm_name" {
  value = azurerm_linux_virtual_machine.main.name
}

output "vm_public_ip" {
  value = azurerm_public_ip.vm.ip_address
}

output "ssh_command" {
  value = "ssh ${var.admin_username}@${azurerm_public_ip.vm.ip_address}"
}

output "api_url" {
  value = "http://${azurerm_public_ip.vm.ip_address}:8000"
}

output "grafana_url" {
  value = "http://${azurerm_public_ip.vm.ip_address}:3000"
}

output "acr_name" {
  value = azurerm_container_registry.main.name
}

output "acr_login_server" {
  value = azurerm_container_registry.main.login_server
}

# The three values GitHub Actions needs for OIDC login. None are secrets.
output "github_actions_variables" {
  value = {
    AZURE_CLIENT_ID       = azurerm_user_assigned_identity.github_deploy.client_id
    AZURE_TENANT_ID       = data.azurerm_client_config.current.tenant_id
    AZURE_SUBSCRIPTION_ID = var.subscription_id
    AZURE_RESOURCE_GROUP  = azurerm_resource_group.main.name
    AZURE_VM_NAME         = azurerm_linux_virtual_machine.main.name
    ACR_NAME              = azurerm_container_registry.main.name
  }
}
