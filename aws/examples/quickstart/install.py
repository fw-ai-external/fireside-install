#!/usr/bin/env python3
"""Install the AWS Fireside runtime (training, batch or both) in a private subnet.

Submit jobs separately with the SDK or firectl.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Optional

VARIABLES = "install.tfvars.json"
# Written by setup-batch.py before it became a shim for install.py; reused when present.
LEGACY_VARIABLES = "batch.install.tfvars.json"
MANIFEST = "fireside-release.json"
WORKLOADS = ("training", "batch", "both")
DEFAULT_NAMES = {"training": "fireside-training", "batch": "fireside-batch", "both": "fireside"}


def required(label: str, default: str = "") -> str:
    while True:
        value = input(f"{label}{f' [{default}]' if default else ''}: ").strip() or default
        if value:
            return value
        print("Enter a value.")


def required_list(label: str) -> list[str]:
    while True:
        entries = [part.strip() for part in required(label).split(",") if part.strip()]
        if entries:
            return entries
        print("Enter at least one value.")


def bucket(label: str) -> Optional[str]:
    while True:
        name = input(f"{label}: ").strip()
        if not name:
            return None
        name = name.removeprefix("s3://").removesuffix("/")
        if re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", name) and ".." not in name:
            return name
        print("Enter one S3 bucket name, without a prefix or wildcard, or press Enter to skip.")


def read_object(path: Path, what: str) -> dict:
    """A JSON object from path, or exit naming the file (what says which file it is)."""
    try:
        value = json.loads(path.read_text())
    except OSError as exc:
        sys.exit(f"Can't read {what} {path} ({exc.strerror}).")
    except ValueError as exc:
        sys.exit(f"{what.capitalize()} {path} isn't valid JSON: {exc}.")
    if not isinstance(value, dict):
        sys.exit(f"{what.capitalize()} {path} isn't a JSON object.")
    return value


def release_workloads(directory: Path, manifest: Optional[str] = None) -> list[str]:
    """The workloads the release's AMI can run, read from release_manifest (default: beside main.tf)."""
    path = directory / (manifest or MANIFEST)
    if not path.is_file():
        sys.exit(f"Can't find the release manifest {path}. Put the release's {MANIFEST} there.")
    release = read_object(path, "the release manifest")
    roles = release.get("job_images")
    if roles is None:
        # Releases up to 0.0.1-rc.2 don't list job_images; their AMIs carry only the batch image.
        return ["batch"]
    if not isinstance(roles, dict):
        sys.exit(f"job_images in the release manifest {path} isn't a JSON object.")
    workloads = [role for role in ("training", "batch") if roles.get(role)]
    if not workloads:
        sys.exit(f"The release manifest {path} lists no training or batch job image.")
    return workloads + (["both"] if len(workloads) == 2 else [])


SETTINGS = ("workload", "release_manifest", "runtime_image", "s3_video_prefix")
# A setting an HCL variable file may set. The installer doesn't parse HCL (comments, expressions,
# heredocs), so it leaves any check that depends on such a setting to Terraform.
UNKNOWN = object()
# Each setting is a string, None (null or unset) or UNKNOWN.
Settings = dict[str, object]


def terraform_settings(directory: Path, saved: dict) -> Settings:
    """Settings as Terraform resolves them for the installer's plan.

    Terraform reads TF_VAR_* first, then terraform.tfvars, terraform.tfvars.json, *.auto.tfvars and *.auto.tfvars.json
    together in name order, then -var-file (the saved answers), each overriding the last. JSON files
    are read exactly; a setting named in an HCL file outside a # or // comment is UNKNOWN.
    """
    settings: Settings = {key: os.environ[f"TF_VAR_{key}"] for key in SETTINGS if f"TF_VAR_{key}" in os.environ}
    files = [directory / "terraform.tfvars", directory / "terraform.tfvars.json"]
    files += sorted([*directory.glob("*.auto.tfvars"), *directory.glob("*.auto.tfvars.json")], key=lambda f: f.name)
    for path in files:
        if not path.is_file():
            continue
        if path.suffix == ".json":
            values = read_object(path, "the variable file")
        else:
            text = path.read_text()
            # A line comment can't set a value. Block comments and heredocs stay in, so a name there is UNKNOWN.
            code = "\n".join(re.split(r"#|//", line, maxsplit=1)[0] for line in text.splitlines())
            values = {key: UNKNOWN for key in SETTINGS if re.search(rf"\b{key}\b", code)}
        settings.update({key: values[key] for key in SETTINGS if key in values})
    settings.update({key: saved[key] for key in SETTINGS if key in saved})
    return settings


def allowed_workloads(directory: Path, settings: Settings) -> Optional[list[str]]:
    """The workloads the plan's images can run, or None when the installer can't tell and Terraform decides."""
    image, manifest = settings.get("runtime_image"), settings.get("release_manifest")
    if image is UNKNOWN or manifest is UNKNOWN:
        print("An HCL variable file sets the release or images; Terraform checks the workload.", flush=True)
        return None
    if image:
        return None  # Internal qualification images (BATCH-QUALIFICATION.md), not the release's AMI.
    return release_workloads(directory, manifest)


