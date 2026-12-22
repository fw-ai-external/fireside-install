# Quickstart: the Fireside runtime (Temporal, the training worker and its
# jobs) on one VM in your own GCP project, in a VPC with no external addresses
# whose only egress is Google APIs and, through a Secure Web Proxy, the
# Fireworks API. Copy this directory into your infrastructure repo, add
# a backend, fill in terraform.tfvars and apply in your project. Fireworks
# never applies it.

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

  # backend "gcs" {
  #   bucket = "<your-terraform-state-bucket>"
  #   prefix = "fireside"
  # }
}

variable "project_id" {
  description = "Your GCP project."
  type        = string
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "zone" {
  type    = string
  default = "us-central1-a"
}

variable "machine_type" {
  description = "The runtime VM's machine type. It runs no GPU work: size it for Temporal, PostgreSQL and tokenizing max_concurrent jobs. A change stops and resizes the VM; its work disk and jobs carry over. GCE resizes in place only within a machine series (e2-standard-4 to e2-highmem-8); install.sh refuses other changes."
  type        = string
  default     = "e2-standard-4"
  nullable    = false
}

variable "subnet_cidr" {
  description = "IP range of the runtime's subnet."
  type        = string
  default     = "10.10.0.0/24"
}

variable "existing_network" {
  description = "Run in your own VPC instead of the network module's: subnetwork is the self link of a subnet in region. Then the module's egress controls are yours to provide (existing-vpc.md): give egress_proxy, an explicit proxy that enforces the Fireworks allowlist, and its TLS inspection CA, or the runtime reaches Fireworks directly. Null: the quickstart creates the network."
  type = object({
    subnetwork            = string
    egress_proxy          = optional(string)
    tls_inspection_ca_pem = optional(string)
    gate_subnet           = optional(string)
  })
  default = null

  validation {
    condition     = var.existing_network == null || can(regex("projects/[^/]+/regions/[^/]+/subnetworks/[^/]+$", var.existing_network.subnetwork))
    error_message = "existing_network.subnetwork is a subnet's self link, projects/<p>/regions/<r>/subnetworks/<s>."
  }

  validation {
    condition     = var.existing_network == null ? true : strcontains(var.existing_network.subnetwork, "/regions/${var.region}/")
    error_message = "existing_network.subnetwork must be in region: the VM and its work disk are created there."
  }
}

variable "release_manifest" {
  description = "The release's fireside-release.json (docs/release-manifest.md). The VM boots the release's Compute Engine image (vm_images.gcp), which carries the runtime and training images: nothing to pull, no registry. Null: fireside-release.json in this directory."
  type        = string
  default     = null
}

variable "release_images" {
  description = "How the VM gets the release's images. oidc (the default): it boots Container-Optimized OS and pulls them by digest from the release registry with a Fireworks OIDC token for fireworks_account_id (Fireside must be enabled for the account; nothing is shared with you), then verifies them against the release's signed manifest (signed_release_manifest). vm_image: it boots the release's Compute Engine image (vm_images.gcp), which carries them; your deploying principal needs use of that image. A change replaces the VM; its work disk carries over."
  type        = string
  default     = "oidc"
  nullable    = false

  validation {
    condition     = contains(["vm_image", "oidc"], var.release_images)
    error_message = "release_images is vm_image or oidc."
  }

  # oidc: the release must list the runtime image, refused with a plain
  # message rather than a missing-key error.
  validation {
    condition     = var.release_images != "oidc" || try(length(jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))).images["fireside-runtime"].ref) > 0, false)
    error_message = "release_images = oidc runs the release manifest's images.fireside-runtime, and the manifest has none: use the release's own fireside-release.json."
  }

  # oidc: the release must list a job image for workload (the VM image path
  # checks that at boot), refused before anything is created.
  validation {
    condition = var.release_images != "oidc" || try(alltrue([
      for role in var.workload == "both" ? ["training", "batch"] : [var.workload] :
      length(jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))).images[jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json"))).job_images[role]].ref) > 0
    ]), false)
    error_message = "release_images = oidc runs the release manifest's job image for workload = \"${var.workload}\", and the manifest has none: ${var.workload == "both" ? "both needs job_images.training and job_images.batch" : "it needs job_images.${var.workload}"}, each naming an image in images."
  }
}

