variable "project_id" {
  description = "The GCP project to create the network in."
  type        = string
}

variable "region" {
  description = "Region of the subnets and the Secure Web Proxy."
  type        = string
}

variable "name" {
  description = "Name of the VPC and subnet, and prefix of the routes, DNS zones, firewall rules and the Secure Web Proxy's resources."
  type        = string
  default     = "fireworks-training"

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{0,40}[a-z0-9])?$", var.name))
    error_message = "name must be 1-42 lowercase letters, digits or hyphens, starting with a letter and not ending with a hyphen."
  }
}

variable "subnet_cidr" {
  description = "IP range of the subnet."
  type        = string
  default     = "10.10.0.0/24"

  validation {
    condition     = can(cidrnetmask(var.subnet_cidr))
    error_message = "subnet_cidr must be an IPv4 CIDR range, such as 10.10.0.0/24."
  }
}

variable "proxy_only_subnet_cidr" {
  description = "IP range of the proxy-only subnet the Secure Web Proxy runs in (/26 or larger). It must not overlap subnet_cidr, and the VPC may have only one per region."
  type        = string
  default     = "10.10.1.0/26"

  validation {
    condition     = can(cidrnetmask(var.proxy_only_subnet_cidr)) && try(tonumber(split("/", var.proxy_only_subnet_cidr)[1]) <= 26, false)
    error_message = "proxy_only_subnet_cidr must be an IPv4 CIDR range of /26 or larger, such as 10.10.1.0/26."
  }
}

variable "egress_proxy_address" {
  description = "The Secure Web Proxy's address, in subnet_cidr and not used by anything else. Null: the third address from the top of subnet_cidr (10.10.0.253 for the default)."
  type        = string
  default     = null

  validation {
    condition     = var.egress_proxy_address == null || can(cidrhost("${coalesce(var.egress_proxy_address, "-")}/32", 0))
    error_message = "egress_proxy_address must be an IPv4 address, such as 10.10.0.253."
  }
}

variable "ca_deletion_protection" {
  description = "Protect the TLS inspection CA from deletion. Turn off before destroying the network."
  type        = bool
  default     = true
}

variable "allow_hugging_face" {
  description = "Let the proxy through to Hugging Face (huggingface.co, hf.co and their subdomains, where downloads redirect), host only and not decrypted, so any method: it is an upload channel as well as a download one, for whatever reaches the proxy (the runtime-host firewall keeps jobs from it). Off by default: job images bake their tokenizers and run with HF_HUB_OFFLINE=1, so turning this on opens the network but does not by itself make a job download."
  type        = bool
  default     = false
}

variable "flow_logs" {
  description = "VPC flow logs on the subnet (every flow, 5-second aggregation). Firewall logs are controlled by traffic_logs."
  type        = bool
  default     = true
}

variable "traffic_logs" {
  description = "Enable firewall traffic logs. Turn off alongside flow_logs when no Cloud Logging sink is used. The Secure Web Proxy's own request logs are separate."
  type        = bool
  default     = true
}

variable "enable_apis" {
  description = "Enable the Compute Engine, Cloud DNS, Network Security and Network Services APIs. Turn off if you manage project services elsewhere."
  type        = bool
  default     = true
}

variable "google_apis_vip" {
  description = "Which Private Google Access VIP the VMs use. private: private.googleapis.com, every Google API. restricted: restricted.googleapis.com, only the APIs VPC Service Controls supports; use it when the project is inside a perimeter (cd_rom/fw_hosted/vpc_sc)."
  type        = string
  default     = "private"

  validation {
    condition     = contains(["private", "restricted"], var.google_apis_vip)
    error_message = "google_apis_vip is private or restricted."
  }
}

variable "dns_allowlist" {
  description = "Let the VMs resolve only the names they need: the Google zones (googleapis.com, pkg.dev, gcr.io), Compute Engine's .internal names, the hosts the proxy lets through, the CRL and issuer hosts of the Fireworks certificate (yr1.c.lencr.org, yr1.i.lencr.org), which the proxy needs to check it, and dns_allowed_names. Every other name gets an answer with no address from a Cloud DNS response policy, so data cannot leave in DNS lookups. It also hides private zones of yours that this network sees, unless they are in dns_allowed_names."
  type        = bool
  default     = true
}

variable "dns_allowed_names" {
  description = "With dns_allowlist: more names the VMs may resolve, without a trailing dot. \"example.com\" allows that name alone; \"*.example.com\" allows every name below it. Use it for private zones of yours that this network sees, such as runtime-vm's api_dns_zone. Allowing a name only lets it resolve: the firewall and the proxy still decide what the VMs can reach."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for n in var.dns_allowed_names : can(regex("^(\\*\\.)?([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\.)*[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", n))])
    error_message = "dns_allowed_names are lowercase DNS names without a trailing dot, each optionally starting with \"*.\", such as fireside.ml.acme.internal or *.acme.internal."
  }
}
