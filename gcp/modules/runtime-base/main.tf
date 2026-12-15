# What the Fireside runtime needs in your GCP project wherever it runs: the
# APIs, the runtime's service account and its grants, and the artifact bucket.
# No API key is stored: the runtime exchanges its service account's identity
# for short-lived Fireworks keys, through a binding Fireworks creates for it
# (output wif_identity). Each place the runtime runs calls this
# module and adds its own compute:
#
#   runtime_vm   one Compute Engine VM (infra/common/runtime_host)
#   runtime_gke  a GKE workload, not built yet (runtime_gke/README.md)
#
# The service account is the runtime's and every job's identity: a VM runs
# as it, and a GKE workload would bind its Kubernetes service account to it
# through Workload Identity.

locals {
  artifact_bucket = coalesce(var.artifact_bucket_name, "${var.project_id}-${var.name}")
  artifact_root   = "gs://${local.artifact_bucket}/${var.artifact_prefix}"
  # The distinct buckets named by tokenizer_download_models (gs://<bucket>/<prefix>).
  tokenizer_buckets = toset([
    for uri in values(var.tokenizer_download_models) : regex("^gs://([^/]+)/", uri)[0]
  ])
  labels = merge({ app = var.name }, var.labels)

  apis = var.enable_apis ? toset(concat(
    [
      "iam.googleapis.com",
      "iamcredentials.googleapis.com",
      "storage.googleapis.com",
    ],
    # gcp-observability-ok: the customer's own runtime logs in the customer's own project; cloud_logging=false turns it off
    var.cloud_logging ? ["logging.googleapis.com"] : [],
    length(var.image_repositories) > 0 ? ["artifactregistry.googleapis.com"] : [],
    var.place_apis,
  )) : toset([])
}

resource "google_project_service" "apis" {
  for_each = local.apis

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# The runtime's identity, for the runtime and for every job: it reads and writes
# the artifact bucket, reads the dataset buckets and the images, and (with
# cloud_logging) writes logs. No other project role. Fireworks' binding names
# this identity, so a service account kept across installs
# (service_account_email) keeps its binding.
resource "google_service_account" "runtime" {
  count = var.service_account_email == null ? 1 : 0

  project      = var.project_id
  account_id   = var.name
  display_name = "Fireside runtime: Temporal, the training worker and its jobs"

  depends_on = [google_project_service.apis]
}

# Before service_account_email, the account had no count. The move keeps it,
# and with it the numeric ID that Fireworks' binding names. runtime_vm chains
# its own move (from before runtime_base) into this one.
moved {
  from = google_service_account.runtime
  to   = google_service_account.runtime[0]
}

data "google_service_account" "existing" {
  count = var.service_account_email == null ? 0 : 1

  project    = var.project_id
  account_id = var.service_account_email
}

locals {
  runtime_sa = var.service_account_email == null ? {
    email     = google_service_account.runtime[0].email
    member    = google_service_account.runtime[0].member
    name      = google_service_account.runtime[0].name
    unique_id = google_service_account.runtime[0].unique_id
    } : {
    email     = var.service_account_email
    member    = "serviceAccount:${var.service_account_email}"
    name      = "projects/${var.project_id}/serviceAccounts/${var.service_account_email}"
    unique_id = data.google_service_account.existing[0].unique_id
  }
}

# Job records and outputs. Anyone who can write here can submit and cancel
# jobs: grant write access as deliberately as "start a training run".
resource "google_storage_bucket" "artifacts" {
  project                     = var.project_id
  name                        = local.artifact_bucket
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
  labels                      = local.labels

  versioning {
    enabled = true
  }

  # Versioning keeps an overwritten job record recoverable for a week.
  lifecycle_rule {
    condition {
      days_since_noncurrent_time = 7
      with_state                 = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket_iam_member" "runtime_artifacts" {
  bucket = google_storage_bucket.artifacts.name
  role   = "roles/storage.objectUser"
  member = local.runtime_sa.member
}

resource "google_storage_bucket_iam_member" "submitters" {
  for_each = var.job_submitters

  bucket = google_storage_bucket.artifacts.name
  role   = "roles/storage.objectUser"
  member = each.value
}

resource "google_storage_bucket_iam_member" "runtime_datasets" {
  for_each = var.dataset_buckets

  bucket = each.value
  role   = "roles/storage.objectViewer"
  member = local.runtime_sa.member
}

# The buckets holding enabled tokenizers (tokenizer_download_models), which
# jobs stage their tokenizer files from. Like dataset_buckets, the buckets
# themselves are yours: this grants the runtime's service account read on each
# one named there, so an enabled model does not pass the runtime's gate only
# to fail in the job with a storage 403.
resource "google_storage_bucket_iam_member" "runtime_tokenizers" {
  for_each = local.tokenizer_buckets

  bucket = each.value
  role   = "roles/storage.objectViewer"
  member = local.runtime_sa.member
}

# The runtime's API hands out signed URLs for dataset uploads and downloads.
# It signs them as its own account through IAM signBlob (no key file), which
# needs this grant on itself. It mints nothing the runtime cannot already get
# from its own credentials.
resource "google_service_account_iam_member" "runtime_signs_urls" {
  service_account_id = local.runtime_sa.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = local.runtime_sa.member
}

resource "google_project_iam_member" "runtime_log_writer" {
  count = var.cloud_logging && var.grant_log_writer ? 1 : 0

  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = local.runtime_sa.member
}

resource "google_artifact_registry_repository_iam_member" "runtime_images" {
  for_each = { for r in var.image_repositories : "${r.project}/${r.location}/${r.name}" => r }

  project    = each.value.project
  location   = each.value.location
  repository = each.value.name
  role       = "roles/artifactregistry.reader"
  member     = local.runtime_sa.member
}
