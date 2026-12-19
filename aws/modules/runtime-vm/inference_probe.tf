# An opt-in check that the host's renewed key still serves inference: a timer
# sends one 1-token chat completion with whatever key the host holds and logs
# the result to the console (boot_log_command). Off by default, which leaves the
# user data, and so the instance, unchanged.
variable "inference_probe" {
  description = "Opt-in: every interval_minutes, one 1-token chat completion to model with the host's current key, logged to the console with the HTTP status and when that key was installed (never the key or the reply). For checking that a renewed key still serves inference after the first one expires. The binding's Fireworks service account must be allowed to query model. It adds about 1 KB of user data: with batch_qualification on a batch host, the total is over EC2's 16 KB and the instance's precondition refuses it. Null installs nothing."
  type = object({
    model            = string
    interval_minutes = optional(number, 15)
  })
  default = null

  validation {
    condition = var.inference_probe == null ? true : (
      can(regex("^accounts/[a-z0-9-]+/models/[A-Za-z0-9._-]+(#accounts/[a-z0-9-]+/deployments/[a-z0-9-]+)?$", var.inference_probe.model)) &&
      var.inference_probe.interval_minutes >= 5 && var.inference_probe.interval_minutes <= 60 &&
      floor(var.inference_probe.interval_minutes) == var.inference_probe.interval_minutes
    )
    error_message = "inference_probe.model is accounts/<a>/models/<m>, optionally #accounts/<a>/deployments/<d>; interval_minutes is a whole number from 5 to 60."
  }
}

locals {
  inference_probe_files = var.inference_probe == null ? {} : {
    "/etc/${var.name}/inference-probe.sh"                     = file("${path.module}/scripts/inference-probe.sh")
    "/etc/${var.name}/inference-probe.env"                    = "PROBE_MODEL=${var.inference_probe.model}\n"
    "/etc/systemd/system/${var.name}-inference-probe.service" = <<-EOT
      [Unit]
      Description=One inference request with the host's current Fireworks key
      After=${var.name}.service

      [Service]
      Type=oneshot
      EnvironmentFile=/etc/${var.name}/host.env
      EnvironmentFile=/etc/${var.name}/inference-probe.env
      Environment=HOME=/run/${var.name}/home
      ExecStart=/bin/bash /etc/${var.name}/console.sh /etc/${var.name}/inference-probe.sh
      TimeoutStartSec=2min
    EOT
    "/etc/systemd/system/${var.name}-inference-probe.timer"   = <<-EOT
      [Unit]
      Description=Probe inference every ${var.inference_probe.interval_minutes} minutes

      [Timer]
      OnActiveSec=5min
      OnUnitActiveSec=${var.inference_probe.interval_minutes}min
    EOT
    # Started with the runtime, after its first key is in place.
    "/etc/systemd/system/${var.name}.service.d/inference-probe.conf" = "[Service]\nExecStartPost=/usr/bin/systemctl start --no-block ${var.name}-inference-probe.timer\n"
  }
}

output "inference_probe" {
  description = "The inference probe's settings, or null when it is off."
  value       = var.inference_probe
}
