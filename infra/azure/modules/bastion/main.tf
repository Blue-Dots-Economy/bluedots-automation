locals {
  environment_name = "${var.building_block}-${var.environment}"
  name             = "${local.environment_name}-bastion"
  common_tags = merge({
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "Azure"
  }, var.tags)
}

resource "azurerm_network_security_group" "bastion" {
  name                = "${local.name}-nsg"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  security_rule {
    name                       = "ssh-from-vnet"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.vnet_cidr
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "deny-other-inbound"
    priority                   = 4000
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_interface" "bastion" {
  name                = "${local.name}-nic"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.subnet_id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "bastion" {
  network_interface_id      = azurerm_network_interface.bastion.id
  network_security_group_id = azurerm_network_security_group.bastion.id
}

resource "azurerm_linux_virtual_machine" "bastion" {
  name                  = local.name
  location              = var.location
  resource_group_name   = var.resource_group_name
  size                  = var.vm_size
  admin_username        = "azureuser"
  network_interface_ids = [azurerm_network_interface.bastion.id]
  tags                  = local.common_tags

  identity {
    type = "SystemAssigned"
  }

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
apt-get update -y
apt-get install -y git make openssl tar gzip unzip jq
curl -fsSL https://aka.ms/InstallAzureCLIDeb | bash
az aks install-cli
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
curl -fsSL "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64" -o /usr/local/bin/yq
chmod +x /usr/local/bin/yq
curl -fsSL "https://github.com/derailed/k9s/releases/latest/download/k9s_Linux_amd64.tar.gz" -o /tmp/k9s.tar.gz
tar -xzf /tmp/k9s.tar.gz -C /usr/local/bin k9s
cat > /etc/systemd/system/aks-kubeconfig.service <<UNIT
[Unit]
Description=Fetch the AKS kubeconfig once the VM identity has its cluster roles
After=network-online.target
StartLimitIntervalSec=0
[Service]
Type=oneshot
User=azureuser
ExecStart=/bin/bash -c 'az login --identity >/dev/null && az aks get-credentials --resource-group ${var.resource_group_name} --name ${var.cluster_name} --overwrite-existing && kubelogin convert-kubeconfig -l msi'
Restart=on-failure
RestartSec=30
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now --no-block aks-kubeconfig.service
EOT
  )

  lifecycle {
    ignore_changes = [custom_data, source_image_reference, admin_ssh_key] # keys are kept in step by the run command below
  }
}

# The EKS access entry's equivalent: the VM identity may fetch a kubeconfig and is cluster-admin.
resource "azurerm_role_assignment" "bastion_cluster_user" {
  scope                = var.cluster_id
  role_definition_name = "Azure Kubernetes Service Cluster User Role"
  principal_id         = azurerm_linux_virtual_machine.bastion.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "bastion_cluster_admin" {
  scope                = var.cluster_id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = azurerm_linux_virtual_machine.bastion.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# admin_ssh_key forces a new VM, so key changes are written to the running VM instead (adds and removals).
resource "terraform_data" "authorized_keys" {
  input = sha256(join("\n", var.authorized_keys))
}

resource "azurerm_virtual_machine_run_command" "authorized_keys" {
  name               = "authorized-keys"
  location           = var.location
  virtual_machine_id = azurerm_linux_virtual_machine.bastion.id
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
      error_message = "The authorized_keys script failed on the VM, so the old keys may still work. Fix the VM (disk space, azureuser home), then run terragrunt apply -replace=azurerm_virtual_machine_run_command.authorized_keys in the bastion unit; a plain re-apply does not run the script again."
    }
  }
}
