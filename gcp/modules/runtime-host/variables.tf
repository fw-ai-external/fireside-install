variable "name" {
  description = "The host's name: container, systemd units, /etc/<name>, /run/<name> and the work disk's mount."
  type        = string
  default     = "fireside"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$", var.name))
    error_message = "name is 1-24 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "runtime_image" {
  description = "The Fireside runtime image (runtime/Dockerfile): Temporal, PostgreSQL and the worker. Pinned by digest. Null, with job_image: the host boots a Fireside VM image (infra/common/vm_image) and runs the images it carries for workload."
  type        = string
  default     = null

  validation {
    condition     = var.runtime_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.runtime_image, "x")))
    error_message = "runtime_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running host."
  }
}

variable "job_image" {
  description = "The customer-hosted job service image each job runs in. Pinned by digest. Null together with runtime_image (see there)."
  type        = string
  default     = null

  validation {
    condition     = var.job_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.job_image, "x")))
    error_message = "job_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running job."
  }

  validation {
    condition     = (var.job_image == null) == (var.runtime_image == null)
    error_message = "Set runtime_image and job_image together, or neither to run the images a Fireside VM image carries."
  }
}

variable "batch_job_image" {
  description = "With workload = \"both\" and job_image: the batch job image, beside job_image (the training one). Pinned by digest. Null with a Fireside VM image, which carries both."
  type        = string
  default     = null

  validation {
    condition     = var.batch_job_image == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", coalesce(var.batch_job_image, "x")))
    error_message = "batch_job_image must be <registry-host>/<path>@sha256:<64 hex digits>: a tag can move under a running job."
  }

  validation {
    condition     = var.batch_job_image == null || (var.workload == "both" && var.job_image != null)
    error_message = "batch_job_image is for workload = \"both\" with job_image set."
  }

  validation {
    condition     = var.workload != "both" || (var.batch_job_image == null) == (var.job_image == null)
    error_message = "With workload = \"both\", set job_image (training) and batch_job_image together, or neither to run the images a Fireside VM image carries."
  }
}

variable "artifact_root" {
  description = "Where job records, datasets copies and outputs live: gs://..., s3://... or an absolute path on the host."
  type        = string

  validation {
    condition     = can(regex("^(gs|s3)://[a-z0-9][a-z0-9._-]*[a-z0-9](/.*)?$", var.artifact_root)) || startswith(var.artifact_root, "/")
    error_message = "artifact_root must be gs://<bucket>[/prefix], s3://<bucket>[/prefix] or an absolute path."
  }
}

variable "fireworks_account_id" {
  description = "Your Fireworks account id (FIREWORKS_ACCOUNT_ID), not accounts/<id>."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.fireworks_account_id))
    error_message = "fireworks_account_id is the account id (lowercase letters, digits, hyphens), not accounts/<id>."
  }
}

variable "fireworks_base_url" {
  description = "A proxy or broker in front of https://api.fireworks.ai (FIREWORKS_BASE_URL). Null calls the API directly."
  type        = string
  default     = null

  validation {
    condition     = var.fireworks_base_url == null || can(regex("^https://", coalesce(var.fireworks_base_url, "-")))
    error_message = "fireworks_base_url must be an https:// URL."
  }
}

variable "egress_proxy" {
  description = "An explicit egress proxy, as http://<host>:<port>, that the runtime's Fireworks gate reaches Fireworks through (FIREWORKS_GATE_EGRESS_PROXY). Jobs are not given it. On GCP, infra/gcp/network's egress_proxy output: a Secure Web Proxy enforcing the Fireworks API allowlist; pass its tls_inspection_ca_pem as extra_ca_pem. Null: the gate connects directly."
  type        = string
  default     = null

  validation {
    condition     = var.egress_proxy == null || can(regex("^http://[a-z0-9.-]+:[0-9]{1,5}/?$", coalesce(var.egress_proxy, "-")))
    error_message = "egress_proxy must be http://<host>:<port>, such as http://10.10.0.253:443."
  }
}

