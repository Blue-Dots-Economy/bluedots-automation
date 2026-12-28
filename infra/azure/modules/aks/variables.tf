variable "environment" {
  description = "Environment name"
  type        = string
}

variable "building_block" {
  description = "Building block name"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group of this instance"
  type        = string
}

variable "vnet_id" {
  description = "VNet the nodes join; the cluster identity gets Network Contributor on it"
  type        = string
}

variable "node_subnet_ids" {
  description = "Node subnets; the default pool uses the first"
  type        = list(string)

  validation {
    condition     = length(var.node_subnet_ids) > 0
    error_message = "AKS needs at least one node subnet: add a subnet with type: aks to network.subnet_config."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version (minor, e.g. 1.33); null takes the AKS default"
  type        = string
  default     = null
}

variable "node_vm_size" {
  description = "VM size of the default node pool"
  type        = string
  default     = "Standard_D4as_v5"
}

variable "node_disk_size_gb" {
  description = "OS disk size of each node"
  type        = number
  default     = 40
}

variable "node_count_min" {
  description = "Minimum nodes (autoscaler)"
  type        = number
  default     = 2
}

variable "node_count_max" {
  description = "Maximum nodes (autoscaler)"
  type        = number
  default     = 6
}

variable "node_count_desired" {
  description = "Initial node count; null starts at node_count_min"
  type        = number
  default     = null
}

variable "zones" {
  description = "Availability zones for the nodes, e.g. [\"1\", \"2\"]; empty = no zone pinning"
  type        = list(string)
  default     = []
}

variable "public_endpoint" {
  description = "API server reachable from the internet (false = private cluster)"
  type        = bool
  default     = true
}

variable "api_authorized_cidrs" {
  description = "IP ranges allowed to reach a public API server; empty = any IP. Not used by a private cluster."
  type        = list(string)
  default     = []
}

variable "nat_gateway_public_ips" {
  description = "Outbound IPs of the nodes; added to api_authorized_cidrs so the nodes keep reaching the API"
  type        = list(string)
  default     = []
}

variable "nat_gateway_enabled" {
  description = "Outbound traffic goes through the network's NAT gateway (else the cluster load balancer)"
  type        = bool
  default     = true
}

variable "service_cidr" {
  description = "Kubernetes service range; must not overlap the VNet"
  type        = string
  default     = "172.16.0.0/16"
}

variable "pod_cidr" {
  description = "Overlay pod range; must not overlap the VNet or service_cidr"
  type        = string
  default     = "192.168.0.0/16"
}

variable "admin_group_object_ids" {
  description = "Entra ID groups that get cluster-admin and Key Vault Crypto Officer (so any member can plan/apply)"
  type        = list(string)
  default     = []
}

variable "monitoring_enabled" {
  description = "Send control-plane logs and container insights to a Log Analytics workspace"
  type        = bool
  default     = false
}

variable "monitoring_log_categories" {
  description = "Control-plane log categories sent to Log Analytics"
  type        = list(string)
  default     = ["kube-apiserver", "kube-controller-manager", "kube-scheduler"]
}

variable "monitoring_retention_days" {
  description = "Log Analytics retention in days (30-730)"
  type        = number
  default     = 30
}

variable "tags" {
  description = "Extra tags for every resource"
  type        = map(string)
  default     = {}
}
