# Install a dedicated CL runtime on GCP

This preset installs the existing Fireside VM/runtime in the customer's GCP
project and selects a private Continual Learning (CL) job image. It reuses the
shared Temporal worker, Docker job transport, durable work disk, workload identity federation
key delivery, and outbound-only network. It does not build or publish the CL
recipe. The public repository contains infrastructure and protocol integration;
the delivered private image contains the recipe and the CL job adapter.

Use a **separate installation name, Terraform state, and artifact bucket** from
an SFT/DPO installation. One runtime has one job image and workload. Replacing an
SFT runtime's job image with CL could break existing jobs. The CL preset fixes
concurrency to one and disables the Gateway API; Phase 1 operations use GCS job
records with the operator's customer ADC credentials. It creates no SSH/IAP
access, external VM address, GCP Batch job, or new public API.

## Prerequisites

- Terraform 1.9+, customer GCP credentials, and permission to create the shared
  network, VM, service account, artifact bucket, secret container and IAM grants.
- A qualified Fireside runtime image and a **private CL adapter image**, both
  pinned by digest. The latter must include offline tokenizer assets and
  implement Fireside's `list/get/create/cancel/run --spec-json` image protocol,
  fixed config/image admission, and durable job logs. The raw native
  `fireworks-cl` recipe image alone cannot run under this worker. The public
  [image preflight wrapper](../../../../worker/continual_learning/image) dispatches
  the protocol to the private `fireworks-cl-job` entrypoint.
- Existing customer buckets with uniform bucket-level access for the native
  config, input objects, and run/snapshot state. These must be separate from the
  new runtime artifact bucket; they may share one bucket under disjoint prefixes.
- A reviewed native config with no credentials, uploaded before installation.
  Record its exact object URI, GCS generation, SHA-256 of the raw bytes, `run_id`,
  `run_uri`, and `snapshot_uri`. The preset does not read native config contents
  into Terraform state. The private adapter verifies these identities against
  the downloaded, generation-pinned bytes before running the recipe.

Image pull access is granted only to `image_repositories`. An installer needs
IAM authority in each listed repository, including a private repository in a
different project. Alternatively, its owner can grant the receipt's service
account reader access separately. Do not make the image repository public.

### Image signatures

A Fireside host starts only images that a signed Fireside release lists, and
checks them against the release's signed `fireside-release.json` before it
starts (`release-signing/verify-release.sh`). The private CL adapter image is
in no signed release, and this preset boots Container-Optimized OS with no
release manifest, so the runtime refuses to start unless you set
`allow_unsigned_images = true` (as in `terraform.tfvars.example`). The host
then logs a warning and skips the signature check for both images. The digests
you pin in `runtime_image` and `job_image` are what the VM runs, so take them
only from a reviewed, qualified build. This stays until CL images ship in a
signed release.

## Install

1. Copy this root into the customer's infrastructure repository, pin its module
   sources to the reviewed Fireside revision, and configure a remote Terraform
   backend. Use a new state for CL. From this checkout the relative module paths
   already work.
2. Copy `terraform.tfvars.example` to a local `terraform.tfvars`. Fill in the
   customer region/zone, qualified image digests, immutable config reference,
   native run identities and narrowly scoped input/state prefixes. Grant the
   researchers' identities through `job_submitters`.
3. Review `terraform plan`, then apply:

   ```bash
   terraform init
   terraform plan -out=install.plan
   terraform apply install.plan
   umask 077
   terraform output -json install_receipt > install.json
   ```

