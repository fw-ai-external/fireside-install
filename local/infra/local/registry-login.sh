#!/bin/bash
# registry-login.sh <image>...: run.sh start's pull when
# FIRESIDE_REGISTRY_AUTH=api-key. Pulls each image that is not on this machine
# yet from Fireworks' release registry, by digest, with a short-lived access
# token, never with your own Docker login.
#
# The API key in $FIREWORKS_API_KEY_VAR (default FIREWORKS_API_KEY) asks
# Fireworks for the token (generateWorkloadIdentityToken). With KEY_MINT
# (run.sh's keyless start: its staged refresh-key.sh), a five-minute key that
# script mints from your cloud sign-in asks instead, a new one for each token,
# since a slow pull outlasts one. Fireworks checks that the key belongs to a
# member of FIREWORKS_ACCOUNT_ID (a keyless key: FIREWORKS_SERVICE_ACCOUNT)
# with a role other than inference-user, and that the account has Fireside
# enabled (allow-fireside). The Fireworks OIDC token it returns (purpose
# FIRESIDE_INSTALL, at most 15 minutes) is exchanged at Google STS, at the
# audience Fireworks returns, for an access token that reads the release
# repository for about an hour. The VM's fireside-registry-login.sh does the
# same with the VM's own key (runtime_host); this is its laptop counterpart,
# apart from it because that file is in every VM's user data.
#
# The key and the tokens pass to other programs only through files in a
# scratch folder (0700, removed on exit, Ctrl-C and TERM), never through argv,
# and are never printed. The tokens are in no program's environment; the key
# stays in the environment you exported it in, so the programs this starts
# (curl, docker, python3) inherit it, as they do from run.sh. Docker reads the
# access token from the Docker config run.sh start makes for the release pulls
# (DOCKER_CONFIG, run.sh's pull_config): it names your current context and
# links your context store, so the pull reaches your daemon as you do, and its
# auths entry keeps Docker to that file rather than the platform's credential
# store (macOS keychain, secretservice, pass). The token is written into those
# auths directly, with no `docker login`, and run.sh removes the folder after
# the pulls. A config without run.sh's marker is refused, so your own is never
# written to.
#
# The registry is FIRESIDE_RELEASE_REGISTRY, which run.sh names: Fireworks'
# release registry, where the release workflow promotes a release's images
# (its variable of the same name). It must be an Artifact Registry repository,
# since the token is Google's, and every image must be a digest in it, checked
# before anything is minted, so a manifest that names another registry gets no
# token. run.sh verifies the pulled images against the signed manifest
# afterwards (verify-release.sh); a digest pins their bytes in the meantime.
# Any failure stops the start: there is no fallback to your own Docker login.
#
# EMULATED_IMAGES (run.sh's) names images whose index has no build for this
# daemon: they are pulled for linux/amd64, to run under emulation.
#
# FIREWORKS_API_URL (default FIREWORKS_BASE_URL, else https://api.fireworks.ai)
# and GOOGLE_STS_URL override the endpoints. Both must be https:// URLs: any
# other is refused before the key or a token is sent.
#
# The two requests that carry the key and the token don't read your curl
# config (.curlrc in $CURL_HOME, $XDG_CONFIG_HOME or your home folder; curl -q),
# which could add a header, an output or a URL to them. A proxy or a CA bundle
# they need comes from the environment: https_proxy (and NO_PROXY), and
# CURL_CA_BUNDLE or SSL_CERT_FILE.
set -euo pipefail
# Never traced: the key passes through a variable below.
set +x
umask 077

