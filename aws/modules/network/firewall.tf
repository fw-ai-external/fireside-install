# AWS Network Firewall: the Fireworks API allowlist, enforced outside the VM.
#
# Traffic from the runtime's subnet that is not for an AWS API (those use the
# VPC endpoints) is routed through the firewall, then the NAT gateway. The
# firewall decrypts the runtime's HTTPS (TLS inspection, TCP 443 from the
# runtime's subnet) with a CA that only the runtime's gate trusts
# (tls_inspection_ca_pem, passed to runtime-vm's extra_ca_pem), and drops:
#
#   1. TLS whose server name (SNI) is not a Fireworks host (or Hugging Face's
#      with allow_hugging_face). The firewall checks the upstream certificate
#      against the SNI, so this ties the connection to a real Fireworks host;
#      without it a client could send Host: api.fireworks.ai to any server.
#   2. HTTP/2: its request line is not checked here, so the firewall fails
#      closed rather than let it through unread. The gate speaks HTTP/1.1.
#   3. HTTP with no Host header, or to any host but the allowed ones.
#   4. A request to the Fireworks API whose method, path and (for a write)
#      query are not in runtime/fireworksgate/allowlist.json or host_rules
#      (the runtime host's release-registry token mint).
#   5. With allow_hugging_face, any method on Hugging Face but GET and HEAD.
#   6. TCP that is not HTTP once its protocol is known.
#
# Only drop rules decide, and there is no default drop. A Suricata `pass` on a
# TCP connection passes the whole connection, so a second request on a
# kept-alive connection would go unchecked; drop rules are evaluated on every
# request. A default drop (aws:drop_established*) drops whatever no `pass`
# rule matched, which is every allowed request here, so rule 6 takes its place.

