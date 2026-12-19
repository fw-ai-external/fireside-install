#!/bin/bash
# One-step Fireside install on AWS: checks the release's AMI is shared with
# the account, keeps Terraform's state and the settings in an S3 bucket in the
# account, applies this quickstart, binds the instance's identity to your
# Fireworks account and waits for the runtime.
#
#   ./install.sh --region us-east-1 --fireworks-account <id> \
#     [--availability-zone us-east-1a] [--workload training|batch|both] \
#     [--name fireside] [--dataset-bucket <bucket>]... \
#     [--api-source-range <cidr>]... [--api-hostname fireside.internal] [--no-api] \
#     [--api-auth fireworks|key] [--api-auth-role admin|member] \
#     [--state-bucket <bucket>] [--yes] [--no-bind] [--wait-minutes 10] [--plan]
#
# The one-line installer runs it for you (install.sh at the package's root):
#
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- aws --region us-east-1 --fireworks-account <id>
#
# Before you run it: sign the AWS CLI in to the account as someone who can
# create VPCs, Network Firewall, IAM roles, S3 buckets and EC2 instances (an
# administrator), and ask Fireworks to share the release's AMI with the
# account. The runtime has no stored Fireworks key: it trades the instance
# role's identity token for short-lived keys. The script turns on outbound
# identity federation in the account (once; aws iam
# enable-outbound-web-identity-federation) and, if firectl is signed in as an
# admin of the Fireworks account (firectl signin --account-id <id>), creates
# the binding after the apply, once you confirm (--yes: without asking;
# --no-bind: never). Otherwise an account admin runs the command it prints.
#
# State: s3://<state bucket>/fireside/<name>/terraform.tfstate, and the
# settings the last apply used beside it (install.tfvars.json). The bucket is
# fireside-tfstate-<account>-<region> unless you pass --state-bucket; the
# script creates it (versioned, encrypted, no public access) when it is
# missing. Rerunning the command, from any machine, upgrades in place: it
# starts from the saved settings, and a flag changes only its own setting. The
# workload is fixed once installed. The settings are saved once an apply
# succeeds; an apply that stops partway leaves them as pending, and the next
# run starts from those.
#
# API, on a new install: on, port 443, host name fireside.internal, signed-in
# Fireworks admins (--api-auth fireworks; --api-auth-role member for any
# member). It answers only the ranges you pass with --api-source-range (your
# VPN or a peered network): the instance has no public address. --no-api
# turns it off, and with it the API's host name and sign-in settings.
#
# --plan shows Terraform's plan and changes nothing. Terraform shows its plan
# and asks before applying it; --yes applies without asking.
#
# Run it from this directory, next to fireside-release.json. Needs aws (v2),
# terraform 1.10 or later (the S3 backend's lockfile), python3 and curl;
# firectl to bind.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "install.sh: $*" >&2; exit 1; }
say() { echo "install.sh: $*" >&2; }

region="" account="" zone="" workload="" name="" state_bucket="" api_hostname="" api_auth="" api_auth_role=""
api="" no_api=0 yes=0 bind=1 wait_minutes=10 action=apply
buckets=() api_ranges=()
need() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (see --help)"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --region) need "$@"; region="$2"; shift 2 ;;
    --fireworks-account) need "$@"; account="$2"; shift 2 ;;
    --availability-zone) need "$@"; zone="$2"; shift 2 ;;
    --workload) need "$@"; workload="$2"; shift 2 ;;
    --name) need "$@"; name="$2"; shift 2 ;;
    --dataset-bucket) need "$@"; buckets+=("${2#s3://}"); shift 2 ;;
    --api-source-range) need "$@"; api_ranges+=("$2"); api=1; shift 2 ;;
    --api-hostname) need "$@"; api_hostname="$2"; api=1; shift 2 ;;
    --api-auth) need "$@"; api_auth="$2"; shift 2 ;;
    --api-auth-role) need "$@"; api_auth_role="$2"; shift 2 ;;
    --no-api) no_api=1; shift ;;
    --state-bucket) need "$@"; state_bucket="${2#s3://}"; shift 2 ;;
    --yes) yes=1; shift ;;
    --no-bind) bind=0; shift ;;
    --wait-minutes) need "$@"; wait_minutes="$2"; shift 2 ;;
    --plan) action=plan; shift ;;
    -h | --help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