variable "signed_release_manifest" {
  description = "With release_images = oidc: the release's signed fireside-release.json, with its bundle (.sigstore.json) beside it. The VM checks the images it pulls against them. The signed manifest and its bundle are attached to the release (fireside/gcp/v<version> on GitHub) and kept under sbom/ in the public install repository. Null: the install repository's sbom/fireside-release.json. Required, with its bundle, once releases are signed (runtime_host's signing.env): the plan and apply.sh stop without them, since the VM wouldn't start the images. While releases are unsigned, a missing one only warns."
  type        = string
  default     = null
}

variable "fireworks_account_id" {
  description = "Your Fireworks account id."
  type        = string
}

variable "dataset_buckets" {
  description = "Buckets holding your training data."
  type        = set(string)
  default     = []
}

variable "gcs_video_prefix" {
  description = "Optional directory for signing batch video URLs at dispatch, e.g. gs://my-data/clips/. Must be in dataset_buckets. Adds no storage or IAM grants."
  type        = string
  default     = null
}

variable "job_submitters" {
  description = "Who may submit and cancel jobs, e.g. group:ml-team@example.com."
  type        = set(string)
  default     = []
}

variable "workload" {
  description = "both (default): training and batch jobs in one runtime, each from its own job image (needs a release whose VM image carries a training image); or training, or batch. Fixed at installation: a later plan that changes it fails."
  type        = string
  default     = "both"
}

variable "batch_deployments" {
  description = "With workload = \"batch\" or \"both\" and api_port: the preemptible deployment each model's batch jobs run on, {\"accounts/<a>/models/<m>\" = \"accounts/<a>/deployments/<d>\"}. Other models' jobs get a deployment of their own."
  type        = map(string)
  default     = {}
}

variable "batch_max_concurrency" {
  description = "With workload = \"batch\" or \"both\": the most inference requests one batch job keeps in flight, 1 to 10,000. Null: the runtime default, 10,000."
  type        = number
  default     = null
}

