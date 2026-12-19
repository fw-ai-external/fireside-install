#!/bin/bash
# Prints the CloudFormation quick-create link for a release: the console's
# "Create stack" page with fireside-runtime.yaml loaded and the release's AMI
# for the region filled in. The customer fills in the rest and creates the
# stack with their own credentials (design §4.3 item 4).
#
#   quick-create-link.sh <template-url> <fireside-release.json> <region>
#
# template-url is fireside-runtime.yaml where the release publishes it: an
# https:// URL CloudFormation can read (in practice, S3).
set -euo pipefail
[ $# -eq 3 ] || { echo "usage: $0 <template-url> <fireside-release.json> <region>" >&2; exit 2; }
command -v python3 >/dev/null || { echo "$0 needs python3" >&2; exit 1; }
python3 -I - "$@" <<'PY'
import json, re, sys
from urllib.parse import quote, urlencode
url, manifest_path, region = sys.argv[1:]
if not url.startswith("https://"):
    sys.exit(f"template URL must be https://, got {url!r}")
if not re.fullmatch(r"[a-z]{2}(-[a-z]+)+-\d+", region):
    sys.exit(f"not a region: {region!r}")
with open(manifest_path) as f:
    manifest = json.load(f)
ami = manifest.get("vm_images", {}).get("aws", {}).get(region)
if not isinstance(ami, str) or not re.fullmatch(r"ami-[0-9a-f]{8,17}", ami):
    sys.exit(f"{manifest_path} has no AMI for {region}: vm_images.aws = {manifest.get('vm_images', {}).get('aws')}")
query = urlencode({"templateURL": url, "stackName": "fireside", "param_ImageId": ami}, quote_via=quote, safe="")
print(f"https://{region}.console.aws.amazon.com/cloudformation/home?region={region}#/stacks/quickcreate?{query}")
PY
