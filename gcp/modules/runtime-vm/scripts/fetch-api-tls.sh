#!/bin/bash
# Prints the latest version of your Secret Manager secret holding the API's
# certificate and key (API_TLS_SECRET, projects/<p>/secrets/<s>), for
# install-api-tls.sh. It goes to stdout only: never to argv, a log or a disk.
set -euo pipefail
: "${API_TLS_SECRET:?}"
metadata="${METADATA_ENDPOINT:-http://metadata.google.internal}"
secretmanager="${SECRETMANAGER_ENDPOINT:-https://secretmanager.googleapis.com}"

token="$(curl -sSf --retry 5 -H 'Metadata-Flavor: Google' \
  "$metadata/computeMetadata/v1/instance/service-accounts/default/token" |
  grep -o '"access_token" *: *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
[ -n "$token" ] || { echo "no access token from the metadata server" >&2; exit 1; }

response="$(curl -sS --retry 5 -w '\n%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$token") \
  "$secretmanager/v1/$API_TLS_SECRET/versions/latest:access")"
status="${response##*$'\n'}"
if [ "$status" != 200 ]; then
  echo "reading $API_TLS_SECRET failed with HTTP $status; add the certificate and key as a version of the secret, and grant the runtime's service account access (README)" >&2
  exit 1
fi
printf '%s' "${response%$'\n'*}" | tr -d ' \n' | grep -o '"data":"[^"]*"' | cut -d'"' -f4 | base64 -d
