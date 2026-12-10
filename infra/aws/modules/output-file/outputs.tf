output "global_cloud_values_path" {
  description = "Absolute path of the generated cloud-values.yaml file (cloud infra + computed config)"
  value       = local_sensitive_file.global_cloud_values.filename
}
