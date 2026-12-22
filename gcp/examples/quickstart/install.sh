#!/bin/bash
# One-step Fireside install on GCP: writes terraform.tfvars, applies this
# quickstart (./apply.sh apply), waits for the runtime and prints how to
# reach it.
#
#   ./install.sh --project <id> --fireworks-account <id> \
#     [--region us-central1] [--zone us-central1-a] \
#     [--machine-type e2-standard-4] \
#     [--dataset-bucket <bucket>]... [--submitter <member>]... \
#     [--gcs-video-prefix gs://<dataset-bucket>/<directory>/ | --no-gcs-video] \
#     [--fireworks-service-account <id>] \
#     [--api-port 8080] [--api-hostname fireside.internal] \
#     [--api-source-range <cidr>]... [--no-api] \
#     [--api-auth fireworks|key] [--api-auth-role admin|member] \
#     [--release-images oidc|vm_image] \
#     [--replace] [--yes] [--no-bind] [--wait-minutes 10] [--plan] [--no-connect]
#   ./install.sh --uninstall --project <id> [--yes] [--delete-data] [--keep-binding]
#
# --uninstall removes the install once you confirm: uninstall.sh --help says
# what it destroys and what it keeps (your data, unless --delete-data).
#
# Rerunning it upgrades in place (same state bucket). It starts from your
# terraform.tfvars (or the copy saved with the state) and keeps every setting
# in it. A flag that would change or remove a setting already there is
# refused unless you pass --replace or confirm at the prompt. --plan shows
# Terraform's plan and changes nothing, terraform.tfvars included.
# Terraform shows its plan and asks before applying it; --yes applies
# without asking. If the plan is declined or fails, or the script stops
# before Terraform starts applying, terraform.tfvars is put back as it was.
# Once the apply has started the new settings stay (the previous file is
# terraform.tfvars.bak), even if the apply or the copy saved with the state
# then fails: the script says how to finish. A setting that is null counts as unset (api_port = null:
# the API is off). Settings that come from the existing configuration's
# api_hostname_provider are left to it: with fireworks, the API's name comes
# from api_dns_zone, so no api_hostname is added and --api-hostname is refused.
#
# API, on a new install: on, reachable from IAP (35.235.240.0/20) so you can
# tunnel in from your machine; add --api-source-range for a VPN or peered
# range. --api-auth fireworks (the default): people who ran `firectl signin`
# for the account: any member (--api-auth-role member, the default) or, with
# --api-auth-role admin, its admins only. An install from before member
# became the default that saved no role keeps admins only.
# --api-auth key: only the runtime's own key, which never leaves the VM.
# The installer verifies the API's certificate against the pin the runtime
# logs, checks that it names the API's host, and saves it as fireside-ca.pem
# for curl and firectl. The runtime keeps its certificate when the API's name
# changes; after a rename the script stops and says how to replace it.
#
# Then it leaves this machine connected: it installs the fireside-gcp command in
# ~/.fireside/bin (FIRESIDE_HOME/bin), saves the connection (VM, port and the
# verified certificate) in ~/.fireside/gcp/connections/<project>, and starts
# `fireside-gcp connect`, an IAP tunnel in the background to
# https://localhost:8080 (or the next free port). `fireside-gcp ui` opens the
# console, `fireside-gcp connect` reconnects after a reboot, `fireside-gcp help` lists
# the rest. --no-connect saves the connection without starting the tunnel.
# The runtime's own certificate names localhost, so nothing goes in
# /etc/hosts; one from api_tls_secret that doesn't is used by its host name.
#
# --release-images: how the VM gets the release's images. oidc, the default
# on a new install: Container-Optimized OS pulls them with the account's
# Fireworks login (Fireside must be enabled for the account; export
# FIREWORKS_API_KEY to have that checked first). vm_image: the VM boots the
# release's Compute Engine image, which Fireworks shares with you. A rerun
# keeps what is installed; an install from before oidc was the default keeps
# vm_image until you pass --release-images oidc (that replaces the VM; its
# work disk and jobs carry over).
#
# --machine-type sizes the runtime VM (CPU and memory; it runs no GPU work).
# Unset, the VM is e2-standard-4 (4 vCPUs, 16 GB). Changing it on a rerun
# stops and resizes the VM; its work disk and jobs carry over. GCE resizes
# only within a machine series (e2-standard-4 -> e2-highmem-8), so a rerun
# refuses another series (e2 -> n2) before planning: that needs a new VM.
# Series without Persistent Disk (Hyperdisk only: N4, C4, X4, ...) or with Arm
# or GPUs are refused on any install: the VM's disks are pd-balanced.
#
# The runtime starts only once the VM's identity is bound to your Fireworks
# account; the script waits up to --wait-minutes. If firectl is installed and
# signed in as an admin of the account (firectl signin --account-id <id>), the
# script creates the binding after the apply, once you confirm (--yes: without
# asking; --no-bind: never). Otherwise an account admin runs the commands it
# prints (terraform output binding_commands).
# Run it from this directory, next to fireside-release.json. Needs gcloud,
# terraform, curl and openssl.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "install.sh: $*" >&2; exit 1; }

# --uninstall: uninstall.sh does it, with the other arguments.
for arg in "$@"; do
  if [ "$arg" = --uninstall ]; then
    rest=()
    for other in "$@"; do [ "$other" = --uninstall ] || rest+=("$other"); done
    exec ./uninstall.sh ${rest[@]+"${rest[@]}"}
  fi
done

project="" account="" region="" zone="" machine_type="" fw_sa="" action="apply"
api="" api_port="" api_hostname="" wait_minutes=10
api_auth="" api_auth_role="" release_images="" replace=0 yes=0 bind=1 connect=1
buckets=() submitters=() api_ranges=()
video_prefix="" video_off=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project) project="$2"; shift 2 ;;
    --fireworks-account) account="$2"; shift 2 ;;
    --region) region="$2"; shift 2 ;;
    --zone) zone="$2"; shift 2 ;;
    --machine-type) machine_type="$2"; shift 2 ;;
    --dataset-bucket) buckets+=("$2"); shift 2 ;;
    --gcs-video-prefix) video_prefix="${2:?--gcs-video-prefix needs a gs:// directory}"; shift 2 ;;
    --no-gcs-video) video_off=1; shift ;;
    --submitter) submitters+=("$2"); shift 2 ;;
    --fireworks-service-account) fw_sa="$2"; shift 2 ;;
    --api-port) api_port="$2"; api=1; shift 2 ;;
    --api-hostname) api_hostname="$2"; api=1; shift 2 ;;
    --api-source-range) api_ranges+=("$2"); api=1; shift 2 ;;
    --api-auth) api_auth="$2"; shift 2 ;;
    --api-auth-role) api_auth_role="$2"; shift 2 ;;
    --no-api) api=0; shift ;;
    --release-images) release_images="$2"; shift 2 ;;
    --replace) replace=1; shift ;;
    --yes) yes=1; shift ;;
    --no-bind) bind=0; shift ;;
    --no-connect) connect=0; shift ;;
    --wait-minutes) wait_minutes="$2"; shift 2 ;;
    --plan) action="plan"; shift ;;
    -h | --help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[ -n "$project" ] || die "--project is required"
