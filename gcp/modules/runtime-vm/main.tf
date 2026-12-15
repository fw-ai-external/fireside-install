# The Fireside runtime on one VM in your own GCP project: the GCP place for
# the host contract (infra/common/runtime_host). The VM runs the
# runtime container (Temporal, PostgreSQL, the training worker and the job
# watcher); each job runs in its own container from the job service image.
#
# runtime_base creates what any GCP place needs: the artifact bucket, the
# runtime's service account and its grants; no API key is stored (the VM
# exchanges its identity for short-lived keys, wif_identity). This module adds the VM's own: the work disk, the VM and its API
# address (compute.tf, api.tf). The network comes from outside
# (infra/gcp/network).

module "base" {
  source = "../runtime-base"

  project_id                = var.project_id
  region                    = var.region
  name                      = var.name
  artifact_bucket_name      = var.artifact_bucket_name
  artifact_prefix           = var.artifact_prefix
  dataset_buckets           = var.dataset_buckets
  job_submitters            = var.job_submitters
  tokenizer_download_models = var.tokenizer_download_models
  image_repositories        = var.image_repositories
  cloud_logging             = var.cloud_logging
  grant_log_writer          = var.grant_log_writer
  enable_apis               = var.enable_apis
  labels                    = var.labels
  service_account_email     = var.service_account_email
  wif_audience              = var.wif_audience
  fireworks_service_account = var.fireworks_service_account
  # Secret Manager only for your own API certificate (api_tls_secret).
  place_apis = concat(["compute.googleapis.com"], var.api_tls_secret != null ? ["secretmanager.googleapis.com"] : [])
}

locals {
  artifact_root = module.base.artifact_root
  labels        = module.base.labels
}

# These moved into runtime_base: an existing VM install keeps them as they are.
moved {
  from = google_project_service.apis
  to   = module.base.google_project_service.apis
}

moved {
  from = google_service_account.runtime
  to   = module.base.google_service_account.runtime
}

moved {
  from = google_storage_bucket.artifacts
  to   = module.base.google_storage_bucket.artifacts
}

moved {
  from = google_storage_bucket_iam_member.runtime_artifacts
  to   = module.base.google_storage_bucket_iam_member.runtime_artifacts
}

moved {
  from = google_storage_bucket_iam_member.submitters
  to   = module.base.google_storage_bucket_iam_member.submitters
}

moved {
  from = google_storage_bucket_iam_member.runtime_datasets
  to   = module.base.google_storage_bucket_iam_member.runtime_datasets
}

moved {
  from = google_storage_bucket_iam_member.runtime_tokenizers
  to   = module.base.google_storage_bucket_iam_member.runtime_tokenizers
}

moved {
  from = google_service_account_iam_member.runtime_signs_urls
  to   = module.base.google_service_account_iam_member.runtime_signs_urls
}

moved {
  from = google_project_iam_member.runtime_log_writer
  to   = module.base.google_project_iam_member.runtime_log_writer
}

moved {
  from = google_artifact_registry_repository_iam_member.runtime_images
  to   = module.base.google_artifact_registry_repository_iam_member.runtime_images
}

# A job image may publish its own durable logs. Otherwise, without a log sink,
# only bootstrap diagnostics are readable; nobody has a shell on the VM.
check "logs_are_readable" {
  assert {
    condition     = var.cloud_logging || var.job_logs_in_artifacts
    error_message = "No job log sink is configured: enable a log sink or use a job image that publishes durable artifact logs. The VM has no SSH; boot_log_command reads bootstrap diagnostics only."
  }
}
