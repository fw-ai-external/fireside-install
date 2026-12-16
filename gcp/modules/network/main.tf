# A VPC for the job service: one subnet, no external addresses, and no way out
# but two. Google APIs go through Private Google Access (the
# private.googleapis.com VIP, with private DNS so their names resolve to it).
# Everything else goes through a Secure Web Proxy; the firewall lets the VMs
# reach the proxy and the VIP and denies all other egress (logged when
# traffic_logs is on). There is no ingress at all: no SSH, no IAP.
#
# The proxy enforces the Fireworks API allowlist itself
# (runtime/fireworksgate/allowlist.json, the list the runtime's gate also
# enforces on the VM): it decrypts traffic to the Fireworks hosts with a CA
# this module creates, and lets a request through only if its method, path and
# (for a write) query fit the list. Because the proxy runs outside the VM,
# the list holds even if the VM is compromised. The proxy's path checks are
# coarser than the gate's (no regexes; see api_rules below), so the gate on the
# VM still does the exact match. With allow_hugging_face it
# also lets through Hugging Face's hosts, without decrypting them.
#
# DNS is allowlisted too (dns_allowlist): a Cloud DNS response policy lets the
# VMs resolve only the Google zones above, Compute Engine's .internal names,
# and the hosts the proxy lets through. Every other name gets a local answer
# with no address, so a lookup of <data>.attacker.example never leaves Google's
# resolver.
#
# What this does not stop: the Google APIs VIP is open to any Google API
# (a compromised VM can write to someone else's bucket with someone else's
# credentials), and an allowed Fireworks call can carry data to any Fireworks
# account. Closing the first needs restricted.googleapis.com with a VPC Service
# Controls perimeter; the second, tying calls to the customer's account.
#
# Ported from fw-ai/cd-rom-prototype (cdrom-prototype/network.tf); the proxy is
# the CD-ROM Security Review's outbound decision.

