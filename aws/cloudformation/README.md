# Fireside on AWS with CloudFormation

`fireside-runtime.yaml` runs the Fireside runtime on one EC2 instance from a
release's Fireside AMI (design §4.3 items 3, 4 and 6). It is the one-click
path: a quick-create link opens it in the console with the release's AMI
filled in. Terraform users use [`../quickstart`](../quickstart)
instead; both run the same host contract
([`common/runtime_host`](../../common/runtime_host)).

## What the stack takes

| Parameter | What |
|---|---|
| `ImageId` | The release's AMI for the region (`fireside-release.json`, `vm_images.aws`). The link fills it in |
| `VpcId`, `SubnetId`, `AvailabilityZone` | A private subnet with HTTPS egress to the AWS APIs and `api.fireworks.ai`, and its zone |
| `AllowedCidr` | Who may reach the API on port 443 |
| `FireworksAccountId` | Your account |
| `WifAudience`, `FireworksServiceAccount` | The audience and, optionally, the Fireworks service account of the host's workload identity federation binding. Defaults: `https://api.fireworks.ai`, none |
| `CredentialRefreshMinutes` | How often the instance renews its Fireworks key, 1 to 20. Default 1, which fits the 5-minute keys a binding created with `firectl` grants. Lower it if the binding's `max_key_ttl` grants less than two renewals: the boot log then names a value that fits |
| `ApiHostname`, `HostedZoneId` | The API's host name (its TLS certificate is made for it), and optionally a private zone for its A record |
| `ApiTlsSecret` | Optional: the full ARN (with its 6-character suffix) of a Secrets Manager secret holding your own certificate and key for `ApiHostname`, served instead of the runtime's own ([infra/README.md](../../README.md#your-own-certificate)) |
| `Workload`, `InstanceType`, `WorkVolumeSizeGb` | Defaults: `batch`, `m6i.xlarge`, 100 GB |

It creates a security group, the artifact bucket, a log group, the work
volume, the instance's role and profile, a launch template and the instance.
The bucket, the log group and the work volume have `DeletionPolicy: Retain`:
deleting the stack keeps your jobs and Temporal's database. The instance gets
no public address and pulls nothing: the AMI carries the images.

No API key is stored. The instance exchanges its role's STS identity token
for a short-lived Fireworks key. Before the stack, enable outbound identity
federation in the account once (`aws iam enable-outbound-web-identity-federation`);
after it, send Fireworks the `WifIdentity` output and the issuer
(`aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text`)
for the binding. The runtime starts once the binding is active.

## Upgrades

Update the stack with the new release's AMI (`ImageId`), or with the new
release's template. Any change to the launch template replaces the instance.
CloudFormation creates the new instance before it terminates the old one, so
the template does not attach the work volume: the instance attaches it
itself (`scripts/attach-volume.sh`, before every start of the runtime) once
the old instance is gone. Running jobs' containers start again and continue.
The API's private address changes; the stack updates the A record when it
manages it (`HostedZoneId`).

## Changing it

`fireside-runtime.yaml` is generated: edit `main.tf` (the instance's
configuration, from runtime-host) or `template.tf` (everything else), then

```bash
infra/aws/cloudformation/render.sh
```

`terraform test` here fails while the committed template is stale. CI also
runs `cfn-lint` on it.

## The quick-create link

```bash
infra/aws/cloudformation/quick-create-link.sh <template-url> fireside-release.json us-east-1
```

`<template-url>` is where the release publishes `fireside-runtime.yaml`. Not
decided yet (worklog phase 0); CloudFormation reads it from S3.

## Not verified

No stack has been created: there is no Fireside AMI yet (worklog phase 0).
Unchecked against AWS: the upgrade's volume handover, and that AL2023 names
the attached volume `/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_<id>`
(infra/aws/runtime_vm relies on the same name).
