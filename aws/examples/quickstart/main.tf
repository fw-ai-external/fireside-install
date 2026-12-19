# Quickstart: the Fireside runtime (Temporal, the training worker and its
# jobs) on one EC2 instance in your own AWS account, in a VPC with no public
# addresses whose egress is this account's AWS APIs (endpoint policies), DNS, and, through a Network Firewall, the
# Fireworks API calls on runtime/fireworksgate/allowlist.json. Copy this directory into your
# infrastructure repo, add a backend, fill in terraform.tfvars and apply in
# your account. Fireworks never applies it.
#
# Not runnable for training yet: see infra/README.md, "Where it stands".

terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.10"
    }
  }

  # backend "s3" {
  #   bucket = "<your-terraform-state-bucket>"
  #   key    = "fireside/terraform.tfstate"
  #   region = "us-east-1"
  # }
}

variable "name" {
  description = "Unique deployment name; use a separate backend/state for an internal smoke."
  type        = string
  default     = "fireside"
}

variable "batch_deployments" {
  type    = map(string)
  default = {}
}

variable "batch_max_concurrency" {
  description = "With workload = \"batch\" or \"both\": the most inference requests one batch job keeps in flight (BATCH_MAX_CONCURRENCY), 1 to 10,000. Null: the runtime default, 10,000 (the ceiling)."
  type        = number
  default     = null
}

variable "batch_qualification" {
  type = object({
    driver_image        = string
    run_id              = string
    model               = string
    approved_budget_usd = number
  })
  default = null
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "availability_zone" {
  type    = string
  default = "us-east-1a"
}

variable "existing_network" {
  description = "Run in your own VPC instead of the network module's: a private subnet, the instance's security groups, and, if your egress decrypts TLS, its inspection CA (PEM) for the runtime's gate to trust. Then the module's egress controls are yours to provide (existing-vpc.md). availability_zone is the subnet's. Null: the quickstart creates the network."
  type = object({
    subnet_id             = string
    security_group_ids    = list(string)
    tls_inspection_ca_pem = optional(string)
  })
  default = null

  validation {
    condition     = var.existing_network == null ? true : can(regex("^subnet-[0-9a-f]+$", var.existing_network.subnet_id)) && length(var.existing_network.security_group_ids) > 0 && alltrue([for g in var.existing_network.security_group_ids : can(regex("^sg-[0-9a-f]+$", g))])
    error_message = "existing_network needs a subnet id (subnet-...) and at least one security group id (sg-...)."
  }
}

variable "release_manifest" {
  description = "The release's fireside-release.json (docs/release-manifest.md). With release_images = vm_image the instance boots the release's AMI for region (vm_images.aws), which carries the runtime and job images; with oidc it pulls the manifest's ecr_images. Null: fireside-release.json in this directory, unless runtime_image and job_image are set."
  type        = string
  default     = null

  validation {
    condition = var.runtime_image != null || var.release_images == "oidc" || can(regex(
      "^ami-([0-9a-f]{8}|[0-9a-f]{17})$",
      jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))).vm_images.aws[var.region]
    ))
    error_message = "Supply a Fireside release manifest containing a regional AMI under vm_images.aws for ${var.region}. Obtain the AWS release and have its AMI shared with your account before applying, or set release_images = \"oidc\" to pull the images instead."
  }

  validation {
    condition     = var.runtime_image != null || var.release_images != "oidc" || try(length(jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))).ecr_images["fireside-runtime"].ref) > 0, false)
    error_message = "release_images = oidc pulls the release manifest's ecr_images, and this manifest has no fireside-runtime there: use an aws release from after the release ECR copy (its fireside-release.json lists ecr_images)."
  }
}

