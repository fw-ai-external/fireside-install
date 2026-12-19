#!/bin/bash
# Lets the host's Docker pull the runtime and job images from ECR as the
# instance's role, unless the host has them. Runs before prepare.sh. The runtime
# container never pulls: it runs the job image the host already has, by digest.
# Images under FIRESIDE_REGISTRY are left to fireside-registry-login.sh, which
# ran first with a Fireworks OIDC token: a login here to the same host would
# replace that one.
set -euo pipefail
: "${RUNTIME_IMAGE:?}" "${JOB_IMAGE:?}" "${HOME:?}"
mkdir -p "$HOME"
fireside_host=""
[ -z "${FIRESIDE_REGISTRY:-}" ] || fireside_host="${FIRESIDE_REGISTRY%%/*}"
declare -A done_hosts=()
for image in "$RUNTIME_IMAGE" "$JOB_IMAGE" "${BATCH_JOB_IMAGE:-}" "${QUALIFICATION_IMAGE:-}"; do
  [ -n "$image" ] || continue
  docker image inspect "$image" >/dev/null 2>&1 && continue
  if [ -n "$fireside_host" ]; then
    case "$image" in "$FIRESIDE_REGISTRY"/*) continue ;; esac
  fi
  host="${image%%/*}"
  if [ "$host" = "$fireside_host" ]; then
    echo "$image is on $host, the Fireside release registry's host, but outside $FIRESIDE_REGISTRY: Docker can log in to one host only one way, and that host uses the Fireworks OIDC login. Push it to another registry." >&2
    exit 1
  fi
  # <account>.dkr.ecr.<region>.amazonaws.com
  if [[ "$host" =~ ^[0-9]{12}\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$ ]] && [ -z "${done_hosts[$host]:-}" ]; then
    aws ecr get-login-password --region "${BASH_REMATCH[1]}" |
      docker login --username AWS --password-stdin "$host" >/dev/null
    done_hosts[$host]=1
  fi
done
