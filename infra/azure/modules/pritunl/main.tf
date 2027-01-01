locals {
  environment_name = "${var.building_block}-${var.environment}"
  name             = "${local.environment_name}-pritunl"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)
}

resource "azurerm_public_ip" "pritunl" {
  name                = "${local.name}-ip"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.common_tags
}

resource "azurerm_network_security_group" "pritunl" {
  name                = "${local.name}-nsg"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  security_rule {
    name                   = "openvpn"
    priority               = 100
    direction              = "Inbound"
    access                 = "Allow"
    protocol               = "*" # 1194 over UDP and TCP
    source_port_range      = "*"
    destination_port_range = "1194"
    #trivy:ignore:AZU-0047 VPN port open by design; each user's certificate is the access control
    source_address_prefixes    = var.vpn_ingress_cidrs
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "ssh-admin"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["22", "443"]
    source_address_prefixes    = distinct(concat(var.admin_ingress_cidrs, [var.vnet_cidr]))
    destination_address_prefix = "*"
  }
}

#trivy:ignore:AZU-0076 the VPN server needs a public IP; its NSG opens only the VPN port and admin CIDRs
resource "azurerm_network_interface" "pritunl" {
  name                = "${local.name}-nic"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.pritunl.id
  }
}

resource "azurerm_network_interface_security_group_association" "pritunl" {
  network_interface_id      = azurerm_network_interface.pritunl.id
  network_security_group_id = azurerm_network_security_group.pritunl.id
}

resource "azurerm_linux_virtual_machine" "pritunl" {
  name                  = local.name
  location              = var.location
  resource_group_name   = var.resource_group_name
  size                  = var.vm_size
  admin_username        = "azureuser"
  network_interface_ids = [azurerm_network_interface.pritunl.id]
  tags                  = local.common_tags

  dynamic "admin_ssh_key" {
    for_each = toset(var.authorized_keys)
    content {
      username   = "azureuser"
      public_key = admin_ssh_key.value
    }
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
    disk_size_gb         = 30
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(<<EOT
#!/bin/bash
set -euxo pipefail
curl -fsSL https://www.mongodb.org/static/pgp/server-7.0.asc | gpg --dearmor -o /usr/share/keyrings/mongodb-server-7.0.gpg
echo "deb [ signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse" > /etc/apt/sources.list.d/mongodb-org-7.0.list
curl -fsSL https://raw.githubusercontent.com/pritunl/pgp/master/pritunl_repo_pub.asc | gpg --dearmor -o /usr/share/keyrings/pritunl.gpg
echo "deb [ signed-by=/usr/share/keyrings/pritunl.gpg ] https://repo.pritunl.com/stable/apt jammy main" > /etc/apt/sources.list.d/pritunl.list
apt-get update -y
apt-get install -y mongodb-org pritunl
systemctl enable mongod pritunl
systemctl start mongod pritunl
EOT
  )

  # Stateful: the Pritunl config lives in MongoDB on this disk, so day-2 applies must never recreate the VM.
  lifecycle {
    ignore_changes = [custom_data, source_image_reference, admin_ssh_key] # keys are kept in step by the run command below
  }
}

# admin_ssh_key forces a new VM, so key changes are written to the running VM instead (adds and removals).
resource "terraform_data" "authorized_keys" {
  input = sha256(join("\n", var.authorized_keys))
}

resource "azurerm_virtual_machine_run_command" "authorized_keys" {
  name               = "authorized-keys"
  location           = var.location
  virtual_machine_id = azurerm_linux_virtual_machine.pritunl.id
  tags               = local.common_tags

  source {
    script = <<-EOT
      set -eu
      install -d -m 700 -o azureuser -g azureuser /home/azureuser/.ssh
      echo '${base64encode(join("\n", var.authorized_keys))}' | base64 -d > /home/azureuser/.ssh/authorized_keys.new
      echo >> /home/azureuser/.ssh/authorized_keys.new
      chown azureuser:azureuser /home/azureuser/.ssh/authorized_keys.new
      chmod 600 /home/azureuser/.ssh/authorized_keys.new
      mv /home/azureuser/.ssh/authorized_keys.new /home/azureuser/.ssh/authorized_keys
    EOT
  }

  lifecycle {
    replace_triggered_by = [terraform_data.authorized_keys] # a key change runs a new command, so the result below is never a stale one

    postcondition {
      condition     = coalesce(try(self.instance_view[0].exit_code, null), 0) == 0 && try(self.instance_view[0].execution_state, "") != "Failed"
      error_message = "The authorized_keys script failed on the VM, so the old keys may still work. Fix the VM (disk space, azureuser home), then run terragrunt apply -replace=azurerm_virtual_machine_run_command.authorized_keys in the pritunl unit; a plain re-apply does not run the script again."
    }
  }
}