variable "release_images" {
  description = "How the instance gets the release's images. vm_image (the default): it boots the release's AMI (vm_images.aws), which carries them; your account must be shared on that AMI. oidc: it boots stock Amazon Linux and pulls them by digest from the release ECR (the manifest's ecr_images) with a Fireworks OIDC token for fireworks_account_id: nothing is shared with you, Fireside must be enabled for the account, and the instance verifies the images against the release's signed manifest (signed_release_manifest) before starting them. The release ECR is in us-east-1, so oidc needs region = us-east-1. A change replaces the instance; its work volume carries over."
  type        = string
  default     = "vm_image"
  nullable    = false

  validation {
    condition     = contains(["vm_image", "oidc"], var.release_images)
    error_message = "release_images is vm_image or oidc."
  }
}

variable "signed_release_manifest" {
  description = "With release_images = oidc: the release's signed fireside-release.json, with its bundle (.sigstore.json) beside it, both attached to the release (fireside/aws/v<version> on GitHub). The instance checks the images it pulls against them. Null: sbom/fireside-release.json at the package's root, three levels up from aws/examples/quickstart."
  type        = string
  default     = null
}

variable "runtime_image" {
  description = "Internal qualification only (BATCH-QUALIFICATION.md): a runtime image in ECR, pinned by digest, instead of the release's AMI. Set with job_image."
  type        = string
  default     = null
}

variable "allow_unsigned_images" {
  description = "Internal qualification only (BATCH-QUALIFICATION.md): start runtime_image and job_image though no signed Fireside release lists them."
  type        = bool
  default     = false
}

variable "job_image" {
  description = "Internal qualification only: the matching job image in ECR, pinned by digest. Set with runtime_image. With workload = \"both\", the training image."
  type        = string
  default     = null
}

variable "batch_job_image" {
  description = "Internal qualification only: with workload = \"both\" and job_image, the batch job image in ECR, pinned by digest."
  type        = string
  default     = null
}

variable "workload" {
  description = "both (default): training and batch jobs in one runtime, each from its own job image (needs a release whose AMI carries a training image); or training, or batch. Fixed at installation: a later plan that changes it fails. batch requires the BIJ-enabled runtime and job image."
  type        = string
  default     = "both"
  validation {
    condition     = contains(["training", "batch", "both"], var.workload)
    error_message = "workload must be training, batch or both."
  }
}

variable "ecr_repository_arns" {
  description = "With runtime_image and job_image (and batch_job_image): ECR repositories holding them."
  type        = list(string)
  default     = []
}

variable "fireworks_account_id" {
  description = "Your Fireworks account id."
  type        = string
}

variable "wif_audience" {
  description = "Audience of the instance's identity token: the one in its workload identity federation binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"
}

variable "fireworks_service_account" {
  description = "Optional check: the Fireworks service account of the binding the instance's token matches. Fireworks refuses the exchange if it names another one; it never chooses between bindings. Null: no check."
  type        = string
  default     = null
}

variable "credential_ttl_minutes" {
  description = "Lifetime the host asks for each short-lived Fireworks key. Fireworks may grant less (the binding's max_key_ttl). Null: 5 minutes, or three renewals if that is longer."
  type        = number
  default     = null
}

variable "credential_refresh_minutes" {
  description = "How often the host renews its key; at most a third of credential_ttl_minutes. If Fireworks grants a key shorter than two renewals, the runtime refuses to start and its boot log names a value that fits."
  type        = number
  default     = 1
}

variable "existing_instance_profile_name" {
  description = "Optional preconfigured EC2 instance profile. Its owner manages the role and all runtime permissions."
  type        = string
  default     = null

  validation {
    condition     = var.existing_instance_profile_name == null || can(regex("^[A-Za-z0-9_+=,.@-]{1,128}$", var.existing_instance_profile_name))
    error_message = "Supply an IAM instance profile name (without its path or ARN)."
  }
}

variable "existing_artifact_bucket" {
  description = "Existing bucket for jobs, checkpoints and logs. Omit to create a dedicated bucket."
  type        = string
  default     = null
}

variable "artifact_prefix" {
  description = "Prefix for job files and attempt logs in the artifact bucket."
  type        = string
  default     = "jobs"
}

