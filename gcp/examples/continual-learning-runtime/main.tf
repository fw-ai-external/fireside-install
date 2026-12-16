# A dedicated CL installation using the same VM, host and Temporal runtime as
# training. The private job image implements the training job-image protocol.
terraform {
  required_version = ">= 1.9.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
    # The network module's Secure Web Proxy service agent.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 7.0"
    }
  }
  # Add your remote backend before sharing this installation with operators.
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

locals {
  artifact_bucket = coalesce(var.artifact_bucket_name, "${var.project_id}-${var.name}")
}

module "network" {
  source = "../../modules/network"

  project_id   = var.project_id
  region       = var.region
  name         = "${var.name}-network"
  subnet_cidr  = var.subnet_cidr
  enable_apis  = var.enable_apis
  flow_logs    = false
  traffic_logs = false
}

module "runtime" {
  source = "../../modules/runtime-vm"

  project_id    = var.project_id
  region        = var.region
  zone          = var.zone
  name          = var.name
  subnetwork    = module.network.subnetwork
  network       = module.network.network_self_link
  egress_proxy  = module.network.egress_proxy
  runtime_image = var.runtime_image
  job_image     = var.job_image
  # The private CL image is in no signed release (README, "Image signatures").
  allow_unsigned_images = var.allow_unsigned_images
  # Continual learning runs training only. Named, since runtime_vm defaults to
  # both, and the workload is fixed at installation.
  workload             = "training"
  image_repositories   = var.image_repositories
  fireworks_account_id = var.fireworks_account_id
  fireworks_base_url   = var.fireworks_base_url
  # Keyless: the binding this VM's identity is exchanged under.
  wif_audience               = var.wif_audience
  fireworks_service_account  = var.fireworks_service_account
  credential_ttl_minutes     = var.credential_ttl_minutes
  credential_refresh_minutes = var.credential_refresh_minutes
  # The gate trusts the proxy's TLS inspection CA, and yours if you give one.
  extra_ca_pem         = join("\n", compact([module.network.tls_inspection_ca_pem, var.extra_ca_pem]))
  artifact_bucket_name = local.artifact_bucket
  artifact_prefix      = "jobs"
  job_submitters       = var.job_submitters
  machine_type         = var.machine_type
  work_disk_size_gb    = var.work_disk_size_gb
  deletion_protection  = var.deletion_protection
  enable_apis          = var.enable_apis

  # This is a separate installation, not a change to an existing SFT image/root.
  # CL Phase 1 submits job records through customer ADC. No Gateway or VM shell.
  api_port              = null
  max_concurrent        = 1
  cloud_logging         = false
  job_logs_in_artifacts = true
  job_environment = {
    CL_CONFIG_REF             = jsonencode(var.config_ref)
    CL_ALLOWED_STATE_PREFIXES = jsonencode(sort(tolist(var.state_prefixes)))
    CL_ALLOWED_API_ORIGINS    = jsonencode(sort(tolist(var.allowed_api_origins)))
    CL_JOB_IMAGE              = var.job_image
  }
}

module "cl_storage" {
  source = "../../modules/cl-storage"

  service_account_email = module.runtime.service_account_email
  config_uri            = var.config_ref.uri
  dataset_prefixes      = var.dataset_prefixes
  state_prefixes        = var.state_prefixes
}
