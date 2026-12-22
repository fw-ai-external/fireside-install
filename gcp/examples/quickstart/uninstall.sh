#!/bin/bash
# Removes a Fireside install from your GCP project.
#
#   ./install.sh --uninstall --project <id> [--yes] [--delete-data] [--keep-binding]
#   (one-line installer: ... | bash -s -- gcp --uninstall --project <id>)
#
# It finds the install from its Terraform state (gs://<project>-fireside-tfstate/
# fireside/, or STATE_BUCKET and STATE_PREFIX as install.sh takes them), lists
# what it destroys and what it keeps, and asks before it changes anything.
#
# Destroyed: the runtime VM, the network with its Secure Web Proxy (and the
# Cloud Router the proxy creates, swg-autogen-router-*), its TLS inspection CA
# (deletion protection lifted), firewall rules, routes and DNS, the runtime's
# service account and its grants (your dataset buckets lose only its read
# access). Project APIs stay enabled.
#
# Kept, unless --delete-data: your data. The artifact bucket
# gs://<project>-fireside (every job's outputs, metrics and logs), the work
# disk fireside-work (Temporal's database: your jobs' history) and the state
# bucket. The script prints the commands that delete them. A new install in
# this project needs the bucket and disk gone first.
#
# --delete-data deletes them too (the bucket with every object version), now
# or on a later run: the first run records what it kept in
# fireside/uninstalled.json beside the state, and a later
# `--uninstall --delete-data` finds it there. It asks you to type the project
# ID; without a terminal it needs --yes too.
#
# --yes: don't ask (needed without a terminal).
# --keep-binding (or --no-bind): leave the Fireworks workload identity binding. By default it
# is deleted when firectl is signed in as an admin of the account and the
# binding binds this install's VM identity; otherwise the script prints the
# command. The Fireworks service account (fireside-runtime) stays: other
# installs of the account may use it.
#
# The install's own flags (--fireworks-account, --region, --api-*, ...) are
# accepted and ignored, so the install command plus --uninstall works.
# --plan is refused: there is no dry run (without --yes it asks first).
#
# Then it deletes the settings (terraform.tfvars) and the state saved in the
# state bucket, so a later install is a new one, and this machine's
# connection (~/.fireside/gcp/connections/<project>). If it stops partway,
# run it again: it goes on from what the state and the record still hold.
set -euo pipefail
cd "$(dirname "$0")"
qdir="$PWD"
die() { echo "uninstall: $*" >&2; exit 1; }

project="" yes=0 delete_data=0 keep_binding=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project)
      [ $# -ge 2 ] || die "--project needs a project ID"
      project="$2"
      shift 2
      ;;
    --project=*) project="${1#--project=}"; shift ;;
    --yes) yes=1; shift ;;
    --delete-data) delete_data=1; shift ;;
    --keep-binding | --no-bind) keep_binding=1; shift ;;
    --plan) die "--plan with --uninstall: there is no dry run; without --yes it lists what it would do and asks first" ;;
    # The install command plus --uninstall works: its settings don't matter here.
    --fireworks-account | --region | --zone | --machine-type | --dataset-bucket | --gcs-video-prefix | --submitter | \
      --fireworks-service-account | --api-port | --api-hostname | --api-source-range | --api-auth | --api-auth-role | \
      --release-images | --wait-minutes)
      [ $# -ge 2 ] || die "$1 needs a value"
      shift 2
      ;;
    --no-gcs-video | --no-api | --replace | --no-connect) shift ;;
    -h | --help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "--uninstall takes --project, --yes, --delete-data and --keep-binding (and ignores the install's own flags), not $1" ;;
  esac
