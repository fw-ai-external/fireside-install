#!/bin/bash
# verify-release.sh <manifest> <image>...: the images belong to the signed
# release (docs/supply-chain.md). No python or jq (COS).
set -euo pipefail
[ $# -ge 2 ] || { echo "usage: $0 <manifest> <image> ..." >&2; exit 2; }
manifest="$1"
shift
anchor="${RELEASE_SIGNING_DIR:-$(cd "$(dirname "$0")" && pwd)}"

# signing.env, read as data: never sourced.
SIGNING_MODE='' SIGNER_IDENTITY_REGEXP='' SIGNER_OIDC_ISSUER='' COSIGN_IMAGE=''
while IFS='=' read -r key value; do
  case "$key" in
    SIGNING_MODE | SIGNER_IDENTITY_REGEXP | SIGNER_OIDC_ISSUER | COSIGN_IMAGE) printf -v "$key" '%s' "$value" ;;
  esac
done <"$anchor/signing.env"

if [ -z "$SIGNING_MODE" ]; then
  echo "verify-release: warning: Fireside releases are not signed yet; running $* unverified" >&2
  exit 0
fi
if [ "${ALLOW_UNSIGNED_IMAGES:-}" = 1 ]; then
  echo "verify-release: WARNING: ALLOW_UNSIGNED_IMAGES=1: running $* without checking the release signature" >&2
  exit 0
fi
die() {
  echo "verify-release: refusing to start: $*" >&2
  echo "verify-release: (development builds only: ALLOW_UNSIGNED_IMAGES=1 skips this check)" >&2
  exit 1
}

bundle="$manifest.sigstore.json"
[ -f "$manifest" ] || die "no release manifest at $manifest; Fireside releases are signed, so the images must come from one"
[ -f "$bundle" ] || die "no signature bundle at $bundle"
# A VM image carries the verifier image; elsewhere it is pulled once.
docker image inspect "$COSIGN_IMAGE" >/dev/null 2>&1 || docker pull --quiet "$COSIGN_IMAGE" >/dev/null ||
  die "the verifier image $COSIGN_IMAGE is not on this host and cannot be pulled"

# cosign runs as its image's own user: it reads copies, whatever the owner
# and mode of the originals.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/anchor" "$stage/release"
cp "$manifest" "$stage/release/fireside-release.json"
cp "$bundle" "$stage/release/fireside-release.json.sigstore.json"
case "$SIGNING_MODE" in
  keyless)
    # Else the VM image's (preload.sh).
    root="$anchor/trusted_root.json"
    [ -f "$root" ] || root="${IMAGE_TRUSTED_ROOT:-/var/lib/fireside/release-signing/trusted_root.json}"
    [ -f "$root" ] || die "SIGNING_MODE=keyless needs $root"
    cp "$root" "$stage/anchor/trusted_root.json"
    pin=(--certificate-identity-regexp "$SIGNER_IDENTITY_REGEXP" --certificate-oidc-issuer "$SIGNER_OIDC_ISSUER"
      --trusted-root /anchor/trusted_root.json)
    ;;
  kms)
    [ -f "$anchor/cosign.pub" ] || die "SIGNING_MODE=kms needs $anchor/cosign.pub"
    cp "$anchor/cosign.pub" "$stage/anchor/"
    # Release signatures made with the key are not logged (sign-release.sh).
    pin=(--key /anchor/cosign.pub --insecure-ignore-tlog)
    ;;
  *) die "unknown SIGNING_MODE '$SIGNING_MODE' in $anchor/signing.env" ;;
esac
chmod -R a+rX "$stage"
if ! out="$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
  -v "$stage/anchor:/anchor:ro" -v "$stage/release:/release:ro" "$COSIGN_IMAGE" \
  verify-blob "${pin[@]}" --bundle /release/fireside-release.json.sigstore.json /release/fireside-release.json 2>&1)"; then
  die "$manifest is not signed by the Fireside release workflow: $out"
fi

ref_re='^[a-z0-9.-]+(:[0-9]+)?/[^@[:space:]]+@sha256:[a-f0-9]{64}$'
for image in "$@"; do
  [[ "$image" =~ $ref_re ]] || die "$image is not pinned as <registry-host>/<path>@sha256:<64 hex>"
  # The ref as a JSON value of a "ref" key (refs hold no quote or backslash).
  pattern="\"ref\"[[:space:]]*:[[:space:]]*\"${image//./[.]}\""
  # The copy cosign verified, not the original, which could change meanwhile.
  grep -Eq "$pattern" "$stage/release/fireside-release.json" || die "$image is not an image of the signed release $manifest"
  docker image inspect "$image" >/dev/null 2>&1 || die "$image is not on this host under that digest"
done
echo "verify-release: $* verified against $(basename "$manifest") ($SIGNING_MODE)"
