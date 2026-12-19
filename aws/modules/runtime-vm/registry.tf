# The Fireside release ECR (fireside_registry), pulled with a Fireworks OIDC
# token rather than the instance's role. Before each start the host's
# Fireworks key mints a token for the account (purpose FIRESIDE_INSTALL_AWS),
# AWS STS exchanges it for an hour of the release account's pull role, and
# Docker logs in to the release ECR as that role, then out again once
# prepare.sh has pulled (common/runtime_host/scripts/fireside-ecr-login.sh).
#
# The instance's role needs no grant for it: sts:AssumeRoleWithWebIdentity is
# authorized by the token alone, and ECR by the assumed role. The host calls
# STS in its own region (sts.<region>.amazonaws.com) and ECR in the
# registry's, which infra/aws/network reaches through its VPC endpoints.

locals {
  # Whether the host pulls from the release registry: an image under it is
  # set. With vm_image and none set, a Fireside AMI carries the images.
  fireside_registry_pulls = var.fireside_registry != null && anytrue([
    for image in [var.runtime_image, var.job_image, var.batch_job_image] :
    image != null && startswith(coalesce(image, "-"), "${coalesce(var.fireside_registry, "-")}/")
  ])
  fireside_registry_region = var.fireside_registry == null ? null : regex("^[0-9]{12}\\.dkr\\.ecr\\.([a-z0-9-]+)\\.", var.fireside_registry)[0]
  # fireside-release-ecr-pull in the registry's account (terraform/aws/fireside-release).
  fireside_registry_role_arn = var.fireside_registry == null ? null : coalesce(
    var.fireside_registry_role_arn,
    "arn:aws:iam::${regex("^([0-9]{12})\\.", var.fireside_registry)[0]}:role/fireside-release-ecr-pull",
  )
}

# The release ECR is in one region. From another, the pulls leave the VPC
# (ECR and its layer storage are not behind the region's endpoints), and
# infra/aws/network's firewall drops everything but Fireworks there. A
# warning: your own network may route them. Only when the host pulls from it.
check "fireside_registry_is_reachable" {
  assert {
    condition     = !local.fireside_registry_pulls || local.fireside_registry_region == var.region
    error_message = "fireside_registry is in ${coalesce(local.fireside_registry_region, "-")} and the runtime in ${var.region}: its pulls leave the VPC, and infra/aws/network's firewall drops them. Boot a Fireside AMI (vm_image), which needs no pull, or let your network reach ECR in ${coalesce(local.fireside_registry_region, "-")}."
  }
}

# Releases are signed, and the host checks the images it pulls against the
# release's signed manifest: release_manifest, delivered through the artifact
# bucket (release.tf). Without it (a Fireside AMI carries the pre-bake
# manifest, which needn't list the ECR copies) the host refuses the pulled
# images at start unless allow_unsigned_images. A warning: the same holds for
# any pulled image.
check "fireside_registry_images_can_be_verified" {
  assert {
    condition     = !local.fireside_registry_pulls || var.allow_unsigned_images || var.release_manifest != null || module.host.release_signing_mode == ""
    error_message = "fireside_registry: the host pulls the release's images but has no signed manifest listing them to check them against, so it refuses to start them unless allow_unsigned_images. Set release_manifest to the release's signed fireside-release.json and its bundle, or boot its Fireside AMI (vm_image, without runtime_image and job_image: nothing to pull)."
  }
}

# The verifier comes from the release ECR beside the images: ghcr.io is
# outside the network's egress allowlist (cd_rom_release.yml copies it there).
locals {
  cosign_mirror = coalesce(var.cosign_mirror, var.fireside_registry != null && var.release_manifest != null ? "${var.fireside_registry}/cosign" : "-") == "-" ? null : coalesce(var.cosign_mirror, "${var.fireside_registry}/cosign")
}