locals {
  # private.googleapis.com reaches every Google API. restricted.googleapis.com
  # reaches only the APIs VPC Service Controls supports, and is what a project
  # inside a perimeter uses (google_apis_vip).
  google_vip = {
    private = {
      host  = "private.googleapis.com"
      range = "199.36.153.8/30"
      ips   = ["199.36.153.8", "199.36.153.9", "199.36.153.10", "199.36.153.11"]
    }
    restricted = {
      host  = "restricted.googleapis.com"
      range = "199.36.153.4/30"
      ips   = ["199.36.153.4", "199.36.153.5", "199.36.153.6", "199.36.153.7"]
    }
  }[var.google_apis_vip]
  google_vip_range = local.google_vip.range
  google_vip_ips   = local.google_vip.ips
  google_zones = {
    googleapis = "googleapis.com."
    pkg-dev    = "pkg.dev."
    gcr-io     = "gcr.io."
  }

  apis = var.enable_apis ? toset([
    "compute.googleapis.com",
    "dns.googleapis.com",
    "networksecurity.googleapis.com",
    "networkservices.googleapis.com",
    "privateca.googleapis.com",
  ]) : toset([])

  # The Secure Web Proxy's address in the subnet, by default near its top
  # (GCP reserves the last two), away from the addresses VMs are given first.
  proxy_address = coalesce(var.egress_proxy_address, cidrhost(var.subnet_cidr, -3))
  # What the proxy listens on for CONNECT. TLS runs inside the tunnel, client
  # to Fireworks; the connection to the proxy itself is plain HTTP.
  proxy_port = 443

  # Hugging Face's site and the CDN and Xet storage hosts its downloads
  # redirect to. Off unless allow_hugging_face.
  hugging_face_hosts = ["huggingface.co", "*.huggingface.co", "hf.co", "*.hf.co"]

  # The Fireworks API allowlist, shared with the runtime's gate. Each rule
  # becomes a proxy rule on the decrypted request: its methods, its path, and
  # for a write its query.
  #
  # Secure Web Proxy allows at most 5 regexes in a policy, of at most 100
  # characters each, and the list has 24 rules. So the matchers use no
  # regexes: only ==, startsWith, endsWith and contains. That is coarser than
  # the gate (runtime/fireworksgate), which keeps the exact checks. Where the
  # two can't be told apart, the proxy lets a call the runtime makes through:
  #   - The proxy's request.path carries the query ("/v1/accounts?pageSize=2"):
  #     release e2e run 48836365807 saw that GET refused by a rule that was
  #     request.path == '/v1/accounts'. So every path check also takes the
  #     path followed by "?" and a query. The query never satisfies a path
  #     check: the text a "*" path must contain or end with must not be in
  #     the query, and the guards below apply to the query too. So a request
  #     whose query contains ":", "/.", "//", one of the escapes below, or the
  #     text of its rule's path, is refused.
  #   - A path with no "*" must be equal to the rule's path.
  #   - A "*" can't be checked to be one name: the proxy checks the text before
  #     the first "*" (startsWith), after the last one (endsWith) and between
  #     them (contains), so a "*" may span several names.
  #   - Every path with a "*" has no "/." (so no "." or ".." name, nothing
  #     hidden), no "//" (no empty name) and none of the escapes the gate
  #     refuses that the runtime's queries never carry: an escaped ".", ":",
  #     "%", "\\" or NUL, or an escaped "/" next to a "." (an escaped ".."
  #     name). An escaped "/" alone is allowed: queries carry it (a checkpoint
  #     page token, a training shape's name), and in the path it can only
  #     make a "*" span names, which a "/" already can. Unless the rule's own path
  #     has a ":" or ends in "/**", it has no ":" either, so a "*" can't take a
  #     custom method such as ":undelete".
  #   - A write carries no query or, if its rule names some, a query that
  #     starts with one of them as name=value (as the allowlist spells it, or
  #     its snake_case form) and has no ";". If the rule names one, the query
  #     has no "&" either; if it names more, the names after the first are
  #     not checked. Secure Web Gateway's matcher has no lower(), so this check is
  #     case-sensitive; the gate on the VM folds case and decides. The docs
  #     don't say whether request.query keeps the leading "?", so both match.
  #
  # Each matcher is built as data first, a list of terms that must all hold,
  # each term a list of atoms of which one must, so the tests can evaluate
  # exactly what the proxy is given (tests/network.tftest.hcl).
  api_allowlist = jsondecode(file("${path.module}/allowlist.json"))
  # Requests only the runtime host sends, never a job: kept out of
  # allowlist.json, which the gate on the VM also enforces for the jobs, so
  # job permissions don't change. A rule here admits the host alone because
  # jobs reach the proxy only through the gate: runtime_host's
  # egress-firewall.sh drops traffic to the proxy from GATE_SUBNET, the Docker
  # network jobs run on. It drops nothing from other Docker networks (the
  # gate itself leaves through the default one), so a job started outside
  # GATE_SUBNET would void this. These come last, so the allowlist's rules
  # keep their names and priorities.
  host_rules = [
    { methods = ["POST"], path = "/v1/accounts/*:generateWorkloadIdentityToken", use = "runtime host, fireside_registry: mint the token that reads the release registry (fireside-registry-login.sh)" },
  ]
  api_rules = [for r in concat(local.api_allowlist.rules, local.host_rules) : {
    use     = r.use
    methods = r.methods
    path    = r.path
    reads   = contains(r.methods, "*") || contains(r.methods, "GET") || contains(r.methods, "HEAD")
    writes  = contains(r.methods, "*") || length(setsubtract(r.methods, ["GET", "HEAD"])) > 0
    # A "*" query, or a rule with no method but GET or HEAD, checks no query.
    query_any   = contains(try(r.query, []), "*")
    query_count = length([for q in try(r.query, []) : q if q != "*"])
    query_names = distinct(flatten([for q in try(r.query, []) :
      [q, lower(replace(q, "/([A-Z])/", "_$1"))] if q != "*"
    ]))
    below = endswith(r.path, "/**")
    # The literal text around the path's "*"s: one piece means no "*".
    parts = split("*", trimsuffix(r.path, "/**"))
  }]

  api_terms = [for r in local.api_rules : concat(
    # Method.
    contains(r.methods, "*") ? [] : [[for m in r.methods : { s = "method", op = "eq", a = m, neg = false }]],

    # Path, with no "*": equal, or with "/**" also anything below.
    length(r.parts) == 1 ? [concat(
      [{ s = "path", op = "eq", a = r.parts[0], neg = false }, { s = "path", op = "sw", a = "${r.parts[0]}?", neg = false }],
      r.below ? [{ s = "path", op = "sw", a = "${r.parts[0]}/", neg = false }] : [],
    )] : [],

    # Path, with "*"s: the text before, between and after them. The text
    # between and after must not be in the query, so only the path part of
    # request.path can hold it.
    length(r.parts) > 1 ? concat(
      [[{ s = "path", op = "sw", a = r.parts[0], neg = false }]],
      concat([], [for p in slice(r.parts, 1, length(r.parts) - 1) : [
        [{ s = "path", op = "has", a = p, neg = false }],
        [{ s = "query", op = "has", a = p, neg = true }],
      ] if p != "/"]...),
      r.parts[length(r.parts) - 1] == "" ? (
        r.below ? [] : [[{ s = "path", op = "ew", a = "/", neg = true }], [{ s = "path", op = "has", a = "/?", neg = true }]]
        ) : [
        [{ s = "query", op = "has", a = r.parts[length(r.parts) - 1], neg = true }],
        concat(
          [
            { s = "path", op = "ew", a = r.parts[length(r.parts) - 1], neg = false },
            { s = "path", op = "has", a = "${r.parts[length(r.parts) - 1]}?", neg = false },
          ],
          r.below ? [{ s = "path", op = "has", a = "${r.parts[length(r.parts) - 1]}/", neg = false }] : [],
        ),
      ],
      r.below || strcontains(r.path, ":") ? [] : [[{ s = "path", op = "has", a = ":", neg = true }]],
    ) : [],

    # Path, with "*"s or "/**": no dot names, empty names or risky escapes,
    # anywhere in request.path, query included.
    length(r.parts) > 1 || r.below ? [for x in local.api_path_refused : [{ s = "path", op = "has", a = x, neg = true }]] : [],

    # Query, for a write (GET and HEAD may carry any).
    r.query_any || !r.writes ? [] : [for t in(length(r.query_names) == 0 ?
      [[{ s = "query", op = "eq", a = "", neg = false }, { s = "query", op = "eq", a = "?", neg = false }]] :
      concat(
        [concat(
          [{ s = "query", op = "eq", a = "", neg = false }, { s = "query", op = "eq", a = "?", neg = false }],
          flatten([for n in r.query_names : [{ s = "query", op = "sw", a = "${n}=", neg = false }, { s = "query", op = "sw", a = "?${n}=", neg = false }]]),
        )],
        r.query_count > 1 ? [] : [[{ s = "query", op = "has", a = "&", neg = true }]],
        [[{ s = "query", op = "has", a = ";", neg = true }]],
      )
      ) : concat(r.reads ? [{ s = "method", op = "eq", a = "GET", neg = false }, { s = "method", op = "eq", a = "HEAD", neg = false }] : [], t)
    ],
  )]

  # What no path with a "*" or "/**" may contain, query included: a "." or
  # empty name, and the escapes the gate refuses (runtime/fireworksgate
  # plain()) but for "%2F" alone. The matcher has no lower(), so both cases.
  api_path_refused = concat(["/.", "//"], flatten([for e in ["%2E", "%3A", "%25", "%5C", "%00", "%2F.", ".%2F"] : distinct([e, lower(e)])]))

  api_subject = { method = "request.method", path = "request.path", query = "request.query" }
  api_fn      = { sw = "startsWith", ew = "endsWith", has = "contains" }
  api_matchers = [for terms in local.api_terms : join(" && ", [for t in terms : format(length(t) > 1 ? "(%s)" : "%s", join(" || ", [for a in t :
    a.op == "eq" ? format("%s %s '%s'", local.api_subject[a.s], a.neg ? "!=" : "==", a.a) : format("%s%s.%s('%s')", a.neg ? "!" : "", local.api_subject[a.s], local.api_fn[a.op], a.a)
  ]))])]

  proxy_hosts = concat(local.api_allowlist.hosts, var.allow_hugging_face ? local.hugging_face_hosts : [])
  # The hosts named in the certificate api.fireworks.ai serves: its CRL and its
  # issuer, both Let's Encrypt's. With TLS inspection the proxy checks that
  # chain before it mints its own certificate, and resolves these names
  # through this network's DNS. Refused, it ends every handshake with a TLS
  # "handshake failure" alert. Exact names, so nothing else under lencr.org
  # resolves. If the certificate moves to another intermediate or CA, its
  # hosts (openssl x509 -noout -ext crlDistributionPoints,authorityInfoAccess)
  # go here.
  ca_hosts = ["yr1.c.lencr.org", "yr1.i.lencr.org"]

  # The DNS allowlist (dns_allowlist). Allowed: each private Google zone and
  # Compute Engine's internal names (metadata.google.internal, the VMs' own
  # names), whole, since Google answers every name under them; the hosts the
  # proxy lets through, in case anything on the network (the proxy included)
  # looks them up through this network's DNS; the CA hosts the proxy needs
  # to check the Fireworks certificate (ca_hosts); and dns_allowed_names. A
  # "*.example.com" entry allows example.com's subdomains.
  dns_allowed = distinct(concat(
    ["internal", "*.internal"],
    flatten([for z in values(local.google_zones) : [trimsuffix(z, "."), "*.${trimsuffix(z, ".")}"]]),
    local.proxy_hosts,
    local.ca_hosts,
    var.dns_allowed_names,
  ))
  # Refused: everything else. A wildcard does not reach below a level another
  # rule names (RFC 4592: naming api.fireworks.ai makes "ai" and
  # "fireworks.ai" levels of their own, so "*." no longer covers x.ai), so
  # besides the root every level of every allowed name gets its own wildcard
  # refusal, unless an allowed wildcard already covers that level: a refusal
  # there would win over the broader allow (longest suffix) and cut off names
  # it lets through, such as siblings of fireside.ml.acme.internal under
  # *.internal.
  dns_levels = distinct(flatten([for n in local.dns_allowed : [
    for i in range(length(split(".", trimprefix(n, "*.")))) :
    join(".", slice(split(".", trimprefix(n, "*.")), i, length(split(".", trimprefix(n, "*.")))))
  ]]))
  dns_allowed_whole = [for n in local.dns_allowed : trimprefix(n, "*.") if startswith(n, "*.")]
  dns_refused = concat(["*"], [for l in local.dns_levels : "*.${l}" if !anytrue([
    for w in local.dns_allowed_whole : l == w || endswith(l, ".${w}")
  ])])
  # Rule names: readable, and unique through a short hash of the DNS name.
  dns_rule_name = { for n in concat(local.dns_allowed, local.dns_refused) : n => format("%s-%s",
    replace(substr(replace(replace(n, "*", "any"), ".", "-"), 0, 48), "/-+$/", ""),
    substr(sha1(n), 0, 6),
  ) }
}

