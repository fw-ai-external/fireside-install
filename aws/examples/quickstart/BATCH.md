# Batch inference on AWS with Terraform

Use the AWS Terraform release bundle when you want Terraform to create the VM. Keep the bundle's relative module layout. Open its `examples/quickstart` directory. If you already operate an EC2 host, follow the existing-EC2 install guide in the source repository.

## Guided install

Open the release bundle’s `aws/examples/quickstart` directory with the regional AMI manifest. The wizard, `install.py`, installs a runtime for training, batch or both; `--workload batch` skips that question. The workload is fixed once installed. Without `--workload`, it offers the workloads whose job images the release manifest lists. Have your Fireworks account ID and private network settings ready, and choose storage and an EC2 instance profile. Use a dedicated Terraform state and your usual AWS profile. Python 3.9+ can collect the inputs offline. Planning and applying also require Terraform, AWS CLI credentials and appropriate AWS permissions.

```sh
python3 install.py --workload batch --configure-only  # collect or edit inputs offline
python3 install.py --workload batch                   # show the AWS plan
python3 install.py --workload batch --apply           # review a fresh plan, then type yes
```

The installer saves answers in `install.tfvars.json`. Edit the file to change them. `setup-batch.py` still works: it runs `install.py --workload batch` and keeps its answers in `batch.install.tfvars.json`, or reuses `install.tfvars.json` if `install.py` saved a batch install there. `install.py` reuses `batch.install.tfvars.json` when `install.tfvars.json` doesn't exist. The default command and `--plan-only` stop after the plan. With `--apply` the installer displays the plan, checks it for runtime IAM deletions and applies that exact plan only after confirmation.

