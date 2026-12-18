output "user_data" {
  description = "The cloud-init document. Replace the VM when it changes: cloud-init reads it only on first boot (every boot on Container-Optimized OS)."
  value       = local.user_data
}

output "files" {
  description = "Every file the cloud-init document writes, by path."
  value       = local.files
}

output "runtime_env" {
  description = "The runtime container's environment, by variable. infra/local/run.sh writes the same variables."
  value       = local.runtime_env
}

output "service_env" {
  description = "Each job container's environment, by variable."
  value       = local.service_env
}

output "config_dir" {
  description = "Where the host's configuration and scripts live."
  value       = local.config_dir
}

output "work_mount" {
  description = "Where the work disk is mounted: Temporal's database and the jobs' records."
  value       = local.work_mount
}

output "api_port" {
  description = "The host port the Gateway API (gRPC and REST) is published on, or null."
  value       = var.api_port
}

output "key_env" {
  description = "The key exchange's settings, by variable, as host.env carries them: audience, token URL, requested lifetime and renewal interval."
  value       = local.key_env
}

output "key_timer" {
  description = "The systemd timer unit that renews the key, as the host installs it."
  value       = local.key_timer
}

output "release_signing_mode" {
  description = "signing.env's SIGNING_MODE: empty while releases are unsigned, else keyless or kms. When set, verify-release.sh checks every release image against the signed manifest (release_manifest) unless allow_unsigned_images."
  value       = regex("(?m)^SIGNING_MODE=([^\n]*)$", local.signing_env)[0]
}

output "trusted_root" {
  description = "Sigstore's trust root (release-signing/trusted_root.json), for a host whose user data can't carry it and whose VM image doesn't either: infra/aws/runtime_vm delivers it beside the signed release manifest."
  value       = file("${path.module}/release-signing/trusted_root.json")
}