die() { echo "registry-login: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 <image>..."
mode="${FIRESIDE_REGISTRY_AUTH:-}"
[ "$mode" = api-key ] || die "FIRESIDE_REGISTRY_AUTH must be api-key, not '$mode'"
account="${FIREWORKS_ACCOUNT_ID:-}"
[ -n "$account" ] || die "set FIREWORKS_ACCOUNT_ID to your Fireworks account id"
account_re='^[A-Za-z0-9._-]+$'
[[ "$account" =~ $account_re ]] || die "FIREWORKS_ACCOUNT_ID ($account) is not an account id"

# 1. The registry, pinned before any credential is read: run.sh's
# FIRESIDE_RELEASE_REGISTRY, an Artifact Registry repository
# (<location>-docker.pkg.dev/<project>/<repository>), whose host alone gets
# the token.
registry="${FIRESIDE_RELEASE_REGISTRY:-}"
[ -n "$registry" ] || die "FIRESIDE_RELEASE_REGISTRY is not set: run infra/local/run.sh start, which names Fireworks' release registry"
registry_re='^[a-z0-9-]+-docker\.pkg\.dev/[a-z0-9-]+/[a-z0-9-]+$'
[[ "$registry" =~ $registry_re ]] ||
  die "FIRESIDE_RELEASE_REGISTRY ($registry) is not an Artifact Registry repository (<location>-docker.pkg.dev/<project>/<repository>), so no Fireside token is minted for it: the token is a Google access token"
registry_host="${registry%%/*}"
digest_re='^[a-z0-9.-]+(/[a-z0-9._-]+)+@sha256:[a-f0-9]{64}$'
missing=()
for image in "$@"; do
  if ! [[ "$image" =~ $digest_re ]] || [[ "$image" != "$registry"/* ]]; then
    die "$image is not a digest in Fireworks' release registry ($registry, FIRESIDE_RELEASE_REGISTRY), so no Fireside token is sent for it. A release's manifest names its images there, where its run.sh looks: if install.sh local installed this release, report it to Fireworks; for a manifest of your own, unset FIRESIDE_REGISTRY_AUTH to pull with your own Docker login"
  fi
  docker image inspect "$image" >/dev/null 2>&1 || missing+=("$image")
done
if [ "${#missing[@]}" -eq 0 ]; then
  echo "the release images are on this machine already; nothing to pull"
  exit 0
fi
command -v python3 >/dev/null || die "FIRESIDE_REGISTRY_AUTH needs python3"

# The Docker config run.sh made for these pulls, and no other: the access
# token goes into its auths.
config="${DOCKER_CONFIG:-}"
if ! python3 -I - "$config/config.json" <<'PY' 2>/dev/null; then
import json, sys
assert "fireside.invalid" in json.load(open(sys.argv[1]))["auths"]
PY
  die "DOCKER_CONFIG (${config:-unset}) is not the Docker config infra/local/run.sh start makes for the release pulls, so no token is written to it: run infra/local/run.sh start"
fi

tmp="${TMPDIR:-/tmp}"
work="$(mktemp -d "${tmp%/}/fireside-registry.XXXXXX")"
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT
# bash runs the EXIT trap on a signal only if the signal is trapped.
trap 'exit 130' INT
trap 'exit 143' TERM

api="${FIREWORKS_API_URL:-${FIREWORKS_BASE_URL:-https://api.fireworks.ai}}"
api="${api%/}"
sts_url="${GOOGLE_STS_URL:-https://sts.googleapis.com/v1/token}"
# The API key goes to the first, the Fireworks token to the second: both over
# HTTPS only, checked before either is read or sent (and curl is held to it,
# --proto, so a redirect cannot take them elsewhere either).
if [ -n "${FIREWORKS_API_URL:-}" ]; then api_from=FIREWORKS_API_URL; else api_from=FIREWORKS_BASE_URL; fi
case "$api" in
  https://?*) ;;
  *) die "$api_from ($api) is not an https:// URL, so your API key is not sent to it" ;;
esac
case "$sts_url" in
  https://?*) ;;
  *) die "GOOGLE_STS_URL ($sts_url) is not an https:// URL, so no Fireside token is sent to it" ;;
esac
net=(--proto "=https" --connect-timeout 10 --max-time 60)
# -q, which must be curl's first argument, is on each call that carries the
# key or a token (above).
curlrc="; your .curlrc is not read: give a proxy in https_proxy and a CA bundle in CURL_CA_BUNDLE or SSL_CERT_FILE"

# A response's "message" (Fireworks) or "error: error_description" (STS):
# they name the check that failed, never a token.
reason() {
  python3 -I - "$1" "$2" <<'PY' 2>/dev/null || true
import json, sys
body = json.load(open(sys.argv[1]))
if sys.argv[2] == "sts":
    print(": ".join(str(body[k]) for k in ("error", "error_description") if body.get(k)))
else:
    print(body.get("message", ""))
PY
}

# 2. A Fireworks OIDC token for the account, into $work/mint.
mint_with_key() {
  local var="${FIREWORKS_API_KEY_VAR:-FIREWORKS_API_KEY}" status message name_re='^[A-Za-z_][A-Za-z0-9_]*$' what
  local advice="use an API key of account $account"
  if [ -n "${KEY_MINT:-}" ]; then
    what="the key minted from your cloud sign-in" advice="it was minted a moment ago, so run this again"
    bash "$KEY_MINT" --into "$work" </dev/null || die "cannot mint a key from your cloud sign-in for the release pulls (above)"
    if [ ! -s "$work/api-key" ] || [ "$(wc -l <"$work/api-key" | tr -d ' ')" != 0 ] || grep -q $'\r' "$work/api-key"; then
      die "the key minted from your cloud sign-in is empty or holds a line break"
    fi
    { printf 'Authorization: Bearer ' && cat "$work/api-key"; } >"$work/auth"
    rm -f "$work/api-key" "$work/api-key-batch"
  else
    what="\$$var"
    [[ "$var" =~ $name_re ]] || die "FIREWORKS_API_KEY_VAR ($var) is not a variable name"
    [ -n "${!var:-}" ] || die "\$$var is not set: export your Fireworks API key in it, or set FIREWORKS_API_KEY_VAR to the variable that holds it"
    case "${!var}" in *$'\n'* | *$'\r'*) die "\$$var holds a line break, so it is not an API key" ;; esac
    printf 'Authorization: Bearer %s' "${!var}" >"$work/auth"
  fi
  local url="$api/v1/accounts/$account:generateWorkloadIdentityToken"
  status="$(curl -q -sS "${net[@]}" -H "@$work/auth" -H 'Content-Type: application/json' \
    --data '{"purpose":"WORKLOAD_IDENTITY_TOKEN_PURPOSE_FIRESIDE_INSTALL"}' \
    -o "$work/mint" -w '%{http_code}' "$url" 2>"$work/err")" || status=000
  rm -f "$work/auth"
  if [ "$status" = 200 ]; then return 0; fi
  message="$(reason "$work/mint" fireworks)"
  case "$status" in
    401) die "Fireworks didn't accept $what (HTTP 401${message:+: $message}): $advice" ;;
    403) die "not allowed: Fireworks won't issue a Fireside token for account $account (HTTP 403${message:+: $message}). The account needs Fireside enabled (ask Fireworks), and the key must belong to a member whose role is not inference-user." ;;
    404) die "Fireworks has no account $account (HTTP 404): check FIREWORKS_ACCOUNT_ID" ;;
    400) die "Fireworks refused the Fireside token request (HTTP 400${message:+: $message}); if it says the purpose is not enabled, Fireworks has not turned on Fireside install tokens yet" ;;
    429) die "too many Fireside token requests for account $account (HTTP 429${message:+: $message}); wait a minute and run this again" ;;
    000)
      message="$(tail -n 1 "$work/err")"
      die "couldn't reach $api for a Fireside token (${message:-network failure}, not a denial); run this again$curlrc"
      ;;
    *) die "couldn't get a Fireside token: $url returned HTTP $status${message:+ ($message)}, not a denial; run this again" ;;
  esac
}

# 3. Google STS: the token for an access token, into $config/config.json.
access_token() {
  rm -f "$work/mint" "$work/token" "$work/audience" "$work/sts" "$config/config.json.new"
  mint_with_key
  # The field that is wrong goes above the summary; the token never does.
  python3 -I - "$work" <<'PY' || die "Fireworks' answer had no Fireside token and Google audience (above); run this again, or contact Fireworks"
import json, sys
w = sys.argv[1]
try:
    with open(f"{w}/mint") as f:
        m = json.load(f)
except (OSError, ValueError) as e:
    sys.exit(f"registry-login: Fireworks' answer is not JSON ({type(e).__name__})")
if not isinstance(m, dict):
    sys.exit(f"registry-login: Fireworks' answer is a JSON {type(m).__name__}, not an object")
token, audience = m.get("token"), m.get("audience")
if not isinstance(token, str) or not token:
    sys.exit("registry-login: Fireworks' answer has no token")
if "\n" in token or "\r" in token:
    sys.exit("registry-login: Fireworks' answer's token holds a line break")
# The token goes to Google STS only, for a Google workload identity provider.
if not isinstance(audience, str) or not audience.startswith("//iam.googleapis.com/"):
    sys.exit(f"registry-login: Fireworks' answer's audience, {audience!r:.200}, is not a Google workload identity provider (//iam.googleapis.com/...), so the token is not sent to Google STS")
with open(f"{w}/token", "w") as f:
    f.write(token)
with open(f"{w}/audience", "w") as f:
    f.write(audience)
PY
  rm -f "$work/mint"
  local status message
  status="$(curl -q -sS "${net[@]}" -o "$work/sts" -w '%{http_code}' \
    --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
    --data-urlencode "audience@$work/audience" \
    --data-urlencode "scope=https://www.googleapis.com/auth/cloud-platform" \
    --data-urlencode "requested_token_type=urn:ietf:params:oauth:token-type:access_token" \
    --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:jwt" \
    --data-urlencode "subject_token@$work/token" \
    "$sts_url" 2>"$work/err")" || status=000
  rm -f "$work/token"
  if [ "$status" != 200 ]; then
    message="$(reason "$work/sts" sts)"
    [ -n "$message" ] || message="$(tail -n 1 "$work/err")"
    case "$status" in
      400 | 401 | 403) die "not entitled: Google STS refused account $account's Fireside token (HTTP $status${message:+: $message}). Fireworks' access for the account isn't active yet; contact Fireworks." ;;
      000) die "couldn't reach Google STS ($sts_url) to exchange the Fireside token (${message:-network failure}, not a denial); run this again$curlrc" ;;
      *) die "couldn't exchange the Fireside token at Google STS (HTTP $status${message:+: $message}), not a denial; run this again" ;;
    esac
  fi
  # Into run.sh's config, beside its marker and current context: replaced
  # whole (0600), so Docker never reads half a file. An answer without a
  # token exits 3; a config it can't write says why (never with the token).
  local wrote=0
  python3 -I - "$work" "$registry_host" "$config" <<'PY' || wrote=$?
import base64, json, os, sys
w, host, config = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(f"{w}/sts") as f:
        token = json.load(f)["access_token"]
except (OSError, ValueError, KeyError, TypeError):
    token = None
if not isinstance(token, str) or not token:
    sys.exit(3)
path = os.path.join(config, "config.json")
try:
    with open(path) as f:
        docker = json.load(f)
    docker["auths"][host] = {"auth": base64.b64encode(f"oauth2accesstoken:{token}".encode()).decode()}
    fd = os.open(f"{path}.new", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(docker, f)
    os.replace(f"{path}.new", path)
except (OSError, ValueError, KeyError, TypeError) as e:
    sys.exit(f"registry-login: {type(e).__name__}: {e}")
PY
  case "$wrote" in
    0) ;;
    3) die "Google STS returned no access token; run this again" ;;
    *) die "cannot write the access token into $config/config.json (above)" ;;
  esac
  rm -f "$work/sts"
}

# 4. The pulls, with that config. A token that stops working (expired during
# a slow pull, say) is minted again, once for each image: a first install
# pulls several GB, and a later image's pull may outlast the new token too.
# Each after a line naming it, and on a terminal with Docker's own progress;
# quiet elsewhere, as run.sh's docker_pull.
pull() {
  if [ -t 1 ]; then docker pull "$@"; else docker pull --quiet "$@" >/dev/null; fi
}
access_token
n=0
for image in "${missing[@]}"; do
  n=$((n + 1))
  reminted=
  platform=() emulated='' name="${image%@*}"
  case " ${EMULATED_IMAGES:-} " in *" $image "*) platform=(--platform linux/amd64) emulated=' for linux/amd64' ;; esac
  echo "pulling ${name##*/} ($n of ${#missing[@]})$emulated"
  until pull ${platform[@]+"${platform[@]}"} "$image" 2>"$work/pull"; do
    if [ -z "$reminted" ] && grep -Eq 'unauthorized|denied:' "$work/pull"; then
      reminted=1
      echo "registry-login: $registry_host refused the token for $image; getting a new one" >&2
      access_token
      continue
    fi
    message="$(tail -n 1 "$work/pull")"
    if grep -Eq 'unauthorized|denied:' "$work/pull"; then
      die "not entitled: $registry_host refused account $account's Fireside token for $image (${message}). Contact Fireworks."
    fi
    die "cannot pull $image: ${message:-docker pull failed}"
  done
done
echo "pulled ${#missing[@]} image(s) from $registry with a Fireworks OIDC token for account $account"
