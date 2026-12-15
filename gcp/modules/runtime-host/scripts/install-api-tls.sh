#!/bin/bash
# README: TLS. Installs a valid new version; "check" also restarts UNIT.
set -euo pipefail
: "${API_TLS_DIR:?}"
d="$API_TLS_DIR"
keep() { echo "$1" >&2; [ -s "$d/key.pem" ] && exit 0; exit 1; }
command -v openssl >/dev/null || keep "No openssl."
pem="$(bash "$(dirname "$0")/fetch-api-tls.sh" | tr -d '\r')" || keep "Cannot read the secret."
sum="$(printf '%s\n' "$pem" | sha256sum)"
[ "$sum" = "$(cat "$d/sha256" 2>/dev/null)" ] && exit 0
u=10001
install -d -m 0700 -o $u -g $u "$d"
t="$(mktemp -d "$d/.new.XXXXXX")"
trap 'rm -rf "$t"' EXIT
if ! printf '%s\n' "$pem" | awk -v d="$t" '
/^-----BEGIN CERTIFICATE-----$/ { o = d "/cert.pem"; c++ }
/^-----BEGIN (RSA |EC )?PRIVATE KEY-----$/ { o = d "/key.pem"; k++ }
o { print > o }
/^-----END / { o = "" }
END { if (c < 1 || k != 1) { exit 1 } }' ||
  [ "$(openssl x509 -noout -pubkey -in "$t/cert.pem" 2>/dev/null)" != "$(openssl pkey -pubout -in "$t/key.pem" 2>/dev/null)" ] ||
  ! openssl x509 -noout -checkend 0 -in "$t/cert.pem" >/dev/null ||
  [[ "$(openssl x509 -noout -dateopt iso_8601 -startdate -in "$t/cert.pem")" > "notBefore=$(date -u '+%F %TZ')" ]]; then
  keep "Not installed: not a valid certificate with its key."
fi
echo "$sum" >"$t/sha256"
chown $u:$u "$t/cert.pem" "$t/key.pem"
chmod 0400 "$t/key.pem"
openssl x509 -noout -fingerprint -sha256 -enddate -in "$t/cert.pem" | sed 's/^/Installing: /'
mv -f "$t/cert.pem" "$t/key.pem" "$t/sha256" "$d/"
if [ "${1:-}" = check ]; then
  systemctl try-restart "$UNIT"
fi
