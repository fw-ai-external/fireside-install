# Prepare CL storage for an existing Fireside runtime

This example only grants storage access. **It cannot run CL by itself:** the shared
Fireside runtime also needs a qualified private CL job adapter and the dedicated
CL runtime preset with its job submission integration. It does
not replace Temporal, install a second runtime, or provide a shell/SSH path.

Before applying, have an existing Fireside runtime service account and GCS
objects/prefixes for config, datasets, and native CL state/snapshots. They can
share a bucket under separate prefixes. Each bucket must use uniform
bucket-level access. The native config must contain no credentials.

1. Copy this example into your infrastructure repo, pin the module source to
   a reviewed commit, and add your Terraform backend.
2. Populate `terraform.tfvars` from the example using the existing runtime's
   `service_account_email` output. `config_uri` names the exact native config
   object. `state_prefixes` must cover `run_uri` and `snapshot_uri`, with a
   trailing `/`. Omit dataset scopes already authorized by the shared runtime.
3. Run `terraform init` and review `terraform plan`, then `terraform apply`.
   Only conditional bucket IAM memberships are created; no job is submitted.

In a Terraform root that already owns a runtime, compose the companion module
directly with `service_account_email = module.runtime.service_account_email`.
Bucket ownership and the existing VM identity remain unchanged. IAM conditions
do not override broader grants that identity already has; see the
[module contract](../cl_storage).

For a CL job, deliver a qualified adapter image pinned by digest (including
offline tokenizer assets) and the SHA-256 of the exact native config bytes,
e.g. from `sha256sum config.json`. This example does not define the future job
payload. Config verification, preflight, start/resume/cancel/cleanup and job
status/log access belong to the CL adapter and operator. Registry access and
API-key delivery remain owned by the shared runtime. Applying this example
does not claim that integration is available.
