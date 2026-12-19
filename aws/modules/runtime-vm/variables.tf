variable "name" {
  description = "Prefix for every resource this module creates, and the host's name (infra/common/runtime_host)."
  type        = string
  default     = "fireside"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$", var.name))
    error_message = "name is 1-24 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "region" {
  description = "The AWS region everything is in (the provider's region)."
  type        = string
}

variable "availability_zone" {
  description = "The availability zone of the instance and its work volume: the subnet's zone."
  type        = string

  validation {
    condition     = startswith(var.availability_zone, var.region)
    error_message = "availability_zone must be in region."
  }
}

variable "subnet_id" {
  description = "The instance's private subnet, for example infra/aws/network's subnet_id. It must reach the AWS APIs and api.fireworks.ai over HTTPS."
  type        = string
}

variable "security_group_ids" {
  description = "The instance's security groups, for example infra/aws/network's security_group_id."
  type        = list(string)
}

variable "vm_image" {
  description = "A Fireside AMI (infra/common/vm_image), from the release manifest's vm_images.aws.<region>: Amazon Linux 2023 with Secure Boot, NitroTPM, Docker and the release's images. The instance boots it as is and pulls nothing; runtime_image and job_image default to the images it carries. Null: runtime_image and job_image are required, and the instance boots ami_id or stock Amazon Linux."
  type        = string
  default     = null
}

variable "runtime_image" {
  description = "The Fireside runtime image (runtime/Dockerfile), pinned by digest, in a registry the instance can pull from. Null with vm_image: the one it carries."
  type        = string
  default     = null

  validation {
    condition     = var.runtime_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.runtime_image, "x")))
    error_message = "runtime_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running host."
  }
}

variable "job_image" {
  description = "The customer-hosted job service image, pinned by digest, in a registry the instance can pull from. For training with the API on, use the baked training image from the same fireside commit as runtime_image (worker/managed_training/README.md): with any other image the API refuses training creates. Null with vm_image: the one it carries."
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

variable "ecr_repository_arns" {
  description = "ECR repositories holding runtime_image and job_image; the instance's role can pull from each. Empty if the images are elsewhere, you grant that yourself, or with only vm_image, whose images need no registry."
  type        = list(string)
  default     = []
}

variable "fireside_registry" {
  description = "The Fireside release ECR, 516583934623.dkr.ecr.us-east-1.amazonaws.com/fireside for a release (fireside-release.json, ecr_images). Images under it are pulled with a Fireworks OIDC token for fireworks_account_id: before each start the host mints one with its Fireworks key, assumes fireside_registry_role_arn with it for an hour (sts:AssumeRoleWithWebIdentity, no session tags), logs Docker in to ECR as that role and logs out again after the pulls. With release_manifest (the release's signed manifest), the host verifies the images it pulls against it; without one they start only with allow_unsigned_images. No grant on our registry and no ecr_repository_arns entry is needed; the account needs Fireside enabled at Fireworks. Null: every image is pulled as the instance's role (ecr_repository_arns)."
  type        = string
  default     = null

  validation {
    condition     = var.fireside_registry == null || can(regex("^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com(/[a-z0-9._-]+)+$", coalesce(var.fireside_registry, "-")))
    error_message = "fireside_registry is an ECR registry and path, <account>.dkr.ecr.<region>.amazonaws.com/<path> (for a release 516583934623.dkr.ecr.us-east-1.amazonaws.com/fireside), with no scheme, tag or trailing slash."
  }

  # qualify.sh pulls its driver after the start, once Docker has logged out
  # of the release ECR, and registry-login.sh refuses any image on that host
  # outside fireside_registry.
  validation {
    condition     = var.fireside_registry == null || var.batch_qualification == null || split("/", try(var.batch_qualification.driver_image, "-"))[0] != split("/", coalesce(var.fireside_registry, "-"))[0]
    error_message = "batch_qualification.driver_image can't be on fireside_registry's host: the qualification pulls it after the start, when the release login is gone. Push it to a registry the instance's role can read."
  }
}

variable "fireside_registry_role_arn" {
  description = "With fireside_registry: the role the Fireworks token is exchanged for. Null: fireside-release-ecr-pull in the registry's account, the release account's pull role (terraform/aws/fireside-release, output ecr_pull_role_arn)."
  type        = string
  default     = null

  validation {
    condition     = var.fireside_registry_role_arn == null || (var.fireside_registry != null && can(regex("^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", coalesce(var.fireside_registry_role_arn, "-"))))
    error_message = "fireside_registry_role_arn is an IAM role ARN (arn:aws:iam::<account>:role/<name>) and needs fireside_registry."
  }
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

variable "extra_ca_pem" {
  description = "Extra CA bundle (PEM) for a TLS-inspecting proxy, or null."
  type        = string
  default     = null
}

variable "artifact_bucket_name" {
  description = "Name of the bucket created for job records and outputs. Null: <name>-<account id>-<region>."
  type        = string
  default     = null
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
  description = "Existing same-region S3 bucket for jobs, outputs, checkpoints and logs. The customer manages its bucket settings."
  type        = string
  default     = null

  validation {
    condition = var.existing_artifact_bucket == null ? true : (
      can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.existing_artifact_bucket)) &&
      !strcontains(var.existing_artifact_bucket, "..") && var.artifact_bucket_name == null
    )
    error_message = "Supply a single existing S3 bucket name and omit artifact_bucket_name, which names a new managed bucket."
  }
}

