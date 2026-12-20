variable "project_id" {
  description = "Your GCP project."
  type        = string
}

variable "region" {
  description = "Region for the bucket."
  type        = string
}

variable "zone" {
  description = "Zone for the VM and its work disk. Both must stay in one zone: a zonal disk attaches only to a VM in its zone."
  type        = string

  validation {
    condition     = startswith(var.zone, "${var.region}-")
    error_message = "zone must be in region."
  }
}

variable "name" {
  description = "Prefix for every resource this module creates, and the host's name (infra/common/runtime_host)."
  type        = string
  default     = "fireside"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$", var.name))
    error_message = "name is 1-24 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "subnetwork" {
  description = "Self link of the VM's subnet, for example infra/gcp/network's subnetwork output. It must reach Google APIs; api.fireworks.ai is reached through egress_proxy."
  type        = string
}

variable "network" {
  description = "Self link of the subnet's VPC network, when the same configuration creates the subnet (infra/gcp/network's network_self_link output). The API's firewall rule goes in it, and the subnet isn't read at plan time, when on a fresh install it doesn't exist yet. Null: read from the subnet, which must already exist (your VPC, or a Shared VPC's)."
  type        = string
  default     = null

  validation {
    condition     = var.network == null || can(regex("projects/[^/]+/global/networks/[^/]+$", var.network))
    error_message = "network is a VPC's self link, projects/<p>/global/networks/<n>."
  }
}

variable "vm_image" {
  description = "A Fireside Compute Engine image (infra/common/vm_image), from the release manifest's vm_images.gcp, as projects/<project>/global/images/<image>: Container-Optimized OS with the release's images. The VM boots it and pulls nothing; runtime_image and job_image default to the images it carries. Null: runtime_image and job_image are required, and the VM boots cos_image."
  type        = string
  default     = null
}

variable "runtime_image" {
  description = "The Fireside runtime image (runtime/Dockerfile), pinned by digest, in a registry the VM can pull from. Null with vm_image: the one it carries."
  type        = string
  default     = null

  validation {
    condition     = var.runtime_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.runtime_image, "x")))
    error_message = "runtime_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running host."
  }
}

variable "job_image" {
  description = "The customer-hosted job service image, pinned by digest, in a registry the VM can pull from. For training with the API on, use the baked training image from the same fireside commit as runtime_image (worker/managed_training/README.md): with any other image the API refuses training creates. Null with vm_image: the one it carries."
  type        = string
  default     = null

  validation {
    condition     = var.job_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.job_image, "x")))
    error_message = "job_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running job."
  }

  validation {
    condition     = (var.job_image == null) == (var.runtime_image == null) && (var.runtime_image != null || var.vm_image != null)
    error_message = "Set vm_image (a Fireside VM image, which carries both images), or runtime_image and job_image together; images set with vm_image override the ones it carries."
  }
}

variable "image_repositories" {
  description = "Artifact Registry repositories holding runtime_image and job_image; the VM's service account gets reader on each. Empty if you grant that yourself, or with only vm_image, whose images need no registry."
  type = list(object({
    project  = string
    location = string
    name     = string
  }))
  default = []
}

variable "fireworks_account_id" {
  description = "Your Fireworks account id, not accounts/<id>."
  type        = string
}

variable "fireworks_base_url" {
  description = "A proxy or broker in front of https://api.fireworks.ai. Null calls the API directly."
  type        = string
  default     = null
}

variable "egress_proxy" {
  description = "An explicit egress proxy, as http://<host>:<port>, that the runtime's Fireworks gate reaches Fireworks through: infra/gcp/network's egress_proxy output. Pass the network's tls_inspection_ca_pem in extra_ca_pem too. Null: the gate connects directly, which only works on a subnet with its own way to the internet."
  type        = string
  default     = null

  validation {
    condition     = var.egress_proxy == null || can(regex("^http://[a-z0-9.-]+:[0-9]{1,5}/?$", coalesce(var.egress_proxy, "-")))
    error_message = "egress_proxy must be http://<host>:<port>, such as http://10.10.0.253:443."
  }
}

