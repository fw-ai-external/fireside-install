#!/bin/bash
# Logs the host's Docker in to the Fireside release ECR with a Fireworks OIDC
# token: the AWS counterpart of fireside-registry-login.sh, run in its place
# when FIRESIDE_REGISTRY is an ECR registry. The host's Fireworks key asks
# Fireworks for a token for this account (generateWorkloadIdentityToken,
# purpose FIRESIDE_INSTALL_AWS; the account needs the allow-fireside
# entitlement). AWS STS trades it, with no session tags, for at most an hour
# of the release account's pull role (FIRESIDE_REGISTRY_ROLE_ARN), whose ECR
# password Docker logs in with. Nothing long-lived is stored, and the runtime
# unit logs Docker out again once prepare.sh has pulled.
#
# The key: FIREWORKS_API_KEY_FILE when set (a laptop, infra/local/run.sh),
# otherwise fetch-api-key.sh's exchange in scratch, as on GCP (a VM).
#
# Does nothing when every image under FIRESIDE_REGISTRY, the release
# verifier's included, is already on the host (a Fireside VM image preloads
# them).
set -euo pipefail
: "${FIRESIDE_REGISTRY:?}" "${FIRESIDE_REGISTRY_ROLE_ARN:?}" "${FIREWORKS_ACCOUNT_ID:?}" "${STATE_DIR:?}" "${CONFIG_DIR:?}" "${HOME:?}"
api="${FIREWORKS_API_URL:-https://api.fireworks.ai}"
api="${api%/}"
registry_host="${FIRESIDE_REGISTRY%%/*}"
if [[ ! "$registry_host" =~ ^[0-9]{12}\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$ ]]; then
  echo "FIRESIDE_REGISTRY ($FIRESIDE_REGISTRY) is not an ECR registry, <account>.dkr.ecr.<region>.amazonaws.com/<path>" >&2
  exit 1
fi
ecr_region="${BASH_REMATCH[1]}"
# STS in the host's own region: in infra/aws/network that is the VPC's STS
# endpoint. The registry's region otherwise (a laptop).
sts_region="${AWS_REGION:-$ecr_region}"

# The release verifier's image too, as fireside-registry-login.sh reads it.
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
command -v aws >/dev/null || { echo "pulling from $registry_host needs the AWS CLI (aws)" >&2; exit 1; }

# Keys, tokens and credentials go through files only: never argv, the
# environment or a log.
umask 077
install -d -m 0700 "$STATE_DIR/exchange"
work="$(mktemp -d "$STATE_DIR/exchange/XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Fireworks is reached the way fetch-api-key.sh reaches it: through the
# egress proxy when there is one, trusting the TLS-inspection CA as well as
# the system's. STS and ECR are AWS APIs, reached the way the host reaches
# every AWS API (in infra/aws/network, the VPC endpoints).
fireworks=(-sS --http1.1 --retry 5 --max-time 60)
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

# A JSON string field of a response, read without jq. The values read here
# never contain quotes.
field() {
  tr -d '\r\n' <"$1" | grep -o "\"$2\" *: *\"[^\"]*\"" | head -1 | sed 's/.*: *"\(.*\)"$/\1/' || true
}

# The AWS CLI with only the credentials this script gives it: never the
# instance role's or the user's own.
aws_clean() {
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE -u AWS_DEFAULT_PROFILE \
    -u AWS_ROLE_ARN -u AWS_WEB_IDENTITY_TOKEN_FILE -u AWS_CONTAINER_CREDENTIALS_RELATIVE_URI \
    -u AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONFIG_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
    AWS_PAGER= "$@"
}

# The last line of the CLI's error, without the token should it ever echo it.
aws_error() {
  local line
  line="$(grep -v '^[[:space:]]*$' "$work/err" | tail -n 1)"
  printf '%s' "${line//"$(cat "$work/token")"/<token>}"
}

# 1. A Fireworks key.
if [ -n "${FIREWORKS_API_KEY_FILE:-}" ]; then
  [ -s "$FIREWORKS_API_KEY_FILE" ] || { echo "FIREWORKS_API_KEY_FILE ($FIREWORKS_API_KEY_FILE) is empty or missing" >&2; exit 1; }
  cp "$FIREWORKS_API_KEY_FILE" "$work/key"
else
  # fetch-api-key.sh's exchange and checks, but installed in scratch, owned
  # by root (the job image's user is known only after the pull), with no
  # batch copy. Its readiness line is for the runtime's key, so it is
  # dropped here.
  install -d -m 0700 "$work/state"
  id -u >"$work/state/container-uid"
  id -g >"$work/state/container-gid"
  STATE_DIR="$work/state" KEY_DIR="$work/key-dir" BATCH_KEY_DIR="" \
    bash "$CONFIG_DIR/fetch-api-key.sh" >/dev/null
  cp "$work/key-dir/api-key" "$work/key"