Guided apply reads the saved plan with `terraform show -json`. HCP Terraform requires workspace-admin access for this operation on a remote saved plan. Operators with apply access can use the manual flow below and inspect the plan with `terraform show batch.plan` before applying. [HCP Terraform saved plans](https://developer.hashicorp.com/terraform/cloud-docs/workspaces/run/cli#remote-saved-plans)

**Before your first batch.** You can leave the model prompt blank during installation. Before submitting a job, map its model to an existing preemptible deployment in your Fireworks account. Supply the mapping in the wizard or add `"batch_deployments": {"accounts/fireworks/models/example": "accounts/acme/deployments/example"}` to the saved JSON later. Review the plan before applying a later change because updating the host configuration can replace the EC2 instance. The SDK or `firectl` submits each job with its model and input dataset. Jobs for the same model reuse the mapping.

**Runtime identity.** Enter an existing EC2 **instance profile name** to reuse its attached role. A role alone needs an instance profile before EC2 can use it. Reuse reads the profile, passes it to the instance and reports the actual role ARN in `terraform output wif_identity`. The role owner maintains its permissions for AWS STS, the selected S3 prefixes and logs, and KMS, ECR or Secrets Manager when configured. Match the Fireworks binding to that role and audience. Press Enter at the profile prompt to have Terraform manage a new role, inline policy and profile.

**Optional S3 video input.** Check that your release or custom batch image supports signing at
dispatch. The manifest lists workloads, not individual runner features. Legacy AMIs without
`job_images` cannot use signing. For a new install, pass `--s3-video` with batch or both,
choose an approved input bucket and enter a relative directory such as `clips/`. Press Enter to leave signing
off. In Terraform, set `s3_video_prefix = "s3://example-media/clips/"` only if
`example-media` is already authorized in `dataset_buckets`. Signing adds no IAM grants.
Every submitter can read the dataset bucket, so never add a private bucket just to sign
videos. Use a dedicated same-region directory approved for inference. Review the plan
for instance replacement. Encrypted objects may also require KMS decrypt access.
The bucket must permit signed reads from the inference service's network.
See the [input format and expiry rules](../qualification/README.md#sign-video-requests-at-dispatch).

**Installer permissions.** Offline configuration needs no AWS access. For a live plan, the operator needs read access to the Terraform backend, AMI, network, storage and selected instance profile. For a new or replacement EC2 host, the operator also needs the provisioning permissions for the reviewed plan. With `release_images = "oidc"`, the plan also writes the release's signed manifest, its bundle and the trust root to `<artifact_prefix>/fireside-release/` in the artifact bucket, so on a reused bucket the operator needs `s3:PutObject` and `s3:DeleteObject` there. Reusing an identity requires these two IAM grants on the **operator**:

| Step | Action | Scope |
| --- | --- | --- |
| Plan with an existing profile | `iam:GetInstanceProfile` | The existing **instance profile ARN** |
| Launch EC2 with that profile | `iam:PassRole` | The **attached role ARN**, with `StringEquals` on `iam:PassedToService` set to `ec2.amazonaws.com` |

The IAM owner can copy [these Terraform statements](installer-iam.tf.example) into the stack that manages the installer’s access. Replace the sample ARNs and add the statements to the operator’s existing policy before the first live plan.

Use the profile name at the installer prompt. To identify the role for the grant, an operator with profile read access can run:

```sh
aws iam get-instance-profile --instance-profile-name "$PROFILE_NAME" \
  --query 'InstanceProfile.{profile:Arn,role:Roles[0].Arn}' --output json
```

Copy both returned ARNs, including any IAM paths. Profile and role names can differ. The runtime role must already trust EC2 and have its workload permissions. Repeating a batch on an already configured host with the same profile uses its existing identity. Creating a new identity instead requires IAM role, policy and profile management. For an installation already in Terraform state, retain its ownership mode or arrange a state migration with its owner. [AWS role-passing guidance](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html)

**Storage.** Press Enter at the artifact bucket and prefix prompts for a dedicated bucket under `jobs/`. To reuse a bucket in this region, enter its name and reserve a prefix, such as `ml/batch`. Outputs, checkpoints and attempt logs share that root. Anyone with write access there can submit or cancel jobs. The bucket owner controls retention, encryption and bucket policy, including any KMS or cross-account grants. A separate input bucket can be selected for read-only access. After apply, complete the WIF and private DNS steps below.

For a reused bucket encrypted with a customer-managed KMS key, the runtime needs `kms:Decrypt` and `kms:GenerateDataKey` on that key, and its key policy must permit the role. If Terraform manages the role and the same key is appropriate for the EC2 volumes, set `kms_key_arn` in your tfvars before planning. For separate storage and volume keys, or an existing profile, have the IAM owner grant the bucket-key permissions to the runtime role.

## Manual install

1. Obtain the release's `fireside-release.json` and access to its AMI in your region. The default manifest location is beside `main.tf`. The plan checks the regional image is available to your AWS account.
2. Copy `batch.tfvars.example` to `terraform.tfvars`. Set your Fireworks account, private subnet, security groups, hostname and client CIDRs. Set the availability zone to the subnet's zone. You can configure batch routing now or before your first job. Use a separate state with your usual backend and access controls.
3. Review the target account and resource plan, then apply the saved plan.

   ```sh
   aws sts get-caller-identity --query Account --output text
   terraform init
   terraform plan -out=batch.plan
   terraform apply batch.plan
   ```

4. No API key is stored. Send `terraform output wif_identity` (and the issuer from `aws iam get-outbound-web-identity-federation-info`) to Fireworks for the binding, to a service account authorized for inference on the mapped deployment. The runtime starts once the binding is active. Resolve the private API hostname to the private address. Configure the client to trust the runtime certificate or use your own trusted certificate.
5. From an allowed client, submit a short JSONL dataset and batch through the gateway using the Fireworks SDK or `firectl`. Start with a unique job ID and verify the returned IDs, errors and checkpoint in the customer bucket. Inspect the attempt log with:

   ```sh
   aws s3 ls "$(terraform output -raw artifact_root)/_logs/" --recursive
   ```

Batch images with the log archiver upload attempt logs automatically in byte ranges, independently of job completion. A retained work volume lets the timer retry an interrupted upload. Bytes written since the last upload can be lost if the volume itself is destroyed. Use a release that includes both the archiver and the host timer.
