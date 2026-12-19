terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    # The generated TLS inspection CA (unless inspection_ca_certificate_arn).
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}
