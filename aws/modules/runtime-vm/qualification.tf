# A reviewed, fixed-purpose SDK smoke runs once on the sandbox host. The
# driver shares only the runtime's network, not its filesystem or Docker socket.
variable "batch_qualification" {
  description = "Opt-in internal sandbox smoke. A reviewed plan authorizes ten synthetic rows and the selected budget; null installs nothing."
  type = object({
    driver_image        = string
    run_id              = string
    model               = string
    approved_budget_usd = number
  })
  default = null
  validation {
    condition     = var.batch_qualification == null ? true : var.workload == "batch"
    error_message = "Qualification requires workload = batch."
  }
  validation {
    # Workload rejection is independent of image/mapping validation, so it
    # cannot be masked by another invalid field in a negative test.
    condition = var.batch_qualification == null || var.workload != "batch" ? true : (
      var.api_port == null && var.runtime_image != null &&
      can(regex("^[a-z0-9.-]+(:[0-9]+)?/[^@\\s]+@sha256:[a-f0-9]{64}$", var.batch_qualification.driver_image)) &&
      can(regex("^[a-z0-9][a-z0-9-]{0,31}$", var.batch_qualification.run_id)) &&
      contains(keys(var.batch_deployments), var.batch_qualification.model) &&
      var.batch_qualification.approved_budget_usd > 0 && var.batch_qualification.approved_budget_usd <= 100
    )
    error_message = "Qualification needs batch mode, no published API, runtime_image and job_image set, a digest-pinned driver, a unique lowercase run ID, an approved model/deployment mapping and budget in (0,100]."
  }
}

locals {
  # Gzipped: EC2 takes 16 KB of user data, and the host's files are close to
  # that uncompressed. cloud-init unpacks it.
  instance_user_data = null
  plain_user_data    = length(local.extra_host_files) == 0 ? module.host.user_data : local.extended_user_data
  # Compact when the release login is in (fireside_registry), or when the
  # plain user data is over EC2's 16 KB (a Fireside AMI host with workload
  # both, keyless and an inspection CA is). In the compact user data each file
  # is plain text (no encoding) under the one outer gzip: in the plain one the
  # files are base64 inside the cloud-config, which the outer gzip barely
  # shrinks. Only then, so hosts that fit keep their user data byte for byte
  # (a change replaces the instance).
  plain_user_data_base64    = base64gzip(local.plain_user_data)
  plain_user_data_bytes     = length(local.plain_user_data_base64) / 4 * 3 - (endswith(local.plain_user_data_base64, "==") ? 2 : endswith(local.plain_user_data_base64, "=") ? 1 : 0)
  compact                   = var.fireside_registry != null || local.plain_user_data_bytes > 16384
  instance_user_data_base64 = local.compact ? base64gzip(local.compact_user_data) : local.plain_user_data_base64
  plain_cloud_config        = yamldecode(trimprefix(local.plain_user_data, "#cloud-config\n"))
  compact_user_data = "#cloud-config\n${yamlencode(merge(local.plain_cloud_config, {
    write_files = [for f in local.plain_cloud_config.write_files : merge(
      { for k, v in f : k => v if k != "encoding" },
      { content = base64decode(f.content) },
    )]
  }))}"
  # Decoded size, which is what EC2's 16 KB limit counts. 16,384 to 16,386 raw
  # bytes all encode to 21,848 characters, so the base64 length alone can't tell
  # the last fitting size from the two above it: subtract the padding.
  instance_user_data_bytes = length(local.instance_user_data_base64) / 4 * 3 - (endswith(local.instance_user_data_base64, "==") ? 2 : endswith(local.instance_user_data_base64, "=") ? 1 : 0)
  # Files added to the host's own: the qualification smoke and the inference
  # probe (inference_probe.tf). With neither, the user data is the host's.
  extra_host_files = merge(var.batch_qualification == null ? {} : local.qualification_files, local.inference_probe_files)
  qualification_manifest = var.batch_qualification == null ? null : {
    aws_account_id      = data.aws_caller_identity.current.account_id
    region              = var.region
    account_id          = var.fireworks_account_id
    artifact_root       = local.artifact_root
    runtime_image       = var.runtime_image
    job_image           = var.job_image
    driver_image        = var.batch_qualification.driver_image
    run_id              = var.batch_qualification.run_id
    model               = var.batch_qualification.model
    deployment          = lookup(var.batch_deployments, var.batch_qualification.model, "")
    approved_budget_usd = var.batch_qualification.approved_budget_usd
  }
  qualification_unit = <<-EOT
    [Unit]
    Description=One bounded internal BIJ SDK qualification
    Requires=${var.name}.service
    After=${var.name}.service

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    EnvironmentFile=/etc/${var.name}/host.env
    Environment=HOME=/run/${var.name}/home
    ExecStart=/bin/bash /etc/${var.name}/console.sh /etc/${var.name}/qualify.sh
    TimeoutStartSec=15min
    ExecStopPost=-/usr/bin/docker stop --time 30 ${var.name}-qualification
  EOT
  qualification_files = {
    "/etc/${var.name}/qualification.json"                          = jsonencode(local.qualification_manifest)
    "/etc/${var.name}/qualify.sh"                                  = file("${path.module}/scripts/qualify.sh")
    "/etc/systemd/system/${var.name}-qualification.service"        = local.qualification_unit
    "/etc/systemd/system/${var.name}.service.d/qualification.conf" = "[Service]\nExecStartPost=/usr/bin/systemctl start --no-block ${var.name}-qualification.service\n"
  }
  host_cloud_config = yamldecode(trimprefix(module.host.user_data, "#cloud-config\n"))
  extended_user_data = "#cloud-config\n${yamlencode(merge(local.host_cloud_config, {
    write_files = concat(local.host_cloud_config.write_files, [for path, content in local.extra_host_files : {
      path = path, content = base64encode(content), encoding = "b64", permissions = "0644", owner = "root"
    }])
  }))}"
}

output "qualification_evidence" {
  description = "Read claim.json/result.json here; an existing claim or an absent result is not a passing test."
  value       = var.batch_qualification == null ? null : "${local.artifact_root}/_qualification/${var.batch_qualification.run_id}/"
}
