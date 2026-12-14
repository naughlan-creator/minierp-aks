variable "location" {
  type    = string
  default = "uksouth"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "node_vm_size" {
  type    = string
  default = "Standard_D2s_v5"
}

variable "node_count" {
  type    = number
  default = 2
}

variable "kubernetes_version" {
  type        = string
  default     = null # null = AKS default version; patch upgrades are automatic
  description = "Pin a minor version (e.g. 1.33) for production."
}

variable "budget_amount" {
  type    = number
  default = 50 # in your billing currency
}

variable "budget_start_date" {
  type    = string
  default = "2026-12-01T00:00:00Z" # must be the first day of a month
}

variable "budget_email" {
  type        = string
  description = "Where budget alerts go. Set it in budget.secret.auto.tfvars (gitignored)."
}

variable "zones" {
  type        = list(string)
  default     = ["2", "3"]
  description = "Availability zones for the node pool. Check with: az vm list-skus --location <region> --size <vm size> --zone"
}

variable "github_repo" {
  type        = string
  default     = "naughlan-creator/minierp-aks"
  description = "GitHub repo (owner/name) allowed to sign in via OIDC"
}

variable "github_owner_id" {
  type        = string
  default     = "185542165"
  description = "Immutable GitHub owner ID (gh api repos/OWNER/REPO --jq .owner.id)"
}

variable "github_repo_id" {
  type        = string
  default     = "1486950316"
  description = "Immutable GitHub repo ID (gh api repos/OWNER/REPO --jq .id)"
}

variable "monitored_namespaces" {
  description = "Namespaces Container Insights collects from. Add each tenant namespace here."
  type        = list(string)
  default     = ["tenant-a"]
}

variable "alert_email" {
  description = "Where alerts are emailed. Set with TF_VAR_alert_email; never commit it."
  type        = string
}