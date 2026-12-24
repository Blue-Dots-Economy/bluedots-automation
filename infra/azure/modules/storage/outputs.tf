output "storage_account_name" {
  description = "Storage account name"
  value       = azurerm_storage_account.this.name
}

output "storage_account_id" {
  description = "Storage account resource id"
  value       = azurerm_storage_account.this.id
}

output "blob_endpoint" {
  description = "Blob service endpoint, e.g. https://<account>.blob.core.windows.net/"
  value       = azurerm_storage_account.this.primary_blob_endpoint
}

output "containers" {
  description = "Containers by key"
  value = {
    for k, c in azurerm_storage_container.this : k => {
      name = c.name
      id   = c.id
      type = var.buckets[k].type
    }
  }
}

output "app_container" {
  description = "Container the apps write to (storage.app_bucket_key)"
  value       = azurerm_storage_container.this[var.app_bucket_key].name

  precondition {
    condition     = contains(keys(var.buckets), var.app_bucket_key)
    error_message = "storage.app_bucket_key (${var.app_bucket_key}) is not a key of storage.buckets (${join(", ", keys(var.buckets))})."
  }
}

output "app_container_scope" {
  description = "Resource Manager scope of the app container, for role assignments"
  value       = "${azurerm_storage_account.this.id}/blobServices/default/containers/${var.app_bucket_key}"

  precondition {
    condition     = contains(keys(var.buckets), var.app_bucket_key)
    error_message = "storage.app_bucket_key (${var.app_bucket_key}) is not a key of storage.buckets (${join(", ", keys(var.buckets))})."
  }
}