resource "google_project_service" "apis" {
  for_each = local.apis

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "this" {
  project                         = var.project_id
  name                            = var.name
  auto_create_subnetworks         = false
  routing_mode                    = "REGIONAL"
  delete_default_routes_on_create = true

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "this" {
  project                  = var.project_id
  name                     = var.name
  region                   = var.region
  network                  = google_compute_network.this.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true

  dynamic "log_config" {
    for_each = var.flow_logs ? [1] : []
    content {
      aggregation_interval = "INTERVAL_5_SEC"
      flow_sampling        = 1.0
      metadata             = "INCLUDE_ALL_METADATA"
    }
  }
}

# Required for Private Google Access to the VIP; the traffic stays on Google's
# network.
resource "google_compute_route" "google_apis" {
  project          = var.project_id
  name             = var.google_apis_vip == "private" ? "${var.name}-private-googleapis" : "${var.name}-${var.google_apis_vip}-googleapis"
  network          = google_compute_network.this.id
  dest_range       = local.google_vip_range
  next_hop_gateway = "default-internet-gateway"
  priority         = 100
}

# The VPC was created without a default route, so this is the only internet
# route; the egress firewall rules below limit it to HTTPS.
resource "google_compute_route" "internet" {
  project          = var.project_id
  name             = "${var.name}-internet"
  network          = google_compute_network.this.id
  dest_range       = "0.0.0.0/0"
  next_hop_gateway = "default-internet-gateway"
  priority         = 1000
}

# --- Secure Web Proxy -------------------------------------------------------
#
# The only way to the internet. It runs on Google's managed proxies in the
# proxy-only subnet and reaches the internet through a Cloud NAT it creates for
# itself; the VMs' own subnet has no NAT, so without the proxy nothing leaves.

resource "google_compute_subnetwork" "proxy_only" {
  project       = var.project_id
  name          = "${var.name}-proxy-only"
  region        = var.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.proxy_only_subnet_cidr
  purpose       = "REGIONAL_MANAGED_PROXY"
  role          = "ACTIVE"
}

# --- TLS inspection ---------------------------------------------------------
#
# The proxy decrypts traffic to the Fireworks hosts to check each request's
# method and path. It mints certificates for them from this CA, which only the
# runtime trusts, and only in its own processes: the gate, the jobs and the
# host's key exchange each add it to a private copy of the system bundle
# (runtime-vm's extra_ca_pem; the quickstart passes tls_inspection_ca_pem).
# It is never added to the host's system trust store.
#
# The CA has no name constraints. CA Service only creates them critical
# (RFC 5280 4.2.1.10), and Secure Web Proxy fails every inspected handshake
# when the CA's are critical. What limits it instead: its key never leaves CA
# Service; only the proxy's service agent may request certificates
# (google_privateca_ca_pool_iam_binding below, authoritative for the role);
# the proxy inspects only the Fireworks hosts; and nothing that trusts it can
# reach any other host.

data "google_project" "this" {
  project_id = var.project_id
}

# Secure Web Proxy acts as this service agent when it asks the CA for
# certificates. It does not exist until something creates it.
resource "google_project_service_identity" "networksecurity" {
  provider = google-beta

  project = var.project_id
  service = "networksecurity.googleapis.com"

  depends_on = [google_project_service.apis]
}

# The first CA (pool and CA "<name>-tls-inspection") had critical name
# constraints, from which Secure Web Proxy could not issue. It has deletion
# protection, so the module forgets it without deleting it. On a network
# created before this change it stays in your project, unused; disable and
# delete it by hand (infra/gcp/README.md, "Upgrading").
removed {
  from = google_privateca_certificate_authority.tls_inspection
  lifecycle {
    destroy = false
  }
}

removed {
  from = google_privateca_ca_pool.tls_inspection
  lifecycle {
    destroy = false
  }
}

# The grant was additive; the binding below replaces it and keeps the proxy's
# service agent as the only member, so forgetting it leaves no gap.
removed {
  from = google_privateca_ca_pool_iam_member.tls_inspection_v2
  lifecycle {
    destroy = false
  }
}

resource "google_privateca_ca_pool" "tls_inspection_v2" {
  project  = var.project_id
  name     = "${var.name}-tls-inspection-v2"
  location = var.region
  tier     = "DEVOPS"

  publishing_options {
    publish_ca_cert = false
    publish_crl     = false
  }

  depends_on = [google_project_service.apis]
}

resource "google_privateca_certificate_authority" "tls_inspection_v2" {
  project                  = var.project_id
  pool                     = google_privateca_ca_pool.tls_inspection_v2.name
  certificate_authority_id = "${var.name}-tls-inspection-v2"
  location                 = var.region
  type                     = "SELF_SIGNED"
  # 3 years, the bound for a private single-purpose CA
  # (docs/credential-rotation.md, "TLS certificates"). Its key stays in CA
  # Service and is never on a VM; the proxy mints the short-lived leaf
  # certificates itself. Replace it at least 30 days before expire_time
  # (`gcloud privateca roots describe`): a new CA in a new pool, and the
  # runtime VM re-created to trust it (infra/gcp/README.md, "Upgrading").
  lifetime            = "94608000s"
  deletion_protection = var.ca_deletion_protection
  # Without deletion protection, a destroy deletes the CA for good. A CA left
  # in its 30-day grace period blocks deleting the pool and re-creating the
  # same names.
  skip_grace_period                      = !var.ca_deletion_protection
  ignore_active_certificates_on_deletion = !var.ca_deletion_protection

  config {
    subject_config {
      subject {
        organization = "Fireside"
        common_name  = "${var.name} egress inspection"
      }
    }
    x509_config {
      ca_options {
        is_ca                  = true
        max_issuer_path_length = 0
      }
      key_usage {
        base_key_usage {
          cert_sign = true
          crl_sign  = true
        }
        extended_key_usage {
          server_auth = true
        }
      }
    }
  }

  key_spec {
    algorithm = "EC_P256_SHA256"
  }
}

# Authoritative for the role on this pool: the proxy's service agent is the
# only principal that may request certificates, and a member added by hand is
# removed on the next apply.
resource "google_privateca_ca_pool_iam_binding" "tls_inspection_v2" {
  ca_pool = google_privateca_ca_pool.tls_inspection_v2.id
  role    = "roles/privateca.certificateManager"
  members = ["serviceAccount:${google_project_service_identity.networksecurity.email}"]
}

resource "google_network_security_tls_inspection_policy" "egress" {
  project  = var.project_id
  name     = "${var.name}-egress"
  location = var.region
  ca_pool  = google_privateca_ca_pool.tls_inspection_v2.id
  # Fireworks' own certificate is checked against the public CAs.
  exclude_public_ca_set = false
  # Left at the default on purpose. Secure Web Proxy supports neither a
  # minimum TLS version nor a trust config or cipher suite profile here
  # (cloud.google.com/secure-web-proxy/docs/enable-tls-inspection); with
  # TLS_1_2 set, every inspected CONNECT ended in a TLS handshake failure.
  min_tls_version = "TLS_VERSION_UNSPECIFIED"

  depends_on = [
    google_privateca_certificate_authority.tls_inspection_v2,
    google_privateca_ca_pool_iam_binding.tls_inspection_v2,
  ]
}

# --- Policy ------------------------------------------------------------------

resource "google_network_security_url_lists" "fireworks" {
  project     = var.project_id
  name        = "${var.name}-fireworks-hosts"
  location    = var.region
  description = "The Fireworks API's hosts (runtime/fireworksgate/allowlist.json)."
  values      = local.api_allowlist.hosts

  depends_on = [google_project_service.apis]
}

resource "google_network_security_url_lists" "hugging_face" {
  count = var.allow_hugging_face ? 1 : 0

  project     = var.project_id
  name        = "${var.name}-hugging-face-hosts"
  location    = var.region
  description = "Hugging Face, allowed without inspection (allow_hugging_face)."
  values      = local.hugging_face_hosts

  depends_on = [google_project_service.apis]
}

# A Secure Web Proxy denies what no rule allows: a host not listed, and on the
# Fireworks hosts any request whose method and path no rule names.
resource "google_network_security_gateway_security_policy" "egress" {
  project               = var.project_id
  name                  = "${var.name}-egress"
  location              = var.region
  description           = "Egress from ${var.name}: the Fireworks API allowlist, inspected; Hugging Face with allow_hugging_face."
  tls_inspection_policy = google_network_security_tls_inspection_policy.egress.id

  depends_on = [google_project_service.apis]
}

# One rule per line of allowlist.json, in its order, then the host rules.
resource "google_network_security_gateway_security_policy_rule" "fireworks_api" {
  count = length(local.api_rules)

  project                 = var.project_id
  name                    = format("fireworks-api-%02d", count.index)
  location                = var.region
  gateway_security_policy = google_network_security_gateway_security_policy.egress.name
  enabled                 = true
  priority                = 100 + count.index
  basic_profile           = "ALLOW"
  description             = "${join(",", local.api_rules[count.index].methods)} ${local.api_rules[count.index].path}: ${local.api_rules[count.index].use}"
  # host() is the CONNECT target, checked against the TLS SNI.
  session_matcher        = "inUrlList(host(), '${google_network_security_url_lists.fireworks.id}') && destination.port == 443"
  application_matcher    = local.api_matchers[count.index]
  tls_inspection_enabled = true
}

resource "google_network_security_gateway_security_policy_rule" "hugging_face" {
  count = var.allow_hugging_face ? 1 : 0

  project                 = var.project_id
  name                    = "hugging-face"
  location                = var.region
  gateway_security_policy = google_network_security_gateway_security_policy.egress.name
  enabled                 = true
  priority                = 1000
  basic_profile           = "ALLOW"
  description             = "CONNECT to Hugging Face, port 443, not inspected (allow_hugging_face)."
  session_matcher         = "inUrlList(host(), '${google_network_security_url_lists.hugging_face[0].id}') && destination.port == 443"
  tls_inspection_enabled  = false
}

resource "google_network_services_gateway" "egress" {
  project                              = var.project_id
  name                                 = "${var.name}-egress"
  location                             = var.region
  type                                 = "SECURE_WEB_GATEWAY"
  routing_mode                         = "EXPLICIT_ROUTING_MODE"
  addresses                            = [local.proxy_address]
  ports                                = [local.proxy_port]
  network                              = google_compute_network.this.id
  subnetwork                           = google_compute_subnetwork.this.id
  gateway_security_policy              = google_network_security_gateway_security_policy.egress.id
  delete_swg_autogen_router_on_destroy = true

  depends_on = [
    google_compute_subnetwork.proxy_only,
    google_network_security_gateway_security_policy_rule.fireworks_api,
    google_network_security_gateway_security_policy_rule.hugging_face,
  ]
}

# --- DNS -------------------------------------------------------------------

resource "google_dns_managed_zone" "google" {
  for_each = local.google_zones

  project     = var.project_id
  name        = "${var.name}-private-${each.key}"
  dns_name    = each.value
  description = "Resolve ${each.value} to the private Google APIs VIP."
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = google_compute_network.this.id
    }
  }

  depends_on = [google_project_service.apis]
}

