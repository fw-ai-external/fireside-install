# Your own certificate for the API (api_tls_secret), for example one your
# internal CA issued for api_hostname. The secret is yours: this module only
# lets the runtime's service account read it. Before each start the VM copies
# its latest version to tmpfs (runtime_host's install-api-tls.sh), so the key
# never reaches a disk or Terraform's state. Until the grant and a version
# exist, the runtime retries its start every 15 seconds.

locals {
  api_tls_secret = var.api_tls_secret == null ? null : regex("^projects/(?P<project>[^/]+)/secrets/(?P<secret_id>[^/]+)$", var.api_tls_secret)
}

resource "google_secret_manager_secret_iam_member" "runtime_api_tls" {
  count = var.api_tls_secret != null ? 1 : 0

  project   = local.api_tls_secret.project
  secret_id = local.api_tls_secret.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${module.base.service_account_email}"
}