variable "gate_subnet" {
  description = "With egress_proxy: the jobs' Docker network (runtime_host's gate_subnet). Only the gate's address in it may reach the proxy. It must not overlap your VPC (a proxy inside it is looked for on the Docker bridge) or Docker's default bridge, 172.17.0.0/16. Null: 172.31.254.0/24."
  type        = string
  default     = "172.31.254.0/24"
  nullable    = false

  validation {
    condition = var.egress_proxy == null ? true : (
      !can(regex("^http://[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:", var.egress_proxy)) ? true :
      cidrhost("${regex("^http://([0-9.]+):", var.egress_proxy)[0]}/${split("/", var.gate_subnet)[1]}", 0) != cidrhost(var.gate_subnet, 0)
    )
    error_message = "egress_proxy is inside gate_subnet, the jobs' Docker network, so the gate would look for it on the bridge: set gate_subnet to a range your VPC does not use."
  }

  validation {
    # Two ranges overlap when they agree on the shorter prefix.
    condition = can(cidrhost(var.gate_subnet, 0)) && (var.egress_proxy == null ? true :
      cidrhost("${cidrhost(var.gate_subnet, 0)}/${min(16, tonumber(split("/", var.gate_subnet)[1]))}", 0) !=
    cidrhost("172.17.0.0/${min(16, tonumber(split("/", var.gate_subnet)[1]))}", 0))
    error_message = "gate_subnet must be an IPv4 CIDR outside Docker's default bridge, 172.17.0.0/16, or Docker refuses to create the jobs' network."
  }
}

variable "extra_ca_pem" {
  description = "Extra CA bundle (PEM) for a TLS-inspecting proxy, or null."
  type        = string
  default     = null
}

variable "artifact_bucket_name" {
  description = "Name of the bucket created for job records and outputs. Null: <project_id>-<name>."
  type        = string
  default     = null
}

variable "artifact_prefix" {
  description = "Prefix in the bucket that holds the jobs."
  type        = string
  default     = "jobs"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", var.artifact_prefix))
    error_message = "artifact_prefix is a relative path without leading or trailing slashes."
  }
}

variable "dataset_buckets" {
  description = "Buckets holding your training data; the VM's service account can read them."
  type        = set(string)
  default     = []
}

variable "gcs_video_prefix" {
  description = "One directory in an approved dataset bucket for signing GCS video GETs at batch dispatch. All job submitters can use its videos. Null disables signing."
  type        = string
  default     = null

  validation {
    condition = var.gcs_video_prefix == null ? true : (
      var.workload != "training" &&
      can(regex("^gs://[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]/([A-Za-z0-9._-]+/)+$", var.gcs_video_prefix)) &&
      alltrue([for label in split(".", try(split("/", var.gcs_video_prefix)[2], "")) : length(label) > 0 && length(label) <= 63]) &&
      alltrue([for part in split("/", var.gcs_video_prefix) : !contains([".", ".."], part)]) &&
      contains(var.dataset_buckets, try(split("/", var.gcs_video_prefix)[2], ""))
    )
    error_message = "gcs_video_prefix needs a batch-enabled VM and one gs://bucket/directory/ in dataset_buckets, without dot segments or wildcards."
  }
}

variable "job_submitters" {
  description = "Who may submit and cancel jobs (object user on the artifact bucket), e.g. group:ml-team@example.com."
  type        = set(string)
  default     = []
}

variable "machine_type" {
  description = "The VM's machine type. Jobs only tokenize and drive trainers on Fireworks; no GPU here."
  type        = string
  default     = "e2-standard-4"
}

variable "boot_disk_size_gb" {
  description = "Boot disk size. It holds the pulled images, the job image being several GB."
  type        = number
  default     = 50
}

