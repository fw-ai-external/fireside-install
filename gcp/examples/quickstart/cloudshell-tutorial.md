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

Cloud Shell no longer ships Terraform: its `terraform` only prints how to
install it. Install it from HashiCorp's apt repository:

```bash
wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install -y terraform
terraform version
```

`terraform version` should print `Terraform v1.…`. Cloud Shell keeps the
install only for this session's machine: run these again in a new session.

Pick the project:

<walkthrough-project-setup></walkthrough-project-setup>

```bash
gcloud config set project <walkthrough-project-id/>
```

## The release

The release is the `fireside-release.json` next to `main.tf`. The release
link opens a copy that already has it; elsewhere, download it from the release.

Nothing is shared with you. The VM boots Container-Optimized OS and pulls the
release's images with a Fireworks token for your account, so Fireside must be
enabled for the account (ask Fireworks once; it covers every release). To have
`cloudshell.sh` check that before it creates anything, the way the VM will,
give it an API key of the account. It isn't saved, and without it the install
goes ahead unchecked:

```bash
export FIREWORKS_API_KEY=<an API key of your Fireworks account>
```

If it says the account isn't entitled, ask Fireworks to enable Fireside for
it, then run it again.

The token only goes to Fireworks' release registry
(`us-docker.pkg.dev/fw-fireside-images`): a `fireside-release.json` that names
another registry is refused before anything is sent. If you pick another
release's `fireside-release.json`, set `signed_release_manifest` to that
release's signed copy too; the plan refuses images the signed manifest doesn't
list. A signed release needs its signed `fireside-release.json` and its
`.sigstore.json` together (the install repository's `sbom/` has both): without them
the script stops before it creates anything, since the VM wouldn't start the
images.

To boot the release's Compute Engine image instead, set
`release_images = "vm_image"` in `terraform.tfvars`. Fireworks then shares the
image with the account Terraform deploys as (or its group or domain), and
`cloudshell.sh` checks that share first.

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
