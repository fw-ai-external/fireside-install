output "artifact_root" {
  description = "Where jobs live: submit one by writing <artifact_root>/<job_id>/job.json."
  value       = local.artifact_root
}

output "artifact_bucket" {
  value = module.base.artifact_bucket
}

output "service_account_email" {
  description = "The VM's service account. Grant it read access to dataset buckets this module does not manage."
  value       = module.base.service_account_email
}

output "wif_identity" {
  description = "The VM's identity for its Fireworks workload identity federation binding (binding_commands creates it). The runtime starts once the binding exists; no API key is stored."
  value       = merge(module.base.wif_identity, { account_id = var.fireworks_account_id })
}

locals {
  # The Fireworks service account the binding's keys act as: the ID in
  # fireworks_service_account (validated: no shell characters), else
  # fireside-runtime. Fireworks finds a binding created with firectl only when
  # the host names it with its account, as binding_selector does.
  binding_service_account = var.fireworks_service_account == null ? "fireside-runtime" : reverse(split("/", var.fireworks_service_account))[0]
  binding_selector        = "accounts/${var.fireworks_account_id}/users/${local.binding_service_account}"
  # Every argument single-quoted, so the commands stay what they look like
  # whatever a value holds.
  binding_args = { for k, v in {
    account = var.fireworks_account_id
    id      = local.binding_service_account
    subject = module.base.wif_identity.subject
    email   = "email=${module.base.wif_identity.email}"
  } : k => "'${replace(v, "'", "'\\''")}'" }
}

output "binding_commands" {
  description = "Run these with firectl as an admin of the Fireworks account: a user-role service account, then the workload identity binding that lets the VM exchange its identity for that account's short-lived keys. The runtime starts once the binding exists. Lines starting with # say what else the install needs first."
  value = join("\n", concat(
    var.wif_audience == "https://api.fireworks.ai" ? [] : [
      "# wif_audience is not https://api.fireworks.ai, which a binding created this way expects: ask Fireworks for the binding instead.",
    ],
    var.fireworks_service_account == local.binding_selector ? [] : [
      "# Also set fireworks_service_account = \"${local.binding_selector}\" and apply again: Fireworks finds this binding only when the VM names it so.",
    ],
    [
      "firectl -a ${local.binding_args.account} user create --service-account --user-id ${local.binding_args.id} --role user",
      "firectl -a ${local.binding_args.account} workload-identity-binding create ${local.binding_args.id} --preset google --subject ${local.binding_args.subject} --claim ${local.binding_args.email} --service-account ${local.binding_args.id}",
    ],
  ))
}

output "instance" {
  value = google_compute_instance.runtime.name
}

output "machine_type" {
  description = "The VM's machine type."
  value       = google_compute_instance.runtime.machine_type
}

output "work_disk" {
  description = "The disk holding Temporal's database and the jobs' records."
  value       = google_compute_disk.work.id
}

output "logs_command" {
  description = "From your machine: the last hour of the runtime's and the jobs' logs (null with cloud_logging off)."
  value       = var.cloud_logging ? "gcloud logging read 'resource.type=\"gce_instance\" AND resource.labels.instance_id=\"${google_compute_instance.runtime.instance_id}\"' --project ${var.project_id} --freshness 1h --order asc" : null
}

output "boot_log_command" {
  description = "From your machine: the VM's serial console, where the host's own scripts (key exchange, registry login, pulls, work disk) print. Read it when the runtime never starts."
  value       = "gcloud compute instances get-serial-port-output ${google_compute_instance.runtime.name} --project ${var.project_id} --zone ${var.zone}"
}

output "api_url" {
  description = "The Gateway API (gRPC and REST) under its host name (null without api_port). Point firectl or the SDK here."
  value       = var.api_port != null ? "https://${local.api_hostname}:${var.api_port}" : null
}

output "api_auth" {
  description = "Which callers the API accepts: key (the runtime's own key) or fireworks (signed-in account members, or only admins with api_auth_role = admin)."
  value       = var.api_auth
}

output "api_auth_role" {
  description = "With api_auth = fireworks, which signed-in members of the account the API lets in: member (any) or admin (admins only). Null with api_auth = key."
  value       = var.api_auth == "fireworks" ? var.api_auth_role : null
}

output "api_hostname" {
  description = "The API's host name: api_hostname, or the Fireworks-provided one (null without api_port). A TLS certificate for the API is issued for this name."
  value       = local.api_hostname
}

output "api_address" {
  description = "The VM's reserved internal address, where the host name's A record points (null without api_port). Add the record yourself if you set no api_dns_zone."
  value       = var.api_port != null ? google_compute_address.api[0].address : null
}

output "api_tls_secret" {
  description = "The secret the API's certificate and key come from (api_tls_secret), or null when the runtime makes its own. A new version takes effect on the next restart."
  value       = var.api_tls_secret
}

output "instance_self_link" {
  description = "The VM's self link, for a load balancer's instance group (cd_rom/fw_hosted/public_endpoint). It stays the same when a changed configuration replaces the VM."
  value       = google_compute_instance.runtime.self_link
}

output "instance_id" {
  description = "The VM's numeric id. Unlike its self link, it changes each time the VM is replaced, so an instance group can re-add the new VM."
  value       = google_compute_instance.runtime.instance_id
}

output "zone" {
  value = var.zone
}

output "key_renewal" {
  description = "How the host renews its short-lived Fireworks key: the rendered systemd timer, and the exchange's settings as host.env carries them. No secrets."
  value = {
    timer = module.host.key_timer
    env   = module.host.key_env
  }
}

output "host_files" {
  description = "Every file the VM's user data writes, by path (runtime_host files): what a calling module's tests check the host gets."
  value       = module.host.files
  sensitive   = true
}

output "verifies_release_images" {
  description = "Whether the VM checks its release images against the release's signed manifest before it starts them: releases are signed (runtime_host's signing.env) and allow_unsigned_images is off. Then the VM needs release_manifest, or a VM image that carries it, to start."
  value       = module.host.release_signing_mode != "" && !var.allow_unsigned_images
}