variable "gate_subnet" {
  description = "With egress_proxy: the IPv4 subnet of the Docker network jobs run on (FIREWORKS_GATE_SUBNET). The gate takes its second-to-last address, and the host's firewall (DOCKER-USER) lets only that address reach the egress proxy, so jobs cannot use the proxy themselves. It must not overlap the VPC or another Docker network on the host."
  type        = string
  default     = "172.31.254.0/24"

  validation {
    condition     = can(cidrhost(var.gate_subnet, 0)) && can(regex("^[0-9.]+/([0-9]|1[0-9]|2[0-8])$", var.gate_subnet)) && cidrsubnet(var.gate_subnet, 0, 0) == var.gate_subnet
    error_message = "gate_subnet must be an IPv4 network address of /28 or larger, such as 172.31.254.0/24."
  }
}

variable "extra_ca_pem" {
  description = "Extra CA bundle (PEM) for a TLS-inspecting proxy, or null."
  type        = string
  default     = null

  validation {
    condition     = var.extra_ca_pem == null || can(regex("-----BEGIN CERTIFICATE-----", coalesce(var.extra_ca_pem, "-")))
    error_message = "extra_ca_pem must be PEM certificates."
  }
}

variable "work_device" {
  description = "Device path of the work disk, stable across reboots (for example /dev/disk/by-id/google-<name>). It holds Temporal's database and each job's records. Empty: no disk to mount, the work mount is a plain directory."
  type        = string
  default     = ""
}

variable "identity_token_script" {
  description = "Contents of identity-token.sh, cloud-specific: print an OIDC token for the host's cloud identity, with audience $WIF_AUDIENCE, to stdout. fetch-api-key.sh exchanges it for a short-lived Fireworks API key; nothing long-lived is stored."
  type        = string
}

variable "api_tls_secret" {
  description = "With api_tls: your secret holding the API's certificate (PEM, leaf first, then its chain) and its private key, as the cloud names it (API_TLS_SECRET in host.env). Before each start, fetch_api_tls_script reads it and install-api-tls.sh copies it to tmpfs, and the API serves it (API_TLS_CERT_FILE, API_TLS_KEY_FILE) instead of making a certificate of its own. Null: the runtime makes its own (API_TLS=self)."
  type        = string
  default     = null

  validation {
    condition     = var.api_tls_secret == null || (var.api_tls && can(regex("^[A-Za-z0-9/:._+=@-]+$", coalesce(var.api_tls_secret, "-"))))
    error_message = "api_tls_secret needs api_tls, and is a secret's name or ARN."
  }
}

variable "fetch_api_tls_script" {
  description = "With api_tls_secret: contents of fetch-api-tls.sh, cloud-specific. It prints the latest version of $API_TLS_SECRET to stdout."
  type        = string
  default     = null

  validation {
    condition     = (var.fetch_api_tls_script == null) == (var.api_tls_secret == null)
    error_message = "Set fetch_api_tls_script and api_tls_secret together."
  }
}

variable "wif_audience" {
  description = "Audience of the host's identity token: the one in this host's workload identity federation binding at Fireworks."
  type        = string
  default     = "https://api.fireworks.ai"

  validation {
    condition     = can(regex("^[A-Za-z0-9._:/-]{1,256}$", var.wif_audience))
    error_message = "wif_audience must be 1-256 characters of letters, digits and ._:/-."
  }
}

variable "fireworks_service_account" {
  description = "The Fireworks service account of the binding, in full (accounts/<account>/users/<id>). The host names it with each key exchange: Fireworks finds a binding created with firectl only that way, and refuses one that names another service account (it never chooses between bindings). Null: none, only for a binding Fireworks configured."
  type        = string
  default     = null
}

