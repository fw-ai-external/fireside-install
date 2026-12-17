locals {
  work_device_name = "${var.name}-work"
}

# The host contract, with GCP's pieces: the service account's ID token from
# the metadata server, which the host exchanges for a short-lived Fireworks
# key, and a registry login for Artifact Registry.
module "host" {
  source = "../runtime-host"

  name                 = var.name
  runtime_image        = var.runtime_image
  job_image            = var.job_image
  batch_job_image      = var.batch_job_image
  workload             = var.workload
  artifact_root        = local.artifact_root
  fireworks_account_id = var.fireworks_account_id
  fireworks_base_url   = var.fireworks_base_url
  job_environment = merge(var.job_environment, var.gcs_video_prefix == null ? {} : {
    FIRESIDE_GCS_VIDEO_PREFIX = var.gcs_video_prefix
  })
  # Tokenizers an administrator enabled for models the job image does not bake.
  tokenizer_download_models = var.tokenizer_download_models
  egress_proxy              = var.egress_proxy
  gate_subnet               = var.gate_subnet
  extra_ca_pem              = var.extra_ca_pem
  work_device               = "/dev/disk/by-id/google-${local.work_device_name}"
  identity_token_script     = file("${path.module}/scripts/identity-token.sh")
  # Your certificate for the API, if any (api_tls.tf).
  api_tls_secret       = var.api_tls_secret
  fetch_api_tls_script = var.api_tls_secret != null ? file("${path.module}/scripts/fetch-api-tls.sh") : null
  fireside_registry    = var.fireside_registry
  pre_start_scripts = merge(
    { "registry-login.sh" = file("${path.module}/scripts/registry-login.sh") },
    var.api_port != null ? { "open-api-port.sh" = file("${path.module}/scripts/open-api-port.sh") } : {},
  )
  api_port      = var.api_port
  api_tls       = true
  api_tls_names = compact([local.api_hostname])
  api_auth      = var.api_auth
  api_auth_role = var.api_auth_role
  # A dataset's external_url may name files in the buckets the VM can read.
  dataset_locations          = [for b in sort(var.dataset_buckets) : "gs://${b}"]
  wif_audience               = var.wif_audience
  fireworks_service_account  = var.fireworks_service_account
  credential_ttl_minutes     = var.credential_ttl_minutes
  credential_refresh_minutes = var.credential_refresh_minutes
  batch_deployments          = var.batch_deployments
  batch_max_concurrency      = var.batch_max_concurrency
  max_concurrent             = var.max_concurrent
  poll_seconds               = var.poll_seconds
  allow_unsigned_images      = var.allow_unsigned_images
  # A VM booted from a public OS image: the signed release, and the
  # verifier's image from the release registry (runtime_host variables).
  release_manifest = var.release_manifest
  cosign_mirror    = var.cosign_mirror
}

# Temporal's database and each job's records. Both must outlive the VM:
# replacing the VM (a new image, a changed setting) reattaches this disk, and
# the runtime picks its workflows and jobs back up.
resource "google_compute_disk" "work" {
  project = var.project_id
  name    = local.work_device_name
  zone    = var.zone
  type    = var.work_disk_type
  size    = var.work_disk_size_gb
  labels  = local.labels

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [module.base]
}

# Container-Optimized OS reads user-data at boot only, so a changed
# configuration replaces the VM rather than updating it in place.
resource "terraform_data" "vm_config" {
  input = sha256(module.host.user_data)
}

resource "google_compute_instance" "runtime" {
  project                   = var.project_id
  name                      = var.name
  zone                      = var.zone
  machine_type              = var.machine_type
  allow_stopping_for_update = true
  deletion_protection       = var.deletion_protection
  labels                    = local.labels

  boot_disk {
    auto_delete = true

    initialize_params {
      image  = coalesce(var.vm_image, var.cos_image)
      size   = var.boot_disk_size_gb
      type   = "pd-balanced"
      labels = local.labels
    }
  }

  attached_disk {
    source      = google_compute_disk.work.id
    device_name = local.work_device_name
    mode        = "READ_WRITE"
  }

  # No access_config: no external address.
  network_interface {
    subnetwork = var.subnetwork
    # The reserved address in api.tf, with the API on; otherwise any.
    network_ip = try(google_compute_address.api[0].address, null)
  }

  service_account {
    email  = module.base.service_account_email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    user-data                 = module.host.user_data
    enable-oslogin            = "TRUE"
    block-project-ssh-keys    = "TRUE"
    serial-port-enable        = "FALSE"
    google-logging-enabled    = var.cloud_logging ? "true" : "false"
    google-monitoring-enabled = "false"
  }

  scheduling {
    automatic_restart   = true
    on_host_maintenance = "MIGRATE"
  }

  lifecycle {
    replace_triggered_by = [terraform_data.vm_config]
    precondition {
      condition     = terraform_data.workload_fixed_at_install.output == var.workload
      error_message = "This runtime was installed with workload = \"${terraform_data.workload_fixed_at_install.output}\", and a runtime's workload is fixed at installation: set workload back to \"${terraform_data.workload_fixed_at_install.output}\", or install a new runtime for \"${var.workload}\". Only if the record is wrong (this runtime never ran \"${terraform_data.workload_fixed_at_install.output}\"), remove it with terraform state rm on this module's terraform_data.workload_fixed_at_install."
    }
  }

  # Every grant the runtime needs exists before it starts.
  depends_on = [module.base]
}

# The workload is fixed at installation: each workload's jobs keep their
# records in its own work directory, as its own image's user, so a switch
# would strand the running jobs of the workload that moves. This records the
# installed workload and keeps it (ignore_changes); the instance's
# precondition refuses a plan whose workload differs. The runtime refuses it
# too, from the workload it records on the work disk
# (runtime/cmd/fireside_runtime keepWorkload). To run another workload,
# install a new runtime.
resource "terraform_data" "workload_fixed_at_install" {
  input = var.workload
  lifecycle {
    ignore_changes = [input]
  }
}