# Flag values go into terraform.tfvars inside "...": refuse what HCL would
# read differently (quotes, backslashes, control characters, ${ and %{).
plain() {
  case "$2" in
    *'"'* | *\\* | *[[:cntrl:]]* | *\$\{* | *%\{*) die "$1: '$2' has a character terraform.tfvars can't hold as-is (\", \\, a control character, \${ or %{)" ;;
  esac
}
plain --project "$project"
plain --fireworks-account "$account"
plain --region "$region"
plain --zone "$zone"
plain --fireworks-service-account "$fw_sa"
plain --gcs-video-prefix "$video_prefix"
[ -z "$video_prefix" ] || [ "$video_off" = 0 ] || die "choose --gcs-video-prefix or --no-gcs-video"
plain --api-hostname "$api_hostname"
for v in ${buckets[@]+"${buckets[@]}"}; do plain --dataset-bucket "$v"; done
for v in ${submitters[@]+"${submitters[@]}"}; do plain --submitter "$v"; done
for v in ${api_ranges[@]+"${api_ranges[@]}"}; do plain --api-source-range "$v"; done
[ -z "$api_port" ] || [[ "$api_port" =~ ^[0-9]+$ ]] || die "--api-port is a port number, such as 8443"
[[ "$wait_minutes" =~ ^[0-9]+$ ]] || die "--wait-minutes is a whole number of minutes"
[ -z "$machine_type" ] || [[ "$machine_type" =~ ^[a-z][a-z0-9-]*$ ]] ||
  die "--machine-type is a Compute Engine machine type, such as e2-standard-8"
# machine_series TYPE: e2 for e2-standard-4; legacy custom-4-8192 and the
# shared-core f1-micro and g1-small are N1.
machine_series() { case "$1" in custom-* | f1-micro | g1-small) echo n1 ;; *) echo "${1%%-*}" ;; esac; }
# The VM's boot and work disks are pd-balanced and its image is x86, so only
# x86 series that support Persistent Disk can run it. Newer series (N4, C4,
# C4D, X4 and the like) take Hyperdisk only, Arm series (T2A, C4A, N4A) need
# an Arm image, and accelerator series bring GPUs the runtime doesn't use.
# Unknown series are refused too, rather than failing at create time.
if [ -n "$machine_type" ]; then
  case "$(machine_series "$machine_type")" in
    e2 | n1 | n2 | n2d | t2d | c2 | c2d | c3 | c3d | h3 | m1 | m2 | m3 | z3) ;;
    *) die "--machine-type: $machine_type can't run the runtime VM, whose disks are pd-balanced (Persistent Disk) and image is x86. Use an E2, N2, N2D, N1, T2D, C2, C2D, C3, C3D, H3, M1, M2, M3 or Z3 type, such as e2-standard-8 or n2-standard-8; Hyperdisk-only series such as N4, C4 or X4 aren't supported." ;;
  esac
fi
case "$api_auth" in "" | fireworks | key) ;; *) die "--api-auth is fireworks or key" ;; esac
case "$release_images" in "" | oidc | vm_image) ;; *) die "--release-images is oidc or vm_image" ;; esac
case "$api_auth_role" in "" | admin | member) ;; *) die "--api-auth-role is admin or member" ;; esac
if [ "$api_auth" = fireworks ]; then
  [ "$api" != 0 ] || die "--api-auth fireworks needs the API: drop --no-api"
  api=1
fi
iap_range="35.235.240.0/20"
STATE_BUCKET="${STATE_BUCKET:-$project-fireside-tfstate}"
STATE_PREFIX="${STATE_PREFIX:-fireside}"
# The command that resumes this install against the state that owns its
# resources: the project and both state settings, defaults included, so a
# shell with other STATE_* values set can't point the retry elsewhere.
retry="STATE_BUCKET=$(printf %q "$STATE_BUCKET") STATE_PREFIX=$(printf %q "$STATE_PREFIX") ./install.sh --project $(printf %q "$project")"
# The one-line installer (install.sh at the package's root) names the Terraform
# it fetched, which is on PATH only for this run: the retry puts it back.
if [ -n "${FIRESIDE_TERRAFORM_DIR:-}" ]; then
  retry="PATH=$(printf %q "$FIRESIDE_TERRAFORM_DIR"):\$PATH $retry"
fi
# From this directory, wherever the terminal is: its terraform.tfvars holds
# the settings to resume with.
retry="cd $(printf %q "$PWD") && $retry"

scratch="$(mktemp -d)"
stage="" tunnel_pid="" pending=0 applying=0
progress="$scratch/apply-progress"
cleanup() {
  [ -z "$tunnel_pid" ] || kill "$tunnel_pid" 2>/dev/null || true
  [ -z "$stage" ] || rm -rf "$stage"
  # apply.sh stopped before it was done. Until Terraform starts applying
  # (plan declined or failed, interrupted before the apply), nothing changed:
  # put the old terraform.tfvars back. Once it has started, the new settings
  # may be live, and putting the old file back would make the next apply undo
  # them: keep the new file and say how to finish.
  local how="" bak=""
  [ "$applying" = 0 ] || how="$(cat "$progress" 2>/dev/null || true)"
  if [ "$pending" = 1 ] && [ -z "$how" ]; then
    if [ -f "$scratch/previous.tfvars" ]; then cp "$scratch/previous.tfvars" terraform.tfvars; else rm -f terraform.tfvars; fi
    echo "install.sh: nothing applied, so terraform.tfvars is back as it was." >&2
  elif [ "$pending" = 1 ] && [ -f "$scratch/previous.tfvars" ]; then
    cp "$scratch/previous.tfvars" terraform.tfvars.bak
    bak=" (the previous one is terraform.tfvars.bak)"
  fi
  case "$how" in
    started)
      cat >&2 <<EOF