variable "kms_key_arn" {
  description = "Optional regional KMS key ARN for the artifact bucket and EC2 volumes. For an existing artifact bucket, use its default encryption key if it is also suitable for the volumes."
  type        = string
  default     = null
}

variable "s3_video_prefix" {
  description = "Optional same-region s3://bucket/directory/ for a verified signing-capable batch image. Use a directory already in dataset_buckets. This setting adds no permissions."
  type        = string
  default     = null
}

variable "dataset_buckets" {
  description = "Buckets holding your training data."
  type        = set(string)
  default     = []
}

variable "tokenizer_download_models" {
  description = "Tokenizer files an administrator enabled for training models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"s3://<bucket>/<prefix>\"}. Buckets must be in this region. The instance role may read each prefix named here."
  type        = map(string)
  default     = {}
}

variable "job_submitter_role_names" {
  description = "IAM roles that may submit and cancel jobs."
  type        = set(string)
  default     = []
}

provider "aws" {
  region = var.region
}

variable "api_port" {
  description = "Serve the runtime's Gateway API on this port of its private address. Null: no API."
  type        = number
  default     = null
}

variable "api_hostname_provider" {
  description = "customer: you pass api_hostname. fireworks: a runtime Fireworks hosts; the name is fireside.<api_dns_zone_id's domain>."
  type        = string
  default     = "customer"
}

variable "api_hostname" {
  description = "Your host name for the API, for example fireside.ml.acme.internal. Required with api_port when api_hostname_provider is customer."
  type        = string
  default     = null
}

variable "api_dns_zone_id" {
  description = "An existing Route 53 private hosted zone for the API's A record. customer: optional, it must contain api_hostname; null: add the record to your own DNS. fireworks: required."
  type        = string
  default     = null
}

variable "api_allowed_cidrs" {
  description = "Private ranges allowed to reach api_port (your VPN's, a peered network's)."
  type        = list(string)
  default     = []
}

variable "api_tls_secret_arn" {
  description = "Serve your own certificate for api_hostname, for example from your internal CA, rather than one the runtime makes: the ARN of a Secrets Manager secret holding it (PEM, leaf first, then its chain) followed by its unencrypted key. Its value stays out of Terraform. Null: the runtime's own certificate, which clients pin."
  type        = string
  default     = null
}

variable "api_auth" {
  description = "key: the API accepts the runtime's own Fireworks key. fireworks: people who ran `firectl signin` for fireworks_account_id (admins, or members with api_auth_role = member). Needs api_port and api_tls."
  type        = string
  default     = "key"
}

variable "api_auth_role" {
  description = "With api_auth = fireworks: admin (default) or member."
  type        = string
  default     = "admin"
}

variable "allow_hugging_face" {
  description = "Let the firewall through to Hugging Face. Off by default: the job image bakes its tokenizers."
  type        = bool
  default     = false
}

variable "dns_firewall" {
  description = "The network's Route 53 Resolver DNS Firewall: the VPC resolves only the names the runtime needs, so data cannot leave in DNS queries. See the network module's dns_firewall."
  type        = bool
  default     = true
}

variable "dns_allowed_domains" {
  description = "More names the VPC may resolve with dns_firewall, such as a registry outside amazonaws.com. See the network module's dns_allowed_domains."
  type        = list(string)
  default     = []
}

module "network" {
  count = var.existing_network == null ? 1 : 0

  # In your repo, point this at a pinned copy, e.g.
  # "git::https://github.com/fw-ai/fireworks.git//cd_rom/infra/aws/network?ref=<commit>".
  source = "../../modules/network"

  name                = var.name
  availability_zone   = var.availability_zone
  allow_hugging_face  = var.allow_hugging_face
  dns_firewall        = var.dns_firewall
  dns_allowed_domains = var.dns_allowed_domains
}

