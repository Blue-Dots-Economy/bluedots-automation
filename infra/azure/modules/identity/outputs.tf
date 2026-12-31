output "app_sa_client_id" {
  description = "Client id of the app identity; goes on the service accounts as azure.workload.identity/client-id"
  value       = azurerm_user_assigned_identity.app_sa.client_id
}

output "app_sa_principal_id" {
  description = "Principal id of the app identity"
  value       = azurerm_user_assigned_identity.app_sa.principal_id
}

output "tenant_id" {
  description = "Entra ID tenant of the identity"
  value       = data.azurerm_client_config.current.tenant_id
}
