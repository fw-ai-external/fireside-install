# The Fireside runtime on one EC2 instance in your own AWS account: the AWS
# place for the host contract (infra/common/runtime_host), the
# counterpart of infra/gcp/runtime_vm. The instance runs the runtime
# container (Temporal, PostgreSQL, the training worker and the job watcher);
# each job runs in its own container from the job service image.
#
# Created here: a new artifact bucket unless one is supplied, the instance's role and its grants, the
# work volume and the instance. No API key is stored: the instance exchanges
# its role's identity for a short-lived Fireworks key (wif_identity). The
# network comes from outside (infra/aws/network).
#
# Not runnable for training yet: the job service's runner accepts only gs://
# or local artifact roots (customer_hosted_runner.py in fw-ai/fireworks), and
# the worker's configuration check refuses s3:// too. See infra/README.md.

data "aws_caller_identity" "current" {}

locals {
  manage_artifact_bucket = var.existing_artifact_bucket == null
  artifact_bucket_arn    = local.manage_artifact_bucket ? aws_s3_bucket.artifacts[0].arn : data.aws_s3_bucket.existing_artifacts[0].arn
  artifact_bucket        = coalesce(var.existing_artifact_bucket, var.artifact_bucket_name, "${var.name}-${data.aws_caller_identity.current.account_id}-${var.region}")
  artifact_root          = "s3://${local.artifact_bucket}/${var.artifact_prefix}"
  tags                   = merge({ app = var.name }, var.tags)
  # Each enabled tokenizer's bucket and prefix (s3://<bucket>/<prefix>), and
  # the prefixes the role may list in each bucket.
  tokenizer_sources = distinct([
    for uri in values(var.tokenizer_download_models) : {
      bucket = regex("^s3://([^/]+)/", uri)[0]
      prefix = trimsuffix(regex("^s3://[^/]+/(.+)$", uri)[0], "/")
    }
  ])
  tokenizer_prefixes_by_bucket = {
    for source in local.tokenizer_sources : source.bucket => source.prefix...
  }
}

# The instance reaches S3 through the VPC's regional gateway endpoint and the
# egress firewall, which route its own region only: a tokenizer bucket
# elsewhere would fail when a job stages it.
#
# The region comes from an unsigned path-style HEAD of the bucket. S3 names
# the bucket's region in x-amz-bucket-region whether it answers 200, 403 or
# 301 (another region, no Location), so an installer granted only a prefix of
# the bucket can still plan. aws_s3_bucket would need a bucket-wide
# HeadBucket (s3:ListBucket with no prefix condition). Path-style also covers
# bucket names with dots. The runtime region's endpoint, not the global one:
# a runner that reaches S3 only through its own region's gateway endpoint
# can still plan, and a bucket elsewhere still answers 301 with its region.
data "http" "tokenizer_bucket_region" {
  for_each = local.tokenizer_prefixes_by_bucket
  url      = "https://s3.${var.region}.amazonaws.com/${each.key}"
  method   = "HEAD"

  lifecycle {
    postcondition {
      condition     = lookup(self.response_headers, "X-Amz-Bucket-Region", "") == var.region
      error_message = "Choose tokenizer_download_models buckets in the runtime's AWS region; the instance cannot reach S3 in another region (S3 answered ${self.status_code}, region \"${lookup(self.response_headers, "X-Amz-Bucket-Region", "unknown")}\" for ${each.key})."
    }
  }
}

data "aws_s3_bucket" "existing_artifacts" {
  count  = local.manage_artifact_bucket ? 0 : 1
  bucket = var.existing_artifact_bucket

  lifecycle {
    postcondition {
      condition     = self.bucket_region == var.region
      error_message = "Choose an artifact bucket in the runtime's AWS region."
    }
  }
}

# Job records and outputs. Anyone who can write under the prefix can submit
# and cancel jobs.
resource "aws_s3_bucket" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket        = local.artifact_bucket
  force_destroy = false
  tags          = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket                  = aws_s3_bucket.artifacts[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket = aws_s3_bucket.artifacts[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket = aws_s3_bucket.artifacts[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket = aws_s3_bucket.artifacts[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn != null ? "aws:kms" : "AES256"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = var.kms_key_arn != null
  }
}

# Versioning keeps an overwritten job record recoverable for a week.
resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket = aws_s3_bucket.artifacts[0].id
  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }
}

