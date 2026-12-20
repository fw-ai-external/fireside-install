#!/bin/bash
# Keyless: exchanges the host's cloud identity token (identity-token.sh) for a
# short-lived Fireworks key (RFC 8693 at FIREWORKS_TOKEN_URL, over HTTP/1.1:
# the AWS Network Firewall drops HTTP/2) and writes it to the file each job
# reads per call. Nothing long-lived is stored. Runs before each start and on
# the refresh timer; an old key is left to expire, so no call loses its key.
set -euo pipefail
: "${STATE_DIR:?}" "${KEY_DIR:?}" "${CONFIG_DIR:?}" "${WIF_AUDIENCE:?}" "${CREDENTIAL_TTL_SECONDS:?}" "${CREDENTIAL_REFRESH_MINUTES:?}"
token_url="${FIREWORKS_TOKEN_URL:-https://api.fireworks.ai/inference/v1/oauth/token}"
# A request the new key must pass before it is installed: the model list, on
# the token URL's origin (scheme and host), so an overridden URL keeps it.
origin="${token_url%%://*}://$(printf '%s' "${token_url#*://}" | cut -d/ -f1)"
verify_url="$origin/inference/v1/models"
key_file="$KEY_DIR/api-key"
refresh_seconds=$((CREDENTIAL_REFRESH_MINUTES * 60))

install -d -m 0755 "$KEY_DIR"
# Scratch for the identity token, the response and the key: on the runtime's
# tmpfs state directory, never the disk-backed /tmp, and private to root. The
# identity helper gets it as TMPDIR too, so its own temporary files stay here.
install -d -m 0700 "$STATE_DIR/exchange"
work="$(mktemp -d "$STATE_DIR/exchange/XXXXXX")"
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP # a stop runs EXIT too
export TMPDIR="$work"

# Tokens and keys go through files only: never argv, the environment or a log.
if ! bash "$CONFIG_DIR/identity-token.sh" >"$work/subject"; then
  echo "getting the host's identity token for audience $WIF_AUDIENCE failed" >&2
  exit 1
fi
tr -d '\r\n' <"$work/subject" >"$work/subject.clean"
[ -s "$work/subject.clean" ] || { echo "the host's identity token is empty" >&2; exit 1; }

# Shared by the exchange and the check request; -q: no ~/.curlrc.
net=(-q -sS --http1.1 --retry 5 --max-time 60)
args=("${net[@]}" -o "$work/response" -w '%{http_code}'
  --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange"
  --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:jwt"
  --data-urlencode "subject_token@$work/subject.clean"
  --data-urlencode "requested_ttl=$CREDENTIAL_TTL_SECONDS")
if [ -n "${FIREWORKS_SERVICE_ACCOUNT:-}" ]; then
  args+=(--data-urlencode "service_account_id=$FIREWORKS_SERVICE_ACCOUNT")
fi
# The host reaches Fireworks the way the gate does: through the egress proxy
# when there is one, trusting the TLS-inspection CA as well as the system's.
if [ -n "${EGRESS_PROXY:-}" ]; then
  net+=(--proxy "$EGRESS_PROXY")
  args+=(--proxy "$EGRESS_PROXY")
fi
if [ -s "$CONFIG_DIR/extra-ca.pem" ]; then
  for system in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
    if [ -s "$system" ]; then cat "$system" >"$work/ca.pem"; break; fi
  done
  cat "$CONFIG_DIR/extra-ca.pem" >>"$work/ca.pem"
  net+=(--cacert "$work/ca.pem")
  args+=(--cacert "$work/ca.pem")
fi

# When the grant starts, near enough: the check below counts from here.
exchanged_at=$SECONDS
status="$(curl "${args[@]}" "$token_url")" || status="${status:-000}"
if [ "$status" != 200 ]; then
  # The OAuth error code only: the body may echo request material.
  error="$(grep -o '"error" *: *"[^"]*"' "$work/response" 2>/dev/null | cut -d'"' -f4 || true)"
  echo "the key exchange at $token_url failed with HTTP $status${error:+ ($error)}; is this host's binding active at Fireworks? (wif_identity output)" >&2
  if [ "$status" = 000 ]; then
    # How the connection failed: curl's "* " lines for a bare HEAD (no token).
    for max in "" 1.2; do
      curl "${net[@]}" --retry 0 ${max:+--tls-max "$max"} -vI -o /dev/null -m 20 "$origin/" 2>&1 |
        grep '^\* ' | head -20 | sed "s/^/tls probe${max:+ (TLS <= $max)}: /" >&2 || true
    done
  fi
  exit 1
fi
tr -d ' \r\n' <"$work/response" | grep -o '"access_token":"[^"]*"' | cut -d'"' -f4 | tr -d '\n' >"$work/key" || true
case "$(head -c 3 "$work/key")" in
  fw_) ;;
  *) echo "the key exchange returned no Fireworks key" >&2; exit 1 ;;
