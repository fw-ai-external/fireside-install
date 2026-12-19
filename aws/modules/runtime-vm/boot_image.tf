# The instance's boot image: Amazon Linux 2023 with UEFI Secure Boot and
# NitroTPM on. Stock AL2023 AMIs boot with Secure Boot off and no NitroTPM,
# and both are attributes of an AMI, fixed when it is registered. So, when
# secure_boot is on and ami_id is not set, this module:
#
# 1. copies the latest AL2023 AMI into your account (aws_ami_copy), which gives
#    you your own encrypted copy of its root snapshot;
# 2. registers a new AMI from that snapshot with boot_mode "uefi",
#    tpm_support "v2.0", IMDSv2 only, and AL2023's UEFI variable store, which
#    enrolls Amazon Linux's Secure Boot keys (secure-boot/al2023-uefi.vars,
#    from the amazon-linux-sb-keys package; secure-boot/README.md).
#
# Boot mode "uefi" (not "uefi-preferred") means the instance never falls back
# to legacy BIOS, where Secure Boot would silently be off.
#
# Like the instance, the copy does not follow newer AL2023 releases by itself:
# `terraform apply -replace=aws_ami_copy.al2023[0]` takes the latest, and the
# instance moves to it when it is replaced.

locals {
  # A Fireside AMI (vm_image) is registered with Secure Boot and NitroTPM.
  secure_boot_image = var.secure_boot && var.ami_id == null && var.vm_image == null
  instance_ami      = var.vm_image != null ? var.vm_image : local.secure_boot_image ? aws_ami.secure_boot[0].id : coalesce(var.ami_id, try(data.aws_ssm_parameter.al2023[0].value, null))
}

resource "aws_ami_copy" "al2023" {
  count = local.secure_boot_image ? 1 : 0

  name              = "${var.name}-al2023-source"
  description       = "Amazon Linux 2023, copied for ${var.name}'s Secure Boot image. Its snapshot backs that image."
  source_ami_id     = data.aws_ssm_parameter.al2023[0].value
  source_ami_region = var.region
  encrypted         = true
  kms_key_id        = var.kms_key_arn
  tags              = merge(local.tags, { Name = "${var.name}-al2023-source" })

  lifecycle {
    ignore_changes = [source_ami_id]
  }
}

resource "aws_ami" "secure_boot" {
  count = local.secure_boot_image ? 1 : 0

  name                = "${var.name}-al2023-secure-boot"
  description         = "Amazon Linux 2023 with UEFI Secure Boot (Amazon Linux keys) and NitroTPM 2.0, for ${var.name}."
  architecture        = "x86_64"
  virtualization_type = "hvm"
  ena_support         = true
  root_device_name    = aws_ami_copy.al2023[0].root_device_name
  boot_mode           = "uefi"
  tpm_support         = "v2.0"
  imds_support        = "v2.0"
  uefi_data           = trimspace(file("${path.module}/secure-boot/al2023-uefi.vars"))
  tags                = merge(local.tags, { Name = "${var.name}-al2023-secure-boot" })

  ebs_block_device {
    device_name           = aws_ami_copy.al2023[0].root_device_name
    snapshot_id           = aws_ami_copy.al2023[0].root_snapshot_id
    volume_type           = "gp3"
    delete_on_termination = true
  }
}

# Secure Boot needs an instance type that boots UEFI; NitroTPM needs one on
# the NitroTPM list. Checked at plan time, so a wrong type fails before
# anything is created.
data "aws_ec2_instance_type" "runtime" {
  count = local.secure_boot_image ? 1 : 0

  instance_type = var.instance_type

  lifecycle {
    postcondition {
      condition     = contains(self.boot_modes, "uefi") && self.nitro_tpm_support == "supported"
      error_message = "instance_type ${var.instance_type} must support UEFI boot and NitroTPM for secure_boot (for example m6i, m7i, c6i, r6i). Pick another type, or set secure_boot = false."
    }
  }
}
