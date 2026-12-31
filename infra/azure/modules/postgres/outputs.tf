output "db_address" {
  description = "Server FQDN (private DNS)"
  value       = azurerm_postgresql_flexible_server.this.fqdn
}

output "db_port" {
  description = "Server port"
  value       = 5432
}

output "admin_username" {
  description = "Admin login the bootstrap Job connects as"
  value       = azurerm_postgresql_flexible_server.this.administrator_login
}

output "server_id" {
  description = "Server resource id"
  value       = azurerm_postgresql_flexible_server.this.id
}
