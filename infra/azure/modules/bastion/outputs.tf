output "private_ip" {
  description = "Private IP of the bastion (SSH after VPN connect)"
  value       = azurerm_network_interface.bastion.private_ip_address
}

output "principal_id" {
  description = "Principal id of the bastion identity"
  value       = azurerm_linux_virtual_machine.bastion.identity[0].principal_id
}
