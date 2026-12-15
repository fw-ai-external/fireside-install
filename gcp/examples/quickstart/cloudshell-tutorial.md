# Install the Fireside runtime

## Overview

This puts the Fireside runtime on one VM in your GCP project, in a new VPC
with no external addresses. The VM boots the release's Compute Engine image,
which already carries the runtime and job images.

Terraform's state goes to a bucket in your project, so you can upgrade or
remove the install later from any Cloud Shell session.

## One command

To skip the steps below, run the installer. It signs in if needed, writes
`terraform.tfvars`, shows Terraform's plan and applies it once you type
`yes`, and waits for the runtime:

```bash
./install.sh --project <walkthrough-project-id/> --fireworks-account <your account> \
  --dataset-bucket <bucket> --submitter group:<your team>@<domain>
```

It prints how to reach the API through an IAP tunnel, with the API's
certificate checked against the pin in the runtime's log and saved as
`fireside-ca.pem`, or, if the runtime has not started, the `wif_identity` to
send Fireworks. Rerunning it keeps the settings already in `terraform.tfvars`;
a flag that changes one needs `--replace`. `--plan` changes nothing.
`./install.sh --help` lists the options (region, API auth and role,
`--no-api`, `--plan`, `--yes`).

## Sign in

This Cloud Shell session has a temporary home and starts without your
credentials. Sign in, and give Terraform the same credentials:

```bash
gcloud auth login
gcloud auth application-default login
```

Pick the project:

<walkthrough-project-setup></walkthrough-project-setup>

```bash
gcloud config set project <walkthrough-project-id/>
```

## The release

The VM image comes from the release's `fireside-release.json`, next to
`main.tf`. The release link opens a copy that already has it; elsewhere,
download it from the release.

The image is shared with your organization, not public. Before it creates
anything, `cloudshell.sh` checks that the account Terraform deploys as (the
one you signed in with `gcloud auth application-default login`) may use it.
If it says you can't, ask Fireworks to share this release with that account,
or the Google group or domain you deploy as, then run it again.

## Your settings

```bash
cp terraform.tfvars.example terraform.tfvars
```

Open <walkthrough-editor-open-file filePath="terraform.tfvars">terraform.tfvars</walkthrough-editor-open-file>
and set `project_id`, `region`, `zone` and `fireworks_account_id`. To serve
the API, also set `api_port = 443`, `api_hostname` and `api_source_ranges`
(the private ranges your users connect from).

## Apply

```bash
./cloudshell.sh plan
./cloudshell.sh apply
```

`apply` shows the plan and applies it once you type `yes`. The first run
creates the state bucket `<project>-fireside-tfstate`.

## The Fireworks binding

No API key is stored. The VM exchanges its service account's identity for
short-lived Fireworks keys. Send the `wif_identity` the apply printed to your
Fireworks contact:

```bash
terraform output -json wif_identity
```

The VM starts its runtime once Fireworks reports the binding active.

## Upgrade later

Open the new release's link, put its `fireside-release.json` here, set the
project, and run `./cloudshell.sh apply`: it fetches the `terraform.tfvars`
it saved next to the state. The VM is replaced
with the new image; the work disk, and with it Temporal's database and your
running jobs, carries over.
