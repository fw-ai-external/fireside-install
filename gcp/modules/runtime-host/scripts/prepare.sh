#!/bin/bash
# Runs before every start of the runtime container: mounts the work disk
# (formatting it only when it is blank), pulls both images and verifies them
# against the signed release, prepares the data and work directories, and
# fetches the API key.
set -euo pipefail
: "${WORK_DEVICE?}" "${WORK_MOUNT:?}" "${RUNTIME_IMAGE:?}" "${JOB_IMAGE:?}" "${STATE_DIR:?}" "${DATA_DIR:?}" "${WORK_DIR:?}"
# The runtime image's user (runtime/Dockerfile). PostgreSQL refuses root.
RUNTIME_UID=10001

if [ -n "$WORK_DEVICE" ] && ! mountpoint -q "$WORK_MOUNT"; then
  for _ in $(seq 60); do
    [ -e "$WORK_DEVICE" ] && break
    sleep 2
  done
  [ -e "$WORK_DEVICE" ] || { echo "work disk $WORK_DEVICE is not attached" >&2; exit 1; }
  # blkid -p exits 2 only when it finds no filesystem or partition table. Any
  # other failure must not lead to a format: the disk holds the job records
  # and Temporal's database.
  rc=0
  blkid -p "$WORK_DEVICE" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "formatting blank work disk $WORK_DEVICE"
    mkfs.ext4 -q -m 0 -E lazy_itable_init=0,lazy_journal_init=0,discard "$WORK_DEVICE"
  elif [ "$rc" -ne 0 ]; then
    echo "blkid failed on $WORK_DEVICE (exit $rc); not formatting it" >&2
    exit 1
  fi
  mkdir -p "$WORK_MOUNT"
  mount -o discard,defaults,nosuid,nodev "$WORK_DEVICE" "$WORK_MOUNT"
  # A disk resized in Terraform grows its filesystem on the next boot.
  resize2fs "$WORK_DEVICE" >/dev/null 2>&1 || true
fi

# Pinned by digest: one the host has (a VM image preloads both) is the one.
for image in "$RUNTIME_IMAGE" "$JOB_IMAGE"; do
  docker image inspect "$image" >/dev/null 2>&1 || docker pull --quiet "$image"
done

# Both must be images of a signed release, checked offline against the
# manifest a Fireside VM image carries (release-signing/verify-release.sh).
# Until releases are signed this only warns.
bash "$(dirname "$0")/release-signing/verify-release.sh" \
  "${RELEASE_MANIFEST:-/var/lib/fireside/release/fireside-release.json}" "$RUNTIME_IMAGE" "$JOB_IMAGE"

[ -z "${BATCH_JOB_IMAGE:-}" ] || bash "$(dirname "$0")/both.sh" prepare
# Job containers run as the job image's own user, which must own their work
# directory and be able to read the key file.
mkdir -p "$STATE_DIR"
docker run --rm --entrypoint id "$JOB_IMAGE" -u >"$STATE_DIR/container-uid"
docker run --rm --entrypoint id "$JOB_IMAGE" -g >"$STATE_DIR/container-gid"
owner="$(cat "$STATE_DIR/container-uid"):$(cat "$STATE_DIR/container-gid")"
mkdir -p "$WORK_DIR"
if [ "$(stat -c %u:%g "$WORK_DIR")" != "$owner" ]; then
  chown -R "$owner" "$WORK_DIR"
fi
chmod 0700 "$WORK_DIR"

# Temporal's PostgreSQL data, owned by the runtime image's user.
mkdir -p "$DATA_DIR"
if [ "$(stat -c %u "$DATA_DIR")" != "$RUNTIME_UID" ]; then
  chown -R "$RUNTIME_UID:$RUNTIME_UID" "$DATA_DIR"
fi
chmod 0700 "$DATA_DIR"

# With an egress proxy, keep the jobs off it (written only then).
if [ -f "$(dirname "$0")/egress-firewall.sh" ]; then
  bash "$(dirname "$0")/egress-firewall.sh"
fi

bash "$(dirname "$0")/fetch-api-key.sh"
