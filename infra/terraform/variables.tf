variable "subscription_id" {
  description = "Azure subscription ID to deploy into (az account show --query id -o tsv)."
  type        = string
}

variable "location" {
  description = "Azure region for all resources."
  type        = string
  default     = "centralindia"
}

variable "project" {
  description = "Short project name used in resource names (lowercase letters and digits)."
  type        = string
  default     = "acop"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,9}$", var.project))
    error_message = "project must be 2-10 lowercase letters or digits, starting with a letter."
  }
}

variable "environment" {
  description = "Environment name used in resource names and tags."
  type        = string
  default     = "dev"

  validation {
    condition     = can(regex("^[a-z0-9]{2,8}$", var.environment))
    error_message = "environment must be 2-8 lowercase letters or digits."
  }
}

variable "admin_username" {
  description = "Linux admin user on the VM."
  type        = string
  default     = "azureuser"
}

variable "admin_ssh_public_key" {
  description = "Contents of your SSH public key (e.g. ~/.ssh/id_ed25519.pub). Password login is disabled."
  type        = string

  validation {
    condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+) ", var.admin_ssh_public_key))
    error_message = "admin_ssh_public_key must be an OpenSSH public key (ssh-ed25519 ..., ssh-rsa ...)."
  }
}

variable "admin_source_cidr" {
  description = "Your public IP as a CIDR (e.g. 203.0.113.7/32). Only this range can SSH in (and reach the admin UIs through the tunnel)."
  type        = string

  validation {
    condition     = can(cidrhost(var.admin_source_cidr, 0)) && !contains(["0.0.0.0/0", "*"], var.admin_source_cidr)
    error_message = "admin_source_cidr must be a valid CIDR and must not be 0.0.0.0/0."
  }
}

variable "api_source_cidrs" {
  description = "CIDRs allowed to call the API on port 8000. Empty means only admin_source_cidr."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.api_source_cidrs : can(cidrhost(c, 0))])
    error_message = "Every entry in api_source_cidrs must be a valid CIDR."
  }
}

variable "vm_size" {
  description = "VM size. Standard_B2s (2 vCPU, 4 GiB) fits the API plus the monitoring stack."
  type        = string
  default     = "Standard_B2s"
}

variable "github_repository" {
  description = "GitHub repository allowed to deploy, as owner/name."
  type        = string
  default     = "sarthakverma7004-del/azure-cloud-ops-project"
}

variable "github_environment" {
  description = "GitHub Actions environment whose jobs may deploy (protect it with required reviewers)."
  type        = string
  default     = "production"
}

variable "alert_email" {
  description = "Email address for Azure Monitor alerts and budget notifications."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be an email address."
  }
}

variable "monthly_budget_amount" {
  description = "Monthly cost budget for the resource group, in your billing currency (e.g. INR)."
  type        = number

  validation {
    condition     = var.monthly_budget_amount > 0
    error_message = "monthly_budget_amount must be positive."
  }
}

variable "budget_start_date" {
  description = "First day of the current or a future month, RFC 3339 (e.g. 2027-01-01T00:00:00Z)."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{4}-[0-9]{2}-01T00:00:00Z$", var.budget_start_date))
    error_message = "budget_start_date must be the first day of a month, e.g. 2027-01-01T00:00:00Z."
  }
}

variable "tags" {
  description = "Extra tags applied to every resource."
  type        = map(string)
  default     = {}
}
