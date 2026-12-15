variable "project_id" {
  description = "Your GCP project."
  type        = string
}

variable "region" {
  description = "Region for the artifact bucket."
  type        = string
}

variable "name" {
  description = "Prefix for every resource this module creates."
  type        = string
  default     = "fireside"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$", var.name))
    error_message = "name is 1-24 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "image_repositories" {
  description = "Artifact Registry repositories holding runtime_image and job_image; the runtime's service account gets reader on each. Empty if you grant that yourself, or with only vm_image, whose images need no registry."
  type = list(object({
    project  = string
    location = string
    name     = string
  }))
  default = []
}

variable "artifact_bucket_name" {
  description = "Name of the bucket created for job records and outputs. Null: <project_id>-<name>."
  type        = string
  default     = null
}

variable "artifact_prefix" {
  description = "Prefix in the bucket that holds the jobs."
  type        = string
  default     = "jobs"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", var.artifact_prefix))
    error_message = "artifact_prefix is a relative path without leading or trailing slashes."
  }
}

variable "dataset_buckets" {
  description = "Buckets holding your training data; the runtime's service account can read them."
  type        = set(string)
  default     = []
}

variable "job_submitters" {
  description = "Who may submit and cancel jobs (object user on the artifact bucket), e.g. group:ml-team@example.com."
  type        = set(string)
  default     = []
}

variable "tokenizer_download_models" {
  description = "Tokenizer files an administrator enabled for training models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"gs://<bucket>/<prefix>\"}. Every other such model is refused at submit. The module grants the runtime's service account read on each bucket named here; an administrator uploads the files by hand (worker/managed_training/README.md). Needs the training job image that bakes the rest."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for uri in values(var.tokenizer_download_models) : can(regex("^gs://[^/]+/", uri))])
    error_message = "On GCP, tokenizer_download_models values are gs://<bucket>/<prefix>."
  }
}

variable "cloud_logging" {
  description = "Enable the Logging API and let the runtime's service account write logs, for the runtime's and every job's container output."
  type        = bool
  default     = true
}

variable "grant_log_writer" {
  description = "With cloud_logging, grant the runtime's service account roles/logging.logWriter on the project. Turn off if you grant it yourself, so whoever applies this needs no project IAM admin."
  type        = bool
  default     = true
}

variable "enable_apis" {
  description = "Enable the APIs this module needs. Turn off if you manage project services elsewhere."
  type        = bool
  default     = true
}

variable "labels" {
  type    = map(string)
  default = {}
}

variable "service_account_email" {
  description = "An existing service account in project_id for the runtime, instead of creating one. Fireworks' binding names a service account, so one kept across installs keeps its binding. You grant it nothing: the module grants what the runtime needs."
  type        = string
  default     = null

  validation {
    condition     = var.service_account_email == null || can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]@[-a-z0-9.]+\\.iam\\.gserviceaccount\\.com$", var.service_account_email))
    error_message = "service_account_email is a user-managed service account: <name>@<project>.iam.gserviceaccount.com."
  }
}

variable "wif_audience" {
  description = "Audience of the runtime's ID token: the one in its binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"
}

variable "fireworks_service_account" {
  description = "Optional check: the Fireworks service account of the binding the instance's token matches. Fireworks refuses the exchange if it names another one; it never chooses between bindings. Null: no check."
  type        = string
  default     = null
}

variable "place_apis" {
  description = "More APIs the place needs, e.g. compute.googleapis.com for a VM or container.googleapis.com for GKE. Enabled with the rest when enable_apis is on."
  type        = list(string)
  default     = []
}