done
[ -n "$project" ] || die "--project is required: the project the install is in"
[[ "$project" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "--project $project is not a GCP project ID"
# Nothing changes without a yes: refuse before doing anything when no one can
# give it.
[ "$yes" = 1 ] || [ -t 0 ] ||
  die "nothing changed: no terminal to confirm. Run it in a terminal, or review what it does (--help) and pass --yes."

STATE_BUCKET="${STATE_BUCKET:-$project-fireside-tfstate}"
STATE_PREFIX="${STATE_PREFIX:-fireside}"
state_url="gs://$STATE_BUCKET/$STATE_PREFIX"
record_url="$state_url/uninstalled.json"
own_state_bucket=0
[ "$STATE_BUCKET" != "$project-fireside-tfstate" ] || own_state_bucket=1
fhome="${FIRESIDE_HOME:-$HOME/.fireside}"
conn="$fhome/gcp/connections/$project"
retry="STATE_BUCKET=$(printf %q "$STATE_BUCKET") STATE_PREFIX=$(printf %q "$STATE_PREFIX") $(printf %q "$qdir/install.sh") --uninstall --project $project"
[ "$delete_data" = 0 ] || retry="$retry --delete-data"
[ "$keep_binding" = 0 ] || retry="$retry --keep-binding"
if [ -n "${FIRESIDE_TERRAFORM_DIR:-}" ]; then
  retry="PATH=$(printf %q "$FIRESIDE_TERRAFORM_DIR"):\$PATH $retry"
fi
# in_use WHY: stop, leaving the state to what may be a new install. The
# install this run started from is destroyed. A rerun reads whatever state is
# there then and uninstalls that, a new install's too, so this doesn't say
# "rerun": it says how to check, and to rerun only without --yes.
in_use() {
  die "$1: a new install in $project may have started. The install this run started from is destroyed; its state and settings are left to the new one.
  Check first: gcloud storage cat $state_url/default.tflock (who holds the lock, while it is held) and gcloud storage cat $state_url/default.tfstate (what the state holds now).
  A rerun uninstalls whatever is installed then, a new install included. Only if that is what you want, rerun without --yes and read what it lists before you answer: $retry"
}

command -v gcloud >/dev/null || die "needs gcloud: https://cloud.google.com/sdk/docs/install"
command -v python3 >/dev/null || die "needs python3"
[ -n "$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null)" ] ||
  die "not signed in: run gcloud auth login, then gcloud auth application-default login"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/fireside-uninstall.XXXXXX")"
fetched_tfvars=0
cleanup() {
  rm -rf "$scratch"
  # Settings fetched from the state for this run: the install is going, so
  # don't leave them here for a later install to start from.
  [ "$fetched_tfvars" = 0 ] || rm -f "$qdir/terraform.tfvars"
  rm -f "$qdir/backend_override.tf"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
said() { echo "  $*"; }
missing() { grep -qiE 'matched no objects|not found|404|does not exist|was not found' "$1"; }
# tfset NAME: a string setting in ./terraform.tfvars.
tfset() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([A-Za-z0-9._\/-]*\)\".*/\1/p" terraform.tfvars | tail -n 1; }
# gen_of OBJ: the live generation of $state_url/OBJ, empty when there is none.
gen_of() {
  local g
  if g="$(gcloud storage objects describe "$state_url/$1" --format='value(generation)' 2>"$scratch/err")"; then
    echo "$g"
  elif ! missing "$scratch/err"; then
    cat "$scratch/err" >&2
    die "couldn't read $state_url/$1 (above). Rerun: $retry"
  fi
}
# local_tfvars: settings beside this script, deleted with the install only
# on a run with live state whose saved settings they are (checked below).
tfvars_gen="" state_gen="" local_tfvars=0 had_local_tfvars=0
[ ! -f terraform.tfvars ] || local_tfvars=1 had_local_tfvars=1

# --- What is there --------------------------------------------------------

if ! gcloud storage buckets describe "gs://$STATE_BUCKET" --project "$project" >/dev/null 2>"$scratch/err"; then
  missing "$scratch/err" || {
    cat "$scratch/err" >&2
    die "couldn't read gs://$STATE_BUCKET, the install's state bucket (above), so this can't tell what is installed. Nothing changed."
  }
  state_bucket_there=0
else
  state_bucket_there=1
fi

has_state=0 has_record=0
if [ "$state_bucket_there" = 1 ]; then
  if gcloud storage ls "$state_url/default.tfstate" >/dev/null 2>"$scratch/err"; then
    has_state=1
  elif ! missing "$scratch/err"; then
    cat "$scratch/err" >&2
    die "couldn't read $state_url/ (above). Nothing changed."
  fi
  if gcloud storage cp "$record_url" "$scratch/record.json" >/dev/null 2>"$scratch/err"; then
    has_record=1
  elif ! missing "$scratch/err"; then
    cat "$scratch/err" >&2
    die "couldn't read $record_url (above). Nothing changed."
  fi
fi

# info NAME: what this run knows about the install, from NAME=VALUE lines:
# the record's and the settings' in $scratch/info, the state's (read last,
# so they win) in $scratch/info.state.
: >"$scratch/info"
: >"$scratch/info.state"
info() { cat "$scratch/info" "$scratch/info.state" | sed -n "s/^$1=//p" | tail -n 1; }
setinfo() { echo "$1=$2" >>"$scratch/info"; }
if [ "$has_record" = 1 ]; then
  python3 - "$scratch/record.json" "$project" "$has_state" >>"$scratch/info" 2>"$scratch/err" <<'PY' || {
import json, re, sys
r = json.load(open(sys.argv[1]))
# A record names the project it was written for: STATE_BUCKET/STATE_PREFIX
# pointing at another install's record must not reach that install's data.
# With live state the state says what is installed: a record of another
# project there is an earlier install's, left when this backend was reused,
# and this run ignores it (and replaces it).
if r.get("project") != sys.argv[2]:
    if sys.argv[3] == "1":
        print("stale_record=" + re.sub(r"[^A-Za-z0-9._-]", "", str(r.get("project") or "no project")))
        sys.exit(0)
    sys.exit(f"it records an uninstall of {r.get('project') or 'no project'}, not {sys.argv[2]}")
k = r.get("kept", {})
b = r.get("fireworks_binding") or {}
vals = {
    "bucket": k.get("artifact_bucket") or "",
    "disk": (k.get("work_disk") or {}).get("name", ""),
    "disk_zone": (k.get("work_disk") or {}).get("zone", ""),
    "fw_account": b.get("account", ""),
    "fw_sa": b.get("id", ""),
    "subject": b.get("subject", ""),
    "binding_deleted": "1" if b.get("deleted") else "",
}
for name, v in vals.items():
    assert re.fullmatch(r"[A-Za-z0-9._-]*", v), name
    print(f"{name}={v}")
# Which binding binding_deleted is about.
print(f"rec_binding={vals['fw_account']}/{vals['fw_sa']}/{vals['subject']}")
PY
    cat "$scratch/err" >&2
    die "$record_url isn't a record of this install (above). Nothing changed."
  }
  # Whether to ignore it waits for the state (below): only a state that
  # holds $project's resources shows the backend now belongs to it.
fi

if [ "$has_state" = 0 ] && [ "$has_record" = 0 ]; then
  echo "No Fireside install in $project: no state in $state_url/."
  if [ -d "$conn" ]; then
    FIRESIDE_HOME="$fhome" bash "$qdir/fireside-gcp" stop "$project" >/dev/null 2>&1 && rm -rf "$conn" &&
      echo "Removed this machine's connection ($conn)."
  fi
  exit 0
fi

# --- Terraform: the state and the destroy ----------------------------------

count=0
if [ "$has_state" = 1 ]; then
  command -v terraform >/dev/null || die "needs Terraform 1.9 or later (https://developer.hashicorp.com/terraform/install), or run it through the one-line installer, which fetches it"
  grep -q '"terraform_version"' <<<"$(terraform version -json 2>/dev/null)" ||
    die "needs Terraform: the terraform here isn't Terraform (Cloud Shell's only prints how to install it)"
  gcloud auth application-default print-access-token >/dev/null 2>&1 ||
    die "Terraform has no credentials: run gcloud auth application-default login"
  # The saved settings' generation: the cleanup deletes only that one, never
  # settings a new install saved meanwhile.
  tfvars_gen="$(gen_of terraform.tfvars)"
  # The settings beside this script go with the install only when they are
  # the ones saved with this state (this backend's), unchanged.
  if [ "$local_tfvars" = 1 ] && [ -n "$tfvars_gen" ]; then
    gcloud storage cp "$state_url/terraform.tfvars#$tfvars_gen" "$scratch/saved.tfvars" >/dev/null 2>"$scratch/err" || {
      cat "$scratch/err" >&2
      die "couldn't read $state_url/terraform.tfvars (above). Nothing changed."
    }
    cmp -s terraform.tfvars "$scratch/saved.tfvars" || local_tfvars=0
  else
    local_tfvars=0
  fi
  # The settings the install applied: terraform.tfvars here, or the copy
  # saved with the state. Terraform needs them to plan.
  if [ ! -f terraform.tfvars ]; then
    if gcloud storage cp "$state_url/terraform.tfvars" terraform.tfvars >/dev/null 2>"$scratch/err"; then
      fetched_tfvars=1
    else
      missing "$scratch/err" || { cat "$scratch/err" >&2; die "couldn't read $state_url/terraform.tfvars (above). Nothing changed."; }
    fi
  fi
  # As apply.sh: Terraform merges *_override.tf into main.tf.
  cat >backend_override.tf <<'EOF'
terraform {
  backend "gcs" {}
}
EOF
  echo "Reading the install's state in $state_url/ ..."
  terraform init -input=false -reconfigure -backend-config="bucket=$STATE_BUCKET" \
    -backend-config="prefix=$STATE_PREFIX" >"$scratch/init.log" 2>&1 || {
    cat "$scratch/init.log" >&2
    die "terraform init failed (above). Nothing changed."
  }
fi

# read_state WHY: the state's resources and what this script needs from
# them, in $scratch/info.state; the managed addresses in $scratch/addresses.
read_state() {
  terraform state pull >"$scratch/state.json" 2>"$scratch/err" || {
    cat "$scratch/err" >&2
    die "couldn't read the state (above). $1"
  }
  python3 - "$scratch/state.json" "$project" "$scratch/addresses" >"$scratch/info.state" <<'PY'
import json, re, sys

raw = open(sys.argv[1]).read().strip()
project = sys.argv[2]
state = json.loads(raw) if raw else {}
safe = re.compile(r"[A-Za-z0-9_.:@/\[\]\"=-]*")
out, managed, foreign, dns, addresses = {}, [], [], [], set()
owned = 0  # resources whose project is --project

def addr(r, inst):
    a = (r["module"] + "." if r.get("module") else "") + f"{r['type']}.{r['name']}"
    if "index_key" in inst:
        k = inst["index_key"]
        a += f"[{k}]" if isinstance(k, int) else f'["{k}"]'
    return a

for r in state.get("resources", []):
    if r["mode"] != "managed":
        continue
    for inst in r.get("instances", []):
        a, at = addr(r, inst), inst.get("attributes") or {}
        managed.append(a)
        # A grant names the project of what it is on; everything else must be in
        # --project, but for the API's firewall rule on a Shared VPC (in the host
        # project, named for this one: runtime_vm/api.tf) and its DNS record (in
        # the zone's project, pointing at an address in this one).
        p = at.get("project")
        if p == project:
            owned += 1
        if r["type"] == "google_compute_address" and p == project:
            addresses.add(at.get("address"))
        if re.search(r"_iam_(member|binding|policy)$", r["type"]) or p in (None, "", project):
            pass
        elif (r["type"], r["name"]) == ("google_compute_firewall", "api") and str(at.get("name", "")).endswith(f"-api-{project}"):
            pass
        elif (r["type"], r["name"]) == ("google_dns_record_set", "api"):
            dns.append((f"{a}:{p}", at.get("rrdatas") or []))
        else:
            foreign.append(f"{a}:{p}")
        # Destroying an API's resource must leave the API on.
        if r["type"] == "google_project_service" and at.get("disable_on_destroy") is not False:
            sys.exit(f"{a} would turn off {at.get('service')} on destroy: this script never turns off project APIs")
        key = (r["type"], r["name"])
        if key == ("google_compute_instance", "runtime"):
            out["vm"], out["vm_zone"] = at.get("name"), (at.get("zone") or "").rsplit("/", 1)[-1]
        elif key == ("google_compute_disk", "work"):
            out["disk"], out["disk_zone"], out["disk_addr"] = at.get("name"), (at.get("zone") or "").rsplit("/", 1)[-1], a
        elif key == ("google_storage_bucket", "artifacts"):
            out["bucket"], out["bucket_addr"] = at.get("name"), a
        elif key == ("google_compute_network", "this"):
            out["network"] = at.get("name")
        elif key == ("google_network_services_gateway", "egress"):
            out["gateway"] = at.get("name")
        elif key == ("google_privateca_certificate_authority", "tls_inspection_v2"):
            out["ca"], out["ca_addr"] = at.get("certificate_authority_id"), a
            lifted = at.get("deletion_protection") is False and at.get("skip_grace_period") is True
            out["lift_ca"] = "" if lifted else "1"
        elif key == ("google_service_account", "runtime"):
            out["sa"], out["sa_id"] = at.get("email"), at.get("unique_id")

foreign += [a for a, rrdatas in dns if not rrdatas or not set(rrdatas) <= addresses]
outputs = state.get("outputs", {})
m = re.search(r"firectl -a '?([A-Za-z0-9._-]+)'? workload-identity-binding create '?([A-Za-z0-9._-]+)'?",
              str(outputs.get("binding_commands", {}).get("value", "")))
if m:
    out["fw_account"], out["fw_sa"] = m.group(1), m.group(2)
wif = outputs.get("wif_identity", {}).get("value") or {}
out["subject"] = str(wif.get("subject") or out.get("sa_id") or "") or None
out["count"] = str(len(managed))
out["owned"] = str(owned)
out["foreign"] = ",".join(foreign)
open(sys.argv[3], "w").write("".join(a + "\n" for a in managed))
for k, v in out.items():
    if v is None:
        continue
    v = str(v)
    if not safe.fullmatch(v):
        sys.exit(f"unexpected value in the state for {k}: {v!r}")
    print(f"{k}={v}")
PY
}

if [ "$has_state" = 1 ]; then
  read_state "Nothing changed."
  count="$(info count)"
  [ -z "$(info foreign)" ] ||
    die "the state in $state_url/ holds resources outside $project ($(info foreign)): it isn't this project's install. Nothing changed."
  # Another project's record: ignored (and replaced) only when the state
  # holds $project's resources. An empty state proves nothing: it may be
  # what that project's own interrupted uninstall left.
  if [ -n "$(info stale_record)" ]; then
    [ "$(info owned)" != 0 ] ||
      die "$record_url records an uninstall of $(info stale_record), not $project, and the state beside it holds no resources in $project. Check STATE_BUCKET and STATE_PREFIX. Nothing changed."
    echo "Ignoring $record_url: it records an uninstall of $(info stale_record), and the state here is $project's."
    has_record=0
  fi
  if [ "$count" != 0 ] && [ ! -f terraform.tfvars ]; then
    die "there is no terraform.tfvars here or saved with the state, and Terraform needs the install's settings to plan the destroy. Put them beside this script and rerun. Nothing changed."
  fi
fi

# The Fireworks binding: from the state's outputs or the record, else the
# settings.
if [ -z "$(info fw_account)" ] && [ -f terraform.tfvars ]; then
  a="$(tfset fireworks_account_id)" s="$(tfset fireworks_service_account)"
  s="${s##*/}"
  [ -z "$a" ] || { setinfo fw_account "$a"; setinfo fw_sa "${s:-fireside-runtime}"; }
fi
fw_account="$(info fw_account)" fw_sa="$(info fw_sa)" subject="$(info subject)"
# The record's "binding deleted" is about the binding it names; a reinstall
# under the same state since binds another VM, whose binding still goes.
[ -z "$(info binding_deleted)" ] || [ "$(info rec_binding)" = "$fw_account/$fw_sa/$subject" ] ||
  setinfo binding_deleted ""
bucket="$(info bucket)" disk="$(info disk)" disk_zone="$(info disk_zone)"

# --- Ask -------------------------------------------------------------------

echo
if [ "$count" != 0 ]; then
  echo "Uninstalling Fireside from $project destroys:"
  [ -z "$(info vm)" ] || echo "  - the runtime VM $(info vm) ($(info vm_zone))"
  [ -z "$(info network)" ] || echo "  - the network $(info network), its Secure Web Proxy, TLS inspection CA $(info ca), firewall rules, routes and DNS"
  [ -z "$(info sa)" ] || echo "  - the runtime's service account $(info sa) and its grants"
  grep -vxF -e "$(info disk_addr)" -e "$(info bucket_addr)" "$scratch/addresses" >"$scratch/listed" || true
  if [ -s "$scratch/listed" ]; then
    # What Terraform would destroy: a destroy plan of a local copy of the state
    # without the kept data, as the destroy below will see it. (-target can't
    # leave the data out: the disk depends on resources that are destroyed, so
    # a targeted destroy takes it too and its prevent_destroy stops the plan.)
    # Its own data dir and a local backend, so the install's state and
    # .terraform aren't touched; no refresh, so no calls for what it destroys.
    preview="$scratch/preview"
    mkdir -p "$preview"
    python3 - "$scratch/state.json" "$(info disk_addr)" "$(info bucket_addr)" >"$preview/terraform.tfstate" <<'PY'
import json, sys
state, drop = json.load(open(sys.argv[1])), set(a for a in sys.argv[2:] if a)
def addr(r):
    return (r["module"] + "." if r.get("module") else "") + f"{r['type']}.{r['name']}"
state["resources"] = [r for r in state.get("resources", []) if r["mode"] != "managed" or addr(r) not in drop]
print(json.dumps(state))
PY
    printf 'terraform {\n  backend "local" {\n    path = "%s"\n  }\n}\n' "$preview/terraform.tfstate" >backend_override.tf
    pv() { TF_DATA_DIR="$preview/data" terraform "$@"; }
    ok=1
    pv init -input=false -reconfigure -plugin-dir="${TF_DATA_DIR:-.terraform}/providers" >"$scratch/summary.log" 2>&1 &&
      pv plan -destroy -refresh=false -no-color -input=false -var uninstall=true -var "project_id=$project" \
        -out="$scratch/summary.plan" >>"$scratch/summary.log" 2>&1 &&
      pv show -no-color -json "$scratch/summary.plan" >"$scratch/summary.json" 2>>"$scratch/summary.log" || ok=0
    printf 'terraform {\n  backend "gcs" {}\n}\n' >backend_override.tf
    if [ "$ok" = 0 ]; then
      grep -A 40 -m 1 '^Error' "$scratch/summary.log" >&2 || tail -n 40 "$scratch/summary.log" >&2
      die "terraform plan -destroy failed (above). Nothing changed."
    fi
    python3 - "$scratch/summary.json" <<'PY'
import json, sys
changes = json.load(open(sys.argv[1])).get("resource_changes", [])
gone = [rc["address"] for rc in changes if rc["change"]["actions"] == ["delete"]]
other = [f"{'/'.join(rc['change']['actions'])} {rc['address']}" for rc in changes
         if rc["change"]["actions"] not in (["delete"], ["no-op"], ["read"])]
print(f"  terraform plan -destroy: {len(gone)} to destroy:")
for a in gone + other:
    note = "   (out of the state only: the API stays on)" if ".google_project_service." in a else ""
    print(f"     {a}{note}")
PY
  fi
else
  echo "Fireside is already uninstalled from $project (record: $record_url)."
fi
if [ "$keep_binding" = 1 ] || [ -n "$(info binding_deleted)" ] || [ -z "$fw_account" ]; then :; else
  echo "  - the Fireworks binding $fw_sa in account $fw_account, if it binds this install's VM and firectl is signed in as an account admin"
fi
data=()
[ -z "$bucket" ] || data+=("the artifact bucket gs://$bucket: every job's outputs, metrics and logs")
[ -z "$disk" ] || data+=("the work disk $disk ($disk_zone): Temporal's database, your jobs' history")
if [ "$delete_data" = 1 ]; then
  if [ "$count" != 0 ]; then echo "and, with --delete-data, deletes your data:"; else echo "With --delete-data it deletes your data:"; fi
  for d in ${data[@]+"${data[@]}"}; do echo "  - $d"; done
  [ "$own_state_bucket" = 0 ] || echo "  - the state bucket gs://$STATE_BUCKET, once nothing else is in it"
  echo "None of this can be undone."
  if [ "$yes" != 1 ]; then
    read -r -p "Type the project ID ($project) to delete all of this: " answer
    [ "$answer" = "$project" ] || die "nothing changed: you typed '$answer', not $project"
  fi
else
  if [ ${#data[@]} -gt 0 ]; then
    echo "It keeps your data (--delete-data deletes it):"
    for d in "${data[@]}"; do echo "  - $d"; done
    echo "  - the state bucket gs://$STATE_BUCKET, with a record of what was kept"
  fi
  [ -z "$fw_account" ] ||
    echo "It keeps the Fireworks service account $fw_sa in account $fw_account: other installs may use it."
  if [ "$count" != 0 ] && [ "$yes" != 1 ]; then
    read -r -p "Destroy it? Only 'yes' goes on: " answer
    [ "$answer" = yes ] || die "nothing changed"
  fi
fi

# write_record COMPLETE: what was kept, beside the state, so a later run
# (--delete-data) finds it once the state is gone.
write_record() {
  python3 - "$1" "$project" "$bucket" "$disk" "$disk_zone" "$STATE_BUCKET" "$fw_account" "$fw_sa" "$subject" "${binding_deleted:-$(info binding_deleted)}" >"$scratch/record.out" <<'PY'
import json, sys, time
complete, project, bucket, disk, zone, state_bucket, account, sa, subject, deleted = sys.argv[1:]
print(json.dumps({
    "project": project,
    "uninstalled_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "complete": complete == "1",
    "kept": {
        "artifact_bucket": bucket or None,
        "work_disk": {"name": disk, "zone": zone} if disk else None,
        "state_bucket": state_bucket,
    },
    "fireworks_binding": {"account": account, "id": sa, "subject": subject, "deleted": deleted == "1"} if account else None,
}, indent=2))
PY
  gcloud storage cp "$scratch/record.out" "$record_url" >/dev/null 2>"$scratch/err" || {
    cat "$scratch/err" >&2
    die "couldn't write $record_url (above). Rerun: $retry"
  }
}

# empty_state FILE: whether a state file holds no resources.
empty_state() {
  python3 -c 'import json, sys
raw = open(sys.argv[1]).read().strip()
s = json.loads(raw) if raw else {}
sys.exit(any(r["mode"] == "managed" and r.get("instances") for r in s.get("resources", [])))' "$1"
}

# delete_autogen_routers NETWORK: the Cloud Router Secure Web Proxy creates
# in the install's network (swg-autogen-router-*). The gateway deletes it
# itself (delete_swg_autogen_router_on_destroy), but one created before that
# setting leaves it, and it blocks deleting the network. Only routers on the
# install's network.
delete_autogen_routers() {
  local net="$1" name region network n=0
  [ -n "$net" ] || return 1
  gcloud compute routers list --project "$project" --filter='name ~ ^swg-autogen-router-' \
    --format='value(name,region.basename(),network.basename())' >"$scratch/routers" 2>"$scratch/err" || {
    cat "$scratch/err" >&2
    return 1
  }
  while read -r name region network; do
    [ "$network" = "$net" ] && [[ "$name" == swg-autogen-router-* ]] || continue
    gcloud compute routers delete "$name" --region "$region" --project "$project" --quiet >/dev/null 2>"$scratch/err" || {
      cat "$scratch/err" >&2
      return 1
    }
    said "deleted the Secure Web Proxy's Cloud Router $name ($region)"
    n=$((n + 1))
  done <"$scratch/routers"
  [ "$n" -gt 0 ]
}

if [ "$count" != 0 ]; then
  echo
  # Terraform's provider project is --project, whatever terraform.tfvars says.
  tfargs=(-input=false -var uninstall=true -var "project_id=$project")
  allowed="$scratch/allowed"
  grep -vxF -e "$(info disk_addr)" -e "$(info bucket_addr)" "$scratch/addresses" >"$allowed" || true

  # 1. The data leaves the state first, recorded beside it: the destroy then
  # can't reach it, and a rerun finds it in the record.
  write_record 0
  for a in "$(info disk_addr)" "$(info bucket_addr)"; do
    [ -n "$a" ] || continue
    terraform state rm -no-color "$a" >"$scratch/rm.log" 2>&1 || {
      cat "$scratch/rm.log" >&2
      die "couldn't take $a out of the state (above). Rerun: $retry"
    }
    said "kept $a out of the destroy"
  done

  # 2. The CA's deletion protection is a state-only setting: an apply of just
  # the CA with uninstall = true writes it. Its plan must change nothing else.
  if [ -n "$(info lift_ca)" ]; then
    terraform plan -no-color "${tfargs[@]}" -target="$(info ca_addr)" -out="$scratch/lift.plan" >"$scratch/lift.log" 2>&1 || {
      cat "$scratch/lift.log" >&2
      die "the plan that lifts the CA's deletion protection failed (above). Rerun: $retry"
    }
    terraform show -no-color -json "$scratch/lift.plan" >"$scratch/lift.json"
    bad="$(python3 - "$scratch/lift.json" "$(info ca_addr)" <<'PY'
import json, sys
for rc in json.load(open(sys.argv[1])).get("resource_changes", []):
    a = rc["change"]["actions"]
    if a in (["no-op"], ["read"]) or (a == ["update"] and rc["address"] == sys.argv[2]):
        continue
    print(f"{'/'.join(a)} {rc['address']}")
PY
)"
    [ -z "$bad" ] || die "the plan that lifts the CA's deletion protection would also change: $bad. Not applied; nothing destroyed."
    terraform apply -no-color -input=false "$scratch/lift.plan" >"$scratch/lift.log" 2>&1 || {
      cat "$scratch/lift.log" >&2
      die "lifting the CA's deletion protection failed (above). Rerun: $retry"
    }
    said "lifted the TLS inspection CA's deletion protection"
  fi

  # 3. Destroy exactly what was listed: the plan is checked against it.
  destroy() {
    terraform plan -destroy -no-color "${tfargs[@]}" -out="$scratch/destroy.plan" >"$scratch/destroy.log" 2>&1 || return 1
    terraform show -no-color -json "$scratch/destroy.plan" >"$scratch/destroy.json"
    local bad
    bad="$(python3 - "$scratch/destroy.json" "$allowed" <<'PY'
import json, sys
allowed = set(open(sys.argv[2]).read().split())
for rc in json.load(open(sys.argv[1])).get("resource_changes", []):
    a = rc["change"]["actions"]
    if a in (["no-op"], ["read"], ["forget"]) or (a == ["delete"] and rc["address"] in allowed):
        continue
    print(f"{'/'.join(a)} {rc['address']}")
PY
)"
    [ -z "$bad" ] || die "the destroy plan holds what wasn't listed: $bad. Not applied. Rerun: $retry"
    terraform apply -no-color -input=false "$scratch/destroy.plan" >>"$scratch/destroy.log" 2>&1
  }
  echo "Destroying (this takes a few minutes) ..."
  net="$(info network)"
  # A rerun whose gateway is already gone clears its router first.
  [ -z "$net" ] || [ -n "$(info gateway)" ] || delete_autogen_routers "$net" || true
  if ! destroy; then
    read_state "Rerun to finish: $retry"
    if [ -n "$net" ] && [ -z "$(info gateway)" ] && delete_autogen_routers "$net"; then
      echo "Destroying the rest ..."
      destroy || { cat "$scratch/destroy.log" >&2; die "terraform destroy failed (above). What it destroyed is gone; rerun to finish: $retry"; }
    else
      cat "$scratch/destroy.log" >&2
      die "terraform destroy failed (above). What it destroyed is gone; rerun to finish: $retry"
    fi
  fi
  terraform state pull >"$scratch/state.json"
  empty_state "$scratch/state.json" || die "terraform destroy left resources in the state. Rerun to finish: $retry"
  said "destroyed $(wc -l <"$allowed" | tr -d ' ') resources"
fi

# The state's generation now, checked empty: the cleanup deletes that one
# only. A new install (possible once the data is gone) writes another, which
# stays.
if [ "$has_state" = 1 ]; then
  state_gen="$(gen_of default.tfstate)"
  if [ -n "$state_gen" ]; then
    gcloud storage cp "$state_url/default.tfstate#$state_gen" "$scratch/pinned.json" >/dev/null 2>"$scratch/err" || {
      cat "$scratch/err" >&2
      die "couldn't read $state_url/default.tfstate (above). Rerun to finish: $retry"
    }
    empty_state "$scratch/pinned.json" || in_use "the state in $state_url/ holds resources again"
  fi
fi

# --- Fireworks binding -----------------------------------------------------

binding_deleted="$(info binding_deleted)"
fc() { env -u FIREWORKS_API_KEY firectl -a "$fw_account" "$@"; }
if [ -n "$fw_account" ] && [ -z "$binding_deleted" ] && [ "$keep_binding" = 0 ] && command -v firectl >/dev/null &&
  fc workload-identity-binding list >/dev/null 2>&1; then
  if out="$(fc workload-identity-binding get "$fw_sa" 2>&1)"; then
    if [ -n "$subject" ] && grep -qE "Subject: *${subject}([^0-9]|\$)" <<<"$out"; then
      if fc workload-identity-binding delete "$fw_sa" >/dev/null 2>"$scratch/err"; then
        binding_deleted=1
        said "deleted the Fireworks binding $fw_sa in account $fw_account"
      else
        echo "Couldn't delete the Fireworks binding $fw_sa:"
        sed 's/^/  /' "$scratch/err"
      fi
    else
      echo "The Fireworks binding $fw_sa in account $fw_account binds another identity, not this install's VM: left as it is."
      binding_deleted=other
    fi
  elif grep -qiE 'not ?found' <<<"$out"; then
    binding_deleted=1
  else
    echo "Couldn't check the Fireworks binding $fw_sa in account $fw_account, so it is left as it is:"
    printf '%s\n' "$out" | sed 's/^/  /'
  fi
fi

# --- Data, state and this machine ------------------------------------------

# remove_state [--all-versions]: deletes the settings and the state, the
# generations this run read and no others, so a new install that started
# meanwhile keeps its own; a held lock (default.tflock, Terraform's own, never
# deleted here) or a changed state stops it. --all-versions (--delete-data)
# also deletes the record and the older versions of these objects, listed
# before the checks: nothing a new install writes afterwards. Only versions of
# exactly these objects: a listing of OBJ also lists objects under OBJ/ (a
# folder of the same name, another backend's state), which stay.
remove_state() {
  local obj g u
  : >"$scratch/versions"
  if [ "${1:-}" = --all-versions ]; then
    for obj in default.tfstate terraform.tfvars default.tflock uninstalled.json; do
      gcloud storage ls --all-versions "$state_url/$obj" >>"$scratch/versions" 2>"$scratch/err" || missing "$scratch/err" || {
        cat "$scratch/err" >&2
        die "couldn't list $state_url/$obj (above). Rerun to finish: $retry"
      }
    done
  fi
  if gcloud storage ls "$state_url/default.tflock" >/dev/null 2>"$scratch/err"; then
    in_use "$state_url/default.tflock is held: an install or uninstall is running on this state"
  elif ! missing "$scratch/err"; then
    cat "$scratch/err" >&2
    die "couldn't read $state_url/default.tflock (above). Rerun to finish: $retry"
  fi
  g="$(gen_of default.tfstate)"
  [ "$g" = "$state_gen" ] || in_use "$state_url/default.tfstate changed during the uninstall"
  for obj in default.tfstate:"$state_gen" terraform.tfvars:"$tfvars_gen"; do
    g="${obj#*:}" obj="${obj%%:*}"
    [ -n "$g" ] || continue
    if gcloud storage rm --if-generation-match="$g" "$state_url/$obj" >/dev/null 2>"$scratch/err"; then
      said "deleted $state_url/$obj"
    elif grep -qiE '412|pre-?condition' "$scratch/err"; then
      echo "Left $state_url/$obj: a new install saved it during the uninstall."
    elif ! missing "$scratch/err"; then
      cat "$scratch/err" >&2
      die "couldn't delete $state_url/$obj (above). Rerun to finish: $retry"
    fi
  done
  [ "${1:-}" = --all-versions ] || return 0
  # The live versions now are a new install's: keep them. Read before the
  # record goes, so a failed read leaves the record for a rerun.
  local live=" "
  for obj in default.tfstate terraform.tfvars default.tflock; do
    g="$(gen_of "$obj")"
    [ -z "$g" ] || live+="$obj#$g "
  done
  if gcloud storage rm "$record_url" >/dev/null 2>"$scratch/err"; then
    said "deleted $record_url"
  elif ! missing "$scratch/err"; then
    cat "$scratch/err" >&2
    die "couldn't delete $record_url (above). Rerun to finish: $retry"
  fi
  while read -r u; do
    case "${u%#*}" in
      "$state_url/default.tfstate" | "$state_url/terraform.tfvars" | "$state_url/default.tflock" | "$state_url/uninstalled.json") ;;
      *) continue ;;
    esac
    [[ "${u##*#}" =~ ^[0-9]+$ ]] && [[ "$live" != *" ${u##*/} "* ]] || continue
    gcloud storage rm "$u" >/dev/null 2>"$scratch/err" || missing "$scratch/err" || {
      cat "$scratch/err" >&2
      die "couldn't delete $u (above). Rerun to finish: $retry"
    }
  done <"$scratch/versions"
}