fi

# 2. The OIDC token for this account, for AWS STS. A refusal is final: curl
# retries only timeouts, 408, 429 and 5xx, never a 403. The request carries
# the key, so curl reads no curl config for it (-q, its first argument), as
# for infra/local/registry-login.sh's: on a laptop that would be yours
# (.curlrc in $CURL_HOME, $XDG_CONFIG_HOME or your home folder).
mint_url="$api/v1/accounts/$FIREWORKS_ACCOUNT_ID:generateWorkloadIdentityToken"
printf 'Authorization: Bearer %s' "$(cat "$work/key")" >"$work/auth"
status="$(curl -q "${fireworks[@]}" -o "$work/mint" -w '%{http_code}' -H "@$work/auth" \
  -H 'Content-Type: application/json' \
  --data '{"purpose":"WORKLOAD_IDENTITY_TOKEN_PURPOSE_FIRESIDE_INSTALL_AWS"}' \
  "$mint_url")" || status="${status:-000}"
if [ "$status" != 200 ]; then
  # The API's message only: it names the account and the reason, never a token.
  message="$(field "$work/mint" message)"
  if [ "$status" = 403 ]; then
    echo "this account ($FIREWORKS_ACCOUNT_ID) is not entitled to Fireside; contact Fireworks. POST $mint_url returned HTTP 403${message:+ ($message)}." >&2
  else
    curlrc=''
    if [ "$status" = 000 ] && [ -n "${FIREWORKS_API_KEY_FILE:-}" ]; then
      curlrc=" Your .curlrc is not read: give a proxy in https_proxy and a CA bundle in CURL_CA_BUNDLE or SSL_CERT_FILE."
    fi
    echo "getting a Fireside registry token for account $FIREWORKS_ACCOUNT_ID failed: POST $mint_url returned HTTP $status${message:+ ($message)}.$curlrc" >&2
  fi
  exit 1
fi
field "$work/mint" token | tr -d '\n' >"$work/token"
audience="$(field "$work/mint" audience)"
[ -s "$work/token" ] || { echo "Fireworks returned no registry token" >&2; exit 1; }
# The release account's IAM OIDC provider admits only this client ID; a
# sts.amazonaws.com token is never for the release ECR.
[ "$audience" = fireside-release.fireworks.ai ] || { echo "Fireworks returned an unexpected token audience: ${audience:-none}" >&2; exit 1; }

# 3. AWS STS: the token for the pull role's credentials, for an hour (the
# role's maximum). No session tags: the role's trust does not allow
# sts:TagSession. The token goes to the CLI as a file (file://).
session="fireside-$FIREWORKS_ACCOUNT_ID"
if ! aws_clean AWS_SHARED_CREDENTIALS_FILE=/dev/null aws sts assume-role-with-web-identity --no-sign-request \
  --region "$sts_region" --endpoint-url "https://sts.$sts_region.amazonaws.com" \
  --role-arn "$FIRESIDE_REGISTRY_ROLE_ARN" --role-session-name "${session:0:64}" \
  --web-identity-token "file://$work/token" --duration-seconds 3600 \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text >"$work/creds" 2>"$work/err"; then
  error="$(aws_error)"
  case "$error" in
    *AccessDenied* | *InvalidIdentityToken* | *IDPRejectedClaim*)
      echo "AWS STS refused the Fireside registry token for $FIRESIDE_REGISTRY_ROLE_ARN: $error. Contact Fireworks." >&2 ;;
    *)
      echo "assuming $FIRESIDE_REGISTRY_ROLE_ARN at sts.$sts_region.amazonaws.com failed: $error" >&2 ;;
  esac
  exit 1
fi
read -r access_key secret_key session_token <"$work/creds" || true
if [ -z "${session_token:-}" ] || [ "$session_token" = None ]; then
  echo "AWS STS returned no credentials for $FIRESIDE_REGISTRY_ROLE_ARN" >&2
  exit 1
fi
printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\naws_session_token = %s\n' \
  "$access_key" "$secret_key" "$session_token" >"$work/credentials"
unset access_key secret_key session_token

# 4. ECR's password for the release registry, as the pull role, and Docker.
if ! aws_clean AWS_SHARED_CREDENTIALS_FILE="$work/credentials" \
  aws ecr get-login-password --region "$ecr_region" >"$work/password" 2>"$work/err"; then
  echo "ECR refused a login to $registry_host as $FIRESIDE_REGISTRY_ROLE_ARN: $(aws_error)" >&2
  exit 1
fi
mkdir -p "$HOME"
docker login --username AWS --password-stdin "$registry_host" <"$work/password" >/dev/null
echo "logged in to $registry_host as $FIRESIDE_REGISTRY_ROLE_ARN with a Fireworks OIDC token for account $FIREWORKS_ACCOUNT_ID; ${#missing[@]} image(s) to pull"