install.sh: Terraform started applying and did not finish, so some of the
changes may be in place. terraform.tfvars keeps the settings you approved$bak.
Don't put the old file back: the next apply would undo what was applied.
Rerun to finish: Terraform plans from what is in place now and applies the
rest.
  $retry
EOF
      ;;
    applied)
      cat >&2 <<EOF
install.sh: Terraform applied the plan, but saving terraform.tfvars next to
the state failed. terraform.tfvars has the applied settings$bak.
Save it once gcloud can write to the state bucket:
  gcloud storage cp terraform.tfvars $(printf %q "gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars")
or rerun, which has nothing left to apply and saves the file:
  $retry
EOF
      ;;
  esac
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Sign-in: prompts only for what is missing.
[ -n "$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null)" ] || gcloud auth login
gcloud auth application-default print-access-token >/dev/null 2>&1 || gcloud auth application-default login

# tfv get|set|del|has KEY FILE [VALUE]: one top-level assignment of a tfvars file,
# however many lines it spans (lists, objects, heredocs). get prints the value
# without whitespace or comments, for comparing; set replaces the assignment
# in place or appends it; del drops it. Every other line is kept as it is.
tfv() {
  TFV_MODE="$1" TFV_KEY="$2" TFV_VAL="${4:-}" awk '
    function scan(text,   i, c, out) {
      out = ""
      for (i = 1; i <= length(text); i++) {
        c = substr(text, i, 1)
        # For read-only override detection, ignore block comments even between key and "=".
        if (mode == "has" && !in_str) {
          if (block) {
            if (substr(text, i, 2) == "*/") { block = 0; i++ }
            continue
          }
          if (substr(text, i, 2) == "/*") { block = 1; i++; continue }
        }
        if (in_str) {
          out = out c
          if (c == "\\") { i++; out = out substr(text, i, 1) } else if (c == "\"") in_str = 0
          continue
        }
        if (c == "\"") { in_str = 1; out = out c; continue }
        if (c == "#" || substr(text, i, 2) == "//") break
        if (c == " " || c == "\t" || c == "\r") continue
        if (index("[{(", c)) depth++
        else if (index("]})", c)) depth--
        out = out c
      }
      if (match(out, /<<-?[A-Za-z_][A-Za-z0-9_]*$/)) { hd = substr(out, RSTART + 2); sub(/^-/, "", hd) }
      return out
    }
    function emit(line) {
      if (cur != key) { if (mode != "get") print line }
      else if (mode == "set" && !written) { print key " = " val; written = 1 }
    }
    BEGIN { mode = ENVIRON["TFV_MODE"]; key = ENVIRON["TFV_KEY"]; val = ENVIRON["TFV_VAL"] }
    {
      line = $0
      if (mode == "has") {
        if (hd != "") {
          gsub(/^[ \t]+|[ \t\r]+$/, "", line)
          if (line == hd) hd = ""
        } else {
          top = (depth == 0)
          piece = scan(line)
          if (top && index(piece, key "=") == 1) found = 1
        }
        next
      }
      if (hd != "") {
        t = line; gsub(/^[ \t]+|[ \t\r]+$/, "", t)
        if (cur == key) norm = norm "\n" line
        emit(line)
        if (t == hd) { hd = ""; if (depth <= 0) { depth = 0; cur = "" } }
        next
      }
      if (cur == "") {
        if (!match(line, /^[ \t]*[A-Za-z_][A-Za-z0-9_-]*[ \t]*=/)) { emit(line); next }
        cur = line; sub(/^[ \t]*/, "", cur); sub(/[ \t]*=.*/, "", cur)
        text = line; sub(/^[^=]*=/, "", text)
        if (cur == key) { found = 1; norm = "" }
      } else text = line
      piece = scan(text)
      if (cur == key) norm = norm piece
      emit(line)
      if (hd == "" && depth <= 0) { depth = 0; cur = "" }
    }
    END {
      if (mode == "has") exit !found
      if (mode == "get") {
        if (!found) exit 1
        gsub(/,\]/, "]", norm); gsub(/,\}/, "}", norm)
        print norm
      } else if (mode == "set" && !found) print key " = " val
    }' "$3"
}
# setting KEY FILE: the value of KEY, as tfv get prints it; fails when KEY is
# missing or null (Terraform treats a null input as unset).
setting() {
  local v
  v="$(tfv get "$1" "$2")" || return 1
  [ "$v" != null ] || return 1
  printf '%s\n' "$v"
}
# The normalized form of an HCL value, as tfv get prints it.
norm() { printf 'x = %s\n' "$1" >"$scratch/norm"; tfv get x "$scratch/norm"; }
unquote() { sed 's/^"\(.*\)"$/\1/'; }
hcl_list() { local out="" x; for x in "$@"; do out+="${out:+, }\"$x\""; done; echo "[$out]"; }

# Start from what is installed: terraform.tfvars here, or the copy apply.sh
# saved next to the state.
base="$scratch/base.tfvars"
if [ -f terraform.tfvars ]; then
  cp terraform.tfvars "$base"
  echo "Starting from terraform.tfvars; settings in it are kept."
elif gcloud storage cp "gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars" "$base" >/dev/null 2>"$scratch/saved.err"; then
  echo "Starting from gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars; settings in it are kept."
elif grep -qE 'matched no objects|not found: 404' "$scratch/saved.err"; then
  # No saved copy (or no state bucket yet): a new install.
  : >"$base"
else
  # Any other failure (permission, credentials, network) could hide an
  # installed configuration: stop rather than start over from defaults.
  cat "$scratch/saved.err" >&2
  die "couldn't read gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars, the settings saved with the state, so this can't tell what is installed. Fix the error above and rerun. Nothing changed."
fi
fresh=1
[ ! -s "$base" ] || fresh=0
has() { setting "$1" "$base" >/dev/null; }

# What the flags ask for. want KEY VALUE EXPLICIT: an explicit value (a flag)
# replaces a different one already set, which needs --replace or a yes; a
# default only fills a setting that is missing. drop KEY: remove it.
ops=() adds=() conflicts=()
want() {
  local old
  if old="$(setting "$1" "$base")"; then
    if [ "$3" = 1 ] && [ "$old" != "$(norm "$2")" ]; then
      conflicts+=("$1: $old -> $2")
      ops+=("set" "$1" "$2")
    fi
  else
    adds+=("$1 = $2")
    ops+=("set" "$1" "$2")
  fi
}
drop() {
  local old
  if old="$(setting "$1" "$base")"; then
    conflicts+=("$1: $old -> (removed)")
    ops+=("del" "$1" "")
  fi
}
flag() { if [ -n "$1" ]; then echo 1; else echo 0; fi; }