if [ "$delete_data" = 1 ]; then
  if [ -n "$bucket" ]; then
    # Every object version, then the bucket.
    if gcloud storage rm --recursive --all-versions "gs://$bucket" >/dev/null 2>"$scratch/err"; then
      said "deleted the artifact bucket gs://$bucket"
    elif missing "$scratch/err"; then
      said "the artifact bucket gs://$bucket is already gone"
    else
      cat "$scratch/err" >&2
      write_record 1
      die "couldn't delete gs://$bucket (above). Rerun to finish: $retry"
    fi
    bucket=""
  fi
  if [ -n "$disk" ]; then
    if gcloud compute disks delete "$disk" --zone "$disk_zone" --project "$project" --quiet >/dev/null 2>"$scratch/err"; then
      said "deleted the work disk $disk ($disk_zone)"
    elif missing "$scratch/err"; then
      said "the work disk $disk is already gone"
    else
      cat "$scratch/err" >&2
      write_record 1
      die "couldn't delete the work disk $disk (above). Rerun to finish: $retry"
    fi
    disk=""
  fi
  remove_state --all-versions
  # The installer's own state bucket, only once nothing is left in it, no
  # older version either: a plain delete, which refuses a bucket that isn't
  # empty.
  if [ "$own_state_bucket" = 1 ]; then
    if gcloud storage buckets delete "gs://$STATE_BUCKET" --quiet >/dev/null 2>"$scratch/err"; then
      said "deleted the state bucket gs://$STATE_BUCKET"
    elif grep -qiE '409|not empty' "$scratch/err"; then
      echo "Kept the state bucket gs://$STATE_BUCKET: it holds other objects (or their older versions), such as:"
      gcloud storage ls --all-versions "gs://$STATE_BUCKET/**" 2>/dev/null | head -n 5 | sed 's/^/  /' || true
    elif ! missing "$scratch/err"; then
      cat "$scratch/err" >&2
      die "couldn't delete the state bucket gs://$STATE_BUCKET (above). Rerun to finish: $retry"
    fi
  fi
