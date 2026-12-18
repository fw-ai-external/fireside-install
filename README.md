# Fireside gcp 0.1.6: Terraform

Install with one command, from any machine with gcloud signed in to your project:

```bash
curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/v0.1.6/install.sh |
  bash -s -- --project <project> --fireworks-account <account>
```

`install.sh` downloads this package, fetches Terraform if you need it, and runs
`gcp/examples/quickstart/install.sh` with your arguments (`--help` lists them).

- `gcp/`: Compute Engine runtime (`modules/network`, `modules/runtime-base`, `modules/runtime-vm`,
  `modules/runtime-host`, `modules/cl-storage`) and its examples. Start with `gcp/examples/quickstart`.

To run in a VPC you already have, read `existing-vpc.md` first.

Each quickstart reads `fireside-release.json` from its own directory: this release's VM images and
image digests. Every module in this package is version 0.1.6; reference them by path, as the examples do.
