#!/bin/bash
# Logs the host's Docker in to the Fireside release registry with a Fireworks
# OIDC token, before prepare.sh pulls. A short-lived Fireworks key (from
# fetch-api-key.sh, kept in scratch) asks Fireworks for a token for this account
# (generateWorkloadIdentityToken, purpose FIRESIDE_INSTALL; the account needs
# the allow-fireside entitlement). Google STS exchanges it at the audience
# Fireworks returns, our workload identity provider, for an access token
# that reads the release repository for about an hour, and Docker logs in
# with it. Nothing long-lived is stored: Docker's config is under the state
# directory's HOME, on tmpfs.
#
# Does nothing when every image under FIRESIDE_REGISTRY, the release
# verifier's included, is already on the host (a Fireside VM image preloads
# them).
set -euo pipefail
: "${FIRESIDE_REGISTRY:?}" "${FIREWORKS_ACCOUNT_ID:?}" "${STATE_DIR:?}" "${CONFIG_DIR:?}" "${HOME:?}"
api="${FIREWORKS_API_URL:-https://api.fireworks.ai}"
api="${api%/}"
sts_url="${GOOGLE_STS_URL:-https://sts.googleapis.com/v1/token}"
# The registry's host, parsed the same way in gcp/runtime_vm's
# registry-login.sh, which must skip exactly this host.
registry_host="${FIRESIDE_REGISTRY%%/*}"

# The release verifier's image too (verify-release.sh pulls it before it
# checks the others): from the registry when cosign_mirror is set. Read from
# signing.env as data, never sourced, the way verify-release.sh reads it, and
# only when it would pull it: releases are signed and ALLOW_UNSIGNED_IMAGES
# isn't 1 (it returns before the pull otherwise).
signing_env="${RELEASE_SIGNING_DIR:-$CONFIG_DIR/release-signing}/signing.env"
SIGNING_MODE='' COSIGN_IMAGE=''
if [ -f "$signing_env" ]; then
  while IFS='=' read -r key value; do
    case "$key" in
      SIGNING_MODE | COSIGN_IMAGE) printf -v "$key" '%s' "$value" ;;
    esac
  done <"$signing_env"
fi
verifier=""
[ -z "$SIGNING_MODE" ] || [ "${ALLOW_UNSIGNED_IMAGES:-}" = 1 ] || verifier="$COSIGN_IMAGE"

