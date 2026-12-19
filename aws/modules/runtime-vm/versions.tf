terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.10" # 6.10: aws_instance.primary_network_interface
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4" # 3.x: no error on a non-2xx answer (the 403 or 301 that names the region)
    }
  }
}