want project_id "\"$project\"" 1
# How the VM gets the release's images, written down either way so a later
# default can't switch it (and replace the VM) on upgrade. Without the flag,
# TF_VAR_release_images is what Terraform would use; else a new install takes
# oidc, and an install from before oidc became the default (none set) ran
# vm_image: keep that.
# Refuse overrides that would silently win over an explicit installer flag.
check_later_setting() {
  local flag_name="$1" key="$2" f
  for f in terraform.tfvars.json *.auto.tfvars *.auto.tfvars.json; do
    [ -f "$f" ] || continue
    case "$f" in
      *.json) grep -Eq '(^|[{,])[[:space:]]*"'"$key"'"[[:space:]]*:' "$f" || continue ;;
      *) tfv has "$key" "$f" || continue ;;
    esac
    die "$flag_name: $f sets $key, and Terraform reads it after terraform.tfvars, so the flag would be ignored. Change it there (or remove it) and run this again. Nothing changed."
  done
}
if [ -n "$video_prefix" ]; then
  check_later_setting --gcs-video-prefix gcs_video_prefix
elif [ "$video_off" = 1 ]; then
  check_later_setting --no-gcs-video gcs_video_prefix
fi
if [ -n "$release_images" ]; then
  check_later_setting --release-images release_images
  want release_images "\"$release_images\"" 1
elif ! has release_images; then
  # Only when terraform.tfvars doesn't set it: there, it wins over the
  # environment, which is then never used (nor checked).
  case "${TF_VAR_release_images:-}" in "" | oidc | vm_image) ;; *) die "TF_VAR_release_images is oidc or vm_image, not $TF_VAR_release_images" ;; esac
  if [ "$fresh" = 1 ]; then
    want release_images "\"${TF_VAR_release_images:-oidc}\"" 0
  else
    want release_images "\"${TF_VAR_release_images:-vm_image}\"" 0
  fi
fi
if [ -n "$account" ]; then
  want fireworks_account_id "\"$account\"" 1
else
  has fireworks_account_id || die "--fireworks-account is required"
fi
old_region="$(setting region "$base" | unquote || true)"
want region "\"${region:-us-central1}\"" "$(flag "$region")"
if [ -n "$zone" ]; then
  want zone "\"$zone\"" 1
elif [ -n "$region" ] && [ -n "$old_region" ] && [ "$region" != "$old_region" ]; then
  # A new region needs a zone in it.
  want zone "\"$region-a\"" 1
else
  want zone "\"${region:-${old_region:-us-central1}}-a\"" 0
fi
[ -z "$machine_type" ] || want machine_type "\"$machine_type\"" 1
# A rerun resizes the VM in place: Terraform stops it and sets the new type.
# GCE does that only within a machine series (e2-standard-4 -> e2-highmem-8),
# and across series only among first and second generations; moving to a
# newer series (N4, C3, C4) or to or from Local SSD types needs a new VM. Allow only same-series changes, checked
# here so Terraform never stops a working runtime for a resize GCE refuses.
if [ -n "$machine_type" ] && [ "$fresh" = 0 ]; then
  old_type="$(setting machine_type "$base" | unquote || echo e2-standard-4)"
  if [ "$old_type" != "$machine_type" ]; then
    old_series="$(machine_series "$old_type")" new_series="$(machine_series "$machine_type")"
    if [ "$old_series" != "$new_series" ] || [[ "$old_type$machine_type" == *-lssd* ]]; then
      die "--machine-type: the runtime VM is $old_type, and GCE can't resize it to $machine_type in place: it resizes only within a machine series (here $old_series-*, such as $old_series-standard-8). A move to $machine_type needs a new VM, so reinstall instead (a new install, in another project or after terraform destroy, which deletes the work disk and its jobs). Nothing changed."
    fi
  fi
