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

variable "tenants" {
  type        = set(string)
  default     = ["tenant-a"]
  description = "Tenant namespaces. Each gets an identity, federated credential, Key Vault secret access and a backup container, and is monitored (DCR, alerts, dashboard)."

  validation {
    condition     = alltrue([for t in var.tenants : can(regex("^tenant-[a-z0-9]{1,10}$", t))])
    error_message = "Tenant names must look like tenant-<1 to 10 lowercase letters/digits>, e.g. tenant-b (the id becomes part of a 24-character storage account name)."
  }
}

variable "alert_email" {
  description = "Where alerts are emailed. Set with TF_VAR_alert_email; never commit it."
  type        = string
}