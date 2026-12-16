#!/bin/bash
# Lets the host's Docker pull the runtime and job images from Artifact
# Registry or Container Registry as the VM's service account. Runs before
# prepare.sh, which pulls whichever the host does not have; an image the host
# has (a Fireside VM image preloads both) needs no login. Images under
# FIRESIDE_REGISTRY are left to fireside-registry-login.sh, which ran first
# with a Fireworks OIDC token: a credential helper for the same host would
# take over from that login. The runtime container never pulls: it runs the
# job image the host already has, by digest.
#
# The release verifier's image counts too when verify-release.sh would pull it
# (releases are signed and ALLOW_UNSIGNED_IMAGES isn't 1), so a cosign_mirror in Artifact Registry gets
# a login even when the images are cached. signing.env is read as data, never
# sourced, the way verify-release.sh reads it.
set -euo pipefail
: "${RUNTIME_IMAGE:?}" "${JOB_IMAGE:?}" "${HOME:?}"
mkdir -p "$HOME"
signing_env="${RELEASE_SIGNING_DIR:-${CONFIG_DIR:-}/release-signing}/signing.env"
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
# Parsed as runtime_host's fireside-registry-login.sh parses it: this skips
# exactly the host that login covers.
fireside_host=""
[ -z "${FIRESIDE_REGISTRY:-}" ] || fireside_host="${FIRESIDE_REGISTRY%%/*}"
hosts=()
for image in "$RUNTIME_IMAGE" "$JOB_IMAGE" ${BATCH_JOB_IMAGE:+"$BATCH_JOB_IMAGE"} ${verifier:+"$verifier"}; do
  docker image inspect "$image" >/dev/null 2>&1 && continue
  if [ -n "${FIRESIDE_REGISTRY:-}" ]; then
    case "$image" in "$FIRESIDE_REGISTRY"/*) continue ;; esac
  fi
  host="${image%%/*}"
  case "$host" in
    *-docker.pkg.dev | gcr.io | *.gcr.io)
      if [ "$host" = "$fireside_host" ]; then
        echo "$image is on $host, the Fireside release registry's host, but outside $FIRESIDE_REGISTRY: Docker can log in to one host only one way, and that host uses the Fireworks OIDC login. Push it to another registry host." >&2
        exit 1
      fi
      hosts+=("$host")
      ;;
  esac
done
if [ "${#hosts[@]}" -gt 0 ]; then
  docker-credential-gcr configure-docker --registries="$(IFS=,; echo "${hosts[*]}")" >/dev/null
fi
