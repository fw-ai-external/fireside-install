# The runtime's Gateway API (runtime/api) on the instance's private address, for
# callers in the listed ranges only. The instance has no public address, so
# the API is never on the internet; the ranges keep it to the networks you
# name. A security group of its own, added to the instance's.
#
# A changed configuration replaces the instance (compute.tf), so with the API
# on, the instance's primary network interface is a resource of its own: it
# outlives each instance and keeps the API's address.
#
# Clients reach the API by a host name, never by address: it is the name a TLS
# certificate will be issued for. The customer brings it (api_hostname), or,
# for a runtime Fireworks hosts in its own account, it is <name>.<the domain of
# Fireworks' zone>. With api_dns_zone_id, its A record goes into that private
# hosted zone; no public DNS, and no zone of this module's own.

locals {
  api_on         = var.api_port != null
  own_eni        = local.api_on || var.own_network_interface
  api_ingress    = local.api_on && length(var.api_allowed_cidrs) > 0
  api_dns_record = local.api_on && var.api_dns_zone_id != null
  api_hostname = !local.api_on ? null : (
    var.api_hostname_provider == "fireworks"
    ? "${var.name}.${trimsuffix(data.aws_route53_zone.api[0].name, ".")}"
    : var.api_hostname
  )
}

data "aws_subnet" "runtime" {
  count = local.api_ingress ? 1 : 0

  id = var.subnet_id
}

resource "aws_security_group" "api" {
  count = local.api_ingress ? 1 : 0

  name        = "${var.name}-api"
  description = "Fireside runtime: the Gateway API from the allowed ranges"
  vpc_id      = data.aws_subnet.runtime[0].vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-api" })
}

resource "aws_vpc_security_group_ingress_rule" "api" {
  for_each = local.api_ingress ? toset(var.api_allowed_cidrs) : toset([])

  security_group_id = aws_security_group.api[0].id
  description       = "Fireside runtime Gateway API"
  ip_protocol       = "tcp"
  from_port         = var.api_port
  to_port           = var.api_port
  cidr_ipv4         = each.value
}

resource "aws_network_interface" "runtime" {
  count = local.own_eni ? 1 : 0

  description     = local.api_on ? "Fireside runtime: a fixed private address for the Gateway API" : "Fireside runtime"
  subnet_id       = var.subnet_id
  security_groups = concat(var.security_group_ids, aws_security_group.api[*].id)
  tags            = merge(local.tags, { Name = var.name })
}

data "aws_route53_zone" "api" {
  count = local.api_dns_record ? 1 : 0

  zone_id = var.api_dns_zone_id
}

resource "aws_route53_record" "api" {
  count = local.api_dns_record ? 1 : 0

  zone_id = data.aws_route53_zone.api[0].zone_id
  name    = local.api_hostname
  type    = "A"
  ttl     = 300
  records = [aws_network_interface.runtime[0].private_ip]

  lifecycle {
    # The provider's read sets private_zone from the zone (it is null only
    # under a mocked provider, which cannot set it).
    precondition {
      condition     = data.aws_route53_zone.api[0].private_zone != false
      error_message = "api_dns_zone_id must be a private hosted zone: the API's address stays out of public DNS."
    }
    precondition {
      condition     = local.api_hostname == trimsuffix(data.aws_route53_zone.api[0].name, ".") || endswith(local.api_hostname, ".${trimsuffix(data.aws_route53_zone.api[0].name, ".")}")
      error_message = "api_hostname must be inside api_dns_zone_id's domain."
    }
  }
}

check "api_is_reachable" {
  assert {
    condition     = !local.api_on || length(var.api_allowed_cidrs) > 0
    error_message = "api_port is set and api_allowed_cidrs is empty, so this module adds no ingress rule: the API is reachable only if one of security_group_ids allows its port."
  }
}
