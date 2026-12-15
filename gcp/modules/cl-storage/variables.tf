variable "service_account_email" {
  description = "Existing Fireside runtime service account. This module creates no identity or credentials."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+@[a-z0-9-]+\\.iam\\.gserviceaccount\\.com$", var.service_account_email))
    error_message = "Pass the existing runtime service account email, not a user or IAM member string."
  }
}

variable "config_uri" {
  description = "Exact existing GCS JSON object containing the native CL config, with no credentials."
  type        = string

  validation {
    condition     = can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+\\.json$", var.config_uri))
    error_message = "Use gs://bucket/path/config.json with an unescaped object path containing letters, digits, _, ., / or -."
  }
}

variable "dataset_prefixes" {
  description = "Existing GCS input prefixes to read, each ending in /. Omit scopes already authorized by the shared runtime."
  type        = set(string)
  default     = []

  validation {
    condition     = alltrue([for uri in var.dataset_prefixes : can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+/$", uri))])
    error_message = "dataset_prefixes must use gs://bucket/prefix/ with a nonempty object path, a trailing slash and no URI escapes."
  }
}

variable "state_prefixes" {
  description = "GCS prefixes containing native run_uri and snapshot_uri; objectUser permits state, lease and snapshot updates. Each prefix must end in /."
  type        = set(string)

  validation {
    condition     = length(var.state_prefixes) > 0 && alltrue([for uri in var.state_prefixes : can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+/$", uri))])
    error_message = "Provide at least one gs://bucket/prefix/ state prefix with a nonempty object path, a trailing slash and no URI escapes."
  }

  validation {
    condition = alltrue([for state in var.state_prefixes :
      !startswith(var.config_uri, state) && alltrue([for dataset in var.dataset_prefixes :
        !startswith(dataset, state) && !startswith(state, dataset)
      ])
    ])
    error_message = "Writable state prefixes must not include the config object or overlap dataset prefixes. Different prefixes may share a bucket."
  }
}
