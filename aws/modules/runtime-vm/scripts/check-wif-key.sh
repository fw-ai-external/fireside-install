#!/bin/bash
# Existing EC2 WIF startup hook. The host refresher owns this directory.
set -euo pipefail
: "${JOB_IMAGE:?}" "${KEY_DIR:?}"

# Mount the directory exactly as the worker does so atomic file replacements
# stay visible. --mount fails if the publisher's directory is missing.
exec docker run --rm --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges \
  --mount "type=bind,src=$KEY_DIR,dst=/run/fireworks,readonly" \
  -e FIREWORKS_API_KEY_FILE=/run/fireworks/api-key --entrypoint python "$JOB_IMAGE" \
  -c 'import os, sys
from fireside_jobs.batch.credentials import InferenceCredential
if os.geteuid() == 0:
    sys.exit("WIF preflight requires a non-root BIJ job image")
InferenceCredential().read()'
