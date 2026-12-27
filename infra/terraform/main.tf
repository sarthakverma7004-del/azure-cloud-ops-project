data "azurerm_client_config" "current" {}

locals {
  name = "${var.project}-${var.environment}"

  # ACR names are global and alphanumeric only. A short hash of the
  # subscription keeps the name unique without adding the random provider.
  acr_name = "${var.project}${var.environment}${substr(sha1(var.subscription_id), 0, 6)}"

  api_source_cidrs = length(var.api_source_cidrs) > 0 ? var.api_source_cidrs : [var.admin_source_cidr]

  tags = merge(
    {
      project     = var.project
      environment = var.environment
      managed_by  = "terraform"
    },
    var.tags,
  )
}

resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = var.location
  tags     = local.tags
}

# --- Networking -------------------------------------------------------------

resource "azurerm_virtual_network" "main" {
  name                = "vnet-${local.name}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.20.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "app" {
  name                 = "snet-app"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.1.0/24"]
}

resource "azurerm_network_security_group" "app" {
  name                = "nsg-${local.name}-app"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

# Inbound: only what is needed, only from known addresses. Everything else is
# denied by the NSG's built-in DenyAllInBound rule.
resource "azurerm_network_security_rule" "ssh_admin" {
  name                        = "allow-ssh-admin"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = var.admin_source_cidr
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_network_security_rule" "grafana_admin" {
  name                        = "allow-grafana-admin"
  priority                    = 110
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3000"
  source_address_prefix       = var.admin_source_cidr
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_network_security_rule" "api" {
  name                        = "allow-api"
  priority                    = 120
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "8000"
  source_address_prefixes     = local.api_source_cidrs
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

# Outbound: HTTPS/HTTP (packages, ACR, Docker Hub, Azure AD) and NTP only.
# Azure DNS (168.63.129.16) is platform traffic and is not affected.
# Accepted risk: apt, Docker Hub and Entra ID endpoints have no fixed IP
# ranges, so web egress goes to "Internet". Every other egress is denied.
#trivy:ignore:AZU-0051
resource "azurerm_network_security_rule" "out_web" {
  name                        = "allow-out-web"
  priority                    = 100
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = ["80", "443"]
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "Internet"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

# Accepted risk: time sync needs public NTP servers.
#trivy:ignore:AZU-0051
resource "azurerm_network_security_rule" "out_ntp" {
  name                        = "allow-out-ntp"
  priority                    = 110
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Udp"
  source_port_range           = "*"
  destination_port_range      = "123"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "Internet"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_network_security_rule" "out_deny_internet" {
  name                        = "deny-out-internet"
  priority                    = 4000
  direction                   = "Outbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "*"
  destination_address_prefix  = "Internet"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_subnet_network_security_group_association" "app" {
  subnet_id                 = azurerm_subnet.app.id
  network_security_group_id = azurerm_network_security_group.app.id
}

# The same NSG on the NIC as well as the subnet: protection stays even if
# the NIC is ever moved to another subnet.
resource "azurerm_network_interface_security_group_association" "vm" {
  network_interface_id      = azurerm_network_interface.vm.id
  network_security_group_id = azurerm_network_security_group.app.id
}

resource "azurerm_public_ip" "vm" {
  name                = "pip-${local.name}-vm"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

# Accepted risk: a public IP is the only way in without Azure Bastion, which
# costs more than the whole project. Every inbound port is limited by the NSG.
#trivy:ignore:AZU-0076
resource "azurerm_network_interface" "vm" {
  #checkov:skip=CKV_AZURE_119:Public IP needed for SSH and the demo; inbound restricted by NSG to known CIDRs
  name                = "nic-${local.name}-vm"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = azurerm_subnet.app.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.vm.id
  }
}

# --- Container registry -----------------------------------------------------

resource "azurerm_container_registry" "main" {
  # These checks need the Premium SKU (about 10x the Basic price). Basic is
  # the right trade-off for a single-VM project; revisit for production.
  #checkov:skip=CKV_AZURE_139:Private-only ACR needs Premium + private endpoint
  #checkov:skip=CKV_AZURE_233:Zone redundancy needs Premium
  #checkov:skip=CKV_AZURE_237:Dedicated data endpoints need Premium
  #checkov:skip=CKV_AZURE_164:Content trust needs Premium
  #checkov:skip=CKV_AZURE_165:Geo-replication needs Premium
  #checkov:skip=CKV_AZURE_166:Quarantine needs Premium; images are scanned in CI instead
  #checkov:skip=CKV_AZURE_167:Retention policy needs Premium
  #checkov:skip=CKV_AZURE_163:Defender scanning is a paid add-on; Trivy scans images in CI
  name                = local.acr_name
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "Basic"
  # No shared admin password: the VM and CI authenticate with Entra ID.
  admin_enabled = false
  tags          = local.tags
}

# --- Virtual machine --------------------------------------------------------

resource "azurerm_linux_virtual_machine" "main" {
  #checkov:skip=CKV_AZURE_50:The VM agent extension is required by "az vm run-command", which the pipeline uses instead of opening SSH to CI
  name                            = "vm-${local.name}"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  size                            = var.vm_size
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.vm.id]
  tags                            = local.tags

  # Installs Docker and the Azure CLI on first boot. Application and
  # monitoring files are shipped later by the deploy pipeline, so changing
  # them never forces the VM to be rebuilt.
  custom_data = base64encode(templatefile("${path.module}/cloud-init.yaml.tftpl", {
    admin_username = var.admin_username
    acr_name       = azurerm_container_registry.main.name
  }))

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.admin_ssh_public_key
  }

  # Lets the VM pull images from ACR without any stored credential.
  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
    disk_size_gb         = 30
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  # Managed boot diagnostics: serial console and screenshots for debugging
  # a VM that will not boot or accept SSH.
  boot_diagnostics {}
}

resource "azurerm_role_assignment" "vm_acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_linux_virtual_machine.main.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# --- GitHub Actions identity (OpenID Connect, no stored secret) -------------

resource "azurerm_user_assigned_identity" "github_deploy" {
  name                = "id-${local.name}-github-deploy"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

# Only jobs that run in the protected GitHub environment of this repository
# can exchange their token for this identity.
resource "azurerm_federated_identity_credential" "github_environment" {
  name                      = "github-${var.github_environment}"
  user_assigned_identity_id = azurerm_user_assigned_identity.github_deploy.id
  issuer                    = "https://token.actions.githubusercontent.com"
  audience                  = ["api://AzureADTokenExchange"]
  subject                   = "repo:${var.github_repository}:environment:${var.github_environment}"
}

# Least privilege: push images to this registry, run commands on this VM,
# and read (not change) the resource group so the CLI can resolve names.
resource "azurerm_role_assignment" "github_acr_push" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPush"
  principal_id         = azurerm_user_assigned_identity.github_deploy.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "github_vm_operator" {
  scope                = azurerm_linux_virtual_machine.main.id
  role_definition_name = "Virtual Machine Contributor"
  principal_id         = azurerm_user_assigned_identity.github_deploy.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "github_rg_reader" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.github_deploy.principal_id
  principal_type       = "ServicePrincipal"
}
