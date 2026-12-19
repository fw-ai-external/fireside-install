#!/bin/bash
# The runtime container in the foreground, for systemd to supervise. It runs
# Temporal, PostgreSQL, the worker and the job watcher, and starts each job's
# container through this host's Docker.
set -euo pipefail
: "${CONTAINER_NAME:?}" "${RUNTIME_IMAGE:?}" "${JOB_IMAGE:?}" "${DATA_DIR:?}" "${CONFIG_DIR:?}"

# The Gateway API (gRPC and REST), when the host has an API_PORT: the
# container serves it on 8080 (API_ADDR in runtime.env). The cloud's firewall decides who connects.
publish=()
if [ -n "${API_PORT:-}" ]; then
  publish=(-p "$API_PORT:8080")
fi

# Read-only root filesystem, no Linux capabilities, no privilege gain: the
# container writes only to the data volume and /tmp (PostgreSQL's socket).
# It still holds the host's Docker socket to start job containers, which is
# root-equivalent on the host; these flags limit what a compromised process
# can do inside the container, not through that socket.
exec docker run --rm --init --name "$CONTAINER_NAME" \
  --user 10001:10001 \
  --read-only --tmpfs /tmp:rw,nosuid,nodev,noexec,size=64m \
  --cap-drop ALL --security-opt no-new-privileges \
  --group-add "$(stat -c %g /var/run/docker.sock)" \
  --env-file "$CONFIG_DIR/runtime.env" -e "IMAGE=$JOB_IMAGE" -e "BATCH_IMAGE=${BATCH_JOB_IMAGE:-}" \
  -e "FIRESIDE_RELEASE_VERSION=${RELEASE_VERSION:-}" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$DATA_DIR:/var/lib/fireside/temporal" \
  -v "$CONFIG_DIR:$CONFIG_DIR:ro" \
  ${publish[@]+"${publish[@]}"} \
  "$RUNTIME_IMAGE" serve