else
  write_record 1
  remove_state
fi

# The settings beside this script, when they are the ones saved with the
# state just destroyed and still unchanged: a later install here starts from
# scratch. Others (another install's, edited since, or a run with only the
# record) stay.
if [ "$local_tfvars" = 1 ] && [ -f terraform.tfvars ] && cmp -s terraform.tfvars "$scratch/saved.tfvars"; then
  rm -f terraform.tfvars
  said "deleted the settings here ($qdir/terraform.tfvars)"
elif [ "$had_local_tfvars" = 1 ] && [ -f terraform.tfvars ]; then
  echo "Kept the settings here ($qdir/terraform.tfvars): they aren't the ones saved with this install's state."
fi

if [ -d "$conn" ]; then
  if out="$(FIRESIDE_HOME="$fhome" bash "$qdir/fireside-gcp" stop "$project" 2>&1)"; then
    rm -rf "$conn"
    said "removed this machine's connection ($conn)"
  else
    echo "Couldn't stop this machine's tunnel to $project, so its connection stays ($conn):"
    printf '  %s\n' "$out"
  fi
fi

echo
echo "Fireside is uninstalled from $project."
if [ "$delete_data" = 0 ] && { [ -n "$bucket" ] || [ -n "$disk" ]; }; then
  echo
  echo "Kept (recorded in $record_url). A new install in $project needs the"
  echo "bucket and disk gone first. Delete them with --delete-data:"
  echo "  $retry --delete-data"
  echo "or by hand:"
  [ -z "$bucket" ] || echo "  gcloud storage rm --recursive --all-versions gs://$bucket"
  [ -z "$disk" ] || echo "  gcloud compute disks delete $disk --zone $disk_zone --project $project"
  if [ "$own_state_bucket" = 1 ]; then
    echo "  # the state bucket, last: this install's objects, then the bucket once it is empty"
    echo "  gcloud storage rm --all-versions '$state_url/**'"
    echo "  gcloud storage buckets delete gs://$STATE_BUCKET"
  fi
fi
if [ -n "$fw_account" ]; then
  echo
  echo "On the Fireworks side (account $fw_account), for an admin of the account:"
  [ "$binding_deleted" = 1 ] || echo "  firectl -a $fw_account workload-identity-binding delete $fw_sa   # the VM's binding"
  echo "  firectl -a $fw_account user delete $fw_sa   # the service account, only if no other install uses it"
fi
