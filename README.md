# Fireside aws 0.1.5: Terraform

Install with one command, from any machine with the AWS CLI signed in to your account
(Fireworks must have shared this release's AMI with it):

```bash
curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/refs/tags/aws/v0.1.5/install.sh |
  bash -s -- aws --region <region> --fireworks-account <account>
```

`install.sh` downloads this package, fetches Terraform if you need it, and runs
`aws/examples/quickstart/install.sh` with your arguments (`--help` lists them).

- `aws/`: EC2 runtime and its examples; `aws/cloudformation/fireside-runtime.yaml` for CloudFormation.
  Start with `aws/examples/quickstart`.

To run in a VPC you already have, read `existing-vpc.md` first.

Each quickstart reads `fireside-release.json` from its own directory: this release's VM images and
image digests. Every module in this package is version 0.1.5; reference them by path, as the examples do.
