# Keep the managed bucket and its existing settings at their original IDs on upgrade.
moved {
  from = aws_s3_bucket.artifacts
  to   = aws_s3_bucket.artifacts[0]
}

moved {
  from = aws_s3_bucket_public_access_block.artifacts
  to   = aws_s3_bucket_public_access_block.artifacts[0]
}

moved {
  from = aws_s3_bucket_ownership_controls.artifacts
  to   = aws_s3_bucket_ownership_controls.artifacts[0]
}

moved {
  from = aws_s3_bucket_versioning.artifacts
  to   = aws_s3_bucket_versioning.artifacts[0]
}

moved {
  from = aws_s3_bucket_server_side_encryption_configuration.artifacts
  to   = aws_s3_bucket_server_side_encryption_configuration.artifacts[0]
}

moved {
  from = aws_s3_bucket_lifecycle_configuration.artifacts
  to   = aws_s3_bucket_lifecycle_configuration.artifacts[0]
}

moved {
  from = aws_s3_bucket_policy.artifacts
  to   = aws_s3_bucket_policy.artifacts[0]
}

# Preserve managed runtime identities on upgrade.
moved {
  from = aws_iam_role.runtime
  to   = aws_iam_role.runtime[0]
}

moved {
  from = aws_iam_instance_profile.runtime
  to   = aws_iam_instance_profile.runtime[0]
}

moved {
  from = aws_iam_role_policy.runtime
  to   = aws_iam_role_policy.runtime[0]
}
