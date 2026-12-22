# Fireside gcp 0.1.9: Terraform

Install with one command, from any machine with gcloud signed in to your project:

```bash
curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/v0.1.9/install.sh |
  bash -s -- gcp --project <project> --fireworks-account <account>
```

`install.sh` downloads this package, fetches Terraform if you need it, and runs
`gcp/examples/quickstart/install.sh` with your arguments (`gcp --help` lists them).
For a signed release, `install.sh local --fireworks-account <account>` runs the runtime
on your own machine in Docker instead, with your Fireworks API key exported in
`FIREWORKS_API_KEY` (`local --help` lists its options); `install.sh` refuses an unsigned one.

- `gcp/`: Compute Engine runtime (`modules/network`, `modules/runtime-base`, `modules/runtime-vm`,
  `modules/runtime-host`, `modules/cl-storage`) and its examples. Start with `gcp/examples/quickstart`.
- `local/`: the runtime host on a laptop (`infra/local/run.sh`), which `install.sh local` starts.

To run in a VPC you already have, read `existing-vpc.md` first.

Each quickstart reads `fireside-release.json` from its own directory: this release's VM images and
image digests. Every module in this package is version 0.1.9; reference them by path, as the examples do.
