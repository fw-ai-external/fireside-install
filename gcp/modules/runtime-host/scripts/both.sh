#!/bin/bash
# Written only for workload = "both": batch jobs run from BATCH_JOB_IMAGE
# beside the training image (JOB_IMAGE). The two images run as different
# users, so the batch one gets a work directory (BATCH_WORK_DIR) and a copy of
# the key (BATCH_KEY_DIR) of its own; the runtime gives batch jobs those
# (BATCH_IMAGE, BATCH_KEY_DIR and BATCH_WORK_DIR in runtime.env).
#
#   both.sh prepare   from prepare.sh, before WORK_DIR goes to the training
#                     image's user: pull and verify the batch image, and give
#                     its user BATCH_WORK_DIR. A runtime's workload is fixed at
#                     installation (the runtime refuses a change), so no other
#                     workload's directory is ever moved here; a disk from before
#                     the runtime recorded its workload must not have run batch.
#   both.sh key       from fetch-api-key.sh, after it installs KEY_DIR's key:
#                     the same key in BATCH_KEY_DIR, readable by that user. The
#                     renewal timer runs it with host.env only: no image names.
set -euo pipefail
: "${BATCH_KEY_DIR:?}" "${STATE_DIR:?}" "${KEY_DIR:?}"
owner() { echo "$(cat "$STATE_DIR/batch-container-uid"):$(cat "$STATE_DIR/batch-container-gid")"; }

case "${1:-}" in
  prepare)
    : "${BATCH_JOB_IMAGE:?}" "${BATCH_WORK_DIR:?}" "${DATA_DIR:?}"
    mkdir -p "$STATE_DIR"
    docker image inspect "$BATCH_JOB_IMAGE" >/dev/null 2>&1 || docker pull --quiet "$BATCH_JOB_IMAGE"
    bash "$(dirname "$0")/release-signing/verify-release.sh" \
      "${RELEASE_MANIFEST:-/var/lib/fireside/release/fireside-release.json}" "$BATCH_JOB_IMAGE"
    docker run --rm --entrypoint id "$BATCH_JOB_IMAGE" -u >"$STATE_DIR/batch-container-uid"
    docker run --rm --entrypoint id "$BATCH_JOB_IMAGE" -g >"$STATE_DIR/batch-container-gid"
    # A work disk from before the runtime recorded its workload ran one:
    # training (the default then) or batch. Training becomes both by adding
    # batch beside it; batch would leave its jobs' claims in WORK_DIR. Only
    # batch launches supervisors, and it journals each launch under
    # supervisor-launches on this disk (runtime/worker/job reserveLaunch):
    # refuse a disk that has them, before the runtime starts. Image users
    # play no part, as a new release's images may run as other users.
    if [ ! -s "$DATA_DIR/workload" ] && [ -d "$DATA_DIR/supervisor-launches" ]; then
      echo "both.sh: this work disk ran batch jobs before workloads were recorded, and a runtime's workload is fixed at installation: set workload back to batch, or install a new runtime for both" >&2
      exit 1
    fi
    mkdir -p "$BATCH_WORK_DIR"
    if [ "$(stat -c %u:%g "$BATCH_WORK_DIR")" != "$(owner)" ]; then
      chown -R "$(owner)" "$BATCH_WORK_DIR"
    fi
    chmod 0700 "$BATCH_WORK_DIR"
    ;;
  key)
    install -d -m 0755 "$BATCH_KEY_DIR"
    tmp="$(mktemp "$BATCH_KEY_DIR/.api-key.XXXXXX")"
    cat "$KEY_DIR/api-key" >"$tmp"
    chown "$(owner)" "$tmp"
    chmod 0400 "$tmp"
    # Renamed into place: a reader sees the old key or the new one, never half of one.
    mv -f "$tmp" "$BATCH_KEY_DIR/api-key"
    ;;
  *)
    echo "usage: both.sh prepare | key" >&2
    exit 2
    ;;
esac
