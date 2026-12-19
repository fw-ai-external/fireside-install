# The signed release a host booted from stock Amazon Linux checks the images it
# pulls against (release_manifest). Its manifest, bundle and Sigstore's trust
# root come to about 21 KB, more than EC2's 16 KB of user data on their own,
# so they go to the artifact bucket as objects named by their SHA-256, and
# only the three hashes ride in host.env. Before each start
# scripts/fetch-release.sh reads them through the VPC's S3 endpoint as the
# instance's role and refuses any that doesn't match its hash: the user data
# stays the anchor, and whoever can write the bucket (the jobs can, under
# artifact_prefix) can stop a start but not change what the host trusts.
#
# A new release changes the hashes, so the user data, so the instance is
# replaced, as for a new Fireside AMI; its work volume carries over.

locals {
  release_files = var.release_manifest == null ? {} : {
    manifest   = var.release_manifest.manifest
    bundle     = var.release_manifest.bundle
    trust_root = module.host.trusted_root
  }
  release_sha256 = { for k, v in local.release_files : k => sha256(v) }
  # Under artifact_prefix, which the instance's role already reads.
  release_files_prefix = "${var.artifact_prefix}/fireside-release"
  release_dir          = "/etc/${var.name}/release"

  release_host_env = var.release_manifest == null ? {} : {
    RELEASE_FILES           = "s3://${local.artifact_bucket}/${local.release_files_prefix}"
    RELEASE_MANIFEST        = "${local.release_dir}/fireside-release.json"
    IMAGE_TRUSTED_ROOT      = "${local.release_dir}/trusted_root.json"
    RELEASE_MANIFEST_SHA256 = local.release_sha256.manifest
    RELEASE_BUNDLE_SHA256   = local.release_sha256.bundle
    TRUSTED_ROOT_SHA256     = local.release_sha256.trust_root
  }
  release_pre_start = var.release_manifest == null ? {} : {
    "fetch-release.sh" = file("${path.module}/scripts/fetch-release.sh")
  }
}

resource "aws_s3_object" "release" {
  for_each = local.release_files

  bucket       = local.artifact_bucket
  key          = "${local.release_files_prefix}/${local.release_sha256[each.key]}"
  content      = each.value
  content_type = "application/json"
  tags         = local.tags

  # The bucket (and, for an existing one, its region check) first.
  depends_on = [aws_s3_bucket.artifacts, data.aws_s3_bucket.existing_artifacts]
}

# The images must be ones the manifest lists, by digest, in images or
# ecr_images: otherwise the host would pull them and then refuse to start.
check "release_manifest_lists_the_images" {
  assert {
    condition = var.release_manifest == null || try(length(setsubtract(
      compact([var.runtime_image, var.job_image, var.batch_job_image]),
      concat(
        [for i in values(jsondecode(var.release_manifest.manifest).images) : i.ref],
        [for i in values(try(jsondecode(var.release_manifest.manifest).ecr_images, {})) : i.ref],
      ),
    )) == 0, false)
    error_message = "release_manifest doesn't list runtime_image, job_image and batch_job_image by those refs (its images or ecr_images), so the host would refuse them at start: use the signed fireside-release.json of the release the images come from."
  }
}