variable "work_disk_size_gb" {
  description = "Work disk size: Temporal's database and each job's records."
  type        = number
  default     = 100
}

variable "work_disk_type" {
  type    = string
  default = "pd-balanced"
}

variable "cos_image" {
  description = "Container-Optimized OS image or family, when vm_image is null."
  type        = string
  default     = "cos-cloud/cos-stable"
}

variable "max_concurrent" {
  description = "Jobs running at once."
  type        = number
  default     = 2
}

variable "poll_seconds" {
  description = "How often the worker checks a job's container and the watcher lists jobs."
  type        = number
  default     = 30
}

variable "credential_ttl_minutes" {
  description = "How long each short-lived Fireworks key lives. Fireworks caps it at the binding's max_key_ttl. Null: 5 minutes, or three renewals if that is longer."
  type        = number
  default     = null
}

variable "credential_refresh_minutes" {
  description = "How often the VM exchanges its identity for a new key; at most a third of credential_ttl_minutes."
  type        = number
  default     = 1
}

variable "cloud_logging" {
  description = "Ship the runtime's and every job's container output to Cloud Logging in your project. Off: it stays in the VM's journal, which nobody can read: the VM has no SSH."
  type        = bool
  default     = true
}

variable "grant_log_writer" {
  description = "With cloud_logging, grant the runtime's service account roles/logging.logWriter on the project. Turn off if you grant it yourself, so whoever applies this needs no project IAM admin."
  type        = bool
  default     = true
}

variable "job_logs_in_artifacts" {
  description = "The installed job image publishes durable logs to the artifact root. Acknowledges an alternative to Cloud Logging; runtime bootstrap diagnostics remain available on the serial console."
  type        = bool
  default     = false
}

variable "job_environment" {
  description = "Non-secret job image settings, passed to the common runtime host. Never include credentials; FIREWORKS_*, CUSTOMER_HOSTED_* and WORKLOAD are reserved."
  type        = map(string)
  default     = {}
  validation {
    condition     = !contains(keys(var.job_environment), "FIRESIDE_GCS_VIDEO_PREFIX") && !contains(keys(var.job_environment), "FIRESIDE_S3_VIDEO_PREFIX")
    error_message = "Set gcs_video_prefix to authorize video signing on this VM."
  }
}

variable "tokenizer_download_models" {
  description = "Tokenizer files an administrator enabled for training models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"gs://<bucket>/<prefix>\"}. Every other such model is refused at submit. The module grants the VM's service account read on each bucket named here; an administrator uploads the files by hand (worker/managed_training/README.md). Needs the training job image that bakes the rest."
  type        = map(string)
  default     = {}
}

variable "enable_apis" {
  description = "Enable the APIs this module needs. Turn off if you manage project services elsewhere."
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "Deletion protection on the VM. Its state is on the work disk and in the bucket, so it is off by default to let a changed image or setting replace it."
  type        = bool
  default     = false
}

variable "labels" {
  type    = map(string)
  default = {}
}

variable "service_account_email" {
  description = "An existing service account in project_id for the VM, instead of creating one. Fireworks' binding names a service account, so one kept across installs keeps its binding. You grant it nothing: the module grants what the VM needs."
  type        = string
  default     = null

  validation {
    condition     = var.service_account_email == null || can(regex("^[a-z][-a-z0-9]{4,28}[a-z0-9]@[-a-z0-9.]+\\.iam\\.gserviceaccount\\.com$", var.service_account_email))
    error_message = "service_account_email is a user-managed service account: <name>@<project>.iam.gserviceaccount.com."
  }
}

variable "fireside_registry" {
  description = "The Fireside release registry (us-docker.pkg.dev/fw-fireside-images/fireside for a release). Images under it are pulled with a Fireworks OIDC token for fireworks_account_id instead of the VM's service account, so no IAM grant on our registry is needed; the account needs Fireside enabled at Fireworks. Null: every image is pulled as the VM's service account (image_repositories)."
  type        = string
  default     = null
}