for c in aws terraform python3; do
  command -v "$c" >/dev/null || die "needs $c"
done
# 1.10 added the S3 backend's own lockfile (use_lockfile), which this state uses.
tf_version="$(terraform version -json 2>/dev/null | sed -n 's/.*"terraform_version": *"\([0-9][0-9.]*\)".*/\1/p' | head -1)" || true
[ -n "$tf_version" ] && [ "$(printf '%s\n' 1.10.0 "$tf_version" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = 1.10.0 ] ||
  die "needs Terraform 1.10 or later (found ${tf_version:-none}): https://developer.hashicorp.com/terraform/install"
if [ "$no_api" = 1 ]; then
  [ -z "$api" ] && [ -z "$api_auth" ] && [ -z "$api_auth_role" ] ||
    die "--no-api turns the API off: leave out --api-source-range, --api-hostname, --api-auth and --api-auth-role"
  api=0
fi
[ -f fireside-release.json ] || die "run it next to fireside-release.json (the package's aws/examples/quickstart)"
[[ "$wait_minutes" =~ ^[0-9]+$ ]] || die "--wait-minutes takes a number of minutes"
case "$workload" in "" | training | batch | both) ;; *) die "--workload is training, batch or both" ;; esac
case "$api_auth" in "" | fireworks | key) ;; *) die "--api-auth is fireworks or key" ;; esac
case "$api_auth_role" in "" | admin | member) ;; *) die "--api-auth-role is admin or member" ;; esac
[ -z "$name" ] || [[ "$name" =~ ^[a-z][a-z0-9-]{0,19}$ ]] || die "--name: lowercase letters, digits and -, starting with a letter, at most 20"
for b in ${buckets[@]+"${buckets[@]}"}; do
  [[ "$b" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "--dataset-bucket takes a bucket name: $b"
done
for r in ${api_ranges[@]+"${api_ranges[@]}"}; do
  [[ "$r" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || die "--api-source-range takes an IPv4 CIDR: $r"
done
[ -z "$api_hostname" ] || [[ "$api_hostname" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
  die "--api-hostname takes a lowercase DNS name with a dot: $api_hostname"

scratch="$(mktemp -d)"
lock_key=""
cleanup() {
  release_lock || true
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
release_lock() { :; }
json() { python3 -c "$1" "${@:2}"; }

# --- Where: the account and region ------------------------------------------
region="${region:-${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null || true)}}}"
[ -n "$region" ] || die "--region is required (no default region in your AWS CLI configuration)"
[[ "$region" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || die "not an AWS region: $region"
aws_account="$(aws sts get-caller-identity --query Account --output text 2>"$scratch/sts.err")" ||
  { cat "$scratch/sts.err" >&2; die "the AWS CLI isn't signed in: aws sso login (or aws configure), then rerun"; }
say "installing in AWS account $aws_account, $region"

# --- The release and its AMI ------------------------------------------------
read -r version ami <<<"$(json 'import json, sys
m = json.load(open("fireside-release.json"))
print(m.get("version", "-"), (m.get("vm_images") or {}).get("aws", {}).get(sys.argv[1]) or "-")' "$region")"
if [ "$ami" = - ]; then
  regions="$(json 'import json; print(", ".join(sorted((json.load(open("fireside-release.json")).get("vm_images") or {}).get("aws", {}))) or "none")')"
  die "Fireside $version has no AMI in $region (it has: $regions). Pass one of those with --region"
fi
if ! aws ec2 describe-images --region "$region" --image-ids "$ami" --query 'Images[0].ImageId' --output text >"$scratch/ami" 2>"$scratch/ami.err" ||
  [ "$(cat "$scratch/ami")" != "$ami" ]; then
  die "Fireside $version's AMI ($ami in $region) isn't shared with AWS account $aws_account. Ask your Fireworks contact to share Fireside aws v$version with $aws_account in $region, then rerun"
fi

# The install lock below needs conditional writes and deletes, which reached
# the AWS CLI in different releases. Without the delete, the lock couldn't be
# released and would block every later run: check both before changing anything.
if [ "$action" = apply ]; then
  for op in put-object:IfNoneMatch delete-object:IfMatch; do
    aws s3api "${op%%:*}" --generate-cli-skeleton input 2>/dev/null | grep -q "\"${op#*:}\"" ||
      die "this AWS CLI ($(aws --version 2>&1 | cut -d' ' -f1)) has no s3api ${op%%:*} ${op#*:} parameter, which the install lock needs. Update the AWS CLI and run the command again"
  done
fi

# --- State and the saved settings -------------------------------------------
name="${name:-fireside}"
state_bucket="${state_bucket:-fireside-tfstate-$aws_account-$region}"
state_prefix="fireside/$name"
if ! aws s3api head-bucket --bucket "$state_bucket" --expected-bucket-owner "$aws_account" --region "$region" 2>/dev/null; then
  if aws s3api head-bucket --bucket "$state_bucket" 2>/dev/null; then
    die "state bucket $state_bucket exists but isn't in account $aws_account: pass --state-bucket"
  fi
  [ "$action" = apply ] || die "no state bucket $state_bucket yet: --plan changes nothing, so run without it first"
  say "creating the state bucket s3://$state_bucket"
  if [ "$region" = us-east-1 ]; then
    aws s3api create-bucket --bucket "$state_bucket" --region "$region" >/dev/null
  else
    aws s3api create-bucket --bucket "$state_bucket" --region "$region" --create-bucket-configuration "LocationConstraint=$region" >/dev/null
  fi
  aws s3api put-public-access-block --bucket "$state_bucket" --region "$region" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-versioning --bucket "$state_bucket" --region "$region" --versioning-configuration Status=Enabled
  aws s3api put-bucket-encryption --bucket "$state_bucket" --region "$region" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
fi
# s3_etag KEY: the object's ETag, "" when it doesn't exist. Any other error
# (no permission, the network) stops the install: reading it as missing would
# start from new-install defaults and drop the installed settings.
s3_etag() {
  local out
  if out="$(aws s3api head-object --bucket "$state_bucket" --key "$1" --region "$region" --query ETag --output text 2>"$scratch/head.err")"; then
    echo "$out"
  elif grep -qE '\(404\)|Not Found' "$scratch/head.err"; then
    echo ""
  else
    cat "$scratch/head.err" >&2
    die "couldn't read s3://$state_bucket/$1"
  fi
}
settings_key="$state_prefix/install.tfvars.json"
pending_key="$state_prefix/install.tfvars.pending.json"
saved="$scratch/saved.json"

# One run at a time changes an install. Terraform's state lock covers only the
# apply: a run that read the settings, or one between its apply and saving its
# settings, could otherwise overwrite a newer run's save or drop its pending
# settings. The lock is held from before the settings are read until they are
# saved, and released on any exit by the run that took it. A run killed
# outright (kill -9, a lost machine) leaves it: the next run says how to clear it.
#
# read_lock KEY OUT: the lock's body into OUT and its ETag on stdout, from one
# GetObject, so the owner seen and the ETag a delete is conditioned on belong
# to the same object.
read_lock() {
  aws s3api get-object --bucket "$state_bucket" --key "$1" --region "$region" --query ETag --output text "$2" 2>"$scratch/lockread.err"
}
if [ "$action" = apply ]; then
  lock_id="$(json 'import uuid; print(uuid.uuid4())')"
  # Deletes the lock only if it is this run's, and only that very object
  # (--if-match its ETag): a lock cleared by hand and taken by another run
  # stays. Set before the PUT, so an interrupt or an unclear failure after S3
  # stored this run's lock still releases it.
  release_lock() {
    [ -n "$lock_key" ] || return 0
    local key="$lock_key" etag
    lock_key=""
    if ! etag="$(read_lock "$key" "$scratch/lock.now")"; then
      # No lock (an unclear PUT that didn't store it): nothing to release.
      grep -qE 'NoSuchKey|\(404\)|Not Found' "$scratch/lockread.err" && return 0
      # Unknown owner: keep the lock, which is safe, but say so.
      echo "install.sh: couldn't read the install lock s3://$state_bucket/$key to release it, so it stays: $(cat "$scratch/lockread.err")" >&2
      echo "install.sh: the next run stops at it and shows its owner; if that is this run (no other run active), clear it with the command it prints" >&2
      return 0
    fi
    grep -qF "\"$lock_id\"" "$scratch/lock.now" || return 0
    aws s3api delete-object --bucket "$state_bucket" --key "$key" --region "$region" --if-match "$etag" \
      >/dev/null 2>"$scratch/unlock.err" && return 0
    grep -qE 'PreconditionFailed|\(412\)' "$scratch/unlock.err" && return 0
    echo "install.sh: couldn't release the install lock: $(cat "$scratch/unlock.err")" >&2
    echo "install.sh: if no run is active, clear it with: aws s3api delete-object --bucket $state_bucket --key $key --region $region --if-match '$etag'" >&2
  }
  lock_key="$state_prefix/install.lock"
  printf '{"run": "%s", "by": "%s@%s", "started": "%s"}\n' "$lock_id" "$(id -un)" "$(hostname)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$scratch/lock.json"
  if ! aws s3api put-object --bucket "$state_bucket" --key "$lock_key" --region "$region" --body "$scratch/lock.json" \
    --if-none-match '*' >/dev/null 2>"$scratch/lock.err"; then
    held_key="$lock_key"
    if grep -qE 'PreconditionFailed|\(412\)|ConditionalRequestConflict|\(409\)' "$scratch/lock.err"; then
      # Another run's lock (this run's PUT was refused): nothing to release.
      lock_key=""
      if held_etag="$(read_lock "$held_key" "$scratch/lock.held")"; then
        die "another run is changing this install (s3://$state_bucket/$held_key: $(cat "$scratch/lock.held")). Wait for it to finish, then run the command again. If no run is active (one was killed), clear that lock (only it: a newer one stays) and rerun: aws s3api delete-object --bucket $state_bucket --key $held_key --region $region --if-match '$held_etag'"
      fi
      die "another run is changing this install (s3://$state_bucket/$held_key). Wait for it to finish, then run the command again"
    fi
    # Unclear: S3 may have stored this run's lock. lock_key stays set, so the
    # exit releases it if it is this run's.
    cat "$scratch/lock.err" >&2
    die "couldn't take the install lock s3://$state_bucket/$held_key"
  fi
fi

# Each read is its own assignment: a failed read (s3_etag dies) then stops the
# install under set -e, where inside [ ] it would read as "missing".
settings_etag="$(s3_etag "$settings_key")"
pending_etag="$(s3_etag "$pending_key")"
state_etag="$(s3_etag "$state_prefix/terraform.tfstate")"
if [ -n "$pending_etag" ]; then
  # The last approved apply didn't finish saving its settings: it stopped
  # partway, or it finished and the save failed. Either way Terraform may have
  # made some or all of its changes, so its settings, not older saved ones,
  # describe the install. Planning from the older ones could undo them.
  aws s3 cp "s3://$state_bucket/$pending_key" "$saved" --region "$region" --only-show-errors ||
    die "couldn't read s3://$state_bucket/$pending_key"
  say "resuming the install in s3://$state_bucket/$state_prefix from the settings of the last approved apply, which didn't finish (to drop them instead, delete s3://$state_bucket/$pending_key and rerun)"
elif [ -n "$settings_etag" ]; then
  aws s3 cp "s3://$state_bucket/$settings_key" "$saved" --region "$region" --only-show-errors ||
    die "couldn't read s3://$state_bucket/$settings_key"
  say "upgrading the install in s3://$state_bucket/$state_prefix (its saved settings, then your flags)"
elif [ -n "$state_etag" ]; then
  die "s3://$state_bucket/$state_prefix holds Terraform state but no install.tfvars.json. Restore it from an earlier version of the object (the bucket is versioned), or pass another --name for a new install"
else
  echo '{}' >"$saved"
fi

# The settings: the saved ones, then the flags. A new install also gets the
# one-line defaults. Each value goes in as JSON, so nothing needs quoting.
new_install="$(json 'import json, sys; print("no" if json.load(open(sys.argv[1])) else "yes")' "$saved")"
[ "$new_install" = yes ] || [ -n "$account" ] || account="$(json 'import json, sys; print(json.load(open(sys.argv[1])).get("fireworks_account_id", ""))' "$saved")"
[ -n "$account" ] || die "--fireworks-account is required"
[[ "$account" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "not a Fireworks account ID: $account"
cat >"$scratch/settings.py" <<'EOF'
import json, sys

saved, out, region, zone, account, name, workload, api, hostname, auth, role, new, buckets, ranges = sys.argv[1:15]
s = json.load(open(saved))
installed = s.get("workload")
if workload and installed and workload != installed:
    sys.exit(f"install.sh: this install runs workload {installed}, which is fixed once installed; use another --name for {workload}")
m = json.load(open("fireside-release.json"))
roles = [r for r in ("training", "batch") if (m.get("job_images") or {}).get(r)] or ["batch"]
choices = roles + (["both"] if len(roles) == 2 else [])
if workload and workload not in choices:
    sys.exit(f"install.sh: this release runs {', '.join(choices)}, not {workload}")
if new == "yes":
    s.update(name=name, workload=workload or choices[-1], api_port=443, api_hostname="fireside.internal", api_auth="fireworks")
elif workload:
    s["workload"] = workload
s["region"] = region
s["availability_zone"] = zone or s.get("availability_zone") or region + "a"
if s["availability_zone"][:-1] != region:
    sys.exit(f"install.sh: availability zone {s['availability_zone']} isn't in {region}")
s["fireworks_account_id"] = account
if buckets:
    s["dataset_buckets"] = sorted(set(s.get("dataset_buckets", []) + buckets.split()))
if api == "0":
    # The runtime refuses a host name or Fireworks sign-in without a port.
    s["api_port"] = None
    for k in ("api_hostname", "api_allowed_cidrs", "api_auth", "api_auth_role"):
        s.pop(k, None)
elif api == "1":
    s["api_port"] = s.get("api_port") or 443
    s.setdefault("api_hostname", "fireside.internal")
    s.setdefault("api_auth", "fireworks")
if hostname:
    s["api_hostname"] = hostname
if ranges:
    s["api_allowed_cidrs"] = sorted(set(s.get("api_allowed_cidrs", []) + ranges.split()))
if (auth or role) and not s.get("api_port"):
    sys.exit("install.sh: the API is off: --api-auth and --api-auth-role need it on (--api-source-range)")
if auth:
    s["api_auth"] = auth
if role:
    s["api_auth_role"] = role
json.dump(s, open(out, "w"), indent=2, sort_keys=True)
EOF
python3 "$scratch/settings.py" "$saved" install.tfvars.json "$region" "$zone" "$account" "$name" "$workload" "$api" \
  "$api_hostname" "$api_auth" "$api_auth_role" "$new_install" "${buckets[*]+${buckets[*]}}" "${api_ranges[*]+${api_ranges[*]}}" ||
  exit 1
name="$(json 'import json; print(json.load(open("install.tfvars.json"))["name"])')"

# --- Fireworks sign-in: outbound identity federation, once per account -----
if ! issuer="$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text 2>"$scratch/wif.err")" ||
  [ -z "$issuer" ] || [ "$issuer" = None ]; then
  if [ "$action" = plan ]; then
    say "outbound identity federation is off in this account; the install turns it on"
    issuer=""
  else
    say "turning on outbound identity federation in account $aws_account (the instance signs in to Fireworks with it)"
    aws iam enable-outbound-web-identity-federation >/dev/null ||
      die "couldn't turn on outbound identity federation: an administrator runs aws iam enable-outbound-web-identity-federation, then rerun"
    issuer="$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text)"
  fi
fi

# --- Terraform ---------------------------------------------------------------
cat >fireside_backend.tf <<'EOF'
# Written by install.sh: the state lives in your account (install.sh --help).
terraform {
  backend "s3" {}
}
EOF
terraform init -input=false -reconfigure \
  -backend-config="bucket=$state_bucket" -backend-config="key=$state_prefix/terraform.tfstate" \
  -backend-config="region=$region" -backend-config="encrypt=true" -backend-config="use_lockfile=true" >"$scratch/init.log" ||
  { cat "$scratch/init.log" >&2; die "terraform init failed"; }
if [ "$action" = plan ]; then
  terraform plan -input=false -var-file=install.tfvars.json
  exit 0
fi
terraform plan -input=false -var-file=install.tfvars.json -out="$scratch/install.plan"
if [ "$yes" != 1 ]; then
  [ -t 0 ] || die "no terminal to confirm the plan: rerun with --yes to apply it"
  read -r -p "Apply the plan shown above? Type yes to continue: " answer
  [ "$answer" = yes ] || { echo "No changes applied."; exit 0; }
fi
# The lock keeps other runs out; this also catches settings changed by hand
# (or by a run that ignored the lock) while the plan waited.
settings_now="$(s3_etag "$settings_key")"
pending_now="$(s3_etag "$pending_key")"
[ "$settings_now" = "$settings_etag" ] && [ "$pending_now" = "$pending_etag" ] ||
  die "this install's settings changed since this plan: run the command again to plan from them"
# Pending until the apply succeeds and the settings are saved; the next run
# starts from pending settings if either step stops.
aws s3 cp install.tfvars.json "s3://$state_bucket/$pending_key" --region "$region" --only-show-errors
terraform apply -input=false "$scratch/install.plan" ||
  die "the apply stopped partway. Fix what Terraform reported and run the same command again: it resumes from the state in s3://$state_bucket/$state_prefix"
aws s3 cp install.tfvars.json "s3://$state_bucket/$settings_key" --region "$region" --only-show-errors
aws s3 rm "s3://$state_bucket/$pending_key" --region "$region" --only-show-errors
release_lock

# output NAME: a Terraform output, empty when it is null or missing. Any other
# failure (state lock, backend, credentials) stops here rather than reading as
# "no output", which would skip the binding and the wait.
output() {
  local v
  if v="$(terraform output -no-color -raw "$1" 2>"$scratch/output.err")"; then
    [ "$v" = null ] || printf '%s\n' "$v"
  elif ! grep -q "Output \"$1\" not found" "$scratch/output.err"; then
    cat "$scratch/output.err" >&2
    die "terraform output $1 failed after the apply. Fix the error above, then run the same command again to finish"
  fi
}
log_group="$(output log_group)"
role_arn="$(output role_arn)"

# --- The Fireworks binding ---------------------------------------------------
binding="aws-$aws_account-$name"
bind_cmd="firectl -a $account workload-identity-binding create $binding --preset aws-iam --issuer-uri $issuer --subject $role_arn --service-account fireside-runtime"
bound=0
fc() { env -u FIREWORKS_API_KEY firectl -a "$account" "$@"; }
bind_identity() {
  [ "$bind" = 1 ] && command -v firectl >/dev/null && [ -n "$issuer" ] && [ -n "$role_arn" ] || return 0
  local out answer
  # Not signed in, or not as an admin: the commands are printed below.
  fc workload-identity-binding list >/dev/null 2>&1 || return 0
  if out="$(fc workload-identity-binding get "$binding" 2>&1)"; then
    # Whole role ARNs only: a longer one (another role whose name starts the same) is not this role.
    if grep -oE 'arn:aws[a-z-]*:iam::[0-9]+:role/[A-Za-z0-9+=,.@_/-]+' <<<"$out" | grep -qxF -- "$role_arn"; then
      echo "Fireworks binding $binding already binds this instance's role."
      bound=1
    else
      echo "Fireworks account \"$account\" has a binding $binding for another identity. Not changing it: delete it (firectl -a $account workload-identity-binding delete $binding), then rerun."
    fi
    return 0
  elif ! grep -qiE 'not ?found' <<<"$out"; then
    printf 'Couldn'"'"'t check Fireworks binding %s, so not creating it:\n%s\n' "$binding" "$out"
    return 0
  fi
  echo
  echo "Bind this instance's role ($role_arn) to Fireworks account \"$account\" as service account fireside-runtime (role user; keys last 5 minutes)."
  if [ "$yes" != 1 ]; then
    [ -t 0 ] || { echo "Not binding without a terminal to confirm: rerun with --yes, or run the command below."; return 0; }
    read -r -p "Create it now? [y/N] " answer
    case "$answer" in y | Y | yes) ;; *) return 0 ;; esac
  fi
  if ! out="$(fc user get fireside-runtime 2>&1)"; then
    grep -qiE 'not ?found' <<<"$out" || { printf 'Couldn'"'"'t check service account fireside-runtime:\n%s\n' "$out"; return 0; }
    fc user create --service-account --user-id fireside-runtime --role user >/dev/null 2>"$scratch/firectl.err" ||
      { echo "Couldn't create service account fireside-runtime:"; cat "$scratch/firectl.err"; return 0; }
  fi
  fc workload-identity-binding create "$binding" --preset aws-iam --issuer-uri "$issuer" --subject "$role_arn" \
    --service-account fireside-runtime >/dev/null 2>"$scratch/firectl.err" ||
    { echo "Couldn't create binding $binding:"; cat "$scratch/firectl.err"; return 0; }
  echo "Created Fireworks binding $binding. The runtime starts within a minute or two."
  bound=1
}
bind_identity

# --- Wait for the runtime ----------------------------------------------------
# Only lines from the instance that runs now: the log group outlives a
# replaced instance, whose pairing link may name an old host name.
instance_id="$(output instance_id)"
since_ms=""
if [ -n "$instance_id" ]; then
  # Falling back to now would miss the start lines the runtime already wrote.
  launched="$(aws ec2 describe-instances --instance-ids "$instance_id" --region "$region" \
    --query 'Reservations[0].Instances[0].LaunchTime' --output text 2>"$scratch/launch.err")" || {
    cat "$scratch/launch.err" >&2
    die "couldn't read instance $instance_id's launch time (ec2:DescribeInstances). Fix the error above, then run the same command again to finish"
  }
  since_ms="$(json 'import sys
from datetime import datetime
try:
    print(int(datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")).timestamp() * 1000))
except ValueError:
    pass' "$launched")"
fi
since_ms="${since_ms:-$(($(date +%s) * 1000))}"
# The last read's error stays in logs.err: printed if the wait ends without a link.
# With the API on, the runtime is up once it logs the pairing link; with it
# off there is no link, and "serving: Temporal on" says the worker started.
api_url="$(output api_url)"
if [ -n "$api_url" ]; then ready_line='fireside://connect'; else ready_line='serving: Temporal on'; fi
runtime_log() {
  aws logs filter-log-events --log-group-name "$log_group" --region "$region" --start-time "$since_ms" \
    --filter-pattern "\"$ready_line\"" --query 'events[].message' --output text 2>"$scratch/logs.err"
}
link="" ready=0 log_failed=0
if [ -n "$log_group" ]; then
  say "waiting up to $wait_minutes minutes for the runtime (log group $log_group)"
  deadline=$((SECONDS + wait_minutes * 60))
  while :; do
    if events="$(runtime_log)"; then
      log_failed=0
      if [ -n "$api_url" ]; then
        link="$(grep -o 'fireside://connect[^[:space:]]*' <<<"$events" | tail -1 || true)"
        [ -z "$link" ] || ready=1
      elif grep -qF "$ready_line" <<<"$events"; then
        ready=1
      fi
    else
      log_failed=1
    fi
    [ "$ready" = 0 ] && [ "$SECONDS" -lt "$deadline" ] || break
    sleep 20
  done
fi

echo
if [ "$ready" = 1 ]; then
  echo "Fireside $version is running in $aws_account ($region)."
  if [ -n "$link" ]; then
    echo "Pairing link (check its pin before you trust the API's certificate):"
    echo "  $link"
  fi
else
  if [ "$log_failed" = 1 ]; then
    echo "Fireside $version is installed, but its log couldn't be read, so whether the runtime started is unknown:"
    cat "$scratch/logs.err"
  else
    echo "Fireside $version is installed, but the runtime hasn't started yet."
  fi
  # Whatever the log says, the runtime can't start without the binding.
  if [ "$bound" != 1 ]; then
    echo "It starts once the instance's role is bound to Fireworks account \"$account\". An admin of the account runs:"
    echo "  firectl signin --account-id $account"
    echo "  firectl -a $account user create --service-account --user-id fireside-runtime --role user   # once"
    echo "  $bind_cmd"
  fi
  if [ "$log_failed" = 1 ]; then
    echo "Check that you can read log group $log_group in $region (logs:FilterLogEvents), then: aws logs tail $log_group --follow --region $region"
  else
    echo "Its log: aws logs tail $log_group --follow --region $region"
  fi
fi
if [ -n "$api_url" ]; then
  echo
  api_address="$(output api_address)"
  api_hostname="$(output api_hostname)"
  echo "API: $api_url, private address $api_address."
  echo "Reach it from a network with a route into the VPC and listed in api_allowed_cidrs (--api-source-range),"
  echo "and point $api_hostname at that address in your DNS (or /etc/hosts for a test)."
fi
echo
echo "Rerun the same command to upgrade or change a setting."
