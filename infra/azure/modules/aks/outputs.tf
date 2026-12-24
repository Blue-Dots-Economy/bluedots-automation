output "cluster_name" {
  description = "AKS cluster name"
  value       = azurerm_kubernetes_cluster.this.name
}

output "cluster_id" {
  description = "AKS cluster resource id"
  value       = azurerm_kubernetes_cluster.this.id
}

output "oidc_issuer_url" {
  description = "OIDC issuer for workload identity federation"
  value       = azurerm_kubernetes_cluster.this.oidc_issuer_url
}

output "node_resource_group" {
  description = "Resource group AKS keeps nodes, disks and load balancers in"
  value       = azurerm_kubernetes_cluster.this.node_resource_group
}

output "node_resource_group_id" {
  description = "Resource id of the node resource group"
  value       = azurerm_kubernetes_cluster.this.node_resource_group_id
}

output "cluster_identity_principal_id" {
  description = "Principal id of the control-plane identity"
  value       = azurerm_user_assigned_identity.cluster.principal_id
}

output "kubelet_identity_object_id" {
  description = "Object id of the kubelet identity"
  value       = azurerm_kubernetes_cluster.this.kubelet_identity[0].object_id
}

output "key_vault_id" {
  description = "Key Vault holding the Secrets-encryption key"
  value       = azurerm_key_vault.secrets.id
}