resource "google_dns_record_set" "google_a" {
  for_each = local.google_zones

  project      = var.project_id
  managed_zone = google_dns_managed_zone.google[each.key].name
  name         = each.key == "googleapis" ? "${local.google_vip.host}." : each.value
  type         = "A"
  ttl          = 300
  rrdatas      = local.google_vip_ips
}

resource "google_dns_record_set" "google_cname" {
  for_each = local.google_zones

  project      = var.project_id
  managed_zone = google_dns_managed_zone.google[each.key].name
  name         = "*.${each.value}"
  type         = "CNAME"
  ttl          = 300
  rrdatas      = [each.key == "googleapis" ? "${local.google_vip.host}." : each.value]
}

# --- DNS allowlist ---------------------------------------------------------
#
# Cloud DNS checks a network's response policy before its private zones,
# Compute Engine's internal names and public DNS, and uses the rule with the
# longest matching suffix. A bypass rule passes the lookup on to those; a
# refusal answers it on the spot, so it never reaches the name's own servers.
# Response policies cannot answer NXDOMAIN: a refusal is a CNAME to a name
# under .internal, with no address, for every record type. Lookups fail at
# once, as they would for a name that does not exist.

resource "google_dns_response_policy" "allowlist" {
  count = var.dns_allowlist ? 1 : 0

  project              = var.project_id
  response_policy_name = "${var.name}-dns-allowlist"
  description          = "${var.name}: resolve only the Google zones, .internal and the hosts the egress proxy lets through (dns_allowlist)."

  networks {
    network_url = google_compute_network.this.id
  }

  depends_on = [google_project_service.apis]
}