variable "fireworks_token_url" {
  description = "The Fireworks token exchange endpoint (RFC 8693)."
  type        = string
  default     = "https://api.fireworks.ai/inference/v1/oauth/token"

  validation {
    condition     = startswith(var.fireworks_token_url, "https://")
    error_message = "fireworks_token_url must be https://."
  }
}

variable "fireside_registry" {
  description = "The Fireside release registry, as <host>/<project>/<repository> (for example us-docker.pkg.dev/fw-fireside-images/fireside). Images under it are pulled with a Fireworks OIDC token: before each start the host's Fireworks key asks Fireworks for one for fireworks_account_id (the account needs the allow-fireside entitlement), Google STS exchanges it for about an hour of read on the release repository, and Docker logs in with it (scripts/fireside-registry-login.sh). An ECR registry (<account>.dkr.ecr.<region>.amazonaws.com/<path>) needs fireside_registry_role_arn: AWS STS exchanges the token for an hour of that role instead (scripts/fireside-ecr-login.sh), and Docker logs out once prepare.sh has pulled. Runs before pre_start_scripts. Null: no such login."
  type        = string
  default     = null

  validation {
    condition     = var.fireside_registry == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$", coalesce(var.fireside_registry, "-")))
    error_message = "fireside_registry is <host>/<path>, such as us-docker.pkg.dev/fw-fireside-images/fireside, with no scheme, tag or trailing slash."
  }
}

variable "fireside_registry_role_arn" {
  description = "With an ECR fireside_registry: the release account's pull role (arn:aws:iam::<account>:role/fireside-release-ecr-pull) that the Fireworks token is exchanged for with sts:AssumeRoleWithWebIdentity, for an hour and with no session tags. Null with any other registry."
  type        = string
  default     = null

  validation {
    condition = (var.fireside_registry_role_arn != null) == can(regex("^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com/", coalesce(var.fireside_registry, "-"))) && (
    var.fireside_registry_role_arn == null || can(regex("^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", coalesce(var.fireside_registry_role_arn, "-"))))
    error_message = "fireside_registry_role_arn is an IAM role ARN, set exactly when fireside_registry is an ECR registry (<account>.dkr.ecr.<region>.amazonaws.com/<path>)."
  }
}

variable "pre_start_scripts" {
  description = "Scripts to run before prepare.sh on every start, by file name, in name order (for example a registry login)."
  type        = map(string)
  default     = {}
}

variable "allow_unsigned_images" {
  description = "Start images that no signed Fireside release lists (ALLOW_UNSIGNED_IMAGES=1 in host.env; release-signing/verify-release.sh). For development, release e2e and qualification sandboxes that run candidate images; never for a customer's runtime."
  type        = bool
  default     = false
}

variable "trust_root_in_image" {
  description = "Leave release-signing/trusted_root.json out of the rendered files: the host's VM image carries it at /var/lib/fireside/release-signing/ (vm_image/scripts/preload.sh). For user data with a size limit: EC2's 16 KB (infra/aws/runtime_vm and the CloudFormation template)."
  type        = bool
  default     = false
}

variable "release_manifest" {
  description = "The release's signed fireside-release.json and its cosign bundle (fireside-release.json.sigstore.json), as text, for a host whose VM image doesn't carry them: one booted from a public OS image that pulls the release images at boot. Written under /etc/<name>/release/, and prepare.sh verifies the images against it (RELEASE_MANIFEST in host.env). Null: the VM image's copy under /var/lib/fireside/release/."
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
  description = "Repository holding the release verifier's image under the digest signing.env pins (COSIGN_IMAGE), for example <release registry>/cosign. The rendered signing.env names <cosign_mirror>@<that digest>, so a host whose VM image doesn't carry the verifier pulls it with its release registry login rather than from ghcr.io. Null: COSIGN_IMAGE as is."
  type        = string
  default     = null

  validation {
    condition     = var.cosign_mirror == null || can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@[:space:]:]+$", var.cosign_mirror))
    error_message = "cosign_mirror is a repository, <registry-host>/<path>, with no tag or digest."
  }
}