variable "wif_audience" {
  description = "Audience of the VM's ID token: the one in its binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"
}

variable "fireworks_service_account" {
  description = "The Fireworks service account of the binding the instance's token matches, sent with each exchange: a user ID, or accounts/<account>/users/<id>. Fireworks refuses the exchange if it names another one. A binding created with firectl (binding_commands) is found only by the accounts/<account>/users/<id> form. Null: none is sent, which only a binding Fireworks configured accepts."
  type        = string
  default     = null

  validation {
    condition     = var.fireworks_service_account == null || can(regex("^(accounts/[a-z0-9][a-z0-9-]*/users/)?[A-Za-z0-9][A-Za-z0-9._-]*$", var.fireworks_service_account))
    error_message = "fireworks_service_account is a user ID or accounts/<account>/users/<id>."
  }
}

variable "api_port" {
  description = "Serve the runtime's Fireworks Gateway API (gRPC and REST) on this port of the VM's internal address. Null: no API; submit jobs through the artifact bucket. Needs api_hostname. The API always serves TLS: a certificate the runtime makes on first start for the API's host name and keeps on the work disk, or yours from api_tls_secret. Clients pin its fingerprint or use it as their CA; `fireside-runtime pair` in the container prints both."
  type        = number
  default     = null
}

variable "api_auth" {
  description = "Which callers the API accepts. key: the Fireworks API key the runtime itself holds. fireworks: people signed in with `firectl signin` that Fireworks says belong to fireworks_account_id, checked through the gate; see api_auth_role. Needs api_port."
  type        = string
  default     = "key"

  validation {
    condition     = contains(["key", "fireworks"], var.api_auth) && (var.api_auth == "key" || var.api_port != null)
    error_message = "api_auth is key or fireworks; fireworks needs api_port."
  }
}

variable "api_auth_role" {
  description = "With api_auth = fireworks: member (default) accepts any member of the account; admin accepts only its admins."
  type        = string
  default     = "member"

  validation {
    condition     = contains(["admin", "member"], var.api_auth_role)
    error_message = "api_auth_role is admin or member."
  }
}

variable "api_tls_secret" {
  description = "Serve your own certificate rather than one the runtime makes: a Secret Manager secret, as projects/<project>/secrets/<id>, whose latest version is the certificate for api_hostname (PEM, leaf first, then its chain) followed by its unencrypted private key, e.g. `cat cert.pem chain.pem key.pem | gcloud secrets versions add <id> --data-file=-`. The module grants the runtime's service account read on it; the VM reads it before each start. Clients that trust your CA need no pairing. Needs api_port."
  type        = string
  default     = null

  validation {
    condition     = var.api_tls_secret == null || (var.api_port != null && can(regex("^projects/[a-z0-9-]+/secrets/[A-Za-z0-9_-]+$", coalesce(var.api_tls_secret, "-"))))
    error_message = "api_tls_secret is projects/<project>/secrets/<id>, and needs api_port."
  }
}

variable "api_hostname_provider" {
  description = "Who names the API. customer: you pass api_hostname. fireworks: for a runtime Fireworks hosts in its own project; the name is <name>.<api_dns_zone's domain>, in Fireworks' private zone."
  type        = string
  default     = "customer"

  validation {
    condition     = contains(["customer", "fireworks"], var.api_hostname_provider)
    error_message = "api_hostname_provider is customer or fireworks."
  }
}

