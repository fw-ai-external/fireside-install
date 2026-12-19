output "artifact_root" {
  description = "Where jobs live: submit one by writing <artifact_root>/<job_id>/job.json."
  value       = local.artifact_root
}

output "artifact_bucket" {
  value = local.manage_artifact_bucket ? aws_s3_bucket.artifacts[0].id : data.aws_s3_bucket.existing_artifacts[0].id
}

output "role_arn" {
  description = "The instance's role. Grant it read access to dataset buckets this module does not manage."
  value       = local.runtime_role_arn
}

output "wif_identity" {
  description = "What to send Fireworks to create this host's workload identity federation binding. The runtime starts once the binding is active; no API key is stored. Terraform cannot read the issuer: run issuer_command, after enabling outbound identity federation in the account once (aws iam enable-outbound-web-identity-federation)."
  value = {
    issuer_command  = "aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text"
    audience        = var.wif_audience
    subject         = local.runtime_role_arn
    service_account = var.fireworks_service_account
    account_id      = var.fireworks_account_id
  }
}

output "instance_id" {
  value = aws_instance.runtime.id
}

output "workload" {
  description = "What the runtime was installed to run, both (training and batch) or batch: fixed for its life."
  value       = terraform_data.workload_fixed_at_install.input
}

output "work_volume" {
  description = "The volume holding Temporal's database and the jobs' records."
  value       = aws_ebs_volume.work.id
}

output "log_group" {
  description = "The CloudWatch Logs group holding the runtime's and the jobs' output (null with cloudwatch_logs off)."
  value       = try(aws_cloudwatch_log_group.runtime[0].name, null)
}

output "logs_command" {
  description = "From your machine: follow the runtime's and the jobs' logs (null with cloudwatch_logs off)."
  value       = var.cloudwatch_logs ? "aws logs tail ${aws_cloudwatch_log_group.runtime[0].name} --region ${var.region} --follow" : null
}

output "boot_log_command" {
  description = "From your machine: the instance's console, where the host's own scripts (key exchange, registry login, pulls, work volume) print. Read it when the runtime never starts."
  value       = "aws ec2 get-console-output --instance-id ${aws_instance.runtime.id} --region ${var.region} --latest --output text"
}

output "api_url" {
  description = "The Gateway API (gRPC and REST) under its host name (null without api_port). Point firectl or the SDK here."
  value       = var.api_port != null ? "https://${local.api_hostname}:${var.api_port}" : null
}

output "api_hostname" {
  description = "The API's host name: api_hostname, or the Fireworks-provided one (null without api_port). A TLS certificate for the API is issued for this name."
  value       = local.api_hostname
}

output "api_address" {
  description = "The instance's fixed private address, where the host name's A record points (null without api_port). Add the record yourself if you set no api_dns_zone_id."
  value       = var.api_port != null ? aws_network_interface.runtime[0].private_ip : null
}

output "api_auth" {
  description = "Which callers the API accepts: key (the runtime's own key) or fireworks (signed-in account admins, or members with api_auth_role = member)."
  value       = var.api_auth
}

output "api_tls_secret_arn" {
  description = "The secret the API's certificate and key come from (api_tls_secret_arn), or null when the runtime makes its own. A new version takes effect on the next restart."
  value       = var.api_tls_secret_arn
}

output "key_renewal" {
  description = "How the host renews its short-lived Fireworks key: the rendered systemd timer, and the exchange's settings as host.env carries them. No secrets."
  value = {
    timer = module.host.key_timer
    env   = module.host.key_env
  }
}

output "fireside_registry_role_arn" {
  description = "With fireside_registry: the release account's role the host assumes with its Fireworks OIDC token to pull the release images (fireside-release-ecr-pull by default). Null without fireside_registry."
  value       = local.fireside_registry_role_arn
}

output "host_files" {
  description = "Every file the instance's user data writes, by path (runtime_host files): what a calling module's tests check the host gets."
  value       = module.host.files
  sensitive   = true
}