variable "host_env" {
  description = "Extra variables for host.env, read by the scripts (for example a cloud's region)."
  type        = map(string)
  default     = {}
}

variable "packages" {
  description = "Packages cloud-init installs first (for example docker on an image without it)."
  type        = list(string)
  default     = []
}

variable "docker_daemon_config" {
  description = "Docker's daemon.json, written to /etc/docker/daemon.json before Docker starts (for example a log driver that ships every container's output). Null: Docker's defaults."
  type        = any
  default     = null
}

variable "runcmd_before_start" {
  description = "Commands cloud-init runs before starting the host (for example enabling docker)."
  type        = list(string)
  default     = []
}

variable "workload" {
  description = "What the runtime runs: training, batch, or both. Each workload runs from its own pinned job image; with both, training and batch jobs share the artifact root and each workload gets max_concurrent job slots. It is fixed at installation: the runtime records it on the work disk and refuses to start with another, and the cloud modules refuse a plan that changes it. The cloud modules and quickstarts default to both; this module keeps training as its default for callers that name no workload."
  type        = string
  default     = "training"

  validation {
    condition     = contains(["training", "batch", "both"], var.workload)
    error_message = "workload must be training, batch or both."
  }
}

variable "job_environment" {
  description = "Non-secret cloud SDK settings for job containers. Runtime identity, artifact root and key settings are reserved. Never supply credential values."
  type        = map(string)
  default     = {}
  validation {
    condition = alltrue([for k, v in var.job_environment :
      can(regex("^[A-Z_][A-Z0-9_]*$", k)) && !strcontains(v, "\n") && !strcontains(v, "\r") &&
      !startswith(k, "FIREWORKS_") && !startswith(k, "CUSTOMER_HOSTED_") && k != "WORKLOAD"
    ])
    error_message = "job_environment requires uppercase names and single-line values; FIREWORKS_*, CUSTOMER_HOSTED_* and WORKLOAD are reserved."
  }

}

variable "max_concurrent" {
  description = "Jobs running at once."
  type        = number
  default     = 2

  validation {
    condition     = var.max_concurrent >= 1 && floor(var.max_concurrent) == var.max_concurrent
    error_message = "max_concurrent must be a positive whole number."
  }
}

variable "poll_seconds" {
  description = "How often the worker checks a job's container and the watcher lists jobs."
  type        = number
  default     = 30

  validation {
    condition     = var.poll_seconds >= 1 && floor(var.poll_seconds) == var.poll_seconds
    error_message = "poll_seconds must be a positive whole number."
  }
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
  description = "How often the host exchanges its identity for a new key. At most a third of credential_ttl_minutes, so a failed renewal or two leaves the key in use valid. The default fits the 5-minute keys of a binding created with firectl (Fireworks caps each key at the binding's max_key_ttl)."
  type        = number
  default     = 1

  validation {
    condition     = var.credential_refresh_minutes >= 1 && floor(var.credential_refresh_minutes) == var.credential_refresh_minutes && (var.credential_ttl_minutes == null || var.credential_refresh_minutes * 3 <= coalesce(var.credential_ttl_minutes, 0))
    error_message = "credential_refresh_minutes must be a whole number of at least 1 and at most a third of credential_ttl_minutes."
  }
}

variable "api_local_only" {
  description = "Enable the Gateway only on loopback inside the runtime container for a co-located qualification driver. Publishes no host port."
  type        = bool
  default     = false
  validation {
    condition     = !var.api_local_only || var.api_port == null
    error_message = "api_local_only cannot be combined with a published api_port."
  }
}