data "aws_iam_policy_document" "artifacts_tls" {
  count = local.manage_artifact_bucket ? 1 : 0

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts[0].arn, "${aws_s3_bucket.artifacts[0].arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  count = local.manage_artifact_bucket ? 1 : 0

  bucket = aws_s3_bucket.artifacts[0].id
  policy = data.aws_iam_policy_document.artifacts_tls[0].json

  depends_on = [aws_s3_bucket_public_access_block.artifacts]
}

# The runtime's and the jobs' container output. Docker on the instance ships
# it here (compute.tf); nobody has a shell on the instance, so this is where
# you read it. Encrypted with CloudWatch's own key: using kms_key_arn here
# would need a key policy grant to CloudWatch Logs.
resource "aws_cloudwatch_log_group" "runtime" {
  count = var.cloudwatch_logs ? 1 : 0

  name              = "/fireside/${var.name}"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

# --- The instance's identity -------------------------------------------------

locals {
  manage_runtime_identity = var.existing_instance_profile_name == null
  runtime_role_arn        = local.manage_runtime_identity ? aws_iam_role.runtime[0].arn : data.aws_iam_instance_profile.existing[0].role_arn
}

data "aws_iam_instance_profile" "existing" {
  count = local.manage_runtime_identity ? 0 : 1
  name  = var.existing_instance_profile_name

  lifecycle {
    postcondition {
      condition     = try(length(self.role_arn) > 0, false)
      error_message = "The existing EC2 instance profile must contain a runtime role."
    }
  }
}

data "aws_iam_policy_document" "assume_ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "runtime" {
  count = local.manage_runtime_identity ? 1 : 0

  name               = "${var.name}-runtime"
  description        = "Fireside runtime: Temporal, the training worker and its jobs"
  assume_role_policy = data.aws_iam_policy_document.assume_ec2.json
  tags               = local.tags
}

resource "aws_iam_instance_profile" "runtime" {
  count = local.manage_runtime_identity ? 1 : 0

  name = "${var.name}-runtime"
  role = aws_iam_role.runtime[0].name
  tags = local.tags
}

