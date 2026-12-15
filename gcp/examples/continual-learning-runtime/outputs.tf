output "install_receipt" {
  description = "Non-secret binding used by the CL operator tool. Export with terraform output -json install_receipt > install.json. Apply success is not a job/readiness check."
  value = {
    schema                = "fireside-cl-install-v1"
    project_id            = var.project_id
    region                = var.region
    zone                  = var.zone
    instance              = module.runtime.instance
    runtime_image         = var.runtime_image
    job_image             = var.job_image
    fireworks_account_id  = var.fireworks_account_id
    fireworks_base_url    = var.fireworks_base_url
    artifact_root         = module.runtime.artifact_root
    service_account_email = module.runtime.service_account_email
    wif_identity          = module.runtime.wif_identity
    config_ref            = var.config_ref
    run_id                = var.run_id
    run_uri               = var.run_uri
    snapshot_uri          = var.snapshot_uri
    dataset_prefixes      = sort(tolist(var.dataset_prefixes))
    state_prefixes        = sort(tolist(var.state_prefixes))
    allowed_api_origins   = sort(tolist(var.allowed_api_origins))
  }
}

output "boot_log_command" {
  description = "Read-only serial output for image pulls, key renewal and bootstrap failures; no shell/SSH access."
  value       = module.runtime.boot_log_command
}

output "api_url" {
  description = "Always null: CL Phase 1 uses artifact commands, not the SFT/DPO Gateway API."
  value       = module.runtime.api_url
}