4. The receipt's `wif_identity` names the VM's service account. Send it to
   Fireworks to create the workload identity federation binding. No API key is
   stored: the VM exchanges its identity for a short-lived key into tmpfs
   before startup and renews it every `credential_refresh_minutes` (1 by
   default, inside the binding's `max_key_ttl`). The VM retries startup until
   the binding is active.
5. Use `install.json` with the [CL operator tool](../../../../worker/continual_learning/operator)
   from the repository root:

   ```bash
   python -m pip install -r worker/continual_learning/operator/requirements.txt
   python worker/continual_learning/operator/cl.py --receipt install.json submit --request-id run-001
   python worker/continual_learning/operator/cl.py --receipt install.json status JOB_ID
   python worker/continual_learning/operator/cl.py --receipt install.json logs JOB_ID
   ```

   The operator uses customer ADC and never reads the API key or accesses the
   VM. Its other commands inspect results, cancel, resume or clean up a job.
   Terraform success proves resource creation, **not runtime readiness or a
   completed CL job**. Job status/artifacts confirm private adapter execution.

The receipt is non-secret JSON using schema `fireside-cl-install-v1`. It binds
the operator to `artifact_root`, both image digests, `config_ref`, native
`run_id`/`run_uri`/`snapshot_uri`, the VM identity, and the admitted storage/API
scopes, Fireworks account and optional API origin. Treat it as customer-private metadata. It contains a secret resource
name, never a secret value, and no API endpoint.

The `CL_CONFIG_REF`, `CL_JOB_IMAGE`, `CL_ALLOWED_STATE_PREFIXES` and
`CL_ALLOWED_API_ORIGINS` environment settings go to the private adapter through
the existing host's job environment. Jobs cannot select another image/config
or an unapproved API destination. API origins are HTTPS origins without paths;
if a proxy is used, set `fireworks_base_url` and allow its origin explicitly.
The fixed native config must agree with that API destination.

## Data and permissions

| Location | Contents | VM permission |
| --- | --- | --- |
| New artifact bucket, `jobs/` | Public job envelope, job status/control and adapter log artifacts | Object read/write/list for the dedicated bucket |
| Exact `config_ref.uri` | Immutable, credential-free native config bytes | Read that object only |
| `dataset_prefixes` | Existing input objects referenced by the native config | Read objects under these prefixes |
| `state_prefixes` | Native run manifests/leases/checkpoints and snapshot outputs | Read/write objects under these prefixes |
| Work disk | Local Temporal/PostgreSQL database and worker records | Mounted on the VM; retained across VM replacement |
| Fireworks binding | Short-lived keys minted for the VM's service account | Matched to the VM's ID token; no stored key |

`job_submitters` receive object read/write/list on the dedicated artifact
bucket, which authorizes job submission and cancellation. They receive no
additional access to the VM, API key, native config or native state. Do not
share this bucket with unrelated workloads. Prefix IAM conditions do not grant
bucket listing or undo broader IAM grants; see the
[storage module contract](../cl_storage).

GCP access uses the attached VM service account and short-lived metadata-server
tokens, with no service-account key file. Fireworks authentication uses the
shared runtime's mounted key file. Its credential owner must maintain overlapping
rotation and verify adapter adoption before revoking the old key; the private
adapter is responsible for rereading the file for long-running API clients.
This preset adds no new credential value or rotator.

## Diagnostics and updates

CL logs are persisted by the private adapter in job artifacts and read through
the operator tool. This preset disables VM Cloud Logging and all network
flow/NAT/firewall logging. If the runtime never starts, run the read-only command
from `terraform output -raw boot_log_command`; the serial console captures key
fetches, image pulls and disk/bootstrap errors. No shell is available.
General runtime/Temporal process output is not streamed by this preset; adding
Chronosphere runtime diagnostics is shared runtime work, not CL recipe logging.
Egress goes only to Google APIs and, through the runtime's gate and the
network's Secure Web Proxy, to the Fireworks API calls in
`runtime/fireworksgate/allowlist.json`. An origin in `allowed_api_origins`
other than the Fireworks hosts is not reachable. With network logs disabled the firewall keeps no record
of attempts; the proxy's own request log is the audit trail of what it allowed
or refused.

When the adapter exhausts its cleanup retry budget, the workflow preserves the
recipe's outcome and reports `Released=false`. Resource settlement remains
pending even if training succeeded. The activity emits the stable structured
event `FiresideTrainingCleanupRetryExhausted` with code
`CLEANUP_RETRY_EXHAUSTED`, job ID, state and the required operator action. Once
runtime logs are exported to Chronosphere, alerts can match that event. No such
export or alert is installed here today; operators must inspect
`cleanup_exhausted`/`cleanup_pending` in GCS job status, repair the cause, and
submit an explicit cleanup job. Retained checkpoints are a separate concern
and must not be released without an explicit request.

Changing the image or the installed config replaces the VM while retaining its
work disk and artifact bucket. Drain or cancel active work first, then apply and
export a new receipt. A new native run uses new run/snapshot identities and its
own config generation/hash; an old receipt must not be reused after rebinding.
The bucket and disk have destruction protection in the shared module. Review
data-retention and teardown separately; do not use this example as a cleanup
script.

## Local verification

```bash
terraform init -backend=false
terraform fmt -check -recursive
terraform validate
terraform test
```

Tests use mocked providers and make no GCP changes. They check the receipt,
scope boundaries, immutable config identity, and disabled Gateway/logging.
The shared module suites cover key-file delivery, VM/network configuration and
job environment propagation. A real VM plus private adapter run is still needed
to validate image qualification and end-to-end training.