esac
expires_at="$(tr -d ' \r\n' <"$work/response" | grep -o '"expires_at":[0-9]*' | cut -d: -f2 || true)"
expires_in="$(tr -d ' \r\n' <"$work/response" | grep -o '"expires_in":[0-9]*' | cut -d: -f2 || true)"
if [ -z "$expires_in" ] && [ -n "$expires_at" ]; then expires_in=$((expires_at - $(date +%s))); fi

when="$(date -u -d "@$expires_at" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null ||
  date -u -r "$expires_at" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "${expires_at:-an unknown time}")"

# The new key must work before it replaces the old one: one request with it.
# The header is read from a file, so the key stays out of argv.
printf 'Authorization: Bearer %s' "$(cat "$work/key")" >"$work/auth"
status="$(curl "${net[@]}" -o /dev/null -w '%{http_code}' -H "@$work/auth" "$verify_url")" || status="${status:-000}"
if [ "$status" != 200 ]; then
  echo "the new key was refused: GET $verify_url returned HTTP $status. The old key, if any, stays in place. Does the binding's Fireworks service account have access?" >&2
  exit 1
fi

# Fireworks may grant less than requested (the binding's max_key_ttl). The
# timer renews every CREDENTIAL_REFRESH_MINUTES, so a grant must outlast two
# intervals: one failed renewal can then be retried before the key expires.
# A shorter grant is not installed: the old key may outlive it.
if [ -z "$expires_in" ]; then
  echo "the key exchange returned no expiry; can't check it against the renewal interval" >&2
  exit 1
fi
# What is left of it now, after the check request, not what was granted.
left=$((expires_in - (SECONDS - exchanged_at)))
if [ "$left" -lt $((2 * refresh_seconds)) ]; then
  echo "Fireworks granted a key for ${expires_in}s (${left}s left), but it is renewed every ${refresh_seconds}s: it would expire before a failed renewal is retried. Set credential_refresh_minutes (CloudFormation: CredentialRefreshMinutes) to at most $((left / 120)), or ask Fireworks for a longer max_key_ttl on this binding. The old key, if any, stays in place." >&2
  exit 1
fi

tmp="$(mktemp "$KEY_DIR/.api-key.XXXXXX")"
cat "$work/key" >"$tmp"
chown "$(cat "$STATE_DIR/container-uid"):$(cat "$STATE_DIR/container-gid")" "$tmp"
chmod 0400 "$tmp"
# Renamed into place: a reader sees the old key or the new one, never half of one.
mv -f "$tmp" "$key_file"
[ -z "${BATCH_KEY_DIR:-}" ] || bash "$(dirname "$0")/both.sh" key

# The readiness line the cutover waits for: printed only once the key has
# passed a request and outlasts two renewals. The expiry, never the value.
echo "API key ready: a request with it succeeded, and it expires at $when"
