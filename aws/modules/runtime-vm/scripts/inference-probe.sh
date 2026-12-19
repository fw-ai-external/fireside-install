#!/bin/bash
# inference_probe: one 1-token chat completion to PROBE_MODEL with the host's
# current key, on a timer. It shows that a renewed key still serves inference
# once the first key has expired. It logs the HTTP status, the OAuth error code
# and when the key in use was installed; never the key or the reply.
set -euo pipefail
: "${STATE_DIR:?}" "${KEY_DIR:?}" "${CONFIG_DIR:?}" "${PROBE_MODEL:?}"
token_url="${FIREWORKS_TOKEN_URL:-https://api.fireworks.ai/inference/v1/oauth/token}"
origin="${token_url%%://*}://$(printf '%s' "${token_url#*://}" | cut -d/ -f1)"
key_file="$KEY_DIR/api-key"
if [ ! -s "$key_file" ]; then
  echo "inference probe: no key installed yet" >&2
  exit 1
fi

install -d -m 0700 "$STATE_DIR/probe"
work="$(mktemp -d "$STATE_DIR/probe/XXXXXX")"
trap 'rm -rf "$work"' EXIT
# The key goes through a file, never argv. Its install time is logged as the
# evidence of which key answered, so it must be the time of the key read: if
# the refresher renames a new key into place in between, read both again.
for _ in 1 2 3; do
  before="$(date -u -r "$key_file" '+%Y-%m-%dT%H:%M:%SZ')"
  printf 'Authorization: Bearer %s' "$(cat "$key_file")" >"$work/auth"
  installed="$(date -u -r "$key_file" '+%Y-%m-%dT%H:%M:%SZ')"
  [ "$before" = "$installed" ] && break
done
# PROBE_MODEL is validated by Terraform: no quotes or backslashes.
printf '{"model":"%s","messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":1}' "$PROBE_MODEL" >"$work/body"

net=(-sS --http1.1 --max-time 60)
if [ -n "${EGRESS_PROXY:-}" ]; then net+=(--proxy "$EGRESS_PROXY"); fi
if [ -s "$CONFIG_DIR/extra-ca.pem" ]; then
  for system in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
    if [ -s "$system" ]; then cat "$system" >"$work/ca.pem"; break; fi
  done
  cat "$CONFIG_DIR/extra-ca.pem" >>"$work/ca.pem"
  net+=(--cacert "$work/ca.pem")
fi

if ! status="$(curl "${net[@]}" -o "$work/response" -w '%{http_code}' -H "@$work/auth" \
  -H 'Content-Type: application/json' --data-binary "@$work/body" \
  "$origin/inference/v1/chat/completions")"; then
  echo "inference probe: incomplete request (HTTP ${status:-000}), with the key installed at $installed" >&2
  exit 1
fi
if [ "$status" = 200 ]; then
  python3 - "$work/response" <<'PY' || { echo "inference probe: HTTP 200 without a chat completion" >&2; exit 1; }
import json
import sys

try:
    with open(sys.argv[1], "rb") as response:
        body = json.load(response)
except (ValueError, OSError):
    sys.exit(1)
choices = body.get("choices") if isinstance(body, dict) else None
if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
    sys.exit(1)
message = choices[0].get("message")
if not isinstance(message, dict):
    sys.exit(1)
has_message = isinstance(message.get("content"), str) or isinstance(message.get("reasoning_content"), str)
sys.exit(0 if has_message else 1)
PY
  echo "inference probe: $PROBE_MODEL answered (HTTP 200) with the key installed at $installed"
  exit 0
fi
error="$(grep -o '"code" *: *"[^"]*"' "$work/response" 2>/dev/null | head -1 | cut -d'"' -f4 || true)"
echo "inference probe: $PROBE_MODEL failed with HTTP $status${error:+ ($error)}, with the key installed at $installed" >&2
exit 1