# The bypass behavior is in google-beta only.
resource "google_dns_response_policy_rule" "allow" {
  provider = google-beta
  for_each = var.dns_allowlist ? toset(local.dns_allowed) : toset([])

  project         = var.project_id
  response_policy = google_dns_response_policy.allowlist[0].response_policy_name
  rule_name       = "allow-${local.dns_rule_name[each.value]}"
  dns_name        = "${each.value}."
  behavior        = "bypassResponsePolicy"
}

resource "google_dns_response_policy_rule" "refuse" {
  provider = google-beta
  for_each = var.dns_allowlist ? toset(local.dns_refused) : toset([])

  project         = var.project_id
  response_policy = google_dns_response_policy.allowlist[0].response_policy_name
  rule_name       = "refuse-${local.dns_rule_name[each.value]}"
  dns_name        = "${each.value}."

  local_data {
    local_datas {
      name    = "${each.value}."
      type    = "CNAME"
      ttl     = 300
      rrdatas = ["dns-refused.internal."]
    }
  }

  # Every allowed name, and the zones they pass on to, exist before the first
  # refusal, so creating the policy never refuses a name the VMs need. On
  # destroy, the refusals go first.
  depends_on = [
    google_dns_response_policy_rule.allow,
    google_dns_record_set.google_a,
    google_dns_record_set.google_cname,
  ]
}