locals {
  # The list the runtime's gate enforces on the VM, read from the same file.
  api_allowlist = jsondecode(file("${path.module}/allowlist.json"))

  # Each allowlist line as "METHOD PATH[?QUERY]", in RE2/PCRE. The path regex is
  # stricter than the gate's pattern, since the firewall cannot run the gate's
  # other checks: "*" is one name that does not start with a dot (so never "."
  # or ".."), and a trailing "/**" is any number of such names, ":" allowed.
  # No "%" anywhere, no ";", no empty segment. "/" is escaped for Suricata's
  # /.../ pcre.
  #
  # Queries, as in the gate (allowlist.json "query"): GET and HEAD may carry
  # any; another method only its rule's names (camelCase or snake_case, any
  # case), each as name=value; "*" any. So a rule with both kinds of method
  # becomes two alternatives.
  api_name      = "[A-Za-z0-9_~-][A-Za-z0-9_.~-]*"
  api_below     = "(?:\\/[A-Za-z0-9_~-][A-Za-z0-9_.~:=,@+-]*)*\\/?"
  api_any_query = "(?:\\?[^ ]*)?"
  # Requests only the runtime host sends, kept out of allowlist.json, which
  # the gate on the VM enforces for the jobs, so the jobs' list doesn't change
  # (infra/gcp/network has the same rule). Unlike GCP's proxy, this firewall
  # sees the instance's address only, so it cannot tell the host from a job
  # that skips the gate; the token such a call returns reads only the release
  # images the account is entitled to. These come last.
  host_rules = [
    { methods = ["POST"], path = "/v1/accounts/*:generateWorkloadIdentityToken", use = "runtime host, fireside_registry: mint the token that reads the release ECR (fireside-ecr-login.sh)" },
  ]
  api_rule_parts = [for r in concat(local.api_allowlist.rules, local.host_rules) : {
    path = format("%s%s",
      replace(replace(replace(trimsuffix(r.path, "/**"), ".", "\\."), "/", "\\/"), "*", local.api_name),
      endswith(r.path, "/**") ? local.api_below : "",
    )
    any_method  = contains(r.methods, "*")
    reads       = [for m in r.methods : m if contains(["GET", "HEAD"], m)]
    writes      = [for m in r.methods : m if !contains(["GET", "HEAD", "*"], m)]
    query_any   = contains(try(r.query, []), "*")
    query_names = join("|", distinct(flatten([for q in try(r.query, []) : [q, lower(replace(q, "/([A-Z])/", "_$1"))] if q != "*"])))
  }]
  api_lines = flatten([for r in local.api_rule_parts : r.any_method ? [
    format("[A-Z]+ %s%s", r.path, r.query_any ? local.api_any_query : ""),
    ] : concat(
    length(r.reads) > 0 ? [format("(?:%s) %s%s", join("|", r.reads), r.path, local.api_any_query)] : [],
    length(r.writes) > 0 ? [format("(?:%s) %s%s", join("|", r.writes), r.path,
      r.query_any ? local.api_any_query : (r.query_names == "" ? "" : format("(?:\\?(?i:%s)=[^&\\; ]*(?:&(?i:%s)=[^&\\; ]*)*)?", r.query_names, r.query_names)),
    )] : [],
  )])
  # The whole request line: method, path and query, then HTTP/1.1 (which
  # requires a Host header; HTTP/1.0 does not).
  api_request_line = format("^(?:%s) HTTP\\/1\\.1$", join("|", local.api_lines))

  fireworks_hosts_re = join("|", [for h in local.api_allowlist.hosts : replace(h, ".", "\\.")])
  hugging_face_hosts = ["huggingface.co", "*.huggingface.co", "hf.co", "*.hf.co"]
  hugging_face_re    = "(?:[a-z0-9-]+\\.)*huggingface\\.co|(?:[a-z0-9-]+\\.)*hf\\.co"
  allowed_hosts_re = join("|", concat(
    [local.fireworks_hosts_re],
    var.allow_hugging_face ? [local.hugging_face_re] : [],
  ))

  firewall_rules = join("\n", concat([
    "drop tls $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: TLS server name not allowed\"; flow:to_server; tls.sni; pcre:!\"/^(?:${local.allowed_hosts_re})$/i\"; sid:1000005; rev:1;)",
    "drop http2 $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: HTTP/2 refused, its requests are not checked\"; flow:to_server; sid:1000001; rev:1;)",
    "drop http $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: no Host header\"; flow:to_server; http.header_names; content:!\"|0d 0a|Host|0d 0a|\"; nocase; sid:1000006; rev:1;)",
    "drop http $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: host not allowed\"; flow:to_server; http.host; pcre:!\"/^(?:${local.allowed_hosts_re})(?::443)?$/\"; sid:1000002; rev:1;)",
    "drop http $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: Fireworks call not on the allowlist\"; flow:to_server; http.host; pcre:\"/^(?:${local.fireworks_hosts_re})(?::443)?$/\"; http.request_line; pcre:!\"/${local.api_request_line}/\"; sid:1000003; rev:3;)",
    ], var.allow_hugging_face ? [
    "drop http $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: Hugging Face is read-only\"; flow:to_server; http.host; pcre:\"/^(?:${local.hugging_face_re})(?::443)?$/\"; http.method; pcre:!\"/^(?:GET|HEAD)$/\"; sid:1000007; rev:1;)",
    ] : [], [
    "drop tcp $HOME_NET any -> $EXTERNAL_NET any (msg:\"fireside: not HTTP\"; flow:to_server,established; app-layer-protocol:!http; sid:1000008; rev:1;)",
  ]))

  generate_ca       = var.inspection_ca_certificate_arn == null
  inspection_ca_arn = local.generate_ca ? aws_acm_certificate.inspection[0].arn : var.inspection_ca_certificate_arn
  inspection_ca_pem = local.generate_ca ? tls_self_signed_cert.inspection[0].cert_pem : var.inspection_ca_pem

  # The firewall's endpoint in its subnet, which the route tables point at.
  firewall_endpoint = one(flatten([
    for s in aws_networkfirewall_firewall.this.firewall_status[0].sync_states : [for a in s.attachment : a.endpoint_id]
  ]))
}

# --- The firewall's subnet ---------------------------------------------------

resource "aws_subnet" "firewall" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.firewall_subnet_cidr
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = false
  tags                    = merge(local.tags, { Name = "${var.name}-firewall" })
}

# What the firewall lets through goes on to the NAT gateway.
resource "aws_route_table" "firewall" {
  vpc_id = aws_vpc.this.id
  tags   = merge(local.tags, { Name = "${var.name}-firewall" })

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.this.id
  }
}

resource "aws_route_table_association" "firewall" {
  subnet_id      = aws_subnet.firewall.id
  route_table_id = aws_route_table.firewall.id
}

# --- TLS inspection CA ---------------------------------------------------------
#
# Generated here unless you bring your own (inspection_ca_certificate_arn): the
# private key is then in Terraform state, so whoever can read the state can
# impersonate the Fireworks API to this VPC. Protect the state accordingly, or
# import a CA into ACM yourself.