def check_video_release(directory: Path, settings: Settings) -> None:
    # job_images rules out the legacy AMIs. It does not advertise individual runner features.
    manifest = settings.get("release_manifest")
    if not settings.get("runtime_image") and manifest is not UNKNOWN:
        release = read_object(directory / (manifest or MANIFEST), "the release manifest")
        if release.get("job_images") is None:
            sys.exit("This legacy AMI cannot sign S3 video requests. Use a release with dispatch signing.")
    print("S3 video requires a batch image with signing at dispatch. Verify support in your release before applying.")


def check_saved_workload(directory: Path, settings: Settings, path: Path) -> None:
    workload = settings.get("workload") or "both"  # Terraform's default.
    if workload is UNKNOWN:
        return
    choices = allowed_workloads(directory, settings)
    if choices is not None and workload not in choices:
        manifest = settings.get("release_manifest") or MANIFEST
        sys.exit(f"{path} installs workload {workload}, but {manifest} supports only {', '.join(choices)}.")


def choose_workload(preset: Optional[str], choices: Optional[list[str]]) -> str:
    """Choices is None when the installer can't tell which images the plan boots: then there's no default."""
    known = choices is not None
    choices = choices if known else list(WORKLOADS)
    default = choices[-1] if known else ""
    if not known and not preset:
        print("Terraform won't check that the AMI carries this workload's job images: pick one your release lists.")
    if preset:
        if preset not in choices:
            sys.exit(f"This release can't run workload {preset}; it supports {', '.join(choices)}.")
        return preset
    while True:
        workload = required(f"Workload ({', '.join(choices)}); fixed once installed", default)
        if workload in choices:
            return workload
        print(f"Enter one of: {', '.join(choices)}.")


