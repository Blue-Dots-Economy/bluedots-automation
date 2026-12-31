output "public_ip" {
  description = "Public IP of the VPN host"
  value       = azurerm_public_ip.pritunl.ip_address
}

output "private_ip" {
  description = "Private IP of the VPN host (admin UI after VPN connect)"
  value       = azurerm_network_interface.pritunl.private_ip_address
}
