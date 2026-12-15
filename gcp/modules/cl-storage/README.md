# CL storage preparation

This companion module grants an **existing Fireside runtime service account**
access to existing CL storage. It creates only additive bucket IAM members:

| Input | Grant |
|---|---|
| `config_uri` | `storage.objectViewer`, conditioned on that exact object |
| `dataset_prefixes` | `storage.objectViewer`, conditioned on each input prefix |
| `state_prefixes` | `storage.objectUser`, conditioned on each run/snapshot prefix, including native lease updates |

State access uses the predefined `objectUser` role for native conditional
creates and updates. That role also includes deletion, so the VM identity can
delete snapshots under these prefixes. This grant does not make snapshots
immutable or provide a retention policy; use customer-owned retention/versioning
controls where required, and qualify their compatibility with state/lease updates.

All referenced buckets must have uniform bucket-level access enabled. Prefixes
end in `/`, so `runs/one/` does not also grant access to `runs/one-other/`.
Config, inputs and state can share a bucket. Writable state prefixes cannot
cover the config object or overlap a declared input prefix. Read-only input
prefixes may include the config. These restrictions apply to this module's
grants only: existing IAM grants are additive and are not restricted here.

These object-name conditions permit direct object access, **not bucket
listing**. The native CL runtime addresses its state objects explicitly.
Choose prefixes covering all objects used by the config's `run_uri` and
`snapshot_uri`; Terraform does not open or validate that config. Omit dataset
scopes already granted by the shared runtime. Do not manage the same
service-account/bucket/role/condition grant in multiple module instances.

This does not deploy a VM, change its runtime, launch CL, expose an API, or add
SSH access. The existing Fireside host continues to run Temporal and its
registered workers. Running CL also requires a qualified private `fireworks-cl-job`
adapter image and the dedicated CL runtime preset. A native-only `fireworks-cl`
image cannot be used as the training worker's `job_image`: it does not implement
the shared `--artifact-root ... run` job-service contract. Storage grants alone
do not establish that the adapter or job submission integration is installed.

The shared runtime owns Artifact Registry access and Fireworks key renewal.
When installing the CL adapter, use the shared runtime's image-repository access and
key delivery, not another API key or a credential in config/Terraform state.
Cloud access uses the existing VM service account identity, with no new key.

CL job delivery must separately pin a qualified image by digest and the exact
native config bytes by SHA-256. The consuming adapter must verify that hash and
perform native config/tokenizer preflight before allocating training. This
module deliberately defines no job/API payload or deployment descriptor.

See the [preparation example](../continual_learning).