variable "artifact_prefix" {
  description = "Prefix in the bucket that holds the jobs."
  type        = string
  default     = "jobs"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", var.artifact_prefix)) && !contains(split("/", var.artifact_prefix), "..") && !contains(split("/", var.artifact_prefix), ".")
    error_message = "artifact_prefix is a relative path with no leading or trailing slashes or dot segments."
  }
}

variable "s3_video_prefix" {
  description = "Optional same-region s3://bucket/directory/ for batch video GET signing. Every batch submitter can send videos under this prefix to inference."
  type        = string
  default     = null
  validation {
    condition = var.s3_video_prefix == null ? true : (
      var.workload != "training" &&
      can(regex("^s3://[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/([a-zA-Z0-9._-]+/)+$", var.s3_video_prefix)) &&
      !contains(split("/", var.s3_video_prefix), ".") && !contains(split("/", var.s3_video_prefix), "..") &&
      contains(var.dataset_buckets, try(split("/", var.s3_video_prefix)[2], ""))
    )
    error_message = "Use a literal s3://bucket/directory/ in an existing dataset_buckets entry with batch enabled, without wildcards or dot segments."
  }
}

variable "dataset_buckets" {
  description = "Buckets holding your training data; the instance's role can read them."
  type        = set(string)
  default     = []
}

variable "job_submitter_role_names" {
  description = "IAM roles that may submit and cancel jobs (read and write under the artifact prefix). Grant as deliberately as \"start a training run\"."
  type        = set(string)
  default     = []
}

