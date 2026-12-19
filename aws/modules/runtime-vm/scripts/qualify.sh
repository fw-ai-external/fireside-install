#!/bin/bash
# Fixed qualification code calls the Gateway in the runtime network namespace.
# This namespace also exposes Temporal to the trusted driver; it is not a
# Gateway-only network boundary. No Docker socket or host filesystem is mounted.
set -euo pipefail
: "${CONFIG_DIR:?}" "${CONTAINER_NAME:?}" "${STATE_DIR:?}" "${KEY_DIR:?}"
manifest="$CONFIG_DIR/qualification.json"
image="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["driver_image"])' "$manifest")"
# Authenticate a driver in a different ECR registry using the existing role.
# This grants no repository permissions; unapproved pulls still fail normally.
QUALIFICATION_IMAGE="$image" /bin/bash "$CONFIG_DIR/registry-login.sh"
docker pull --quiet "$image"
# systemd Type=simple can be active before Docker creates its container.
for _ in $(seq 60); do
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" = true ] && break
  sleep 2
done
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" = true ] || {
  echo 'qualification: runtime container did not start within two minutes' >&2
  exit 1
}
# The existing key belongs to the job image's user. Do not copy it or pass its value.
owner="$(cat "$STATE_DIR/container-uid"):$(cat "$STATE_DIR/container-gid")"
exec docker run --rm --init --name "$CONTAINER_NAME-qualification" \
  --network "container:$CONTAINER_NAME" --user "$owner" \
  --read-only --tmpfs /tmp:rw,nosuid,nodev,noexec,size=16m \
  --cap-drop ALL --security-opt no-new-privileges \
  --pids-limit 64 --cpus 1 --memory 256m \
  -v "$manifest:/qualification.json:ro" -v "$KEY_DIR:/run/fireworks:ro" \
  "$image" --manifest /qualification.json --execute