missing=()
for image in "${RUNTIME_IMAGE:-}" "${JOB_IMAGE:-}" "${BATCH_JOB_IMAGE:-}" "$verifier"; do
  [ -n "$image" ] || continue
  case "$image" in
    "$FIRESIDE_REGISTRY"/*) ;;
    *) continue ;;
  esac
  docker image inspect "$image" >/dev/null 2>&1 || missing+=("$image")
done
[ "${#missing[@]}" -gt 0 ] || exit 0

# Tokens go through files only: never argv, the environment or a log.
install -d -m 0700 "$STATE_DIR/exchange"
work="$(mktemp -d "$STATE_DIR/exchange/XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Fireworks is reached the way fetch-api-key.sh reaches it: through the
# egress proxy when there is one, trusting the TLS-inspection CA as well as
# the system's. Google STS is not: it goes the way the host reaches every
# Google API (on infra/gcp/network, Private Google Access, which the proxy
# doesn't serve), trusting the system's CAs only.
net=(-sS --http1.1 --retry 5 --max-time 60)
fireworks=("${net[@]}")
if [ -n "${EGRESS_PROXY:-}" ]; then
  fireworks+=(--proxy "$EGRESS_PROXY")
fi
if [ -s "$CONFIG_DIR/extra-ca.pem" ]; then
  for system in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
    if [ -s "$system" ]; then cat "$system" >"$work/ca.pem"; break; fi
  done
  cat "$CONFIG_DIR/extra-ca.pem" >>"$work/ca.pem"
  fireworks+=(--cacert "$work/ca.pem")
fi
google=("${net[@]}" --noproxy '*')

# A JSON string field of a response, read without jq (Container-Optimized OS
# has none). The values read here never contain quotes.
field() {
  tr -d '\r\n' <"$1" | grep -o "\"$2\" *: *\"[^\"]*\"" | head -1 | sed 's/.*: *"\(.*\)"$/\1/' || true
}

# 1. A Fireworks key: fetch-api-key.sh's exchange and checks, but installed
# in scratch, owned by root (the job image's user is known only after the
# pull), with no batch copy. Its readiness line is for the runtime's key, so
# it is dropped here.
install -d -m 0700 "$work/state"
id -u >"$work/state/container-uid"
id -g >"$work/state/container-gid"
STATE_DIR="$work/state" KEY_DIR="$work/key-dir" BATCH_KEY_DIR="" \
  bash "$CONFIG_DIR/fetch-api-key.sh" >/dev/null
cp "$work/key-dir/api-key" "$work/key"

# 2. The OIDC token for this account.
mint_url="$api/v1/accounts/$FIREWORKS_ACCOUNT_ID:generateWorkloadIdentityToken"
printf 'Authorization: Bearer %s' "$(cat "$work/key")" >"$work/auth"
status="$(curl "${fireworks[@]}" -o "$work/mint" -w '%{http_code}' -H "@$work/auth" \
  -H 'Content-Type: application/json' \
  --data '{"purpose":"WORKLOAD_IDENTITY_TOKEN_PURPOSE_FIRESIDE_INSTALL"}' \
  "$mint_url")" || status="${status:-000}"
if [ "$status" != 200 ]; then
  # The API's message only: it names the account and the reason, never a token.
  message="$(field "$work/mint" message)"
  case "$status" in
    403) hint="Is Fireside enabled for account $FIREWORKS_ACCOUNT_ID? Contact Fireworks to enable it." ;;
    429) hint="Rate-limited; the service retries the start." ;;
    *) hint="" ;;
  esac
  echo "getting a Fireside registry token for account $FIREWORKS_ACCOUNT_ID failed: POST $mint_url returned HTTP $status${message:+ ($message)}.${hint:+ $hint}" >&2
  exit 1
fi
field "$work/mint" token | tr -d '\n' >"$work/token"
audience="$(field "$work/mint" audience)"
[ -s "$work/token" ] || { echo "Fireworks returned no registry token" >&2; exit 1; }
case "$audience" in
  //iam.googleapis.com/*) ;;
  *) echo "Fireworks returned an unexpected token audience: ${audience:-none}" >&2; exit 1 ;;
esac

# 3. Google STS: the token for an access token on our provider.
status="$(curl "${google[@]}" -o "$work/sts" -w '%{http_code}' \
  --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
  --data-urlencode "audience=$audience" \
  --data-urlencode "scope=https://www.googleapis.com/auth/cloud-platform" \
  --data-urlencode "requested_token_type=urn:ietf:params:oauth:token-type:access_token" \
  --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:jwt" \
  --data-urlencode "subject_token@$work/token" \
  "$sts_url")" || status="${status:-000}"
if [ "$status" != 200 ]; then
  error="$(field "$work/sts" error)"
  description="$(field "$work/sts" error_description)"
  echo "Google STS refused the Fireside registry token: HTTP $status${error:+ ($error${description:+: $description})}" >&2
  exit 1
fi
field "$work/sts" access_token | tr -d '\n' >"$work/access"
[ -s "$work/access" ] || { echo "Google STS returned no access token" >&2; exit 1; }

# 4. Docker. The login lasts as long as the access token (about an hour),
# enough for this start's pulls; each start logs in again.
mkdir -p "$HOME"
docker login --username oauth2accesstoken --password-stdin "$registry_host" <"$work/access" >/dev/null
echo "logged in to $registry_host with a Fireworks OIDC token for account $FIREWORKS_ACCOUNT_ID; ${#missing[@]} image(s) to pull"
