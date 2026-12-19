#!/bin/bash
# Prints your secret holding the API's certificate and key (install-api-tls.sh).
set -euo pipefail
aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$API_TLS_SECRET" \
  --query SecretString --output text
