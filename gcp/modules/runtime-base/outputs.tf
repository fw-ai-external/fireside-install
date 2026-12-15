output "artifact_root" {
  description = "Where jobs live: <artifact_root>/<job_id>/job.json."
  value       = local.artifact_root
}

output "artifact_bucket" {
  value = google_storage_bucket.artifacts.name
}

output "service_account_email" {
  description = "The runtime's service account. Grant it read access to dataset buckets this module does not manage."
  value       = local.runtime_sa.email
}

output "service_account_name" {
  description = "The service account's resource name, for bindings on it (a GKE workload's Workload Identity user)."
  value       = local.runtime_sa.name
}

output "wif_identity" {
  description = "Send this to Fireworks to create the runtime's workload identity federation binding. The runtime starts once the binding is active; no API key is stored."
  value = {
    issuer          = "https://accounts.google.com"
    audience        = var.wif_audience
    subject         = local.runtime_sa.unique_id
    email           = local.runtime_sa.email
    service_account = var.fireworks_service_account
  }
}

output "labels" {
  description = "The labels every resource of the runtime carries."
  value       = local.labels
}

output "enabled_apis" {
  description = "The APIs this module enables (none with enable_apis off)."
  value       = sort(tolist(local.apis))
}
