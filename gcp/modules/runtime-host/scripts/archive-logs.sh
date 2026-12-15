#!/bin/bash
# One bounded pass. The timer retries even after a job or the Runtime exits.
# No Docker socket, API key, specs or ownership records enter the archive.
set -euo pipefail
: "${CONTAINER_NAME:?}" "${JOB_IMAGE:?}" "${WORK_DIR:?}" "${LOG_STATE_DIR:?}" "${RUNNER_LOG_ROOT:?}" "${STATE_DIR:?}" "${WORK_MOUNT:?}"
mountpoint -q "$WORK_MOUNT"
[ -z "${BATCH_WORK_DIR:-}" ] || { WORK_DIR=$BATCH_WORK_DIR JOB_IMAGE=${BATCH_JOB_IMAGE:-$JOB_IMAGE} c=batch-; }
test -d "$WORK_DIR"
uid=$(cat "$STATE_DIR/${c:-}container-uid")
gid=$(cat "$STATE_DIR/${c:-}container-gid")
install -d -m 0700 -o "$uid" -g "$gid" "$LOG_STATE_DIR"
region=()
if [ -n "${AWS_REGION:-}" ]; then
  region=(-e "AWS_REGION=$AWS_REGION" -e "AWS_DEFAULT_REGION=$AWS_REGION")
fi
exec docker run --rm --init --name "$CONTAINER_NAME.log-archive" \
  --user "$uid:$gid" --read-only --tmpfs /tmp:rw,nosuid,nodev,noexec,size=32m \
  --cap-drop ALL --security-opt no-new-privileges \
  ${region[@]+"${region[@]}"} \
  -v "$WORK_DIR:/source:ro" -v "$LOG_STATE_DIR:/archive" \
  --entrypoint python "$JOB_IMAGE" -m fireside_jobs.log_archive \
  --work-dir /source --state-dir /archive --log-root "$RUNNER_LOG_ROOT"