variable "api_port" {
  description = "Host port for the runtime's Fireworks Gateway API (runtime/api: gRPC for firectl, REST for the SDK, on one port), published on every host address. Null: no API. Who may connect is the cloud module's firewall's job: the API speaks plain text and takes your Fireworks API key as its credential."
  type        = number
  default     = null

  validation {
    condition     = coalesce(var.api_port, 8080) >= 1 && coalesce(var.api_port, 8080) <= 65535 && floor(coalesce(var.api_port, 8080)) == coalesce(var.api_port, 8080)
    error_message = "api_port must be a port number, 1-65535."
  }
}

variable "api_tls" {
  description = "Serve the Gateway API over TLS with your certificate (api_tls_secret) or one the runtime makes on first start and keeps on the work disk (API_TLS=self). Clients trust your CA, or pin its fingerprint or use it as their CA: `fireside-runtime pair` in the container prints both. False: plain text."
  type        = bool
  default     = false
}

variable "api_auth" {
  description = "Which callers' keys the API accepts. key: the runtime's own Fireworks key only (API_AUTH unset). fireworks: the runtime's own key or a `firectl signin` token for the account, never another API key (API_AUTH=fireworks); the runtime checks each token with Fireworks through the gate. Needs the API on (api_port or api_local_only)."
  type        = string
  default     = "key"

  validation {
    condition     = contains(["key", "fireworks"], var.api_auth) && (var.api_auth == "key" || var.api_port != null || var.api_local_only)
    error_message = "api_auth is key or fireworks; fireworks needs the API on (api_port or api_local_only)."
  }

  # The runtime refuses API_AUTH=fireworks behind a FIREWORKS_BASE_URL other
  # than the Fireworks API itself (it would trust whatever a broker says
  # about a caller's key), and this module cannot state that a broker
  # forwards the caller's Authorization unchanged. Refuse here, at plan
  # time, rather than replace the VM with a runtime that never starts.
  # The hosts are the runtime's (runtime/fireworksgate/allowlist.json).
  validation {
    condition = var.api_auth != "fireworks" || var.fireworks_base_url == null || contains(
      jsondecode(file("${path.module}/../network/allowlist.json")).hosts,
      lower(try(regex("^https://([A-Za-z0-9.-]+)/?$", var.fireworks_base_url)[0], "-")),
    )
    error_message = "api_auth = fireworks needs fireworks_base_url unset or the Fireworks API itself (https://api.fireworks.ai): the runtime will not trust a proxy or broker to check callers' keys."
  }
}

variable "api_auth_role" {
  description = "With api_auth = fireworks: member (default) accepts any member of the account; admin accepts only callers whose own user in the account has role admin (API_AUTH_ROLE)."
  type        = string
  default     = "member"

  validation {
    condition     = contains(["admin", "member"], var.api_auth_role)
    error_message = "api_auth_role is admin or member."
  }
}

variable "api_tls_names" {
  description = "With api_tls: the host names and addresses clients reach the API by, written into the runtime's certificate (API_TLS_NAMES). Only read when the certificate is first made."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for n in var.api_tls_names : can(regex("^[A-Za-z0-9.:-]+$", n)) && !can(regex("^https?:", n))])
    error_message = "api_tls_names are host names or IP addresses, without a scheme or port."
  }
}

variable "dataset_locations" {
  description = "With the API on: where, besides the artifact root, a dataset's external_url may name files (DATASET_LOCATIONS), as gs://<bucket>[/<prefix>] or s3://<bucket>[/<prefix>]. Jobs read the files there with the host's credentials, so list only buckets the host may read: the cloud modules pass their dataset_buckets. (A laptop's local folders are infra/local/run.sh's DATASET_DIRS.)"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for l in var.dataset_locations : can(regex("^(gs|s3)://[a-z0-9][a-z0-9._-]{1,221}[a-z0-9](/[^,?#\\s]*)?$", l))])
    error_message = "dataset_locations are gs://<bucket>[/<prefix>] or s3://<bucket>[/<prefix>], without commas, queries or spaces."
  }
}

