#!/bin/bash
# The release's signed manifest, its bundle and Sigstore's trust root, for
# prepare.sh to verify the pulled images against: they don't fit in EC2's
# 16 KB of user data, so the install puts them in the artifact bucket, named by
# their SHA-256 (release.tf), and only the hashes ride in host.env. Each file
# is checked against its hash before it is used, so anyone who can write the
# bucket can stop the start, never change what the host trusts. A file already
# here with the right hash is kept: restarts don't fetch again.
set -euo pipefail
: "${RELEASE_FILES:?}" "${RELEASE_MANIFEST:?}" "${IMAGE_TRUSTED_ROOT:?}" "${AWS_REGION:?}" "${HOME:?}"
: "${RELEASE_MANIFEST_SHA256:?}" "${RELEASE_BUNDLE_SHA256:?}" "${TRUSTED_ROOT_SHA256:?}"
mkdir -p "$HOME"

sha256() { sha256sum "$1" | cut -d' ' -f1; }

# fetch <sha256> <path>
fetch() {
  [ -f "$2" ] && [ "$(sha256 "$2")" = "$1" ] && return 0
  mkdir -p "$(dirname "$2")"
  local tmp
  tmp="$(mktemp "$2.XXXXXX")"
  if ! aws s3 cp --only-show-errors --region "$AWS_REGION" "$RELEASE_FILES/$1" "$tmp"; then
    rm -f "$tmp"
    echo "fetch-release: can't read $RELEASE_FILES/$1, the release file for $2 (the install writes it; the instance's role reads it)" >&2
    exit 1
  fi
  if [ "$(sha256 "$tmp")" != "$1" ]; then
    rm -f "$tmp"
    echo "fetch-release: $RELEASE_FILES/$1 isn't the file the install pinned for $2 (SHA-256 mismatch): refusing it" >&2
    exit 1
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$2"
}

fetch "$RELEASE_MANIFEST_SHA256" "$RELEASE_MANIFEST"
fetch "$RELEASE_BUNDLE_SHA256" "$RELEASE_MANIFEST.sigstore.json"
fetch "$TRUSTED_ROOT_SHA256" "$IMAGE_TRUSTED_ROOT"
