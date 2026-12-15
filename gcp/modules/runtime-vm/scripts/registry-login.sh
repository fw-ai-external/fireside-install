#!/bin/bash
# Lets the host's Docker pull the runtime and job images from Artifact
# Registry or Container Registry as the VM's service account. Runs before
# prepare.sh, which pulls whichever the host does not have; an image the host
# has (a Fireside VM image preloads both) needs no login. The runtime container never pulls: it runs the
# job image the host already has, by digest.
set -euo pipefail
: "${RUNTIME_IMAGE:?}" "${JOB_IMAGE:?}" "${HOME:?}"
mkdir -p "$HOME"
hosts=()
for image in "$RUNTIME_IMAGE" "$JOB_IMAGE" ${BATCH_JOB_IMAGE:+"$BATCH_JOB_IMAGE"}; do
  docker image inspect "$image" >/dev/null 2>&1 && continue
  host="${image%%/*}"
  case "$host" in
    *-docker.pkg.dev | gcr.io | *.gcr.io) hosts+=("$host") ;;
  esac
done
if [ "${#hosts[@]}" -gt 0 ]; then
  docker-credential-gcr configure-docker --registries="$(IFS=,; echo "${hosts[*]}")" >/dev/null
fi
