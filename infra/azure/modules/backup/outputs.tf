output "backup_vault_id" {
  description = "Backup vault id"
  value       = azurerm_data_protection_backup_vault.this.id
}

output "backup_instance_id" {
  description = "Backup instance of the cluster"
  value       = azurerm_data_protection_backup_instance_kubernetes_cluster.this.id
}

output "snapshot_resource_group" {
  description = "Resource group holding the disk snapshots"
  value       = azurerm_resource_group.snapshots.name
}