def configure(workload: str, *, s3_video: bool = False) -> dict:
    if s3_video and workload == "training":
        sys.exit("--s3-video requires batch or both.")
    account = required("Fireworks account ID (e.g. acme)")
    name = required("Runtime name", DEFAULT_NAMES[workload])
    while True:
        profile = input(f"Existing EC2 instance profile (Enter to create {name}-runtime): ").strip()
        if not profile or re.fullmatch(r"[A-Za-z0-9_+=,.@-]{1,128}", profile):
            break
        print("Enter the instance profile name, without its path or ARN.")
    region = required("AWS region", os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION", "us-east-1"))
    source = bucket("Existing S3 input bucket for read-only access (optional)")
    destination = bucket("Existing S3 bucket for outputs, checkpoints and logs (Enter to create a dedicated bucket)")
    while True:
        prefix = required("S3 prefix for job files and attempt logs", "jobs")
        if all(re.fullmatch(r"[A-Za-z0-9._-]+", part) and part not in {".", ".."} for part in prefix.split("/")):
            break
        print("Use a relative path such as ml/fireside, without wildcards, empty components or dot segments.")
    target = destination or f"{name}-<AWS account ID>-{region}"
    print(f"Job files and attempt logs will use s3://{target}/{prefix}/.")
    subnet = required("Private subnet ID")
    groups = required_list("Security group IDs for the instance (comma-separated)")
    hostname = required("Private DNS hostname for the runtime API")
    clients = required_list("Allowed client IPv4 CIDRs (comma-separated)")
    values = {
        "name": name,
        "workload": workload,
        "fireworks_account_id": account,
        "region": region,
        "artifact_prefix": prefix,
        "existing_network": {"subnet_id": subnet, "security_group_ids": groups},
        "api_port": 443,
        "api_hostname": hostname,
        "api_allowed_cidrs": clients,
    }
    if workload != "training":
        configure_batch_routing(values, account)
    if profile:
        values["existing_instance_profile_name"] = profile
    if s3_video and not source:
        sys.exit("--s3-video requires an approved S3 input bucket.")
    if source:
        values["dataset_buckets"] = [source]
        if s3_video:
            while True:
                directory = input(
                    f"Optional video directory in s3://{source}/ for signing at dispatch (e.g. clips/): "
                ).strip()
                if not directory:
                    # Override a lower-priority prefix from TF_VAR_* or an auto-loaded variable file.
                    values["s3_video_prefix"] = None
                    break
                if re.fullmatch(r"(?:[A-Za-z0-9._-]+/)+", directory) and not {".", ".."}.intersection(
                    directory.split("/")
                ):
                    values["s3_video_prefix"] = f"s3://{source}/{directory}"
                    break
                print("Enter a relative directory ending in /, without wildcards or dot segments.")
    if destination:
        values["existing_artifact_bucket"] = destination
    return values


def configure_batch_routing(values: dict, account: str) -> None:
    model = input("Optional batch routing: model resource to enable now (Enter to configure later): ").strip()
    if model:
        deployment_prefix = f"accounts/{account}/deployments/"
        while True:
            deployment = required(f"Existing preemptible deployment ID or resource name in {account}").removeprefix(
                deployment_prefix
            )
            if re.fullmatch(r"[a-z0-9][a-z0-9-]*", deployment):
                break
            print(f"Use a deployment ID or a resource name starting with {deployment_prefix}.")
        values["batch_deployments"] = {model: f"{deployment_prefix}{deployment}"}
    else:
        print(
            "Before submitting a batch, add its model and deployment to batch_deployments and apply the reviewed plan."
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--s3-video",
        action="store_true",
        help="prompt for a video directory on new installs with a verified signing-capable batch image",
    )
    parser.add_argument("--workload", choices=WORKLOADS, help="skip the workload prompt")
    parser.add_argument(
        "--answers",
        metavar="FILE",
        help=f"the saved answers, in this directory (default: {VARIABLES}, or {LEGACY_VARIABLES} if only it exists)",
    )
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--configure-only", action="store_true", help="write the inputs without contacting AWS")
    modes.add_argument("--apply", action="store_true", help="show the plan and ask before applying it")
    modes.add_argument("--plan-only", action="store_true", help="show the Terraform plan without applying it")
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    variables = args.answers or VARIABLES
    if not args.answers and not (directory / VARIABLES).exists() and (directory / LEGACY_VARIABLES).exists():
        variables = LEGACY_VARIABLES
    if Path(variables).name != variables or not variables.endswith(".tfvars.json"):
        sys.exit("--answers takes a file name ending in .tfvars.json, in this directory.")
    path = directory / variables
    if path.exists():
        saved = read_object(path, "the saved answers")
        installed = saved.get("workload")
        if args.workload and installed and installed != args.workload:
            sys.exit(
                f"{path} installs workload {installed}, which is fixed once installed. "
                f"Use a new directory and state for {args.workload}."
            )
        settings = terraform_settings(directory, saved)
        if args.workload:
            # The CLI wins over TF_VAR_* and automatic files. Terraform checks the installed state.
            settings["workload"] = args.workload
        # Answers can be edited by hand: check them before any AWS or Terraform command runs.
        check_saved_workload(directory, settings, path)
        if args.s3_video and not settings.get("s3_video_prefix"):
            print(f"Video signing stays off. To enable it, set s3_video_prefix in {path}.")
        if settings.get("s3_video_prefix") and settings["s3_video_prefix"] is not UNKNOWN:
            check_video_release(directory, settings)
        print(f"Using {path}. Edit this file to change the answers.", flush=True)
    else:
        settings = terraform_settings(directory, {})
        choices = allowed_workloads(directory, settings)
        if args.s3_video:
            check_video_release(directory, settings)
        values = configure(choose_workload(args.workload, choices), s3_video=args.s3_video)
        with path.open("x") as stream:
            stream.write(json.dumps(values, indent=2) + "\n")
        print(f"Saved {path}.", flush=True)
    if args.configure_only:
        return
    print("Target AWS account for the current credentials:", flush=True)
    subprocess.run(
        ["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"], cwd=directory, check=True
    )
    subprocess.run(["terraform", "init"], cwd=directory, check=True)
    plan_command = ["terraform", "plan", f"-var-file={variables}"]
    if args.workload:
        # Overrides any variable file, so the plan uses the workload asked for; Terraform refuses a change.
        plan_command.append(f"-var=workload={args.workload}")
    if not args.apply:
        subprocess.run(plan_command, cwd=directory, check=True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        plan_file = Path(tmp) / "install.plan"
        subprocess.run([*plan_command, f"-out={plan_file}"], cwd=directory, check=True)
        # Changing ownership of a managed identity can otherwise delete the same
        # role that a new profile lookup just returned. Leave migrations to its owner.
        rendered = subprocess.check_output(["terraform", "show", "-json", str(plan_file)], cwd=directory)
        for change in json.loads(rendered).get("resource_changes", []):
            if (
                change.get("module_address") == "module.runtime"
                and change.get("mode") == "managed"
                and change.get("type") in {"aws_iam_role", "aws_iam_instance_profile", "aws_iam_role_policy"}
                and change.get("name") == "runtime"
                and "delete" in change["change"]["actions"]
            ):
                sys.exit(
                    "This plan removes or replaces a managed runtime identity. Have the state owner review the migration."
                )
        if input("Apply the plan shown above? Type yes to continue: ").strip() != "yes":
            print("No changes applied.")
            return
        subprocess.run(["terraform", "apply", str(plan_file)], cwd=directory, check=True)
    print("Check terraform output wif_identity against the Fireworks binding before submitting a job.")


if __name__ == "__main__":
    try:
        main()
    except (EOFError, KeyboardInterrupt):
        sys.exit("Setup cancelled.")
    except OSError as exc:
        sys.exit(str(exc))
    except subprocess.CalledProcessError as exc:
        sys.exit(exc.returncode)