fi
[ ${#buckets[@]} -eq 0 ] || want dataset_buckets "$(hcl_list "${buckets[@]}")" 1
[ ${#submitters[@]} -eq 0 ] || want job_submitters "$(hcl_list "${submitters[@]}")" 1
# The binding's service account. A new install names fireside-runtime, so a
# binding created with firectl is found; an install from before this setting
# has none and keeps it that way, so a binding Fireworks configured still
# matches after the upgrade.
if [ -n "$fw_sa" ]; then
  want fireworks_service_account "\"$fw_sa\"" 1
elif [ "$fresh" = 1 ]; then
  want fireworks_service_account '"fireside-runtime"' 0
fi
[ -z "$video_prefix" ] || want gcs_video_prefix "\"$video_prefix\"" 1
if [ "$video_off" = 1 ]; then want gcs_video_prefix null 1; fi

# The API. Without an API flag, a rerun keeps what is installed; a new
# install turns it on.
if [ -z "$api" ]; then
  if [ "$fresh" = 1 ] || has api_port; then api=1; else api=0; fi
fi
if [ "$api" = 0 ]; then
  [ "$fresh" = 1 ] || for k in api_port api_hostname api_hostname_provider api_dns_zone api_source_ranges api_tls_secret api_auth api_auth_role; do drop "$k"; done
else
  turning_on=0
  has api_port || turning_on=1
  want api_port "${api_port:-8080}" "$(flag "$api_port")"
  # api_hostname_provider = fireworks names the API from api_dns_zone, and
  # runtime_vm requires api_hostname unset for it: never add one.
  provider="$(setting api_hostname_provider "$base" | unquote || true)"
  if [ "$provider" = fireworks ]; then
    [ -z "$api_hostname" ] || die "--api-hostname: api_hostname_provider = fireworks names the API from api_dns_zone; drop --api-hostname"
    has api_dns_zone || die "api_hostname_provider = fireworks needs api_dns_zone in terraform.tfvars"
  else
    want api_hostname "\"${api_hostname:-fireside.internal}\"" "$(flag "$api_hostname")"
  fi
  if [ ${#api_ranges[@]} -gt 0 ]; then
    want api_source_ranges "$(hcl_list "$iap_range" "${api_ranges[@]}")" 1
  else
    want api_source_ranges "$(hcl_list "$iap_range")" 0
  fi
  # A rerun without --api-auth keeps the installed mode, even when that is
  # the default (key) and so not written down.
  if [ -n "$api_auth" ] || [ "$turning_on" = 1 ]; then
    want api_auth "\"${api_auth:-fireworks}\"" "$(flag "$api_auth")"
  fi
  # The role is always written down with Fireworks sign-in, so a rerun can
  # tell an install from one written before member became the default, when
  # a role left out meant admin: such an install keeps its admins only.
  # TF_VAR_api_auth_role, which terraform.tfvars would override from now on,
  # picks the default when set.
  installed_auth="$(setting api_auth "$base" | unquote || true)"
  case "${TF_VAR_api_auth_role:-}" in "" | admin | member) ;; *) die "TF_VAR_api_auth_role is admin or member, not $TF_VAR_api_auth_role" ;; esac
  if [ -n "$api_auth_role" ] || { [ "$turning_on" = 1 ] && [ "${api_auth:-fireworks}" = fireworks ]; }; then
    want api_auth_role "\"${api_auth_role:-${TF_VAR_api_auth_role:-member}}\"" "$(flag "$api_auth_role")"
  elif [ "$installed_auth" = fireworks ] && [ "${api_auth:-fireworks}" = fireworks ]; then
    want api_auth_role "\"${TF_VAR_api_auth_role:-admin}\"" 0
  elif [ "$api_auth" = fireworks ]; then
    want api_auth_role "\"${TF_VAR_api_auth_role:-member}\"" 0
  fi
fi

if [ ${#adds[@]} -gt 0 ]; then
  echo "Adds to terraform.tfvars:"
  printf '  %s\n' "${adds[@]}"
fi
if [ ${#conflicts[@]} -gt 0 ]; then
  echo "Replaces settings already in terraform.tfvars:"
  printf '  %s\n' "${conflicts[@]}"
  if [ "$replace" != 1 ]; then
    [ -t 0 ] || die "refusing to replace existing settings: rerun with --replace, or drop those flags to keep them"
    read -r -p "Replace them? [y/N] " answer
    case "$answer" in y | Y | yes) ;; *) die "nothing changed" ;; esac
  fi
fi

candidate="$scratch/terraform.tfvars"
cp "$base" "$candidate"
i=0
while [ $i -lt ${#ops[@]} ]; do
  tfv "${ops[$i]}" "${ops[$((i + 1))]}" "$candidate" "${ops[$((i + 2))]}" >"$candidate.next"
  mv "$candidate.next" "$candidate"
  i=$((i + 3))
done

# What the install ends up with.
get() { setting "$1" "$candidate" | unquote; }
region="$(get region)" zone="$(get zone)"
account="$(get fireworks_account_id)"
if [ "$api" = 1 ]; then
  api_auth="$(get api_auth || echo key)"
  api_auth_role="$(get api_auth_role || echo member)"
fi

export PROJECT_ID="$project"
export STATE_LOCATION="${STATE_LOCATION:-$region}"
[ "$yes" = 0 ] || export AUTO_APPROVE=1
if [ "$action" = plan ]; then
  if [ -f terraform.tfvars ] && cmp -s "$candidate" terraform.tfvars; then
    ./apply.sh plan
  else
    # Plan with the new settings in a copy beside this directory (the modules'
    # relative sources still resolve), so terraform.tfvars stays as it is.
    stage="$(mktemp -d "../.fireside-plan.XXXXXX")"
    tar -cf - --exclude=.terraform --exclude=terraform.tfvars --exclude=backend_override.tf . | tar -xf - -C "$stage"
    cp "$candidate" "$stage/terraform.tfvars"
    echo "Planning with the settings above in a temporary copy; terraform.tfvars is unchanged."
    "$stage/apply.sh" plan
  fi
  exit 0
fi

# apply.sh applies terraform.tfvars, so the new settings go there for the
# apply. It records in APPLY_PROGRESS when Terraform starts applying; if it
# stops before that, cleanup puts the previous file back.
changed=0
if ! cmp -s "$candidate" terraform.tfvars 2>/dev/null; then
  changed=1
  [ ! -f terraform.tfvars ] || cp terraform.tfvars "$scratch/previous.tfvars"
  pending=1
  cp "$candidate" terraform.tfvars
fi
applying=1
APPLY_PROGRESS="$progress" ./apply.sh apply
pending=0 applying=0
if [ "$changed" = 1 ] && [ -f "$scratch/previous.tfvars" ]; then
  cp "$scratch/previous.tfvars" terraform.tfvars.bak
  echo "Wrote terraform.tfvars (the previous one is terraform.tfvars.bak)."
fi

# output NAME: a Terraform output, empty when it is null or missing (Terraform
# stores no null outputs, so both read as not found). Any other failure (state
# lock, backend, credentials) stops here rather than reading as "no output".
output() {
  local v
  if v="$(terraform output -no-color -raw "$1" 2>"$scratch/output.err")"; then
    [ "$v" = null ] || printf '%s\n' "$v"
  elif ! grep -q "Output \"$1\" not found" "$scratch/output.err"; then
    cat "$scratch/output.err" >&2
    die "terraform output $1 failed after the apply. Fix the error above, then rerun to check the runtime: $retry"
  fi
}
# The API's endpoint as Terraform resolved it: the host name may come from
# api_hostname_provider rather than terraform.tfvars. No api_url: the API is
# off (api_port null).
if [ "$api" = 1 ]; then
  api_url="$(output api_url)"
  if [ -z "$api_url" ]; then
    echo "Terraform reports no API (api_url is null): checking the runtime without it."
    api=0
  else
    api_hostname="$(output api_hostname)"
    api_port="${api_url##*:}"
  fi
fi
# No API, so nothing to connect to: stop and forget a connection an earlier
# run (with the API on) saved for this project, whether or not the runtime
# comes up below. Other projects' stay. A tunnel that won't stop keeps its
# connection, so fireside-gcp can still stop it.
if [ "$api" = 0 ]; then
  old_conn="${FIRESIDE_HOME:-$HOME/.fireside}/gcp/connections/$project"
  if [ -d "$old_conn" ]; then
    if stop_out="$(FIRESIDE_HOME="${FIRESIDE_HOME:-$HOME/.fireside}" bash ./fireside-gcp stop "$project" 2>&1)"; then
      rm -rf "$old_conn"
      echo "The API is off: removed this machine's connection to it ($old_conn)."
    else
      echo "The API is off, but stopping this machine's tunnel to it failed, so its connection stays ($old_conn):"
      printf '  %s\n' "$stop_out"
    fi
  fi
fi
instance="$(output boot_log_command | sed -n 's/.*get-serial-port-output \([^ ]*\) .*/\1/p')"
boot_log="gcloud compute instances get-serial-port-output $instance --project $project --zone $zone"
# Cloud Logging carries the runtime container's output (cloud_logging, on in
# this quickstart). Null logs_command: it is off.
instance_id="$(output logs_command | sed -n 's/.*instance_id="\([0-9]*\)".*/\1/p')"

# bind_identity: create the VM's Fireworks binding with the installer's own
# firectl sign-in, so nobody has to run binding_commands by hand. It only acts
# when firectl is signed in as an admin of the account (binding writes refuse
# API keys, so FIREWORKS_API_KEY is left out), the binding is one firectl can
# create (default audience, a service account named by this account) and you
# confirm. It runs only while the runtime hasn't started, so a rerun of a
# working install leaves firectl alone. Never fatal: when it doesn't bind,
# the not-started message prints the commands.
# bound: 1 when the binding exists for this VM, made now or before.
bound=0
fc() { env -u FIREWORKS_API_KEY firectl -a "$account" "$@"; }
bind_identity() {
  [ "$bind" = 1 ] && command -v firectl >/dev/null && command -v python3 >/dev/null || return 0
  local json fields audience sa subject email id out answer
  # An object: -json (-raw takes only strings, numbers and bools). A failed
  # read just skips this step; the not-started message still prints the
  # commands.
  json="$(terraform output -no-color -json wif_identity 2>/dev/null)" || return 0
  fields="$(python3 -c 'import json, sys
w = json.loads(sys.stdin.read())
print(w.get("audience") or "-", w.get("service_account") or "-", w.get("subject") or "-", w.get("email") or "-")' <<<"$json" 2>/dev/null)" || return 0
  read -r audience sa subject email <<<"$fields"
  id="${sa#"accounts/$account/users/"}"
  # A custom audience, or a host that doesn't name its binding by account:
  # a binding made here wouldn't be found. binding_commands says what to do.
  [ "$audience" = https://api.fireworks.ai ] && [ "$id" != "$sa" ] && [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 0
  [[ "$subject" =~ ^[0-9]+$ ]] && [ "$email" != - ] || return 0
  # Not signed in, or not as an admin: the not-started message says how.
  fc workload-identity-binding list >/dev/null 2>&1 || return 0
  if out="$(fc workload-identity-binding get "$id" 2>&1)"; then
    if grep -qE "Subject: *${subject}([^0-9]|\$)" <<<"$out"; then
      echo "Fireworks binding $id already binds this VM's identity."
      bound=1
    else
      echo
      echo "Fireworks account \"$account\" already has a binding $id, for another identity. Not changing it: delete it (firectl -a $account workload-identity-binding delete $id) or name another fireworks_service_account, then rerun."
    fi
    return 0
  elif ! grep -qiE 'not ?found' <<<"$out"; then
    echo
    echo "Couldn't check Fireworks binding $id, so not creating it:"
    printf '%s\n' "$out" | sed 's/^/  /'
    return 0
  fi
  echo
  echo "Bind this VM's identity ($email) to Fireworks account \"$account\" as service account $id (role user; keys last 5 minutes)."
  if [ "$yes" != 1 ]; then
    [ -t 0 ] || { echo "Not binding without a terminal to confirm: rerun with --yes, or run the commands below."; return 0; }
    read -r -p "Create it now? [y/N] " answer
    case "$answer" in y | Y | yes) ;; *) return 0 ;; esac
  fi
  # Create the service account only when it is missing: any other failure
  # (permissions, the network) is reported as it is.
  if ! out="$(fc user get "$id" 2>&1)"; then
    if ! grep -qiE 'not ?found' <<<"$out"; then
      echo "Couldn't check Fireworks service account $id, so not creating the binding:"
      printf '%s\n' "$out" | sed 's/^/  /'
      return 0
    fi
    if ! fc user create --service-account --user-id "$id" --role user >/dev/null 2>"$scratch/firectl.err"; then
      echo "Couldn't create service account $id:"
      sed 's/^/  /' "$scratch/firectl.err"
      return 0
    fi
  fi
  if ! fc workload-identity-binding create "$id" --preset google --subject "$subject" --claim "email=$email" --service-account "$id" >/dev/null 2>"$scratch/firectl.err"; then
    echo "Couldn't create binding $id:"
    sed 's/^/  /' "$scratch/firectl.err"
    return 0
  fi
  echo "Created Fireworks binding $id. The runtime starts within a minute or two."
  bound=1
}

# runtime_log: the runtime's latest start, exit and pairing lines, newest
# first. Fails when the log can't be read (logging off, no permission).
# The VM is in the customer's project and logs there; Fireworks' Chronosphere
# (AGENTS.md) doesn't receive or serve its logs, so Cloud Logging is the only
# place to read them.
runtime_log() {
  [ -n "$instance_id" ] || return 1
  gcloud logging read "resource.type=\"gce_instance\" AND resource.labels.instance_id=\"$instance_id\" AND (\"serving: Temporal on\" OR \"fireside-runtime:\" OR \"fireside://connect\")" \
    --project "$project" --freshness 30d --order desc --limit 50 --format='value(textPayload,jsonPayload.message)' 2>"$scratch/logging.err"
}
# runtime_state: running, exited (the runtime stopped since its last start),
# none (no start logged yet), or unreadable.
runtime_state() {
  local log latest
  log="$(runtime_log)" || { echo unreadable; return; }
  latest="$(printf '%s\n' "$log" | grep -m1 -E 'serving: Temporal on|fireside-runtime:' || true)"
  case "$latest" in
    *"serving: Temporal on"*) echo running ;;
    "") echo none ;;
    *) echo exited ;;
  esac
}
[ "$(runtime_state)" = running ] || bind_identity
pairing_pin() { runtime_log | grep -o 'fireside://connect[^[:space:]]*' | head -1 | sed -n 's/.*pin=sha256%3A\([0-9a-fA-F]\{64\}\).*/\1/p' | tr 'A-F' 'a-f'; }

# The API, through an IAP tunnel to a free local port. Ready = it completes a
# TLS handshake, which only the running runtime does.
lport=$((20000 + RANDOM % 20000))
tunnel_accepts() { (exec 3<>"/dev/tcp/127.0.0.1/$lport") 2>/dev/null; }
open_tunnel() {
  gcloud compute start-iap-tunnel "$instance" "$api_port" --local-host-port="localhost:$lport" \
    --zone "$zone" --project "$project" >"$scratch/tunnel.log" 2>&1 &
  tunnel_pid=$!
  # Up = the local port accepts a connection while gcloud still runs. Not
  # gcloud's "Listening on port" line: gcloud prints it only to a terminal,
  # and its output here goes to a file.
  local n=0
  while [ $n -lt 30 ]; do
    kill -0 "$tunnel_pid" 2>/dev/null || break
    if tunnel_accepts && kill -0 "$tunnel_pid" 2>/dev/null; then return 0; fi
    sleep 1
    n=$((n + 1))
  done
  kill "$tunnel_pid" 2>/dev/null || true
  tunnel_pid=""
  return 1
}
server_cert() {
  openssl s_client -connect "127.0.0.1:$lport" -servername "$api_hostname" </dev/null 2>/dev/null |
    openssl x509 -outform PEM 2>/dev/null
}

echo
echo "Waiting up to $wait_minutes min for the runtime on $instance to start..."
state="" api_state=""
deadline=$(($(date +%s) + wait_minutes * 60))
while :; do
  state="$(runtime_state)"
  if [ "$api" = 1 ]; then
    if [ -n "$tunnel_pid" ] && ! kill -0 "$tunnel_pid" 2>/dev/null; then tunnel_pid=""; fi
    if [ -z "$tunnel_pid" ] && ! open_tunnel; then
      # 4003: IAP reached the VM but nothing listens on the port (yet).
      # Anything else (permissions, a missing firewall rule for IAP) means
      # the API can't be checked from here.
      if grep -q "4003" "$scratch/tunnel.log"; then api_state=down; else api_state=unreachable; fi
    elif server_cert >"$scratch/cert.pem" && [ -s "$scratch/cert.pem" ]; then
      api_state=up
      break
    else
      api_state=down
    fi
  elif [ "$state" = running ]; then
    break
  fi
  [ "$(date +%s)" -lt "$deadline" ] || break
  sleep 20
done

ready=0
if [ "$api" = 1 ] && [ "$api_state" = up ]; then ready=1; fi
if [ "$api" = 0 ] && [ "$state" = running ]; then ready=1; fi
if [ "$ready" = 0 ]; then
  echo
  if [ "$state" = unreadable ]; then
    echo "Couldn't read the runtime's log from Cloud Logging, so this can't tell whether it started:"
    if [ -z "$instance_id" ]; then echo "  cloud_logging is off for this install."; else sed 's/^/  /' "$scratch/logging.err"; fi
  fi
  if [ "$api_state" = unreachable ]; then
    echo "Couldn't open an IAP tunnel to $instance:$api_port, so this can't tell whether the API is up:"
    sed 's/^/  /' "$scratch/tunnel.log"
    echo "  The tunnel needs roles/iap.tunnelResourceAccessor and $iap_range in api_source_ranges."
  fi
  case "$state" in
    running) echo "The runtime started (its log says so), but its API did not answer through the tunnel: check that api_source_ranges has $iap_range." ;;
    unreadable) [ "$api_state" != down ] || echo "The API did not answer through the tunnel within $wait_minutes min." ;;
    exited) echo "The runtime started and then stopped; its log says why: terraform output -raw logs_command" ;;
    none)
      commands="$(terraform output -raw binding_commands)"
      if [ "$bound" = 1 ]; then
        cat <<EOF
