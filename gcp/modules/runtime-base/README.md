# runtime_base

What the Fireside runtime needs in your GCP project wherever it runs. Each
GCP place calls it and adds its own compute:
[`runtime_vm`](../runtime_vm) today, [`runtime_gke`](../runtime_gke) later.

| Creates | |
|---|---|
| APIs | IAM, IAM credentials, Storage; Logging with `cloud_logging`; Artifact Registry with `image_repositories`; plus the place's own (`place_apis`) |
| Artifact bucket | `<project_id>-<name>` by default: private, uniform access, versioned, `prevent_destroy`. Jobs live under `artifact_prefix` |
| Service account | The runtime's and every job's identity, or `service_account_email` to reuse one (so its Fireworks binding survives a reinstall). Object user on the artifact bucket, viewer on `dataset_buckets` and the tokenizer buckets, reader on `image_repositories`, token creator on itself (signed URLs), and log writer with `cloud_logging` |
| No API key | Keyless: the runtime exchanges its service account's ID token for short-lived Fireworks keys. `wif_identity` is what Fireworks needs to create the binding |

`job_submitters` get object user on the artifact bucket: anyone who can write
there can submit and cancel jobs.

The place grants its compute this service account: a VM runs as it; a GKE
workload binds its Kubernetes service account to it with Workload Identity
(`service_account_name`).