variable "batch_deployments" {
  description = "For workload = \"batch\" or \"both\" with the API on: the preemptible deployment each model's batch jobs run on, as {\"accounts/<a>/models/<m>\" = \"accounts/<a>/deployments/<d>\"}. A batch job for any other model is refused."
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([for model, deployment in var.batch_deployments :
      can(regex("^accounts/[^/\\s]+/models/[^/\\s#]+$", model)) && can(regex("^accounts/[a-z0-9-]+/deployments/[a-z0-9-]+$", deployment))
    ])
    error_message = "batch_deployments maps model names (accounts/<a>/models/<m>) to deployment names (accounts/<a>/deployments/<d>)."
  }

  validation {
    condition     = length(var.batch_deployments) == 0 || contains(["batch", "both"], var.workload)
    error_message = "batch_deployments is for a runtime with workload = \"batch\" or \"both\"."
  }

  # The runtime refuses every batch job on a deployment outside its account.
  validation {
    condition     = alltrue([for deployment in values(var.batch_deployments) : startswith(deployment, "accounts/${var.fireworks_account_id}/deployments/")])
    error_message = "Each batch deployment must be in fireworks_account_id's account: accounts/<fireworks_account_id>/deployments/<d>."
  }
}

variable "batch_max_concurrency" {
  description = "For workload = \"batch\" or \"both\": the most inference requests one batch job keeps in flight (BATCH_MAX_CONCURRENCY), 1 to 10,000. Each job finds its best level below this; two jobs on one deployment can each reach it, so the deployment sees at most max_concurrent times this. Null: the runtime default, 10,000 (the ceiling)."
  type        = number
  default     = null

  validation {
    condition     = var.batch_max_concurrency == null || try(var.batch_max_concurrency >= 1 && var.batch_max_concurrency <= 10000 && floor(var.batch_max_concurrency) == var.batch_max_concurrency, false)
    error_message = "batch_max_concurrency must be a whole number from 1 to 10000."
  }

  validation {
    condition     = var.batch_max_concurrency == null || contains(["batch", "both"], var.workload)
    error_message = "batch_max_concurrency is for a runtime with workload = \"batch\" or \"both\"."
  }
}

variable "tokenizer_download_models" {
  description = "For workload = \"training\" or \"both\": tokenizer files an administrator enabled for models whose tokenizer the job image does not bake, as {\"accounts/fireworks/models/<m>\" = \"gs://<bucket>/<prefix>\"} (s3://<bucket>/<prefix> on AWS). The runtime refuses every other such model at submit, and passes this URI to the job, which stages it and loads it with checkpoint code denied. An administrator uploads the files to the bucket by hand (worker/managed_training/README.md); a `fireside tokenizers enable` helper is planned. The host's identity needs read on each bucket named here."
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([for model, uri in var.tokenizer_download_models :
      can(regex("^accounts/fireworks/models/[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", model)) && can(regex("^(gs|s3)://[a-z0-9][a-z0-9._-]*/[^\\s]+$", uri))
    ])
    error_message = "tokenizer_download_models maps Fireworks model names (accounts/fireworks/models/<m>) to gs://<bucket>/<prefix> or s3://<bucket>/<prefix> URIs."
  }

  validation {
    condition     = length(var.tokenizer_download_models) == 0 || contains(["training", "both"], var.workload)
    error_message = "tokenizer_download_models is for a runtime with workload = \"training\" or \"both\"."
  }
}

variable "runtime_environment" {
  description = "Explicit AWS signing regions for the Go Runtime. Only AWS_REGION and AWS_DEFAULT_REGION are accepted; never pass credentials."
  type        = map(string)
  default     = {}
  validation {
    condition = alltrue([for k, v in var.runtime_environment :
      contains(["AWS_REGION", "AWS_DEFAULT_REGION"], k) && can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", v))
    ])
    error_message = "runtime_environment only accepts AWS_REGION/AWS_DEFAULT_REGION with single-line AWS region names."
  }
}