resource "tls_private_key" "inspection" {
  count = local.generate_ca ? 1 : 0

  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "inspection" {
  count = local.generate_ca ? 1 : 0

  private_key_pem       = tls_private_key.inspection[0].private_key_pem
  is_ca_certificate     = true
  validity_period_hours = var.inspection_ca_validity_hours
  # Network Firewall requires digital_signature on an ECDSA CA.
  allowed_uses = ["cert_signing", "crl_signing", "digital_signature"]

  subject {
    organization = "Fireside"
    common_name  = "${var.name} egress inspection"
  }
}

resource "aws_acm_certificate" "inspection" {
  count = local.generate_ca ? 1 : 0

  private_key      = tls_private_key.inspection[0].private_key_pem
  certificate_body = tls_self_signed_cert.inspection[0].cert_pem
  tags             = merge(local.tags, { Name = "${var.name}-egress-inspection" })
}

check "own_ca_has_its_pem" {
  assert {
    condition     = local.generate_ca || var.inspection_ca_pem != null
    error_message = "inspection_ca_certificate_arn needs inspection_ca_pem: the runtime's gate must trust the CA."
  }
}

resource "aws_networkfirewall_tls_inspection_configuration" "this" {
  name        = "${var.name}-egress"
  description = "Decrypt the runtime's HTTPS to check it against the Fireworks API allowlist."
  tags        = local.tags

  tls_inspection_configuration {
    server_certificate_configuration {
      certificate_authority_arn = local.inspection_ca_arn

      # Fireworks' own certificate must be valid and not revoked.
      check_certificate_revocation_status {
        revoked_status_action = "REJECT"
        unknown_status_action = "PASS"
      }

      scope {
        protocols = [6]
        source {
          address_definition = var.private_subnet_cidr
        }
        destination {
          address_definition = "0.0.0.0/0"
        }
        source_ports {
          from_port = 0
          to_port   = 65535
        }
        destination_ports {
          from_port = 443
          to_port   = 443
        }
      }
    }
  }
}

# --- Rules and policy --------------------------------------------------------

resource "aws_networkfirewall_rule_group" "allowlist" {
  name        = "${var.name}-fireworks-allowlist"
  description = "The Fireworks API allowlist (runtime/fireworksgate/allowlist.json)."
  type        = "STATEFUL"
  capacity    = 100
  tags        = local.tags

  rule_group {
    rule_variables {
      ip_sets {
        key = "HOME_NET"
        ip_set {
          definition = [var.private_subnet_cidr]
        }
      }
    }

    rules_source {
      rules_string = local.firewall_rules
    }

    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
  }
}

resource "aws_networkfirewall_firewall_policy" "this" {
  name = "${var.name}-egress"
  tags = local.tags

  firewall_policy {
    stateless_default_actions          = ["aws:forward_to_sfe"]
    stateless_fragment_default_actions = ["aws:forward_to_sfe"]
    tls_inspection_configuration_arn   = aws_networkfirewall_tls_inspection_configuration.this.arn

    # No default drop: it would drop every allowed request, since no `pass`
    # rule matches them. The rules drop what is not allowed (see the top).

    stateful_engine_options {
      rule_order              = "STRICT_ORDER"
      stream_exception_policy = "REJECT"
    }

    stateful_rule_group_reference {
      priority     = 100
      resource_arn = aws_networkfirewall_rule_group.allowlist.arn
    }
  }
}

resource "aws_networkfirewall_firewall" "this" {
  name                = var.name
  firewall_policy_arn = aws_networkfirewall_firewall_policy.this.arn
  vpc_id              = aws_vpc.this.id
  tags                = local.tags

  subnet_mapping {
    subnet_id = aws_subnet.firewall.id
  }
}

# --- Logs ----------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "firewall" {
  for_each = var.flow_logs ? toset(["alert", "flow", "tls"]) : toset([])

  name              = "/fireside/${var.name}/firewall-${each.key}"
  retention_in_days = var.flow_log_retention_days
  tags              = local.tags
}

resource "aws_networkfirewall_logging_configuration" "this" {
  count = var.flow_logs ? 1 : 0

  firewall_arn = aws_networkfirewall_firewall.this.arn

  logging_configuration {
    dynamic "log_destination_config" {
      # TLS: why a connection was reset (unknown CA, a name that doesn't match).
      for_each = { ALERT = "alert", FLOW = "flow", TLS = "tls" }
      content {
        log_type             = log_destination_config.key
        log_destination_type = "CloudWatchLogs"
        log_destination = {
          logGroup = aws_cloudwatch_log_group.firewall[log_destination_config.value].name
        }
      }
    }
  }
}
