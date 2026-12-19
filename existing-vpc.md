# Fireside in your own VPC

The quickstarts create a network for the runtime by default (the `network`
module). To run in a VPC and subnet you already have, set `existing_network`
instead; the quickstart then creates no network. The CloudFormation stack
always takes yours (`VpcId`, `SubnetId`).

| | `existing_network` |
|---|---|
| GCP | `subnetwork` (self link, in `region`); `egress_proxy` and `tls_inspection_ca_pem`, your allowlisting proxy and its CA; `gate_subnet` if your VPC uses `172.31.254.0/24` |
| AWS | `subnet_id`, `security_group_ids`; `tls_inspection_ca_pem` if your egress decrypts TLS. The work volume goes in the subnet's zone |

This is for a new install. On a quickstart that already created its network,
setting `existing_network` plans to delete that network, and on AWS a subnet
in another zone also means a new work volume, which `prevent_destroy` stops.
Moving an install to another network is not supported yet.

## What the runtime needs

- A private subnet: the VM gets no external address and needs no ingress
  except the API's port from `api_source_ranges` / `api_allowed_cidrs`,
  which the runtime module still opens. On a GCP Shared VPC that firewall
  rule goes in the host project, named `<name>-api-<project_id>` so each
  service project's install has its own; whoever applies needs
  `compute.firewalls.create` there. Or leave `api_source_ranges` empty and
  add the rule yourself.
- HTTPS to the cloud's APIs. GCP: Private Google Access (Storage, Secret
  Manager, IAM credentials, Logging, and Artifact Registry without a
  release VM image). AWS: S3, Secrets Manager, STS and CloudWatch Logs, plus
  ECR without a release AMI, through endpoints or NAT.
- HTTPS to `api.fireworks.ai` and `us.api.fireworks.ai`: directly, through
  `egress_proxy` (GCP), or through your firewall (AWS).
- On GCP with `egress_proxy`: jobs run on the Docker network `gate_subnet`
  (default `172.31.254.0/24`), and the host firewall lets only the gate's
  address there reach the proxy. It must overlap neither your VPC nor
  Docker's default bridge, `172.17.0.0/16`. `plan` fails when it overlaps
  the bridge or holds a proxy given as an IP address; with a proxy host
  name, check yourself that its address is outside `gate_subnet`.

## What you then own

The `network` module is where the runtime's egress is locked down. In your
own VPC none of that is created, so the same posture is yours to provide:

| Control | GCP `network` | AWS `network` |
|---|---|---|
| Fireworks allowlist outside the VM (by host, method and path) | Secure Web Proxy with TLS inspection; the host lets only the gate reach it | Network Firewall with TLS inspection on every flow |
| Default-deny egress | Firewall: deny all, allow the Google APIs VIP and the proxy | Security group: TCP 443 only; routes through the firewall |
| Google APIs by private route | Route and private DNS (`googleapis.com`, `pkg.dev`) to `private.googleapis.com` | n/a |
| Cloud APIs only for your own resources | None: the private VIP reaches any Google API | Endpoint policies limited to your account |
| DNS allowlist | Not yet | Not yet |
| Flow and firewall logs | VPC flow logs, firewall logs | VPC flow logs, firewall alert and TLS logs |

Without an allowlist outside the VM, the runtime's gate still sends only
listed Fireworks calls for the jobs that use it. A hostile job, though, can
skip the gate and reach any host your network allows. On GCP, `terraform
plan` warns when `existing_network` has no `egress_proxy`. To reproduce the
controls, copy the rules from the `network` module (`main.tf` on GCP,
`firewall.tf` on AWS): both generate the allowlist from the same file.
