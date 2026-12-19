#!/bin/bash
# Prints an STS web identity token for the instance's role, audience
# WIF_AUDIENCE, for fetch-api-key.sh to exchange (runtime-vm's main.tf).
# GetWebIdentityToken is regional only. The token is never logged.
set -euo pipefail
: "${WIF_AUDIENCE:?}" "${AWS_REGION:?}"
umask 077
out="$(mktemp)" err="$(mktemp)"
trap 'rm -f "$out" "$err"' EXIT
if ! aws sts get-web-identity-token --region "$AWS_REGION" --endpoint-url "https://sts.$AWS_REGION.amazonaws.com" \
  --audience "$WIF_AUDIENCE" --signing-algorithm RS256 --duration-seconds 300 \
  --query WebIdentityToken --output text >"$out" 2>"$err"; then
  if grep -qi "invalid choice" "$err"; then
    echo "this host's AWS CLI has no 'sts get-web-identity-token': update it" >&2
  else
    echo "sts:GetWebIdentityToken failed: $(tail -n 1 "$err"); is outbound identity federation on in this account?" >&2
  fi
  exit 1
fi
tr -d '\r\n' <"$out"