variable "api_hostname" {
  description = "With api_hostname_provider = customer: your host name for the API, for example fireside.ml.acme.internal. Clients use it, and a TLS certificate for the API will be issued for it. Required with api_port. Its A record points at the VM's reserved internal address: this module writes it into api_dns_zone, or you add it to your own DNS."
  type        = string
  default     = null

  validation {
    condition     = var.api_hostname_provider == "fireworks" ? var.api_hostname == null : (var.api_hostname == null) == (var.api_port == null)
    error_message = "With api_hostname_provider = customer, api_hostname and api_port go together: the API is served only under a host name of yours. With fireworks, leave api_hostname unset: the name comes from api_dns_zone."
  }

  validation {
    condition     = var.api_hostname == null || (length(coalesce(var.api_hostname, "x")) <= 253 && can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", coalesce(var.api_hostname, "x"))))
    error_message = "api_hostname is a fully qualified lowercase DNS name with no trailing dot, for example fireside.ml.acme.internal."
  }
}

variable "api_dns_zone" {
  description = "Name of an existing private Cloud DNS managed zone, visible to the callers' networks, that holds the API's A record. customer: optional, and it must contain api_hostname; null: add the record yourself. fireworks: required with api_port."
  type        = string
  default     = null

  validation {
    condition     = var.api_hostname_provider == "fireworks" ? (var.api_dns_zone == null) == (var.api_port == null) : var.api_dns_zone == null || var.api_hostname != null
    error_message = "With api_hostname_provider = customer, api_dns_zone needs api_hostname. With fireworks, api_dns_zone and api_port go together."
  }
}

variable "api_dns_zone_project" {
  description = "Project holding api_dns_zone, for example a Shared VPC host project. Null: project_id."
  type        = string
  default     = null
}

variable "api_source_ranges" {
  description = "Internal ranges allowed to reach api_port, for example your VPN's or a peered VPC's. The API serves TLS, but its credentials are your Fireworks API key and people's sign-in tokens: list only networks that need it. Empty: no rule here; add your own."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for r in var.api_source_ranges : can(cidrhost(r, 0)) && !strcontains(r, ":") && r != "0.0.0.0/0"])
    error_message = "api_source_ranges are IPv4 CIDR ranges, and not 0.0.0.0/0."
  }
}

variable "workload" {
  description = "both (default): training and batch jobs in one runtime, each from its own job image; or training, or batch. Fixed at installation: a plan that changes it fails (the instance's precondition, against terraform_data.workload_fixed_at_install), and so does the runtime. With both, use a VM image that carries a training image, or set job_image (training) and batch_job_image."
  type        = string
  default     = "both"
  validation {
    condition     = contains(["training", "batch", "both"], var.workload)
    error_message = "workload must be training, batch or both."
  }
}

variable "batch_job_image" {
  description = "With workload = \"both\" and job_image (then the training image): the batch job image, pinned by digest, in a registry the host can pull from. Null with vm_image: the one it carries."
  type        = string
  default     = null

  validation {
    condition     = var.batch_job_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.batch_job_image, "x")))
    error_message = "batch_job_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running job."
  }
}

variable "batch_max_concurrency" {
  description = "With workload = \"batch\" or \"both\": the most inference requests one batch job keeps in flight (BATCH_MAX_CONCURRENCY), 1 to 10,000. Null: the runtime default, 10,000 (the ceiling)."
  type        = number
  default     = null
}

variable "batch_deployments" {
  description = "With workload = \"batch\" or \"both\" and api_port: the preemptible deployment each model's batch jobs run on, {\"accounts/<a>/models/<m>\" = \"accounts/<a>/deployments/<d>\"}."
  type        = map(string)
  default     = {}
}

variable "allow_unsigned_images" {
  description = "Start images that no signed Fireside release lists (release-signing/verify-release.sh). For development and release e2e runs of candidate images only."
  type        = bool
  default     = false
}

variable "release_manifest" {
  description = "The release's signed fireside-release.json and its bundle (.sigstore.json), as text, when vm_image is not a Fireside VM image (which carries them): the host verifies the images it pulls against this. Null: the VM image's copy."
  type = object({
    manifest = string
    bundle   = string
  })
  default = null
}

variable "cosign_mirror" {
  description = "Repository holding the release verifier's image under signing.env's digest, for example <release registry>/cosign, for a VM whose image doesn't carry the verifier. Null: the verifier's own registry."
  type        = string
  default     = null
}
