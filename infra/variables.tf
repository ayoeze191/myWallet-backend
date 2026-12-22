variable "project" {
  description = "Short project name, used as a prefix for resource names."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,11}$", var.project))
    error_message = "project must be 2-12 lowercase letters/digits (it ends up in the ACR name, which allows nothing else)."
  }
}

variable "environment" {
  description = "Environment name, e.g. dev or prod."
  type        = string

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

variable "location" {
  description = "Azure region for every resource."
  type        = string
}

variable "owner" {
  description = "Who to ask about these resources. Goes into the tags."
  type        = string
}

variable "node_vm_size" {
  description = "VM size of the single AKS node. Changing it recreates the node pool."
  type        = string
  default     = "Standard_B2s"
}

variable "node_count" {
  description = "Number of AKS nodes. Every extra node is billed in full."
  type        = number
  default     = 1
}

variable "node_os_disk_size_gb" {
  description = "Node OS disk size. AKS defaults to 128 GB; 30 GB is plenty here and cheaper."
  type        = number
  default     = 30
}

variable "kubernetes_version" {
  description = "AKS Kubernetes version. null = the region's current default."
  type        = string
  default     = null
}

variable "log_analytics_daily_quota_gb" {
  description = "Hard daily cap on log ingestion. 0.15 GB/day stays within Azure's 5 GB/month free allowance."
  type        = number
  default     = 0.15
}

variable "log_analytics_retention_days" {
  description = "Log retention. Up to 31 days is free on the PerGB2018 SKU."
  type        = number
  default     = 30
}

variable "cluster_admin_object_ids" {
  description = "Extra Entra ID object IDs (e.g. your own user) to grant cluster-admin, so you can run kubectl from your laptop."
  type        = list(string)
  default     = []
}

variable "extra_tags" {
  description = "Additional tags merged into the common tags."
  type        = map(string)
  default     = {}
}