# --- Firewall --------------------------------------------------------------

resource "google_compute_firewall" "egress_deny_all" {
  project            = var.project_id
  name               = "${var.name}-egress-deny-all"
  network            = google_compute_network.this.id
  direction          = "EGRESS"
  priority           = 65000
  destination_ranges = ["0.0.0.0/0"]

  deny {
    protocol = "all"
  }

  dynamic "log_config" {
    for_each = var.traffic_logs ? [1] : []
    content {
      metadata = "INCLUDE_ALL_METADATA"
    }
  }
}

resource "google_compute_firewall" "egress_google_apis" {
  project            = var.project_id
  name               = "${var.name}-egress-google-apis"
  network            = google_compute_network.this.id
  direction          = "EGRESS"
  priority           = 1000
  destination_ranges = [local.google_vip_range]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
}

# The proxy and nothing else on the internet side: whatever a VM sends out goes
# through it, and the proxy lets through only the Fireworks API allowlist.
resource "google_compute_firewall" "egress_proxy" {
  project            = var.project_id
  name               = "${var.name}-egress-proxy"
  network            = google_compute_network.this.id
  direction          = "EGRESS"
  priority           = 1100
  destination_ranges = ["${local.proxy_address}/32"]

  allow {
    protocol = "tcp"
    ports    = [tostring(local.proxy_port)]
  }

  dynamic "log_config" {
    for_each = var.traffic_logs ? [1] : []
    content {
      metadata = "INCLUDE_ALL_METADATA"
    }
  }
}