The runtime has not started yet, though its Fireworks binding exists. It may
need a few more minutes: rerun to wait again, or read the boot log.
EOF
      else
        cat <<EOF
The runtime has not started yet. Usually this means the VM's identity is not
bound to Fireworks account "$account" yet. An admin of that account binds it
with firectl (a user-role service account, then the binding):

$commands

The runtime starts by itself once the binding exists. Bindings created this
way grant 5-minute keys, which the default credential_refresh_minutes (1) fits.
EOF
        if [ "$bind" = 1 ] && ! grep -q '^#' <<<"$commands"; then
          echo "Or sign in as that admin (firectl signin --account-id $account) and rerun: this script then creates it."
        fi
      fi
      if [ "$(setting release_images terraform.tfvars | unquote || true)" = oidc ] && [ -z "${FIREWORKS_API_KEY:-}" ]; then
        cat <<EOF
Or Fireside isn't enabled for account "$account" yet, so the VM can't pull its
images. To check, export FIREWORKS_API_KEY=<an API key for account $account>
and rerun; if it isn't enabled, ask your Fireworks contact to enable it.
EOF
      fi
      ;;
  esac
  cat <<EOF

Rerun this script (nothing changes) to wait again:
  $retry
or read the boot log:
  $boot_log
EOF
  exit 0
