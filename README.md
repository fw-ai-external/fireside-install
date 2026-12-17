# Fireside gcp 0.1.5: Terraform

- `gcp/`: Compute Engine runtime (`modules/network`, `modules/runtime-base`, `modules/runtime-vm`,
  `modules/runtime-host`, `modules/cl-storage`) and its examples. Start with `gcp/examples/quickstart`.

To run in a VPC you already have, read `existing-vpc.md` first.

Each quickstart reads `fireside-release.json` from its own directory: this release's VM images and
image digests. Every module in this package is version 0.1.5; reference them by path, as the examples do.