locals {
  # The release manifest's fields this root reads (docs/release-manifest.md).
  # Qualification names its own images and boots stock Amazon Linux.
  release  = var.runtime_image != null ? null : try(jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))), null)
  oidc     = var.runtime_image == null && var.release_images == "oidc"
  vm_image = local.oidc ? null : try(local.release.vm_images.aws[var.region], null)

  # release_images = oidc: the manifest's release ECR copies by digest, per
  # workload (as the AMI would carry them: both runs training's as the job
  # image and batch's beside it).
  ecr_training_image = try(local.release.ecr_images[local.release.job_images.training].ref, null)
  ecr_batch_image    = try(local.release.ecr_images[local.release.job_images.batch].ref, null)
  runtime_image      = local.oidc ? try(local.release.ecr_images["fireside-runtime"].ref, null) : var.runtime_image
  job_image          = !local.oidc ? var.job_image : var.workload == "batch" ? local.ecr_batch_image : local.ecr_training_image
  batch_job_image    = !local.oidc ? var.batch_job_image : var.workload == "both" ? local.ecr_batch_image : null
  # <account>.dkr.ecr.<region>.amazonaws.com/<prefix>: the runtime image's repository's parent.
  fireside_registry        = local.oidc ? try(regex("^(.+)/[^/@]+@sha256:[a-f0-9]{64}$", local.runtime_image)[0], null) : null
  fireside_registry_region = try(regex("^[0-9]{12}\\.dkr\\.ecr\\.([a-z0-9-]+)\\.", local.fireside_registry)[0], null)
  # The signed manifest and its bundle, which the instance verifies against.
  # The package's own copy beside main.tf is written before the release is
  # signed, so it has no bundle. Spelled with dirname: release_packages.py
  # maps a path.module-relative "../" path to a file it ships, and this one
  # is outside the package.
  signed_manifest = coalesce(var.signed_release_manifest, "${dirname(dirname(dirname(abspath(path.module))))}/sbom/fireside-release.json")
  # Both files, or neither: a partial download gets the precondition's message, not a file() error.
  release_signature = local.oidc && fileexists(local.signed_manifest) && fileexists("${local.signed_manifest}.sigstore.json") ? {
    manifest = file(local.signed_manifest)
    bundle   = file("${local.signed_manifest}.sigstore.json")
  } : null
  # The workloads the release's AMI can run, as install.py reads them: each
  # job_images role that names an image, and both when it lists the two.
  # Releases up to 0.0.1-rc.2 have no job_images; their AMIs carry only the
  # batch image.
  release_roles     = [for role in ["training", "batch"] : role if try(length(local.release.job_images[role]) > 0, false)]
  release_workloads = try(local.release.job_images, null) == null ? ["batch"] : concat(local.release_roles, length(local.release_roles) == 2 ? ["both"] : [])

  # The network module's, or yours.
  network = var.existing_network != null ? {
    subnet_id             = var.existing_network.subnet_id
    security_group_ids    = var.existing_network.security_group_ids
    availability_zone     = data.aws_subnet.existing[0].availability_zone
    tls_inspection_ca_pem = var.existing_network.tls_inspection_ca_pem
    } : {
    subnet_id             = module.network[0].subnet_id
    security_group_ids    = [module.network[0].security_group_id]
    availability_zone     = module.network[0].availability_zone
    tls_inspection_ca_pem = module.network[0].tls_inspection_ca_pem
  }
}

