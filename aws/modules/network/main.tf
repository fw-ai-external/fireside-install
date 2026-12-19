# A VPC for the Fireside runtime: the AWS counterpart of infra/gcp/network.
# One private subnet for the runtime (no public addresses), reaching AWS APIs
# through VPC endpoints (PrivateLink, and the S3 gateway endpoint). Everything
# else goes through an AWS Network Firewall, then a NAT gateway. The runtime's
# security group allows no ingress and egress on TCP 443 only.
#
# The firewall enforces the Fireworks API allowlist
# (runtime/fireworksgate/allowlist.json, the list the runtime's gate also
# enforces on the VM) by host, method, path and a write's query. To read them
# it decrypts the runtime's HTTPS (TLS inspection) with a CA that only the gate
# trusts. It runs outside the VM, so the list holds even if the VM is
# compromised. See firewall.tf.
#
# DNS through the Route 53 Resolver, which neither the security group nor the
# firewall sees, goes through a Route 53 Resolver DNS Firewall: it resolves
# only the Fireworks API hosts, AWS's own names and the instance's, and
# answers NXDOMAIN to the rest. See dns_firewall.tf.
#
# What it does not stop: an allowed Fireworks call to another Fireworks
# account with that account's key.

data "aws_region" "current" {}

data "aws_caller_identity" "current" {}

locals {
  tags = merge({ app = var.name }, var.tags)
}

resource "aws_vpc" "this" {
  cidr_block = var.vpc_cidr
  # Interface endpoints' private DNS needs both.
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(local.tags, { Name = var.name })
}

# The VPC's default security group allows traffic between its members; nothing
# here uses it, so leave it with no rules at all. AWS makes it untagged, so a
# role that may change only tagged resources (the release e2e's) can't adopt
# it: manage_default_security_group = false leaves it as AWS made it, unused.
resource "aws_default_security_group" "this" {
  count = var.manage_default_security_group ? 1 : 0

  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-default-unused" })
}

# Existing states hold it without an index; keep it at its address.
moved {
  from = aws_default_security_group.this
  to   = aws_default_security_group.this[0]
}

resource "aws_subnet" "private" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.private_subnet_cidr
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = false
  tags                    = merge(local.tags, { Name = "${var.name}-private" })
}

# Holds only the NAT gateway.
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.public_subnet_cidr
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = false
  tags                    = merge(local.tags, { Name = "${var.name}-nat" })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = var.name })
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = merge(local.tags, { Name = "${var.name}-nat" })
}

resource "aws_nat_gateway" "this" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id
  tags          = merge(local.tags, { Name = var.name })

  depends_on = [aws_internet_gateway.this]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-nat" })

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  # Replies to the runtime go back through the firewall: it sees both
  # directions of every flow.
  route {
    cidr_block      = var.private_subnet_cidr
    vpc_endpoint_id = local.firewall_endpoint
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-private" })

  # Everything that is not an AWS API goes through the firewall.
  route {
    cidr_block      = "0.0.0.0/0"
    vpc_endpoint_id = local.firewall_endpoint
  }
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

# --- AWS APIs without the internet ------------------------------------------

# S3 through the gateway endpoint: free, and keeps bucket traffic off the NAT.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  policy            = local.s3_endpoint_policy
  tags              = merge(local.tags, { Name = "${var.name}-s3" })
}

# The endpoints are a way out the firewall doesn't see. With
# restrict_endpoints they reach only endpoint_accounts' resources (this
# account by default), so a compromised VM cannot write to a bucket, log group,
# secret or registry of someone else's with someone else's credentials. Reads
# AWS itself needs stay open: Amazon Linux's package repositories and ECR's
# layer storage (S3), and image pulls from any registry (ECR).
locals {
  endpoint_accounts = coalescelist(var.endpoint_accounts, [data.aws_caller_identity.current.account_id])
  region            = data.aws_region.current.region
  # Null: the endpoint's default policy (full access).
  s3_endpoint_policy          = var.restrict_endpoints ? data.aws_iam_policy_document.s3_endpoint.json : null
  interface_endpoint_policies = { for k, d in data.aws_iam_policy_document.interface_endpoint : k => d.json }
}

