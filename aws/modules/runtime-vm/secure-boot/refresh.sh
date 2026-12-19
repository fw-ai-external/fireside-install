#!/bin/bash
# Replaces al2023-uefi.vars with the UEFI variable store from the current
# amazon-linux-sb-keys package, read from the public amazonlinux:2023 image.
# Needs Docker. Prints the package, the release and the new file's SHA-256 for
# README.md.
set -euo pipefail
cd "$(dirname "$0")"
docker run --rm --platform linux/amd64 amazonlinux:2023 bash -c '
  dnf install -q -y amazon-linux-sb-keys >/dev/null
  rpm -q amazon-linux-sb-keys >&2
  cat /etc/system-release >&2
  cat /usr/share/amazon-linux-sb-keys/uefi.vars' >al2023-uefi.vars.new
[ "$(base64 -d <al2023-uefi.vars.new | head -c 8)" = AMZNUEFI ] || { rm -f al2023-uefi.vars.new; echo "not an EC2 UEFI variable store" >&2; exit 1; }
mv al2023-uefi.vars.new al2023-uefi.vars
shasum -a 256 al2023-uefi.vars
