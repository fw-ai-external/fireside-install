# Route 53 Resolver DNS Firewall: the VPC resolves only the names the runtime
# needs, and answers NXDOMAIN to everything else.
#
# DNS through the Route 53 Resolver (the VPC's .2 address) is not seen by the
# security group or the Network Firewall, so without this a job could carry
# data out in queries to a zone of its own (<data>.attacker.example). The DNS
# Firewall sits in the Resolver itself, so it holds even if the VM is
# compromised. It does not see a query sent straight to another resolver; the
# security group and the Network Firewall drop those (port 53 is not 443).
#
# Allowed, and why:
#   - The Fireworks API hosts (runtime/fireworksgate/allowlist.json), the
#     same list the Network Firewall enforces.
#   - amazonaws.com and its subdomains: the VPC endpoints' private DNS (STS,
#     Secrets Manager, ECR, CloudWatch Logs), S3 through the gateway endpoint
#     (bucket, regional and dualstack names), ECR image pulls from any region,
#     and Amazon Linux's package repositories (al2023-repos-<region>-...s3.
#     dualstack.<region>.amazonaws.com). Their authoritative servers are AWS's,
#     so a query there reaches no one else's.
#   - *.internal: the instance's own names (ip-10-....ec2.internal,
#     *.<region>.compute.internal), answered by the Resolver.
#   - Hugging Face's hosts with allow_hugging_face, as on the Network Firewall.
#   - dns_allowed_domains, for anything a deployment adds (a registry or
#     bucket host of its own).
#
# Not allowed, so NXDOMAIN: reverse lookups (in-addr.arpa: a block's owner
# would see the query), NTP pools (the instance uses Amazon Time Sync,
# 169.254.169.123, which needs no name) and everything else.

locals {
  dns_allowed_domains = distinct(concat(
    local.api_allowlist.hosts,
    ["amazonaws.com", "*.amazonaws.com", "*.internal"],
    var.allow_hugging_face ? local.hugging_face_hosts : [],
    var.dns_allowed_domains,
  ))
}

resource "aws_route53_resolver_firewall_domain_list" "allowed" {
  count = var.dns_firewall ? 1 : 0

  name    = "${var.name}-dns-allowed"
  domains = local.dns_allowed_domains
  tags    = local.tags
}

resource "aws_route53_resolver_firewall_domain_list" "everything" {
  count = var.dns_firewall ? 1 : 0

  name    = "${var.name}-dns-everything"
  domains = ["*"]
  tags    = local.tags
}

resource "aws_route53_resolver_firewall_rule_group" "this" {
  count = var.dns_firewall ? 1 : 0

  name = "${var.name}-dns"
  tags = local.tags
}

# Lower priority first: allowed names, then NXDOMAIN for the rest.
resource "aws_route53_resolver_firewall_rule" "allow" {
  count = var.dns_firewall ? 1 : 0

  name                    = "allowed"
  action                  = "ALLOW"
  firewall_domain_list_id = aws_route53_resolver_firewall_domain_list.allowed[0].id
  firewall_rule_group_id  = aws_route53_resolver_firewall_rule_group.this[0].id
  priority                = 100
  # An allowed name may CNAME elsewhere (an AWS or CDN name); follow it. The
  # chain starts at a name whose owner is trusted, so it ends at one they chose.
  firewall_domain_redirection_action = "TRUST_REDIRECTION_DOMAIN"
}

resource "aws_route53_resolver_firewall_rule" "block" {
  count = var.dns_firewall ? 1 : 0

  name                    = "everything-else"
  action                  = "BLOCK"
  block_response          = "NXDOMAIN"
  firewall_domain_list_id = aws_route53_resolver_firewall_domain_list.everything[0].id
  firewall_rule_group_id  = aws_route53_resolver_firewall_rule_group.this[0].id
  priority                = 200
}

# Fail closed: if the DNS Firewall cannot answer, the Resolver refuses the
# query rather than resolve it unchecked. DISABLED is also AWS's default, so
# manage_dns_firewall_config = false (the release e2e, whose deployer may not
# change a VPC's config) leaves it fail-closed unless someone changed it.
resource "aws_route53_resolver_firewall_config" "this" {
  count = var.dns_firewall && var.manage_dns_firewall_config ? 1 : 0

  resource_id        = aws_vpc.this.id
  firewall_fail_open = "DISABLED"
}

resource "aws_route53_resolver_firewall_rule_group_association" "this" {
  count = var.dns_firewall ? 1 : 0

  name                   = "${var.name}-dns"
  firewall_rule_group_id = aws_route53_resolver_firewall_rule_group.this[0].id
  vpc_id                 = aws_vpc.this.id
  priority               = 101
  # Off, so that dns_firewall = false removes it in one apply. Changing it
  # needs route53resolver permissions, which the runtime's role does not have.
  mutation_protection = "DISABLED"
  tags                = local.tags

  # Both rules exist before the group applies to the VPC, so there is never a
  # moment where the block rule is on and the allow rule is not.
  depends_on = [
    aws_route53_resolver_firewall_rule.allow,
    aws_route53_resolver_firewall_rule.block,
  ]
}

# --- Query logs ----------------------------------------------------------------
#
# Every query and the firewall's answer (firewall_rule_action BLOCK for an
# NXDOMAIN it gave): the first place to look when a name doesn't resolve.

resource "aws_cloudwatch_log_group" "dns" {
  count = var.dns_firewall && var.flow_logs ? 1 : 0

  name              = "/fireside/${var.name}/dns-queries"
  retention_in_days = var.flow_log_retention_days
  tags              = local.tags
}

resource "aws_route53_resolver_query_log_config" "this" {
  count = var.dns_firewall && var.flow_logs ? 1 : 0

  name            = "${var.name}-dns"
  destination_arn = aws_cloudwatch_log_group.dns[0].arn
  tags            = local.tags
}

resource "aws_route53_resolver_query_log_config_association" "this" {
  count = var.dns_firewall && var.flow_logs ? 1 : 0

  resolver_query_log_config_id = aws_route53_resolver_query_log_config.this[0].id
  resource_id                  = aws_vpc.this.id
}