variable "tokenizer_download_models" {
  description = "Tokenizer files an administrator enabled for training models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"gs://<bucket>/<prefix>\"}. The module grants the VM's service account read on each bucket named here."
  type        = map(string)
  default     = {}
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

variable "wif_audience" {
  description = "Audience of the VM's identity token: the one in its workload identity federation binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"
}

variable "fireworks_service_account" {
  description = "The Fireworks service account of the VM's binding (binding_commands creates it): a user ID or accounts/<account>/users/<id>. The VM names it with each exchange, qualified with fireworks_account_id, since Fireworks finds a binding created with firectl only that way. A new install sets fireside-runtime (install.sh and terraform.tfvars.example). Null or \"\": none, for a binding Fireworks configured; an install from before this setting has none, so its binding keeps matching on upgrade."
  type        = string
  default     = null
}

locals {
  # What the VM sends as service_account_id: account-qualified, so a binding
  # created with firectl is found. Unset sends none, as before this setting:
  # an upgrade must not start naming a service account a binding Fireworks
  # configured doesn't (the exchange would refuse it, and the VM is replaced).
  fireworks_service_account = (
    coalesce(var.fireworks_service_account, "-") == "-" || var.fireworks_service_account == "" ? null :
    strcontains(var.fireworks_service_account, "/") ? var.fireworks_service_account :
    "accounts/${var.fireworks_account_id}/users/${var.fireworks_service_account}"
  )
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

variable "api_port" {
  description = "Serve the runtime's Gateway API on this port of its private address. Null: no API."
  type        = number
  default     = null
}

variable "api_hostname_provider" {
  description = "customer: you pass api_hostname. fireworks: a runtime Fireworks hosts; the name is fireside.<api_dns_zone's domain>."
  type        = string
  default     = "customer"
}

variable "api_hostname" {
  description = "Your host name for the API, for example fireside.ml.acme.internal. Required with api_port."
  type        = string
  default     = null
}

variable "api_dns_zone" {
  description = "An existing private Cloud DNS zone in project_id for the API's A record. customer: optional, it must contain api_hostname; null: add the record to your own DNS. fireworks: required."
  type        = string
  default     = null
}

variable "api_source_ranges" {
  description = "Private ranges allowed to reach api_port (your VPN's, a peered network's)."
  type        = list(string)
  default     = []
}

variable "api_tls_secret" {
  description = "Serve your own certificate for api_hostname, for example from your internal CA, rather than one the runtime makes: a Secret Manager secret, projects/<project>/secrets/<id>, whose latest version is the certificate (PEM, leaf first, then its chain) followed by its unencrypted key. Its value stays out of Terraform. Null: the runtime's own certificate, which clients pin."
  type        = string
  default     = null
}

variable "api_auth" {
  description = "key: the API accepts the runtime's own Fireworks key. fireworks: people who ran `firectl signin` for fireworks_account_id (any member, or only admins with api_auth_role = admin). Needs api_port."
  type        = string
  default     = "key"
}

variable "api_auth_role" {
  description = "With api_auth = fireworks: member (default) or admin."
  type        = string
  default     = "member"
}

variable "allow_hugging_face" {
  description = "Let the VM reach Hugging Face through the egress proxy. Off by default: the job image bakes its tokenizers."
  type        = bool
  default     = false
}

variable "uninstall" {
  description = "Set by install.sh --uninstall (uninstall.sh) for its destroy, never by hand: turns off the TLS inspection CA's deletion protection, so the destroy deletes it at once."
  type        = bool
  default     = false
  nullable    = false
}

variable "dns_allowlist" {
  description = "The network's DNS allowlist: the VM resolves only the names it needs, so data cannot leave in DNS lookups. Turn off only if you attach your own Cloud DNS response policy to the VPC (a VPC takes one)."
  type        = bool
  default     = true
}

variable "dns_allowed_names" {
  description = "More names the VM's network may resolve, such as a private zone of yours this VPC sees (\"*.ml.acme.com\"). See the network module's dns_allowed_names."
  type        = list(string)
  default     = []
}

locals {
  # The release manifest's fields this root reads (docs/release-manifest.md).
  release  = jsondecode(file(coalesce(var.release_manifest, "${path.module}/fireside-release.json")))
  oidc     = var.release_images == "oidc"
  vm_image = local.oidc ? null : "projects/${local.release.vm_images.gcp.project}/global/images/${local.release.vm_images.gcp.image}"

  # release_images = oidc: the manifest's images by digest, per workload (as
  # the VM image would carry them: both runs training's as the job image and
  # batch's beside it), from the registry they're in.
  training_image  = try(local.release.images[local.release.job_images.training].ref, null)
  batch_image     = try(local.release.images[local.release.job_images.batch].ref, null)
  runtime_image   = local.oidc ? try(local.release.images["fireside-runtime"].ref, null) : null
  job_image       = !local.oidc ? null : var.workload == "batch" ? local.batch_image : local.training_image
  batch_job_image = local.oidc && var.workload == "both" ? local.batch_image : null
  # us-docker.pkg.dev/<project>/<repository>: the runtime image's repository's parent.
  fireside_registry = local.oidc ? try(regex("^(.+)/[^/@]+@sha256:[a-f0-9]{64}$", local.runtime_image)[0], null) : null
  # The signed manifest: the install repository keeps it, with its bundle,
  # under sbom/ at the repository root (cd_rom_publish_install.yml), three
  # levels up from gcp/examples/quickstart. The package's own copy beside
  # main.tf is written before the release is signed, so it has no bundle.
  # Spelled with dirname: release_packages.py maps a path.module-relative
  # "../" path to a file it ships, and this one is outside the package.
  signed_manifest = coalesce(var.signed_release_manifest, "${dirname(dirname(dirname(abspath(path.module))))}/sbom/fireside-release.json")
  # Both files, or neither: a partial download gets the check's message, not a file() error.
  release_signature = local.oidc && fileexists(local.signed_manifest) && fileexists("${local.signed_manifest}.sigstore.json") ? {
    manifest = file(local.signed_manifest)
    bundle   = file("${local.signed_manifest}.sigstore.json")
  } : null

  # The network module's, or yours.
  network = var.existing_network != null ? var.existing_network : {
    subnetwork            = module.network[0].subnetwork
    egress_proxy          = module.network[0].egress_proxy
    tls_inspection_ca_pem = module.network[0].tls_inspection_ca_pem
    gate_subnet           = null
  }
}

# An install from before existing_network keeps its network.
moved {
  from = module.network
  to   = module.network[0]
}

check "signed_release_manifest" {
  assert {
    # A signed release with no manifest is an error (output.release), not this
    # warning.
    condition     = !local.oidc || local.release_signature != null || module.runtime.verifies_release_images
    error_message = "release_images = oidc found no signed manifest with its bundle at ${local.signed_manifest} (.sigstore.json): the VM runs the images unverified while releases are unsigned, and refuses them once hosts enforce signatures. Set signed_release_manifest to the release's signed fireside-release.json. The signed manifest and its bundle are attached to the release (fireside/gcp/v<version> on GitHub) and kept under sbom/ in the public install repository."
  }
}

check "existing_network_egress" {
  assert {
    condition     = var.existing_network == null || try(var.existing_network.egress_proxy, null) != null
    error_message = "existing_network has no egress_proxy: the runtime's gate filters what well-behaved jobs send Fireworks, but nothing in the network stops a job from reaching any host your VPC allows. Provide an allowlisting proxy, or the controls in existing-vpc.md."
  }
}

module "network" {
  count = var.existing_network == null ? 1 : 0

  # In your repo, point this at a pinned copy, e.g.
  # "git::https://github.com/fw-ai/fireworks.git//cd_rom/infra/gcp/network?ref=<commit>".
  source = "../../modules/network"

  project_id  = var.project_id
  region      = var.region
  subnet_cidr = var.subnet_cidr

  allow_hugging_face = var.allow_hugging_face
  dns_allowlist      = var.dns_allowlist
  dns_allowed_names  = var.dns_allowed_names

  ca_deletion_protection = !var.uninstall
}

module "runtime" {
  # In your repo, point this at a pinned copy, e.g.
  # "git::https://github.com/fw-ai/fireworks.git//cd_rom/infra/gcp/runtime_vm?ref=<commit>".
  source = "../../modules/runtime-vm"

  project_id   = var.project_id
  region       = var.region
  zone         = var.zone
  machine_type = var.machine_type
  subnetwork   = local.network.subnetwork
  # The quickstart's own network: its subnet doesn't exist until apply.
  network      = var.existing_network == null ? module.network[0].network_self_link : null
  egress_proxy = local.network.egress_proxy
  gate_subnet  = local.network.gate_subnet
  # The gate trusts the proxy's TLS inspection CA.
  extra_ca_pem = local.network.tls_inspection_ca_pem
  vm_image     = local.vm_image
  # release_images = oidc: the images by digest, pulled with the Fireworks
  # OIDC login, checked against the signed manifest with the verifier
  # copied beside them (runtime_host cosign_mirror). No IAM grant on the
  # release registry: image_repositories stays empty.
  runtime_image              = local.runtime_image
  job_image                  = local.job_image
  batch_job_image            = local.batch_job_image
  fireside_registry          = local.fireside_registry
  release_manifest           = local.release_signature
  cosign_mirror              = local.oidc ? "${local.fireside_registry}/cosign" : null
  fireworks_account_id       = var.fireworks_account_id
  dataset_buckets            = var.dataset_buckets
  gcs_video_prefix           = var.gcs_video_prefix
  job_submitters             = var.job_submitters
  tokenizer_download_models  = var.tokenizer_download_models
  workload                   = var.workload
  batch_deployments          = var.batch_deployments
  batch_max_concurrency      = var.batch_max_concurrency
  api_port                   = var.api_port
  api_hostname_provider      = var.api_hostname_provider
  api_hostname               = var.api_hostname
  api_dns_zone               = var.api_dns_zone
  api_source_ranges          = var.api_source_ranges
  api_tls_secret             = var.api_tls_secret
  api_auth                   = var.api_auth
  api_auth_role              = var.api_auth_role
  wif_audience               = var.wif_audience
  fireworks_service_account  = local.fireworks_service_account
  credential_ttl_minutes     = var.credential_ttl_minutes
  credential_refresh_minutes = var.credential_refresh_minutes
}

output "release" {
  description = "The release this VM runs, and its Compute Engine image (null with release_images = oidc: Container-Optimized OS, pulling from registry)."
  value       = { version = local.release.version, vm_image = local.vm_image, registry = local.fireside_registry }

  # release_images = oidc: the VM sends its Fireworks OIDC token to
  # fireside_registry, so that is Fireworks' release project and nothing a
  # substituted manifest could name (apply.sh checks the same before it
  # mints a token).
  precondition {
    condition     = !local.oidc || can(regex("^us-docker[.]pkg[.]dev/fw-fireside-images/[a-z0-9-]+$", local.fireside_registry))
    error_message = "release_images = oidc pulls only from Fireworks' release registry (us-docker.pkg.dev/fw-fireside-images), and the release manifest's images are in ${coalesce(local.fireside_registry, "none")}: use the release's own fireside-release.json."
  }

  precondition {
    condition     = !local.oidc || alltrue([for ref in compact([local.runtime_image, local.job_image, local.batch_job_image]) : startswith(ref, "${local.fireside_registry}/")])
    error_message = "release_images = oidc pulls every image from the runtime image's registry (${coalesce(local.fireside_registry, "none")}), and the release manifest names a job image elsewhere: use the release's own fireside-release.json."
  }

  # A signed release: the VM checks its images against the signed manifest and
  # won't start them without it, so refuse the plan rather than create a VM
  # that can't start (apply.sh checks the same before it creates anything).
  precondition {
    condition     = !local.oidc || !module.runtime.verifies_release_images || local.release_signature != null
    error_message = "release_images = oidc on a signed release needs its signed manifest and bundle, and ${local.signed_manifest} and ${local.signed_manifest}.sigstore.json aren't both there: the VM would refuse to start its images. Set signed_release_manifest to the release's signed fireside-release.json, with its .sigstore.json beside it. Both are attached to the release (fireside/gcp/v<version> on GitHub) and kept under sbom/ in the public install repository."
  }

  # The images the VM runs are the signed manifest's, so the VM's signature
  # check passes: a release_manifest for another release needs that release's
  # signed manifest too.
  precondition {
    condition = !local.oidc || local.release_signature == null || try(length(setsubtract(
      compact([local.runtime_image, local.job_image, local.batch_job_image]),
      [for image in values(jsondecode(local.release_signature.manifest).images) : image.ref],
    )) == 0, false)
    error_message = "release_images = oidc runs release_manifest's images, and the signed manifest at ${local.signed_manifest} doesn't list them all, so the VM would refuse them once hosts enforce signatures: set signed_release_manifest to the signed fireside-release.json of the release you chose."
  }
}

output "artifact_root" {
  description = "Where jobs go: write <artifact_root>/<job_id>/job.json to submit one."
  value       = module.runtime.artifact_root
}

output "wif_identity" {
  description = "The VM's identity for its Fireworks binding (binding_commands creates it). The runtime starts once the binding exists; no API key is stored."
  value       = module.runtime.wif_identity
}

output "binding_commands" {
  description = "Run these with firectl as an admin of the Fireworks account to bind the VM's identity; the runtime starts once the binding exists."
  value       = module.runtime.binding_commands
}

output "service_account_email" {
  value = module.runtime.service_account_email
}

output "logs_command" {
  value = module.runtime.logs_command
}

output "boot_log_command" {
  value = module.runtime.boot_log_command
}

output "api_url" {
  description = "The Gateway API under api_hostname (null without api_port)."
  value       = module.runtime.api_url
}

output "api_auth" {
  description = "Which callers the API accepts: key or fireworks (firectl signin)."
  value       = module.runtime.api_auth
}

output "api_hostname" {
  description = "The API's host name, for its TLS certificate (null without api_port)."
  value       = module.runtime.api_hostname
}

output "api_address" {
  description = "Where api_hostname's A record points (null without api_port)."
  value       = module.runtime.api_address
}
