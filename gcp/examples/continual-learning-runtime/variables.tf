variable "project_id" {
  description = "Customer GCP project. All runtime resources are created here."
  type        = string
}

variable "region" {
  description = "Customer-selected GCP region for the VM network and artifact bucket."
  type        = string
}

variable "zone" {
  description = "Customer-selected zone within region for the VM and durable work disk."
  type        = string
}

variable "name" {
  description = "Dedicated CL installation name. Do not reuse an existing SFT/DPO runtime name."
  type        = string
  default     = "fireside-cl"
}

variable "subnet_cidr" {
  type    = string
  default = "10.11.0.0/24"
}

variable "runtime_image" {
  description = "Qualified Fireside Runtime image, pinned by digest."
  type        = string
}

variable "job_image" {
  description = "Private CL image with offline tokenizer assets and the Fireside job adapter, pinned by digest. A raw native recipe image is insufficient."
  type        = string
}

variable "image_repositories" {
  description = "Artifact Registry repositories to grant this VM read access to; applying requires IAM authority in these repositories."
  type = list(object({
    project  = string
    location = string
    name     = string
  }))
  default = []
}

variable "fireworks_account_id" {
  type = string
}

variable "fireworks_base_url" {
  description = "Optional approved HTTPS proxy/broker; its origin must also be in allowed_api_origins. Null uses the Fireworks API directly."
  type        = string
  default     = null

  validation {
    condition = var.fireworks_base_url == null || contains(
      var.allowed_api_origins, trimsuffix(coalesce(var.fireworks_base_url, "https://api.fireworks.ai"), "/")
    )
    error_message = "fireworks_base_url must be an origin explicitly included in allowed_api_origins."
  }
}

variable "extra_ca_pem" {
  description = "Optional public CA bundle for the configured HTTPS proxy; never a private key."
  type        = string
  default     = null
}

variable "allowed_api_origins" {
  description = "HTTPS API origins permitted by the private adapter; no paths, userinfo, query strings or fragments."
  type        = set(string)
  default     = ["https://api.fireworks.ai"]

  validation {
    condition     = length(var.allowed_api_origins) > 0 && alltrue([for origin in var.allowed_api_origins : can(regex("^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?$", origin))])
    error_message = "Provide at least one HTTPS API origin such as https://api.fireworks.ai."
  }
}

variable "artifact_bucket_name" {
  description = "Name of a new, dedicated artifact bucket; null uses <project_id>-<name>. Never an existing data/config/state bucket."
  type        = string
  default     = null
}

variable "config_ref" {
  description = "Exact credential-free native config bytes staged before installation. Generation is a decimal string and sha256 hashes the raw bytes."
  type = object({
    uri        = string
    generation = string
    sha256     = string
  })

  validation {
    condition     = can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+\\.json$", var.config_ref.uri)) && !contains(split("/", var.config_ref.uri), "..") && can(regex("^[1-9][0-9]*$", var.config_ref.generation)) && can(regex("^[a-f0-9]{64}$", var.config_ref.sha256))
    error_message = "config_ref needs an exact gs://bucket/path/config.json URI without traversal, a positive decimal generation string and a lowercase SHA-256."
  }

  validation {
    condition     = !startswith(var.config_ref.uri, "gs://${coalesce(var.artifact_bucket_name, "${var.project_id}-${var.name}")}/")
    error_message = "Keep the config in a separate bucket: runtime and job submitters have write access to the dedicated artifact bucket."
  }
}

variable "dataset_prefixes" {
  description = "Existing dataset object prefixes. Grants object reads only, not bucket listing. Each must end with /."
  type        = set(string)
  default     = []

  validation {
    condition     = alltrue([for uri in var.dataset_prefixes : !startswith(uri, "gs://${coalesce(var.artifact_bucket_name, "${var.project_id}-${var.name}")}/") && !contains(split("/", uri), "..")])
    error_message = "Dataset prefixes must be outside the writable artifact bucket and contain no traversal."
  }
}

variable "state_prefixes" {
  description = "Existing native CL run/snapshot prefixes. Grants object read/write, not bucket listing. Each must end with /."
  type        = set(string)

  validation {
    condition     = alltrue([for uri in var.state_prefixes : !startswith(uri, "gs://${coalesce(var.artifact_bucket_name, "${var.project_id}-${var.name}")}/") && !contains(split("/", uri), "..")])
    error_message = "State prefixes must be outside the artifact bucket and contain no traversal."
  }
}

variable "run_id" {
  description = "run_id from the pinned native config; the private adapter verifies agreement."
  type        = string

  validation {
    condition     = can(regex("^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$", var.run_id))
    error_message = "run_id must be 1-128 letters, digits, dots, underscores or hyphens and start with a letter or digit."
  }
}

variable "run_uri" {
  description = "run_uri from the pinned config, within state_prefixes."
  type        = string

  validation {
    condition     = can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+$", var.run_uri)) && anytrue([for prefix in var.state_prefixes : startswith("${trimsuffix(var.run_uri, "/")}/", prefix)]) && !contains(split("/", var.run_uri), "..")
    error_message = "run_uri must be within an installed state_prefix and contain no traversal."
  }
}

variable "snapshot_uri" {
  description = "snapshot_uri from the pinned config, within state_prefixes and separate from run_uri."
  type        = string

  validation {
    condition = (
      can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/[A-Za-z0-9_./-]+$", var.snapshot_uri)) && anytrue([for prefix in var.state_prefixes : startswith("${trimsuffix(var.snapshot_uri, "/")}/", prefix)]) && !contains(split("/", var.snapshot_uri), "..") &&
      !startswith("${trimsuffix(var.snapshot_uri, "/")}/", "${trimsuffix(var.run_uri, "/")}/") && !startswith("${trimsuffix(var.run_uri, "/")}/", "${trimsuffix(var.snapshot_uri, "/")}/")
    )
    error_message = "snapshot_uri must be within state_prefixes, have no traversal and must not overlap run_uri."
  }
}

variable "job_submitters" {
  description = "IAM principals allowed to submit/cancel jobs and read their artifacts. They get objectUser on the dedicated artifact bucket only; not VM or native state access."
  type        = set(string)
  default     = []
}

variable "machine_type" {
  type    = string
  default = "e2-standard-4"
}

variable "work_disk_size_gb" {
  type    = number
  default = 100
}

variable "enable_apis" {
  type    = bool
  default = true
}

variable "deletion_protection" {
  type    = bool
  default = false
}

variable "wif_audience" {
  description = "Audience of the VM's identity token: the one in its workload identity federation binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"
}

variable "fireworks_service_account" {
  description = "Optional check: the Fireworks service account of the binding the instance's token matches. Fireworks refuses the exchange if it names another one; it never chooses between bindings. Null: no check."
  type        = string
  default     = null
}

variable "credential_ttl_minutes" {
  description = "Lifetime the VM asks for each short-lived Fireworks key. Fireworks may grant less (the binding's max_key_ttl). Null: 5 minutes, or three renewals if that is longer."
  type        = number
  default     = null
}

variable "credential_refresh_minutes" {
  description = "How often the VM renews its key; at most a third of credential_ttl_minutes. Lower it if Fireworks grants keys shorter than two renewals."
  type        = number
  default     = 1
}

variable "allow_unsigned_images" {
  description = "Start runtime_image and job_image although no signed Fireside release lists them (ALLOW_UNSIGNED_IMAGES=1; release-signing/verify-release.sh). The private CL adapter image is in no signed release, so the runtime refuses to start without this. It skips the release signature check for both images; the digests you pin are then the only check."
  type        = bool
  default     = false
}
