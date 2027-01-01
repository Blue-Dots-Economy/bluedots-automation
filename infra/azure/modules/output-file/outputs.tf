output "global_cloud_values_path" {
  description = "Absolute path of the instance cloud-values.yaml that this module fills in"
  value       = local.cloud_values_file
}