fi

echo
echo "The runtime is up on $instance."
if [ "$api" = 0 ]; then
  echo "Submit a job by writing <artifact_root>/<job_id>/job.json; artifact_root: $(output artifact_root)"
  exit 0
fi

# Verify the certificate the API served against the pin the runtime logged
# (a channel you already trust: your project's Cloud Logging), then keep it
# as a CA file: it is self-signed and can vouch for nothing else.
ca="$PWD/fireside-ca.pem"
pin="$(pairing_pin || true)"
got="$(openssl x509 -in "$scratch/cert.pem" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
verified=0
if [ -n "$pin" ] && [ "$pin" = "$got" ]; then
  verified=1
elif [ -n "$pin" ]; then
  die "the API's certificate ($got) is not the one the runtime logged ($pin): something between here and the runtime answered. Don't send it credentials."
fi
# The pin proves which certificate this is, not that it names the API's host:
# the runtime keeps the certificate it made on its work disk when the name
# changes (a new one would break every pinned client), so after a rename
# curl and firectl would refuse it.
cert_names() {
  openssl x509 -in "$1" -noout -text | sed -n '/Subject Alternative Name/{n;p;}' | tr ',' '\n' | sed -n 's/^ *DNS://p'
}
names_host() {
  local n
  while read -r n; do
    [ "$n" != "$2" ] || return 0
    case "$n" in "*."*) [ "${n#\*.}" != "${2#*.}" ] || return 0 ;; esac
  done < <(cert_names "$1")
  return 1
}
if ! names_host "$scratch/cert.pem" "$api_hostname"; then
  names="$(cert_names "$scratch/cert.pem" | paste -sd ' ' -)"
  if [ -n "$(get api_tls_secret || true)" ]; then
    die "the certificate in api_tls_secret names ${names:-no host}, not $api_hostname: add a version to that secret with a certificate for $api_hostname, then rerun this script."
  fi
  die "the API's certificate names ${names:-no host}, not $api_hostname, so curl and firectl will refuse it. The runtime keeps its certificate when the API's name changes. To make one for $api_hostname, delete it on the VM and restart the runtime:
  gcloud compute ssh $instance --zone $zone --project $project --tunnel-through-iap --command 'sudo rm -rf /mnt/disks/$instance-work/temporal/api-tls && sudo systemctl restart $instance.service'