variable "cloudwatch_logs" {
  description = "Ship the runtime's and every job's container output to a CloudWatch Logs group in your account. Off: it stays in the instance's journal, which nobody can read: the instance has no shell access."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "How long CloudWatch keeps the logs. 0: forever."
  type        = number
  default     = 30

  validation {
    condition     = contains([0, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts, such as 7, 30, 90 or 365 (0: forever)."
  }
}

variable "instance_type" {
  description = "Jobs only tokenize and drive trainers on Fireworks; no GPU here."
  type        = string
  default     = "m6i.xlarge"
}

variable "ami_id" {
  description = "AMI for the instance, used as is, when vm_image is null. Null: the latest Amazon Linux 2023 (x86_64), read when the plan runs, with Secure Boot and NitroTPM when secure_boot is on (boot_image.tf). An AMI set here gets them only if it was registered with them."
  type        = string
  default     = null
}

variable "secure_boot" {
  description = "Boot from an Amazon Linux 2023 AMI this module registers with UEFI Secure Boot and NitroTPM 2.0 on (boot_image.tf). Needs an instance_type that supports both. Applies only when ami_id is null. An existing instance moves to the new AMI only when it is replaced."
  type        = bool
  default     = true
}

variable "root_volume_size_gb" {
  description = "Root volume size. It holds the pulled images, the job image being several GB."
  type        = number
  default     = 50
}

variable "work_volume_size_gb" {
  description = "Work volume size: Temporal's database and each job's records."
  type        = number
  default     = 100
}

variable "kms_key_arn" {
  description = "KMS key for the bucket and the volumes. Null: AWS-managed keys."
  type        = string
  default     = null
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

variable "max_concurrent" {
  type    = number
  default = 2
}

variable "poll_seconds" {
  type    = number
  default = 30
}

variable "wif_audience" {
  description = "Audience of the instance's identity token: the one in its workload identity federation binding at Fireworks. The role may get tokens for this audience only."
  type        = string
  default     = "https://api.fireworks.ai"

  validation {
    condition     = can(regex("^[A-Za-z0-9._:/-]{1,256}$", var.wif_audience))
    error_message = "wif_audience must be 1-256 characters of letters, digits and ._:/-."
  }
}

variable "fireworks_service_account" {
  description = "Optional check: the Fireworks service account of the binding the instance's token matches. Fireworks refuses the exchange if it names another one; it never chooses between bindings. Null: no check."
  type        = string
  default     = null
}

variable "credential_ttl_minutes" {
  description = "How long each exchanged key lives. Fireworks caps it at the binding's max_key_ttl, which is 5 minutes for a binding created with firectl. Null: 5 minutes, or three renewals (credential_refresh_minutes) if that is longer, so a renewal interval set before this default keeps planning."
  type        = number
  default     = null

  validation {
    condition     = var.credential_ttl_minutes == null || (coalesce(var.credential_ttl_minutes, 5) >= 5 && coalesce(var.credential_ttl_minutes, 5) <= 1440 && floor(coalesce(var.credential_ttl_minutes, 5)) == coalesce(var.credential_ttl_minutes, 5))
    error_message = "credential_ttl_minutes must be a whole number between 5 (the shortest key Fireworks grants) and 1440."
  }
}

variable "credential_refresh_minutes" {
  description = "How often the instance exchanges its identity for a new key; at most a third of credential_ttl_minutes, so a failed renewal or two leaves the key in use valid."
  type        = number
  default     = 1

  validation {
    condition     = var.credential_refresh_minutes >= 1 && floor(var.credential_refresh_minutes) == var.credential_refresh_minutes && (var.credential_ttl_minutes == null || var.credential_refresh_minutes * 3 <= coalesce(var.credential_ttl_minutes, 0))
    error_message = "credential_refresh_minutes must be a whole number of at least 1 and at most a third of credential_ttl_minutes."
  }
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "api_port" {
  description = "Serve the runtime's Fireworks Gateway API (gRPC and REST) on this port of the instance's private address. Null: no API; submit jobs through the artifact bucket. Needs a host name: api_hostname, or api_hostname_provider = fireworks. The API always serves TLS: a certificate the runtime makes on first start for the API's host name and keeps on the work disk, or yours from api_tls_secret_arn. Clients pin its fingerprint or use it as their CA; `fireside-runtime pair` in the container prints both."
  type        = number
  default     = null
}

variable "own_network_interface" {
  description = "Create the instance's primary network interface as a resource of its own, with this module's tags, even with no API (api_port gives it one already). For a deployer whose RunInstances may only use an existing interface carrying its tag: EC2 creates an untagged one otherwise. A changed value replaces the instance."
  type        = bool
  default     = false
}

variable "api_tls_secret_arn" {
  description = "Serve your own certificate rather than one the runtime makes: the ARN of a Secrets Manager secret in this region whose plain-text value is the certificate for the API's host name (PEM, leaf first, then its chain) followed by its unencrypted private key, e.g. `cat cert.pem chain.pem key.pem` as --secret-string. The instance's role may read it; the instance reads it before each start. A secret encrypted with your own KMS key also needs kms:Decrypt for the role (output role_name) in that key's policy. Clients that trust your CA need no pairing. Needs api_port."
  type        = string
  default     = null

  validation {
    condition     = var.api_tls_secret_arn == null || (var.api_port != null && can(regex("^arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:[A-Za-z0-9/_+=.@-]+-[A-Za-z0-9]{6}$", coalesce(var.api_tls_secret_arn, "-"))))
    error_message = "api_tls_secret_arn is a Secrets Manager secret's full ARN, ending in its 6-character suffix, and needs api_port."
  }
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
  description = "With api_auth = fireworks: admin accepts only the account's admins; member accepts any member."
  type        = string
  default     = "admin"

  validation {
    condition     = contains(["admin", "member"], var.api_auth_role)
    error_message = "api_auth_role is admin or member."
  }
}

variable "api_hostname_provider" {
  description = "Who names the API. customer: you pass api_hostname. fireworks: for a runtime Fireworks hosts in its own account; the name is <name>.<api_dns_zone_id's domain>, in Fireworks' private zone."
  type        = string
  default     = "customer"

  validation {
    condition     = contains(["customer", "fireworks"], var.api_hostname_provider)
    error_message = "api_hostname_provider is customer or fireworks."
  }
}

variable "api_hostname" {
  description = "With api_hostname_provider = customer: your host name for the API, for example fireside.ml.acme.internal. Clients use it, and a TLS certificate for the API will be issued for it. Required with api_port. Its A record points at the instance's fixed private address: this module writes it into api_dns_zone_id, or you add it to your own DNS."
  type        = string
  default     = null

  validation {
    condition     = var.api_hostname_provider == "fireworks" ? var.api_hostname == null : (var.api_hostname == null) == (var.api_port == null)
    error_message = "With api_hostname_provider = customer, api_hostname and api_port go together: the API is served only under a host name of yours. With fireworks, leave api_hostname unset: the name comes from api_dns_zone_id."
  }

  validation {
    condition     = var.api_hostname == null || (length(coalesce(var.api_hostname, "x")) <= 253 && can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", coalesce(var.api_hostname, "x"))))
    error_message = "api_hostname is a fully qualified lowercase DNS name with no trailing dot, for example fireside.ml.acme.internal."
  }
}

variable "api_dns_zone_id" {
  description = "ID of an existing Route 53 private hosted zone in this account, associated with the callers' VPCs, that holds the API's A record. customer: optional, and it must contain api_hostname; null: add the record yourself. fireworks: required with api_port."
  type        = string
  default     = null

  validation {
    condition     = var.api_hostname_provider == "fireworks" ? (var.api_dns_zone_id == null) == (var.api_port == null) : var.api_dns_zone_id == null || var.api_hostname != null
    error_message = "With api_hostname_provider = customer, api_dns_zone_id needs api_hostname. With fireworks, api_dns_zone_id and api_port go together."
  }
}

variable "api_allowed_cidrs" {
  description = "Private ranges allowed to reach api_port, for example your VPN's or a peered VPC's. The API serves TLS, but its credentials are your Fireworks API key and people's sign-in tokens: list only networks that need it. Empty: no rule here; add your own security group."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for r in var.api_allowed_cidrs : can(cidrhost(r, 0)) && !strcontains(r, ":") && r != "0.0.0.0/0"])
    error_message = "api_allowed_cidrs are IPv4 CIDR ranges, and not 0.0.0.0/0."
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

variable "tokenizer_download_models" {
  description = "Tokenizer files an administrator enabled for training models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"s3://<bucket>/<prefix>\"}. The runtime refuses every other such model at submit. Buckets must be in the runtime's region. The module grants the instance role read on each prefix named here, and no more of its bucket; an administrator uploads the files by hand (worker/managed_training/README.md)."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for uri in values(var.tokenizer_download_models) : can(regex("^s3://[^/?#]+/[^/?#*]+(/[^/?#*]+)*/?$", uri))])
    error_message = "On AWS, tokenizer_download_models values are s3://<bucket>/<prefix>, with a non-empty prefix and no '?', '#', '*' or empty segments."
  }
}

variable "release_manifest" {
  description = "The release's signed fireside-release.json and its cosign bundle (fireside-release.json.sigstore.json), as text, for a host that pulls the release's images (fireside_registry, runtime_image and job_image from the manifest's ecr_images) rather than booting its Fireside AMI. They and Sigstore's trust root go to the artifact bucket, pinned by SHA-256 in the user data (release.tf), and the host verifies the images it pulls against them before it starts them. Null: no manifest; pulled images then start only with allow_unsigned_images."
  type = object({
    manifest = string
    bundle   = string
  })
  default = null

  validation {
    condition     = var.release_manifest == null || try(length(jsondecode(var.release_manifest.manifest).images) > 0 && length(jsondecode(var.release_manifest.bundle)) > 0, false)
    error_message = "release_manifest.manifest must be a release's fireside-release.json (with images), and release_manifest.bundle its .sigstore.json bundle."
  }
}

variable "cosign_mirror" {
  description = "Repository holding the release verifier's image under the digest runtime_host's signing.env pins, for a host that verifies pulled images (release_manifest) and can't reach ghcr.io: for a release, <fireside_registry>/cosign, which the release copies there. Null: <fireside_registry>/cosign when fireside_registry and release_manifest are set, else signing.env's own."
  type        = string
  default     = null
}

variable "allow_unsigned_images" {
  description = "Start images that no signed Fireside release lists (release-signing/verify-release.sh). For development and qualification sandboxes that run candidate images only."
  type        = bool
  default     = false
}
