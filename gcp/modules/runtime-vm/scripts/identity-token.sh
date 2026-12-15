#!/bin/bash
# Prints an ID token for the VM's service account, with audience
# $WIF_AUDIENCE, from the metadata server. format=full carries the account's
# email, which Fireworks' binding can require. The shared fetch-api-key.sh
# exchanges it for a short-lived Fireworks key; the token lives about an hour
# and is never written to disk.
set -euo pipefail
: "${WIF_AUDIENCE:?}"
metadata="${METADATA_ENDPOINT:-http://metadata.google.internal}"
curl -sSf --retry 5 -G -H 'Metadata-Flavor: Google' \
  --data-urlencode "audience=$WIF_AUDIENCE" --data-urlencode "format=full" \
  "$metadata/computeMetadata/v1/instance/service-accounts/default/identity"
