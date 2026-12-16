# The runtime's Gateway API (runtime/api) on the VM's internal address, for
# callers in the listed ranges only. The VM has no external address, so the
# API is never on the internet; the ranges keep it to the networks you name.
#
# A changed configuration replaces the VM (compute.tf), so with the API on,
# the VM's internal address is reserved: each new VM takes it over and
# api_url keeps working.
#
# Clients reach the API by a host name, never by address: it is the name a TLS
# certificate will be issued for. The customer brings it (api_hostname), or,
# for a runtime Fireworks hosts in its own project, it is <name>.<the domain of
# Fireworks' zone>. With api_dns_zone, its A record goes into that private
# zone; no public DNS, and no zone of this module's own. The zone exists, so
# its project already has the DNS API.

locals {
  api_on               = var.api_port != null
  api_firewall         = local.api_on && length(var.api_source_ranges) > 0
  api_dns_record       = local.api_on && var.api_dns_zone != null
  api_dns_zone_project = coalesce(var.api_dns_zone_project, var.project_id)
  api_hostname = !local.api_on ? null : (
    var.api_hostname_provider == "fireworks"
    ? "${var.name}.${trimsuffix(data.google_dns_managed_zone.api[0].dns_name, ".")}"
    : var.api_hostname
  )
}

resource "google_compute_address" "api" {
  count = local.api_on ? 1 : 0

  project      = var.project_id
  name         = "${var.name}-api"
  region       = var.region
  subnetwork   = var.subnetwork
  address_type = "INTERNAL"
  purpose      = "GCE_ENDPOINT"
  labels       = local.labels

  depends_on = [module.base]
}

# Only for a subnet that already exists: with network given, the subnet may be
# created in this same apply, and reading it at plan time would fail.
data "google_compute_subnetwork" "runtime" {
  count = local.api_firewall && var.network == null ? 1 : 0

  self_link = var.subnetwork
}

locals {
  api_network = !local.api_firewall ? null : (
    var.network != null ? var.network : data.google_compute_subnetwork.runtime[0].network
  )
  api_network_project = !local.api_firewall ? null : (
    var.network != null ? regex("projects/([^/]+)/global/networks/", var.network)[0] : data.google_compute_subnetwork.runtime[0].project
  )
}

# In the network's project: on a Shared VPC, the host project, where the
# name carries the service project so each install's rule is its own.
resource "google_compute_firewall" "api" {
  count = local.api_firewall ? 1 : 0

  project                 = local.api_network_project
  name                    = local.api_network_project == var.project_id ? "${var.name}-api" : "${var.name}-api-${var.project_id}"
  network                 = local.api_network
  direction               = "INGRESS"
  priority                = 1000
  source_ranges           = var.api_source_ranges
  target_service_accounts = [module.base.service_account_email]

  allow {
    protocol = "tcp"
    ports    = [tostring(var.api_port)]
  }

  # Firewall logs go to Cloud Logging, so they follow cloud_logging.
  dynamic "log_config" {
    for_each = var.cloud_logging ? [1] : []
    content {
      metadata = "INCLUDE_ALL_METADATA"
    }
  }
}

data "google_dns_managed_zone" "api" {
  count = local.api_dns_record ? 1 : 0

  project = local.api_dns_zone_project
  name    = var.api_dns_zone
}

resource "google_dns_record_set" "api" {
  count = local.api_dns_record ? 1 : 0

  project      = local.api_dns_zone_project
  managed_zone = data.google_dns_managed_zone.api[0].name
  name         = "${local.api_hostname}."
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_address.api[0].address]

  lifecycle {
    precondition {
      condition     = data.google_dns_managed_zone.api[0].visibility == "private"
      error_message = "api_dns_zone must be a private zone: the API's address stays out of public DNS."
    }
    precondition {
      condition     = "${local.api_hostname}." == data.google_dns_managed_zone.api[0].dns_name || endswith("${local.api_hostname}.", ".${data.google_dns_managed_zone.api[0].dns_name}")
      error_message = "api_hostname must be inside api_dns_zone's domain."
    }
  }
}

check "api_is_reachable" {
  assert {
    condition     = !local.api_on || length(var.api_source_ranges) > 0
    error_message = "api_port is set and api_source_ranges is empty, so this module adds no firewall rule: the API is reachable only through a rule of your own that targets the runtime's service account."
  }
}
