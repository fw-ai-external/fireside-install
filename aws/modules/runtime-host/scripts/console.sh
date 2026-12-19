#!/bin/bash
# Runs one of the host's scripts with its output copied to the serial console
# as well as the journal. Nobody has a shell on the host, and these scripts run
# before the runtime container exists, so their errors (no key version yet, a
# failed registry login or pull, a missing work disk) would otherwise be
# unreadable. The console is readable from your machine:
#   GCP: gcloud compute instances get-serial-port-output
#   AWS: aws ec2 get-console-output --latest
# The scripts never print the API key, so the console never carries it.
set -uo pipefail
script=${1:?usage: console.sh <script> [args...]}
shift
tag="${CONTAINER_NAME:-fireside}/$(basename "$script")"

if [ ! -w /dev/console ]; then
  exec /bin/bash "$script" "$@"
fi

# stderr joins stdout so both reach the console. If writing to the console
# fails, cat drains the rest, so tee never hits a closed pipe and the script
# is never killed by SIGPIPE. The exit status is the script's.
/bin/bash "$script" "$@" 2>&1 |
  tee >({ sed -u "s|^|$tag: |" >/dev/console 2>/dev/null; cat >/dev/null; })
exit "${PIPESTATUS[0]}"
