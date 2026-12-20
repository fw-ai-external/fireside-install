# The runtime host contract: what every host gives the runtime container, on
# GCP, on AWS, or (through infra/local/run.sh) on a laptop.
#
# It renders the host's configuration under /etc/<name>/, a systemd unit that
# runs the runtime container, a timer that renews the host's short-lived
# Fireworks key, and the cloud-init document that writes them. It creates no
# resources and uses no provider. Keyless: the host exchanges its cloud
# identity for that key (scripts/fetch-api-key.sh), so no key is stored. A
# cloud module supplies only what differs by cloud: how the host gets an
# identity token (identity_token_script), anything to run before each start such as
# a registry login (pre_start_scripts), packages to install, Docker's daemon
# settings such as a log driver (docker_daemon_config), and the work disk's
# device path, and, with api_port, who may reach the API.

locals {
  config_dir = "/etc/${var.name}"
  # tmpfs: the API key never reaches a disk.
  state_dir  = "/run/${var.name}"
  key_dir    = "${local.state_dir}/key"
  work_mount = "/mnt/disks/${var.name}-work"
  # Both on the work disk, so they outlive the VM: Temporal's database, and
  # each job's own records (what proves a later run started the job).
  data_dir = "${local.work_mount}/temporal"
  work_dir = "${local.work_mount}/work"

  # With workload = "both", batch jobs run from their own image, as another
  # user than the training image's: a key copy and a work directory of their
  # own (scripts/both.sh).
  both           = var.workload == "both"
  batch_key_dir  = "${local.state_dir}/key-batch"
  batch_work_dir = "${local.work_mount}/work-batch"

  # The batch image provides a storage-only archiver. It runs independently
  # of the Runtime, so terminal jobs and an API outage do not stop log delivery.
  # The runtime's console reads them back from <artifact_root>/_logs.
  archive_logs  = contains(["batch", "both"], var.workload) && can(regex("^(s3|gs)://", var.artifact_root))
  log_state_dir = "${local.work_mount}/log-archive"

  # Where the runtime container serves the Gateway API (scripts/run.sh).
  api_container_port = 8080

  # The API's TLS: your certificate (api_tls_secret), copied before each
  # start to tmpfs so its key never reaches a disk, or the runtime's own.
  api_tls_on    = var.api_tls && (var.api_port != null || var.api_local_only)
  api_tls_yours = local.api_tls_on && var.api_tls_secret != null
  api_tls_own   = local.api_tls_on && var.api_tls_secret == null
  api_tls_dir   = "${local.state_dir}/api-tls"
  # With your certificate, run.sh also mounts its directory. Only then: any
  # change to run.sh changes the user data, which replaces every VM.
  run_sh_mount = "  -v \"$CONFIG_DIR:$CONFIG_DIR:ro\" \\\n"
  run_sh = local.api_tls_yours ? replace(file("${path.module}/scripts/run.sh"), local.run_sh_mount,
  "${local.run_sh_mount}  -v \"$API_TLS_DIR:$API_TLS_DIR:ro\" \\\n") : file("${path.module}/scripts/run.sh")

  # Without images, the host runs the ones its Fireside VM image carries
  # (infra/common/vm_image): the unit loads RUNTIME_IMAGE and JOB_IMAGE for
  # the workload from this file (and, for both, BATCH_JOB_IMAGE).
  vm_image_env = var.runtime_image == null ? "/var/lib/fireside/images-${var.workload}.env" : null

  # The signed release a host without a Fireside VM image verifies its
  # images against (prepare.sh, both.sh); the bundle sits beside it.
  release_manifest_path = "${local.config_dir}/release/fireside-release.json"

  # verify-release.sh runs signing.env's COSIGN_IMAGE. With cosign_mirror,
  # the rendered copy names the mirror under the same digest: the script is
  # unchanged, so AWS user data (16 KB cap) is too.
  signing_env  = file("${path.module}/release-signing/signing.env")
  cosign_image = regex("(?m)^COSIGN_IMAGE=([^\n]*@sha256:[a-f0-9]{64})$", local.signing_env)[0]
  signing_env_rendered = var.cosign_mirror == null ? local.signing_env : replace(local.signing_env,
  "COSIGN_IMAGE=${local.cosign_image}", "COSIGN_IMAGE=${var.cosign_mirror}@${split("@", local.cosign_image)[1]}")

  # The release registry login: Google STS (fireside-registry-login.sh), or
  # for an ECR registry AWS STS (fireside-ecr-login.sh). The ECR login is
  # removed once prepare.sh has pulled, so the role's ECR password does not
  # outlive the start.
  fireside_ecr = var.fireside_registry_role_arn != null
  fireside_registry_login = var.fireside_registry == null ? null : file(
    "${path.module}/scripts/${local.fireside_ecr ? "fireside-ecr-login.sh" : "fireside-registry-login.sh"}"
  )
  fireside_ecr_logout = local.fireside_ecr ? "ExecStartPre=-/usr/bin/docker logout ${split("/", var.fireside_registry)[0]}\n" : ""

  # Renews the key (key_timer output).
  key_timer = <<-EOT
    [Unit]
    Description=Renew the short-lived Fireworks API key every ${var.credential_refresh_minutes} minutes

    [Timer]
    OnActiveSec=${var.credential_refresh_minutes}min
    OnUnitActiveSec=${var.credential_refresh_minutes}min

    [Install]
    WantedBy=timers.target
  EOT

  # The key exchange's settings (scripts/fetch-api-key.sh), part of host_env.
  # Kept apart so a caller can check them at plan time (key_env output).
  key_env = {
    WIF_AUDIENCE           = var.wif_audience
    FIREWORKS_TOKEN_URL    = var.fireworks_token_url
    CREDENTIAL_TTL_SECONDS = tostring(coalesce(var.credential_ttl_minutes, max(5, var.credential_refresh_minutes * 3)) * 60)
    # The renewal interval, so the exchange can refuse a grant too short for it.
    # In minutes, as the timer and CloudFormation's CredentialRefreshMinutes have it.
    CREDENTIAL_REFRESH_MINUTES = tostring(var.credential_refresh_minutes)
  }

  # Read by the host's scripts and units.
  host_env = merge(
    {
      CONTAINER_NAME = var.name
      CONFIG_DIR     = local.config_dir
      STATE_DIR      = local.state_dir
      KEY_DIR        = local.key_dir
      WORK_DEVICE    = var.work_device
      WORK_MOUNT     = local.work_mount
      DATA_DIR       = local.data_dir
      WORK_DIR       = local.work_dir
    },
    local.key_env,
    var.fireworks_service_account != null ? { FIREWORKS_SERVICE_ACCOUNT = var.fireworks_service_account } : {},
    # The egress proxy, for the host's firewall: only the gate (the last
    # usable address of gate_subnet, see runtime/worker/job GateSubnetPlan)
    # may reach it (scripts/prepare.sh).
    var.egress_proxy != null ? {
      EGRESS_PROXY = var.egress_proxy
      GATE_SUBNET  = var.gate_subnet
      GATE_IP      = cidrhost(var.gate_subnet, -2)
    } : {},
    var.runtime_image != null ? { RUNTIME_IMAGE = var.runtime_image, JOB_IMAGE = var.job_image } : {},
    var.batch_job_image != null ? { BATCH_JOB_IMAGE = var.batch_job_image } : {},
    local.both ? { BATCH_KEY_DIR = local.batch_key_dir, BATCH_WORK_DIR = local.batch_work_dir } : {},
    var.api_port != null ? { API_PORT = tostring(var.api_port) } : {},
    # Mounted read-only into the runtime container (scripts/run.sh).
    local.api_tls_yours ? { API_TLS_SECRET = var.api_tls_secret, API_TLS_DIR = local.api_tls_dir } : {},
    local.archive_logs ? {
      RUNNER_LOG_ROOT = "${trimsuffix(var.artifact_root, "/")}/_logs"
      LOG_STATE_DIR   = local.log_state_dir
    } : {},
    var.allow_unsigned_images ? { ALLOW_UNSIGNED_IMAGES = "1" } : {},
    # The release registry login (scripts/fireside-registry-login.sh).
    var.fireside_registry != null ? {
      FIRESIDE_REGISTRY    = var.fireside_registry
      FIREWORKS_ACCOUNT_ID = var.fireworks_account_id
      FIREWORKS_API_URL    = coalesce(var.fireworks_base_url, "https://api.fireworks.ai")
    } : {},
    local.fireside_ecr ? { FIRESIDE_REGISTRY_ROLE_ARN = var.fireside_registry_role_arn } : {},
    # Without a Fireside VM image: the signed release from the user data.
    var.release_manifest != null ? { RELEASE_MANIFEST = local.release_manifest_path } : {},
    var.host_env,
  )

  # The runtime container's environment: the worker's settings
  # (VMWorker/README.md, "Configuration"). KEY_DIR and WORK_DIR are host
  # paths: the host's Docker mounts them into each job's container.
  runtime_env = merge(
    var.runtime_environment,
    # Without job_image, scripts/run.sh passes the VM image's JOB_IMAGE.
    var.job_image != null ? { IMAGE = var.job_image } : {},
    {
      WORKLOAD                      = var.workload
      CUSTOMER_HOSTED_ARTIFACT_ROOT = var.artifact_root
      SERVICE_ENV                   = "${local.config_dir}/service.env"
      KEY_DIR                       = local.key_dir
      WORK_DIR                      = local.work_dir
      MAX_CONCURRENT                = tostring(var.max_concurrent)
      POLL_SECONDS                  = tostring(var.poll_seconds)
    },
    # scripts/run.sh passes BATCH_JOB_IMAGE (batch_job_image's, or the VM image's) as BATCH_IMAGE.
    local.both ? { BATCH_KEY_DIR = local.batch_key_dir, BATCH_WORK_DIR = local.batch_work_dir } : {},
    var.extra_ca_pem != null ? { EXTRA_CA_FILE = "${local.config_dir}/extra-ca.pem" } : {},
    # The runtime's gate (runtime/fireworksgate) is the only thing on the host
    # given the egress proxy. Jobs are not told about it, and the host's
    # firewall drops their traffic to it (scripts/prepare.sh): the gate, at a
    # fixed address on the jobs' network, is their only way to Fireworks.
    var.egress_proxy != null ? {
      FIREWORKS_GATE_EGRESS_PROXY = var.egress_proxy
      FIREWORKS_GATE_SUBNET       = var.gate_subnet
    } : {},
    # The API inside the container; run.sh publishes it on API_PORT.
    var.api_port != null || var.api_local_only ? {
      API_ADDR = var.api_local_only ? "127.0.0.1:${local.api_container_port}" : ":${local.api_container_port}"
    } : {},
    # TLS on the API itself: your certificate from your secret, or the
    # runtime's own pinned one.
    local.api_tls_own ? merge(
      { API_TLS = "self" },
      length(var.api_tls_names) > 0 ? { API_TLS_NAMES = join(",", var.api_tls_names) } : {},
    ) : {},
    local.api_tls_yours ? {
      API_TLS_CERT_FILE = "${local.api_tls_dir}/cert.pem"
      API_TLS_KEY_FILE  = "${local.api_tls_dir}/key.pem"
    } : {},
    # Who may call the API. key (default): only the account's own key, as
    # the runtime holds it. fireworks: any credential Fireworks says belongs
    # to a member of the account (or, with api_auth_role = admin, an admin),
    # e.g. from `firectl signin`. Fireworks accepts those sign-in tokens on
    # the account check, so the console offers "Sign in with Fireworks" too
    # (API_AUTH_ID_TOKENS; serve refuses it without API_AUTH=fireworks).
    var.api_auth == "fireworks" ? { API_AUTH = "fireworks", API_AUTH_ROLE = var.api_auth_role, API_AUTH_ID_TOKENS = "true" } : {},
    # Where else a dataset's external_url may name files.
    (var.api_port != null || var.api_local_only) && length(var.dataset_locations) > 0 ? {
      DATASET_LOCATIONS = join(",", var.dataset_locations)
    } : {},
    # The deployment the API runs each model's batch jobs on.
    length(var.batch_deployments) > 0 ? { BATCH_DEPLOYMENTS = jsonencode(var.batch_deployments) } : {},
    # The operator's ceiling on each batch job's requests in flight.
    var.batch_max_concurrency != null ? { BATCH_MAX_CONCURRENCY = tostring(var.batch_max_concurrency) } : {},
    # Tokenizers an administrator enabled for models the job image does not
    # bake. Everything else is refused at submit, so the map is the whole
    # exception list.
    length(var.tokenizer_download_models) > 0 ? { TOKENIZER_DOWNLOAD_MODELS = jsonencode(var.tokenizer_download_models) } : {},
  )

  # Each job container's environment (docker --env-file).
  service_env = merge(
    var.job_environment,
    {
      CUSTOMER_HOSTED_ARTIFACT_ROOT = var.artifact_root
      FIREWORKS_ACCOUNT_ID          = var.fireworks_account_id
      FIREWORKS_API_KEY_FILE        = "/run/fireworks/api-key"
    },
    var.fireworks_base_url != null ? { FIREWORKS_BASE_URL = var.fireworks_base_url } : {},
  )

  # Runs a host script with its output also on the serial console
  # (scripts/console.sh): the only place to read why a start failed.
  console = "${local.config_dir}/console.sh"

  # The release registry login first: a cloud's own login in
  # pre_start_scripts skips the images it covers.
  pre_start = join("", concat(
    var.fireside_registry != null ? ["ExecStartPre=/bin/bash ${local.console} ${local.config_dir}/fireside-registry-login.sh\n"] : [],
    [for script in sort(keys(var.pre_start_scripts)) :
      "ExecStartPre=/bin/bash ${local.console} ${local.config_dir}/${script}\n"
    ], local.api_tls_yours ? ["ExecStartPre=/bin/bash ${local.console} ${local.config_dir}/install-api-tls.sh\n"] : [],
  ))

  units = {
    "${var.name}.service" = <<-EOT
      [Unit]
      Description=Fireside runtime: Temporal, PostgreSQL, the job worker and the job watcher
      Requires=docker.service
      Wants=network-online.target
      After=network-online.target docker.service
      # Keep retrying: until Fireworks activates this host's binding, the key
      # exchange fails and so does the start.
      StartLimitIntervalSec=0

      [Service]
      ${local.vm_image_env != null ? "EnvironmentFile=${local.vm_image_env}\n" : ""}EnvironmentFile=${local.config_dir}/host.env
      Environment=HOME=${local.state_dir}/home
      ExecStartPre=-/usr/bin/docker rm -f ${var.name}
      ${local.pre_start}# Mount the work disk, pull the images, prepare the directories, get a key.
      ExecStartPre=/bin/bash ${local.console} ${local.config_dir}/prepare.sh
      ${local.fireside_ecr_logout}# The first pull of a multi-GB job image takes minutes; systemd's 90 s
      # default would kill it and every retry would start over.
      TimeoutStartSec=30min
      ExecStart=/bin/bash ${local.config_dir}/run.sh
      # The runtime stops its jobs' supervision cleanly; running jobs carry on
      # in their own containers and are picked up again on the next start.
      ExecStop=/usr/bin/docker stop --time 60 ${var.name}
      TimeoutStopSec=90
      Restart=always
      RestartSec=15

      # Enabled, so it starts on every boot: cloud-init's runcmd runs only on
      # an instance's first boot on most images (Container-Optimized OS is the
      # exception: it replays user-data every boot).
      [Install]
      WantedBy=multi-user.target
    EOT

    "${var.name}-api-key.service" = <<-EOT
      [Unit]
      Description=Renew the short-lived Fireworks API key
      After=${var.name}.service

      [Service]
      Type=oneshot
      EnvironmentFile=${local.config_dir}/host.env
      Environment=HOME=${local.state_dir}/home
      ExecStart=/bin/bash ${local.console} ${local.config_dir}/fetch-api-key.sh
    EOT

    "${var.name}-api-key.timer" = local.key_timer
  }

  # With your certificate: an hourly check that restarts the runtime when the
  # secret holds a new one, since the runtime reads it only at start.
  api_tls_units = local.api_tls_yours ? {
    "${var.name}-api-tls.service" = <<-EOT
      [Service]
      Type=oneshot
      EnvironmentFile=${local.config_dir}/host.env
      Environment=HOME=${local.state_dir}/home UNIT=${var.name}.service
      ExecStart=/bin/bash ${local.console} ${local.config_dir}/install-api-tls.sh check
    EOT

    "${var.name}-api-tls.timer" = <<-EOT
      [Timer]
      OnActiveSec=1h
      OnUnitActiveSec=1h

      [Install]
      WantedBy=timers.target
    EOT
  } : {}
  log_units = local.archive_logs ? {
    for suffix in ["service", "timer"] : "fireside-log-archive@.${suffix}" => file("${path.module}/scripts/fireside-log-archive@.${suffix}")
  } : {}
  timers = join(" ", concat(["${var.name}-api-key.timer"], local.api_tls_yours ? ["${var.name}-api-tls.timer"] : [], local.archive_logs ? ["fireside-log-archive@${var.name}.timer"] : []))

  files = merge(
    {
      "${local.config_dir}/host.env"    = join("", [for k, v in local.host_env : "${k}=${v}\n"])
      "${local.config_dir}/runtime.env" = join("", [for k, v in local.runtime_env : "${k}=${v}\n"])
      "${local.config_dir}/service.env" = join("", [for k, v in local.service_env : "${k}=${v}\n"])
      "${local.config_dir}/prepare.sh"  = file("${path.module}/scripts/prepare.sh")
      "${local.config_dir}/run.sh"      = local.run_sh
      "${local.config_dir}/console.sh"  = file("${path.module}/scripts/console.sh")
      # The trust anchor and verifier for signed releases (prepare.sh).
      "${local.config_dir}/release-signing/verify-release.sh" = file("${path.module}/release-signing/verify-release.sh")
      "${local.config_dir}/release-signing/signing.env"       = local.signing_env_rendered
      "${local.config_dir}/fetch-api-key.sh"                  = file("${path.module}/scripts/fetch-api-key.sh")
      "${local.config_dir}/identity-token.sh"                 = var.identity_token_script
    },
    { for script, content in var.pre_start_scripts : "${local.config_dir}/${script}" => content },
    var.fireside_registry != null ? { "${local.config_dir}/fireside-registry-login.sh" = local.fireside_registry_login } : {},
    local.archive_logs ? { "${local.config_dir}/archive-logs.sh" = file("${path.module}/scripts/archive-logs.sh") } : {},
    # With trust_root_in_image, verify-release.sh reads the VM image's copy.
    { for f in ["trusted_root.json", "cosign.pub"] : "${local.config_dir}/release-signing/${f}" => file("${path.module}/release-signing/${f}") if fileexists("${path.module}/release-signing/${f}") && !(var.trust_root_in_image && f == "trusted_root.json") },
    var.release_manifest != null ? {
      (local.release_manifest_path)                  = var.release_manifest.manifest
      "${local.release_manifest_path}.sigstore.json" = var.release_manifest.bundle
    } : {},
    var.extra_ca_pem != null ? { "${local.config_dir}/extra-ca.pem" = var.extra_ca_pem } : {},
    # Only with an egress proxy: on AWS user_data is capped at 16 KB (gzipped).
    var.egress_proxy != null ? { "${local.config_dir}/egress-firewall.sh" = file("${path.module}/scripts/egress-firewall.sh") } : {},
    # workload = "both": the batch image's directories (prepare.sh and fetch-api-key.sh run it).
    local.both ? { "${local.config_dir}/both.sh" = file("${path.module}/scripts/both.sh") } : {},
    local.api_tls_yours ? {
      "${local.config_dir}/install-api-tls.sh" = file("${path.module}/scripts/install-api-tls.sh")
      "${local.config_dir}/fetch-api-tls.sh"   = var.fetch_api_tls_script
    } : {},
    var.docker_daemon_config != null ? { "/etc/docker/daemon.json" = jsonencode(var.docker_daemon_config) } : {},
    { for unit, content in merge(local.units, local.api_tls_units, local.log_units) : "/etc/systemd/system/${unit}" => content },
  )

  user_data = "#cloud-config\n${yamlencode(merge(
    length(var.packages) > 0 ? { packages = var.packages } : {},
    {
      write_files = [for path in sort(keys(local.files)) : {
        path        = path
        permissions = "0644"
        owner       = "root"
        encoding    = "b64"
        content     = base64encode(local.files[path])
      }]
      runcmd = concat(var.runcmd_before_start, [
        "systemctl daemon-reload",
        "systemctl enable ${var.name}.service ${local.timers}",
        "systemctl start --no-block ${var.name}.service ${local.timers}",
      ])
    },
  ))}"
}