Then rerun this script (nothing changes) to verify and save the new certificate. Clients that pinned the old one must pair again."
fi
[ "$verified" = 0 ] || cp "$scratch/cert.pem" "$ca"
# Through the tunnel, clients use localhost: the runtime's own certificate
# names it (and 127.0.0.1, ::1), so nothing goes in /etc/hosts. A certificate
# from api_tls_secret may not: then the API's host name, pointed at 127.0.0.1.
host=localhost
names_host "$scratch/cert.pem" localhost || host="$api_hostname"
who="a member"
[ "$api_auth_role" != admin ] || who="an admin"

if [ "$verified" = 0 ]; then
  # No pin to check against (the runtime's log couldn't be read): nothing is
  # saved, and the certificate is checked by hand.
  echo
  echo "Use the API from this machine:"
  [ "$host" = localhost ] || cat <<EOF
  0. Once, add this line to /etc/hosts (its certificate names $host, not localhost):
       127.0.0.1 $host
EOF
  cat <<EOF
  1. In another terminal, keep a tunnel open:
       gcloud compute start-iap-tunnel $instance $api_port --local-host-port=localhost:8080 --zone $zone --project $project
  2. Verify the API's certificate before sending it a credential. Its pin is
     in the runtime's log (pin=sha256%3A<hex>, in the fireside://connect link):
       terraform output -raw logs_command   # run that, and find fireside://connect
     Then fetch the certificate through the tunnel, check that its SHA-256 is
     that pin, and save it:
       openssl s_client -connect 127.0.0.1:8080 -servername $host </dev/null | openssl x509 >fireside-ca.pem
       openssl x509 -in fireside-ca.pem -noout -fingerprint -sha256
EOF
  if [ "$api_auth" = fireworks ]; then
    cat <<EOF
     Only if they match, use fireside-ca.pem:
       curl --cacert fireside-ca.pem -H "Authorization: Bearer \$(firectl token)" https://$host:8080/v1/runtime
EOF
  else
    cat <<EOF
     api_auth is key: the API accepts only the runtime's own Fireworks key,
     which never leaves the VM, so nothing on this machine can call it. To
     sign in with firectl instead, rerun with --api-auth fireworks --replace.
EOF
  fi
  cat <<EOF
     Rerun this script once the runtime's log can be read: it then verifies the
     certificate and connects this machine for you (the fireside-gcp command).
EOF
  exit 0
fi

# The connection: what the fireside-gcp command needs to reach this runtime
# again, with the certificate verified above. Yours alone (0700).
fhome="${FIRESIDE_HOME:-$HOME/.fireside}"
conn="$fhome/gcp/connections/$project"
helper="$fhome/bin/fireside-gcp"
(umask 077 && mkdir -p "$conn" "$fhome/bin")
cat >"$conn/connection.tmp" <<EOF
project=$project
zone=$zone
instance=$instance
api_port=$api_port
host=$host
account=$account
auth=$api_auth
pin=$pin
EOF
mv "$conn/connection.tmp" "$conn/connection"
cp "$ca" "$conn/fireside-ca.pem.tmp" && mv "$conn/fireside-ca.pem.tmp" "$conn/fireside-ca.pem"
cp fireside-gcp "$helper.tmp" && chmod 755 "$helper.tmp" && mv "$helper.tmp" "$helper"
ca="$conn/fireside-ca.pem"
fs() { FIRESIDE_HOME="$fhome" "$helper" "$@"; }
# The export line for the bin folder: $HOME/... when it is under it.
bin_dir="$fhome/bin"
case "$bin_dir" in "$HOME"/*) bin_shown="\$HOME/${bin_dir#"$HOME"/}" ;; *) bin_shown="$bin_dir" ;; esac
path_hint=""
case ":$PATH:" in
  *":$bin_dir:"*) ;;
  *) path_hint="Add $bin_dir to your PATH for the fireside-gcp command:
  export PATH=\"$bin_shown:\$PATH\"" ;;
esac
if [ -n "${FIRESIDE_HOME:-}" ]; then
  path_hint="${path_hint:+$path_hint
}Keep FIRESIDE_HOME=$fhome set when you run it."
fi

echo
if [ "$api_auth" != fireworks ]; then
  cat <<EOF
api_auth is key: the API accepts only the runtime's own Fireworks key, which
never leaves the VM, so nothing on this machine can call it, and no tunnel was
started. To sign in with firectl instead, rerun with --api-auth fireworks --replace.
The connection is saved ($conn): fireside-gcp connect opens the tunnel.
EOF
  [ -z "$path_hint" ] || printf '%s\n' "$path_hint"
  exit 0
fi

connected=0
if [ "$connect" = 0 ]; then
  echo "Saved the connection without connecting (--no-connect)."
elif fs connect "$project" >/dev/null; then
  connected=1
else
  echo "Couldn't start the tunnel (above); the install itself is done."
fi
if [ "$connected" = 1 ]; then
  url="https://$host:$(cat "$conn/tunnel.port")"
  echo "Connected: $url"
else
  # No tunnel yet, so no port: connect picks 8080 or the next free one.
  url="https://$host:<port>"
  echo "Connect with: fireside-gcp connect   (it picks a free local port, 8080 or the next, and prints the URL)"
fi
[ "$host" = localhost ] || echo "Once, add \"127.0.0.1 $host\" to /etc/hosts: the certificate names $host, not localhost."
cat <<EOF
  Open the console:  fireside-gcp ui   (copies a fresh firectl token to paste into "Sign in with Fireworks")
  Call the API:      fireside-gcp curl /v1/runtime
  After a reboot:    fireside-gcp connect   (also: fireside-gcp status, fireside-gcp stop)
EOF
[ -z "$path_hint" ] || printf '%s\n' "$path_hint"
cat <<EOF
Sign in as $who of "$account" first: firectl signin --account-id $account
firectl: firectl --server $url --account-id $account list datasets
  (needs a firectl whose --server takes https://, and the certificate trusted:
  on Linux SSL_CERT_FILE=$ca; on macOS the keychain line below)
Optional: browsers warn about the runtime's self-made certificate, saved as
$ca after it matched the runtime's pin. To trust it on macOS:
  security add-trusted-cert -r trustRoot -k ~/Library/Keychains/login.keychain-db $ca
EOF