# Read and write the jobs, read the datasets and the images, get identity
# tokens for Fireworks, and write logs to its own group. Nothing else.
data "aws_iam_policy_document" "runtime" {
  statement {
    sid       = "ListArtifacts"
    actions   = ["s3:ListBucket"]
    resources = [local.artifact_bucket_arn]
    dynamic "condition" {
      for_each = local.manage_artifact_bucket ? [] : [var.artifact_prefix]
      content {
        test     = "StringLike"
        variable = "s3:prefix"
        values   = ["${condition.value}/*"]
      }
    }
  }
  statement {
    sid       = "ReadWriteJobs"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.artifact_bucket_arn}/${var.artifact_prefix}/*"]
  }
  dynamic "statement" {
    for_each = length(var.dataset_buckets) > 0 ? [1] : []
    content {
      sid       = "ReadDatasets"
      actions   = ["s3:GetObject", "s3:ListBucket"]
      resources = flatten([for b in var.dataset_buckets : ["arn:aws:s3:::${b}", "arn:aws:s3:::${b}/*"]])
    }
  }
  # The enabled tokenizers (tokenizer_download_models), which a job stages
  # before it trains: objects under each configured prefix only, and listing
  # limited to those prefixes. A job spec naming another key in the same
  # bucket is refused by S3, whichever path submitted it.
  dynamic "statement" {
    for_each = length(local.tokenizer_sources) > 0 ? [1] : []
    content {
      sid       = "ReadTokenizers"
      actions   = ["s3:GetObject"]
      resources = sort(distinct([for source in local.tokenizer_sources : "arn:aws:s3:::${source.bucket}/${source.prefix}/*"]))
    }
  }
  dynamic "statement" {
    # One statement per bucket: an s3:prefix condition applies to every
    # bucket in its statement's resources.
    for_each = local.tokenizer_prefixes_by_bucket
    content {
      sid       = "ListTokenizers${index(sort(keys(local.tokenizer_prefixes_by_bucket)), statement.key)}"
      actions   = ["s3:ListBucket"]
      resources = ["arn:aws:s3:::${statement.key}"]
      condition {
        test     = "StringLike"
        variable = "s3:prefix"
        # "<prefix>/" and below only, never the bare prefix: that would list
        # sibling names starting with the same characters. The runtime passes
        # an S3 tokenizer as "<prefix>/", so the job lists only that.
        values = sort(distinct([for prefix in statement.value : "${prefix}/*"]))
      }
    }
  }
  # Keyless: the host gets a web identity token for its role
  # (scripts/identity-token.sh) and Fireworks exchanges it for a short-lived
  # key. Its issuer is the account's outbound identity federation issuer, its
  # subject this role's ARN (output wif_identity). Tokens for the Fireworks
  # audience only, without request tags, and at most 300 s.
  statement {
    sid       = "FireworksWorkloadIdentityToken"
    actions   = ["sts:GetWebIdentityToken"]
    resources = ["*"]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "sts:IdentityTokenAudience"
      values   = [var.wif_audience]
    }
    condition {
      test     = "Null"
      variable = "sts:IdentityTokenAudience"
      values   = ["false"]
    }
    condition {
      test     = "NumericLessThanEquals"
      variable = "sts:DurationSeconds"
      values   = ["300"]
    }
  }
  dynamic "statement" {
    for_each = var.api_tls_secret_arn != null ? [1] : []
    content {
      sid       = "ReadApiTls"
      actions   = ["secretsmanager:GetSecretValue"]
      resources = [var.api_tls_secret_arn]
    }
  }
  dynamic "statement" {
    for_each = length(var.ecr_repository_arns) > 0 ? [1] : []
    content {
      sid       = "EcrToken"
      actions   = ["ecr:GetAuthorizationToken"]
      resources = ["*"]
    }
  }
  dynamic "statement" {
    for_each = length(var.ecr_repository_arns) > 0 ? [1] : []
    content {
      sid       = "PullImages"
      actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
      resources = var.ecr_repository_arns
    }
  }
  dynamic "statement" {
    for_each = var.kms_key_arn != null ? [1] : []
    content {
      sid       = "UseKey"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.kms_key_arn]
    }
  }
  dynamic "statement" {
    for_each = var.cloudwatch_logs ? [1] : []
    content {
      sid       = "WriteLogs"
      actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      resources = ["${aws_cloudwatch_log_group.runtime[0].arn}:log-stream:*"]
    }
  }
}

resource "aws_iam_role_policy" "runtime" {
  count = local.manage_runtime_identity ? 1 : 0

  name   = "fireside-runtime"
  role   = aws_iam_role.runtime[0].id
  policy = data.aws_iam_policy_document.runtime.json
}

# Who may submit and cancel jobs: write job.json and cancel.json, read the rest.
data "aws_iam_policy_document" "submitters" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [local.artifact_bucket_arn]
    dynamic "condition" {
      for_each = local.manage_artifact_bucket ? [] : [var.artifact_prefix]
      content {
        test     = "StringLike"
        variable = "s3:prefix"
        values   = ["${condition.value}/*"]
      }
    }
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${local.artifact_bucket_arn}/${var.artifact_prefix}/*"]
  }
  # With a KMS key, the bucket encrypts with it by default: writing job.json
  # needs GenerateDataKey, reading job records needs Decrypt.
  dynamic "statement" {
    for_each = var.kms_key_arn != null ? [1] : []
    content {
      sid       = "UseKey"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.kms_key_arn]
    }
  }
}

resource "aws_iam_policy" "submitters" {
  count = length(var.job_submitter_role_names) > 0 ? 1 : 0

  name        = "${var.name}-job-submitters"
  description = "Submit and cancel Fireside training jobs"
  policy      = data.aws_iam_policy_document.submitters.json
  tags        = local.tags
}

resource "aws_iam_role_policy_attachment" "submitters" {
  for_each = var.job_submitter_role_names

  role       = each.value
  policy_arn = aws_iam_policy.submitters[0].arn
}

# Without CloudWatch Logs the runtime's and the jobs' output stay in the
# instance's journal, and nobody has a shell to read it. A warning, not an
# error: it is your choice to make.
check "logs_are_readable" {
  assert {
    condition     = var.cloudwatch_logs
    error_message = "cloudwatch_logs is off: nobody can read the runtime's or the jobs' output (the instance has no shell access). Only boot_log_command's console remains."
  }
}
