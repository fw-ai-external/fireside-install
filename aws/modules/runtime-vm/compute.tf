data "aws_ssm_parameter" "al2023" {
  count = var.ami_id == null && var.vm_image == null ? 1 : 0

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# Temporal's database and each job's records. Both must outlive the instance:
# replacing it (a new image, a changed setting) reattaches this volume, and the
# runtime picks its workflows and jobs back up.
resource "aws_ebs_volume" "work" {
  availability_zone = var.availability_zone
  size              = var.work_volume_size_gb
  type              = "gp3"
  encrypted         = true
  kms_key_id        = var.kms_key_arn
  tags              = merge(local.tags, { Name = "${var.name}-work" })

  lifecycle {
    prevent_destroy = true
  }
}

# The host contract, with AWS's pieces: the role's web identity token from
# STS, which the host exchanges for a short-lived Fireworks key, an ECR login,
# Docker installed on Amazon Linux 2023, and Docker shipping every container's
# output to CloudWatch Logs.
module "host" {
  source = "../runtime-host"

  name            = var.name
  runtime_image   = var.runtime_image
  job_image       = var.job_image
  batch_job_image = var.batch_job_image
  workload        = var.workload
  # Role credentials do not select the signing region for native S3 URLs.
  job_environment = merge(
    { AWS_DEFAULT_REGION = var.region, AWS_REGION = var.region },
    var.s3_video_prefix != null ? { FIRESIDE_S3_VIDEO_PREFIX = var.s3_video_prefix } : {},
  )
  runtime_environment  = { AWS_DEFAULT_REGION = var.region, AWS_REGION = var.region }
  artifact_root        = local.artifact_root
  fireworks_account_id = var.fireworks_account_id
  fireworks_base_url   = var.fireworks_base_url
  extra_ca_pem         = var.extra_ca_pem
  # Nitro instances expose EBS volumes as NVMe devices named after the volume.
  work_device                = "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${replace(aws_ebs_volume.work.id, "-", "")}"
  identity_token_script      = file("${path.module}/scripts/identity-token.sh")
  wif_audience               = var.wif_audience
  fireworks_service_account  = var.fireworks_service_account
  credential_ttl_minutes     = var.credential_ttl_minutes
  credential_refresh_minutes = var.credential_refresh_minutes
  # Your certificate for the API, if any.
  api_tls_secret       = var.api_tls_secret_arn
  fetch_api_tls_script = var.api_tls_secret_arn != null ? file("${path.module}/scripts/fetch-api-tls.sh") : null
  # fetch-release.sh (release.tf) sorts before registry-login.sh; both run
  # before prepare.sh, which pulls and verifies.
  pre_start_scripts = merge({ "registry-login.sh" = file("${path.module}/scripts/registry-login.sh") }, local.release_pre_start)
  # The release ECR, with a Fireworks OIDC token (registry.tf); registry-login.sh
  # leaves its images alone.
  fireside_registry          = var.fireside_registry
  fireside_registry_role_arn = local.fireside_registry_role_arn
  cosign_mirror              = local.cosign_mirror
  # identity-token.sh calls the region's STS endpoint; release.tf adds where
  # the signed release is and its hashes.
  host_env              = merge({ AWS_REGION = var.region }, local.release_host_env)
  allow_unsigned_images = var.allow_unsigned_images
  # Sigstore's trusted_root.json (about 7 KB, barely compressible) would put
  # the user data over EC2's 16 KB. A Fireside AMI carries it; with
  # release_manifest, fetch-release.sh fetches it (IMAGE_TRUSTED_ROOT).
  trust_root_in_image = true
  # The default log driver, so the job containers the runtime starts ship
  # their output too. Non-blocking: a CloudWatch outage drops log lines
  # rather than stalling the containers. Each container gets its own stream,
  # named after it.
  docker_daemon_config = var.cloudwatch_logs ? {
    "log-driver" = "awslogs"
    "log-opts" = {
      "awslogs-region"  = var.region
      "awslogs-group"   = aws_cloudwatch_log_group.runtime[0].name
      "tag"             = "{{.Name}}"
      "mode"            = "non-blocking"
      "max-buffer-size" = "4m"
    }
  } : null
  # A Fireside AMI has Docker, so it installs nothing: its subnet may lack a
  # route to the package mirrors.
  packages            = concat(var.vm_image == null ? ["docker"] : [], var.batch_qualification == null ? [] : ["python3"])
  runcmd_before_start = ["systemctl enable --now docker"]
  max_concurrent      = var.max_concurrent
  poll_seconds        = var.poll_seconds
  api_port            = var.api_port
  # Only a published API gets TLS: the qualification smoke's loopback-only
  # API (api_local_only) stays plain http://127.0.0.1.
  api_tls               = var.api_port != null
  api_tls_names         = compact([local.api_hostname])
  api_auth              = var.api_auth
  api_auth_role         = var.api_auth_role
  api_local_only        = var.batch_qualification != null && var.api_port == null
  batch_deployments     = var.batch_deployments
  batch_max_concurrency = var.batch_max_concurrency
  # A dataset's external_url may name files in the buckets the instance can read.
  dataset_locations = [for b in sort(var.dataset_buckets) : "s3://${b}"]
  # Accepted for parity with GCP; training on AWS runs from an S3 artifact
  # root, which the job service does not train from.
  tokenizer_download_models = var.tokenizer_download_models
}

# The instance ignores AMI changes (below), except a new Fireside AMI: that is
# an upgrade, which replaces the instance on the same work volume.
resource "terraform_data" "vm_image" {
  input = var.vm_image
}

resource "aws_instance" "runtime" {
  ami               = local.instance_ami # boot_image.tf
  instance_type     = var.instance_type
  availability_zone = var.availability_zone
  # With the API on (or own_network_interface), the subnet, security groups
  # and address come from the network interface in api.tf.
  subnet_id                   = local.own_eni ? null : var.subnet_id
  vpc_security_group_ids      = local.own_eni ? null : var.security_group_ids
  associate_public_ip_address = local.own_eni ? null : false
  iam_instance_profile        = local.manage_runtime_identity ? aws_iam_instance_profile.runtime[0].name : data.aws_iam_instance_profile.existing[0].name
  user_data                   = local.instance_user_data
  user_data_base64            = local.instance_user_data_base64
  # cloud-init reads user data on first boot only: a changed configuration
  # replaces the instance; the work volume moves to the new one.
  user_data_replace_on_change = true
  tags                        = merge(local.tags, { Name = var.name })

  dynamic "primary_network_interface" {
    for_each = aws_network_interface.runtime

    content {
      network_interface_id = primary_network_interface.value.id
    }
  }

  metadata_options {
    http_tokens = "required"
    # Two hops: jobs in containers reach the instance role's credentials.
    http_put_response_hop_limit = 2
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_size = var.root_volume_size_gb
    volume_type = "gp3"
    encrypted   = true
    kms_key_id  = var.kms_key_arn
  }

  lifecycle {
    # A newer Amazon Linux AMI must not replace a running instance by itself.
    ignore_changes       = [ami]
    replace_triggered_by = [terraform_data.vm_image]

    # EC2 takes at most 16 KB (16,384 bytes) of user data before base64. The
    # optional parts (batch_qualification, inference_probe, extra_ca_pem) can
    # push the gzipped bundle past it; fail here rather than at RunInstances.
    precondition {
      condition     = local.instance_user_data_bytes <= 16384
      error_message = "The instance's user data is over EC2's 16 KB limit (${local.instance_user_data_bytes} bytes, at most 16384). Even compacted it doesn't fit: turn off inference_probe or batch_qualification."
    }
    precondition {
      condition     = terraform_data.workload_fixed_at_install.output == var.workload
      error_message = "This runtime was installed with workload = \"${terraform_data.workload_fixed_at_install.output}\", and a runtime's workload is fixed at installation: set workload back to \"${terraform_data.workload_fixed_at_install.output}\", or install a new runtime for \"${var.workload}\". Only if the record is wrong (this runtime never ran \"${terraform_data.workload_fixed_at_install.output}\"), remove it with terraform state rm on this module's terraform_data.workload_fixed_at_install."
    }
  }

  depends_on = [aws_iam_role_policy.runtime, aws_cloudwatch_log_group.runtime]
}

resource "aws_volume_attachment" "work" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.work.id
  instance_id = aws_instance.runtime.id
  # The volume holds Temporal's PostgreSQL data and the jobs' records, mounted
  # and in use: stop the instance (a clean shutdown) before detaching it when
  # the instance is replaced, rather than pulling it from a running database.
  stop_instance_before_detaching = true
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
