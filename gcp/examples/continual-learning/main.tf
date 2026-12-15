# Prepare CL storage access for an existing Fireside runtime. This creates no
# VM, does not launch CL and does not change the runtime's registered workers.
terraform {
  required_version = ">= 1.9.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }
  # Add a remote backend before sharing this preparation with other operators.
}

variable "project_id" {
  description = "Customer project used by the Terraform provider."
  type        = string
}

variable "service_account_email" {
  description = "service_account_email output of the existing Fireside runtime."
  type        = string
}

variable "config_uri" { type = string }
variable "dataset_prefixes" {
  type    = set(string)
  default = []
}
variable "state_prefixes" { type = set(string) }

provider "google" {
  project = var.project_id
}

module "cl_storage" {
  # When copied, pin this source to a reviewed commit of fw-ai/fireworks (cd_rom/).
  source = "../../modules/cl-storage"

  service_account_email = var.service_account_email
  config_uri            = var.config_uri
  dataset_prefixes      = var.dataset_prefixes
  state_prefixes        = var.state_prefixes
}