data "aws_iam_policy_document" "s3_endpoint" {
  statement {
    sid       = "OwnAccounts"
    actions   = ["*"]
    resources = ["*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = local.endpoint_accounts
    }
  }
  statement {
    sid     = "AwsOwnedReads"
    actions = ["s3:GetObject"]
    resources = [
      "arn:aws:s3:::al2023-repos-${local.region}-de612dc2/*",
      "arn:aws:s3:::prod-${local.region}-starport-layer-bucket/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}

data "aws_iam_policy_document" "interface_endpoint" {
  for_each = var.restrict_endpoints ? setsubtract(var.interface_endpoints, ["sts"]) : toset([])

  statement {
    sid       = "OwnAccounts"
    actions   = ["*"]
    resources = ["*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = local.endpoint_accounts
    }
  }
  dynamic "statement" {
    for_each = startswith(each.value, "ecr.") ? [1] : []
    content {
      sid = "PullFromAnyRegistry"
      actions = [
        "ecr:GetAuthorizationToken",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer",
        "ecr:BatchCheckLayerAvailability",
      ]
      resources = ["*"]
      principals {
        type        = "*"
        identifiers = ["*"]
      }
    }
  }
}

resource "aws_security_group" "endpoints" {
  name        = "${var.name}-endpoints"
  description = "HTTPS from the VPC to its interface endpoints"
  vpc_id      = aws_vpc.this.id
  tags        = merge(local.tags, { Name = "${var.name}-endpoints" })
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_https" {
  security_group_id = aws_security_group.endpoints.id
  description       = "HTTPS from the VPC"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.vpc_cidr
}

# Secrets Manager, ECR, STS and CloudWatch Logs, by default.
resource "aws_vpc_endpoint" "interface" {
  for_each = var.interface_endpoints

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${data.aws_region.current.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private.id]
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true
  # STS keeps the default (full access): credentials alone reach nothing,
  # since every other way out is restricted.
  policy = lookup(local.interface_endpoint_policies, each.value, null)
  tags   = merge(local.tags, { Name = "${var.name}-${each.value}" })
}

# --- The runtime's security group -------------------------------------------

# No ingress: nobody connects to the runtime, and it has no shell access of
# any kind. Egress is HTTPS only. The VPC's DNS
# resolver, the instance metadata service and Amazon Time Sync are not subject
# to security groups.
resource "aws_security_group" "runtime" {
  name        = "${var.name}-runtime"
  description = "Fireside runtime: no ingress, HTTPS egress only"
  vpc_id      = aws_vpc.this.id
  tags        = merge(local.tags, { Name = "${var.name}-runtime" })
}

resource "aws_vpc_security_group_egress_rule" "runtime_https" {
  security_group_id = aws_security_group.runtime.id
  description       = "HTTPS: AWS APIs through the endpoints, the rest through the firewall"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# --- Flow logs ---------------------------------------------------------------

resource "aws_cloudwatch_log_group" "flow" {
  count = var.flow_logs ? 1 : 0

  name              = "/fireside/${var.name}/vpc-flow"
  retention_in_days = var.flow_log_retention_days
  tags              = local.tags
}

data "aws_iam_policy_document" "flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "flow" {
  count = var.flow_logs ? 1 : 0

  name               = "${var.name}-vpc-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.flow_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "flow_write" {
  count = var.flow_logs ? 1 : 0

  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
    resources = ["${aws_cloudwatch_log_group.flow[0].arn}:*"]
  }
}

resource "aws_iam_role_policy" "flow" {
  count = var.flow_logs ? 1 : 0

  name   = "write-flow-logs"
  role   = aws_iam_role.flow[0].id
  policy = data.aws_iam_policy_document.flow_write[0].json
}

resource "aws_flow_log" "this" {
  count = var.flow_logs ? 1 : 0

  vpc_id          = aws_vpc.this.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.flow[0].arn
  iam_role_arn    = aws_iam_role.flow[0].arn
  tags            = local.tags
}