# A syntactically valid ID can still be private to the publisher. Resolve the
# exact AMI with the customer's AWS identity during planning, before creating
# IAM, storage or networking resources.
data "aws_ami" "release" {
  count = local.vm_image == null ? 0 : 1

  # The workload is fixed at installation, so refuse one the release's AMI
  # cannot run before anything is created. Checked here, on the manifest
  # Terraform resolved, so a release_manifest from terraform.tfvars, an
  # *.auto.tfvars file or TF_VAR_release_manifest is covered too.
  lifecycle {
    precondition {
      condition     = var.s3_video_prefix == null || try(local.release.job_images.batch, null) != null
      error_message = "Legacy AMIs cannot sign S3 video requests. Use a release whose batch image supports signing at dispatch."
    }
    precondition {
      condition     = contains(local.release_workloads, var.workload)
      error_message = "workload = \"${var.workload}\" needs a job image the release's AMI doesn't carry. The release manifest ${coalesce(var.release_manifest, "fireside-release.json")} supports: ${length(local.release_workloads) > 0 ? join(", ", local.release_workloads) : "none (job_images lists no training or batch image)"}."
    }
  }

  filter {
    name   = "image-id"
    values = [local.vm_image]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

# The work volume goes in the subnet's zone.
data "aws_subnet" "existing" {
  count = var.existing_network != null ? 1 : 0

  id = var.existing_network.subnet_id
}

# An install from before existing_network keeps its network.
moved {
  from = module.network
  to   = module.network[0]
}

module "runtime" {
  # In your repo, point this at a pinned copy, e.g.
  # "git::https://github.com/fw-ai/fireworks.git//cd_rom/infra/aws/runtime_vm?ref=<commit>".
  source = "../../modules/runtime-vm"

  name               = var.name
  region             = var.region
  availability_zone  = local.network.availability_zone
  subnet_id          = local.network.subnet_id
  security_group_ids = local.network.security_group_ids
  # The runtime's gate trusts the firewall's TLS inspection CA.
  extra_ca_pem = local.network.tls_inspection_ca_pem
  vm_image     = one(data.aws_ami.release[*].id)
  # release_images = oidc: the release ECR copies, pulled with the Fireworks
  # OIDC login and checked against the signed manifest, with the verifier
  # copied beside them (runtime_vm cosign_mirror). No IAM grant on the
  # release ECR: ecr_repository_arns stays as you set it.
  runtime_image                  = local.runtime_image
  job_image                      = local.job_image
  batch_job_image                = local.batch_job_image
  fireside_registry              = local.fireside_registry
  release_manifest               = local.release_signature
  workload                       = var.workload
  ecr_repository_arns            = var.ecr_repository_arns
  fireworks_account_id           = var.fireworks_account_id
  wif_audience                   = var.wif_audience
  fireworks_service_account      = var.fireworks_service_account
  credential_ttl_minutes         = var.credential_ttl_minutes
  credential_refresh_minutes     = var.credential_refresh_minutes
  existing_instance_profile_name = var.existing_instance_profile_name
  existing_artifact_bucket       = var.existing_artifact_bucket
  artifact_prefix                = var.artifact_prefix
  kms_key_arn                    = var.kms_key_arn
  dataset_buckets                = var.dataset_buckets
  s3_video_prefix                = var.s3_video_prefix
  tokenizer_download_models      = var.tokenizer_download_models
  job_submitter_role_names       = var.job_submitter_role_names
  api_port                       = var.api_port
  api_hostname_provider          = var.api_hostname_provider
  api_hostname                   = var.api_hostname
  api_dns_zone_id                = var.api_dns_zone_id
  api_allowed_cidrs              = var.api_allowed_cidrs
  api_tls_secret_arn             = var.api_tls_secret_arn
  api_auth                       = var.api_auth
  api_auth_role                  = var.api_auth_role
  batch_deployments              = var.batch_deployments
  batch_max_concurrency          = var.batch_max_concurrency
  batch_qualification            = var.batch_qualification
  allow_unsigned_images          = var.allow_unsigned_images
}

# release_images = oidc, checked before anything is created.
resource "terraform_data" "release_images" {
  count = local.oidc ? 1 : 0

  input = var.release_images

  lifecycle {
    # The workload is fixed at installation: refuse one the release can't run.
    precondition {
      condition     = contains(local.release_workloads, var.workload) && local.job_image != null && (var.workload != "both" || local.batch_job_image != null)
      error_message = "workload = \"${var.workload}\" needs a job image the release's ecr_images don't list. The release manifest ${coalesce(var.release_manifest, "fireside-release.json")} supports: ${length(local.release_workloads) > 0 ? join(", ", local.release_workloads) : "none"}."
    }
    precondition {
      condition     = var.s3_video_prefix == null || try(local.release.job_images.batch, null) != null
      error_message = "Legacy releases cannot sign S3 video requests. Use a release whose batch image supports signing at dispatch."
    }
    # The release ECR is in one region; from another the pulls leave the VPC
    # and the network's firewall drops them.
    precondition {
      condition     = local.fireside_registry_region == var.region
      error_message = "release_images = oidc pulls from the release ECR in ${coalesce(local.fireside_registry_region, "-")}, and region is ${var.region}: the network's firewall would drop the pulls. Install in ${coalesce(local.fireside_registry_region, "-")}, or use release_images = \"vm_image\" (the release's AMI)."
    }
    precondition {
      condition     = alltrue([for ref in compact([local.runtime_image, local.job_image, local.batch_job_image]) : startswith(ref, "${local.fireside_registry}/")])
      error_message = "release_images = oidc pulls every image from the runtime image's registry (${coalesce(local.fireside_registry, "none")}), and the release manifest names a job image elsewhere: use the release's own fireside-release.json."
    }
    # The instance won't start images it can't verify.
    precondition {
      condition     = local.release_signature != null
      error_message = "release_images = oidc needs the release's signed manifest and bundle, and ${local.signed_manifest} and ${local.signed_manifest}.sigstore.json aren't both there: the instance would refuse to start its images. Set signed_release_manifest to the release's signed fireside-release.json, with its .sigstore.json beside it; both are attached to the release (fireside/aws/v<version> on GitHub)."
    }
    precondition {
      condition = local.release_signature == null || try(length(setsubtract(
        compact([local.runtime_image, local.job_image, local.batch_job_image]),
        [for i in values(jsondecode(local.release_signature.manifest).ecr_images) : i.ref],
      )) == 0, false)
      error_message = "release_images = oidc runs release_manifest's ecr_images, and the signed manifest at ${local.signed_manifest} doesn't list them all, so the instance would refuse them: set signed_release_manifest to the signed fireside-release.json of the release you chose."
    }
  }
}

output "release" {
  description = "The release this instance runs: its version, how it gets the images, and its AMI (null with runtime_image or release_images = oidc)."
  value       = local.release == null ? null : { version = local.release.version, release_images = local.oidc ? "oidc" : "vm_image", vm_image = local.vm_image }
}

output "qualification_evidence" {
  value = module.runtime.qualification_evidence
}

output "artifact_root" {
  description = "Where jobs go: write <artifact_root>/<job_id>/job.json to submit one."
  value       = module.runtime.artifact_root
}

output "wif_identity" {
  description = "What to send Fireworks to create this host's workload identity federation binding (README). The runtime starts once the binding is active; no API key is stored."
  value       = module.runtime.wif_identity
}

output "instance_id" {
  description = "The runtime's EC2 instance (install.sh reads its launch time to tell its logs from a replaced instance's)."
  value       = module.runtime.instance_id
}

output "role_arn" {
  value = module.runtime.role_arn
}

output "log_group" {
  value = module.runtime.log_group
}

output "logs_command" {
  value = module.runtime.logs_command
}

output "boot_log_command" {
  value = module.runtime.boot_log_command
}

output "api_url" {
  description = "The Gateway API under its host name (null without api_port)."
  value       = module.runtime.api_url
}

output "api_hostname" {
  description = "The API's host name, for its TLS certificate (null without api_port)."
  value       = module.runtime.api_hostname
}

output "api_auth" {
  description = "Which callers the API accepts: key or fireworks."
  value       = module.runtime.api_auth
}

output "api_address" {
  description = "Where the host name's A record points (null without api_port)."
  value       = module.runtime.api_address
}
