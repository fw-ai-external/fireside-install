output "network" {
  description = "The VPC's id."
  value       = google_compute_network.this.id
}

# Built from the inputs, like subnetwork below, so runtime-vm can tell at plan
# time that it was given the network and need not read the subnet, which on a
# fresh install doesn't exist until apply.
output "network_self_link" {
  description = "The VPC's self link, built like subnetwork's. Pass it to runtime-vm's network."
  value       = "https://www.googleapis.com/compute/v1/projects/${var.project_id}/global/networks/${var.name}"

  depends_on = [google_compute_network.this]
}

# Built from the inputs, not read from the resource, so the value is known at
# plan time: a module that branches on whether it was given a subnetwork cannot
# evaluate a value that is unknown until apply, so reading self_link here could
# make the first apply fail.
# depends_on keeps the ordering: nothing using this output is created before
# the subnet exists.
output "subnetwork" {
  description = "The subnet's self link. Pass it to runtime-vm's subnetwork."
  value       = "https://www.googleapis.com/compute/v1/projects/${var.project_id}/regions/${var.region}/subnetworks/${var.name}"

  # And nothing using it starts before the DNS allowlist refuses names: on a
  # fresh install the runtime VM, and so any job, waits for the refusals.
  depends_on = [google_compute_subnetwork.this, google_dns_response_policy_rule.refuse]
}

output "egress_proxy" {
  description = "The Secure Web Proxy, as http://<address>:<port>: the only way out to the Fireworks API. Pass it to runtime-vm's egress_proxy."
  value       = "http://${local.proxy_address}:${local.proxy_port}"

  depends_on = [google_network_services_gateway.egress, google_dns_response_policy_rule.refuse]
}

output "allowed_hosts" {
  description = "The hosts the proxy lets through: the Fireworks API's (path by path), plus Hugging Face's with allow_hugging_face."
  value       = local.proxy_hosts
}

output "tls_inspection_ca_pem" {
  description = "The CA the proxy signs Fireworks certificates with. Pass it to runtime-vm's extra_ca_pem, so the runtime's gate trusts the proxy."
  value       = google_privateca_certificate_authority.tls_inspection_v2.pem_ca_certificates[0]
}

output "dns_allowed_names" {
  description = "The names the VMs may resolve (\"*.\" covers a name's subdomains), or null without dns_allowlist. Every other name gets an answer with no address."
  value       = var.dns_allowlist ? local.dns_allowed : null
}

output "tls_inspection_ca_deletion" {
  description = "The TLS inspection CA's deletion settings, from ca_deletion_protection: whether it is protected, and whether a destroy skips its grace period and its active certificates."
  value = {
    deletion_protection                    = google_privateca_certificate_authority.tls_inspection_v2.deletion_protection
    skip_grace_period                      = google_privateca_certificate_authority.tls_inspection_v2.skip_grace_period
    ignore_active_certificates_on_deletion = google_privateca_certificate_authority.tls_inspection_v2.ignore_active_certificates_on_deletion
  }
}
