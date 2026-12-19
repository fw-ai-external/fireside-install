variable "name" {
  description = "Name of the VPC and prefix of everything in it."
  type        = string
  default     = "fireside"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$", var.name))
    error_message = "name is 1-24 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "availability_zone" {
  description = "The availability zone of both subnets; the runtime's EBS volume must be in it too."
  type        = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.10.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be an IPv4 CIDR range."
  }
}

variable "private_subnet_cidr" {
  description = "The runtime's subnet."
  type        = string
  default     = "10.10.0.0/24"

  validation {
    condition     = can(cidrnetmask(var.private_subnet_cidr))
    error_message = "private_subnet_cidr must be an IPv4 CIDR range."
  }
}

variable "public_subnet_cidr" {
  description = "The NAT gateway's subnet."
  type        = string
  default     = "10.10.1.0/28"

  validation {
    condition     = can(cidrnetmask(var.public_subnet_cidr))
    error_message = "public_subnet_cidr must be an IPv4 CIDR range."
  }
}

variable "firewall_subnet_cidr" {
  description = "The Network Firewall endpoint's subnet (a /28 is enough)."
  type        = string
  default     = "10.10.1.16/28"

  validation {
    condition     = can(cidrnetmask(var.firewall_subnet_cidr))
    error_message = "firewall_subnet_cidr must be an IPv4 CIDR range."
  }
}

variable "allow_hugging_face" {
  description = "Let the firewall through to Hugging Face (huggingface.co, hf.co and their subdomains). Off by default: job images bake their tokenizers. The traffic is decrypted like the rest, so a downloader must trust tls_inspection_ca_pem."
  type        = bool
  default     = false
}

variable "inspection_ca_certificate_arn" {
  description = "An ACM certificate ARN for a CA you imported yourself, which the firewall signs inspected connections with. Give its PEM as inspection_ca_pem. Null: this module generates a CA and imports it, which puts the CA's private key in Terraform state."
  type        = string
  default     = null

  validation {
    condition     = var.inspection_ca_certificate_arn == null || can(regex("^arn:aws[a-z-]*:acm:", coalesce(var.inspection_ca_certificate_arn, "-")))
    error_message = "inspection_ca_certificate_arn must be an ACM certificate ARN."
  }
}

variable "inspection_ca_validity_hours" {
  description = "Without inspection_ca_certificate_arn: how long the generated CA is valid. The default, 10 years, keeps existing stacks unchanged; changing it replaces the CA, and with it tls_inspection_ca_pem, which the runtime trusts. Fireworks' own hosts use at most 3 years (26280), the private-CA limit in its credential policy."
  type        = number
  default     = 87600

  validation {
    condition     = var.inspection_ca_validity_hours >= 720 && var.inspection_ca_validity_hours <= 87600 && floor(var.inspection_ca_validity_hours) == var.inspection_ca_validity_hours
    error_message = "inspection_ca_validity_hours must be a whole number from 720 (30 days) to 87600 (10 years)."
  }
}

variable "inspection_ca_pem" {
  description = "The PEM certificate of inspection_ca_certificate_arn's CA. Required with it; ignored without it."
  type        = string
  default     = null

  validation {
    condition     = var.inspection_ca_pem == null || can(regex("-----BEGIN CERTIFICATE-----", coalesce(var.inspection_ca_pem, "-")))
    error_message = "inspection_ca_pem must be a PEM certificate."
  }
}

variable "interface_endpoints" {
  description = "AWS services reached through interface endpoints (PrivateLink). S3 always uses the gateway endpoint. Each interface endpoint costs per hour; drop ones you route through NAT instead."
  type        = set(string)
  default     = ["secretsmanager", "ecr.api", "ecr.dkr", "sts", "logs"]
}

variable "restrict_endpoints" {
  description = "Endpoint policies that let the VPC endpoints reach only endpoint_accounts' resources (plus Amazon Linux's package repositories and ECR's layer storage on S3, and image pulls from any ECR registry). Off: the endpoints allow any account's resources, so a compromised VM could write to someone else's bucket."
  type        = bool
  default     = true
}

variable "endpoint_accounts" {
  description = "With restrict_endpoints: the AWS accounts whose S3 buckets, secrets, log groups and registries the VPC endpoints may reach. Empty: this account only. Add the account of an artifact bucket or registry you push to that lives elsewhere."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.endpoint_accounts : can(regex("^[0-9]{12}$", a))])
    error_message = "endpoint_accounts must be 12-digit AWS account IDs."
  }
}

variable "dns_firewall" {
  description = "Route 53 Resolver DNS Firewall on the VPC: resolve only the Fireworks API hosts, amazonaws.com, *.internal, Hugging Face's with allow_hugging_face, and dns_allowed_domains; NXDOMAIN for anything else. Off: any name resolves, so data can leave in DNS queries."
  type        = bool
  default     = true
}

variable "dns_allowed_domains" {
  description = "With dns_firewall: more names the VPC may resolve, as Route 53 Resolver DNS Firewall domains (example.com, or *.example.com for its subdomains only). For a registry or bucket host outside amazonaws.com. Each is a name whose owner sees the queries, so a way out for data: add only hosts you trust."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for d in var.dns_allowed_domains : can(regex("^(\\*\\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9-]{2,63}\\.?$", d))])
    error_message = "dns_allowed_domains must be lowercase domain names, optionally starting with \"*.\"; \"*\" alone is not allowed."
  }
}

variable "flow_logs" {
  description = "VPC flow logs, the firewall's alert and flow logs, and (with dns_firewall) Resolver query logs, to CloudWatch Logs."
  type        = bool
  default     = true
}

variable "manage_default_security_group" {
  description = "Strip every rule from the VPC's default security group, which nothing here uses. False leaves it as AWS made it (still unused)."
  type        = bool
  default     = true
}

variable "manage_dns_firewall_config" {
  description = "With dns_firewall, set the VPC's DNS Firewall to fail closed (DISABLED, also AWS's default). False leaves the VPC's config as AWS made it, for callers that may not change it."
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  type    = number
  default = 30
}

variable "tags" {
  type    = map(string)
  default = {}
}
