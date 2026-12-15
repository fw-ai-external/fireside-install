locals {
  config_path = try(regex("^gs://([^/]+)/(.+)$", var.config_uri), ["", ""])
  member      = "serviceAccount:${var.service_account_email}"
  dataset_paths = {
    for uri in var.dataset_prefixes : uri => try(regex("^gs://([^/]+)/(.*)$", uri), ["", ""])
  }
  state_paths = {
    for uri in var.state_prefixes : uri => try(regex("^gs://([^/]+)/(.+)$", uri), ["", ""])
  }
}

# IAM conditions require uniform bucket-level access. Exact object access
# permits a direct read, not listing the configuration bucket.
resource "google_storage_bucket_iam_member" "config" {
  bucket = local.config_path[0]
  role   = "roles/storage.objectViewer"
  member = local.member

  condition {
    title       = "cl-config-${substr(sha256(var.config_uri), 0, 16)}"
    description = "Read this CL config object only."
    expression  = "resource.name == ${jsonencode("projects/_/buckets/${local.config_path[0]}/objects/${local.config_path[1]}")}"
  }
}

resource "google_storage_bucket_iam_member" "datasets" {
  for_each = local.dataset_paths

  bucket = each.value[0]
  role   = "roles/storage.objectViewer"
  member = local.member

  condition {
    title       = "cl-input-${substr(sha256(each.key), 0, 16)}"
    description = "Read objects under this CL input prefix."
    expression  = "resource.name.startsWith(${jsonencode("projects/_/buckets/${each.value[0]}/objects/${each.value[1]}")})"
  }
}

resource "google_storage_bucket_iam_member" "state" {
  for_each = local.state_paths

  bucket = each.value[0]
  role   = "roles/storage.objectUser"
  member = local.member

  condition {
    title       = "cl-state-${substr(sha256(each.key), 0, 16)}"
    description = "Update native CL state, leases and snapshots under this prefix."
    expression  = "resource.name.startsWith(${jsonencode("projects/_/buckets/${each.value[0]}/objects/${each.value[1]}")})"
  }
}
