#!/bin/bash
# Applies this quickstart from Google Cloud Shell (the "Open in Cloud Shell"
# link, cloudshell-tutorial.md), with Terraform's state in a bucket in your
# project. Cloud Shell opens a link from outside Google in a temporary home
# that is deleted when the session ends, so state kept there would be lost
# and the next apply could not upgrade or remove what this one made.
#
#   ./cloudshell.sh plan | apply
#
# Settings (environment):
#   PROJECT_ID     your project                      gcloud's current project
#   STATE_BUCKET   the state bucket, created if missing   <PROJECT_ID>-fireside-tfstate
#   STATE_PREFIX   the state's folder in it          fireside
#   STATE_LOCATION where a new state bucket lives    terraform.tfvars' region
#   AUTO_APPROVE   1: apply the plan without asking  ask
#   APPLY_PROGRESS a file that records how far apply got: "started" once the
#                  approved plan starts applying, "applied" once it has
#                  (install.sh reads it to tell a declined apply from one
#                  that changed something)           unset
#
# apply shows Terraform's plan and applies that saved plan once you type yes.
# It reads terraform.tfvars and fireside-release.json from this directory, and
# checks that Terraform's credentials may use the release's VM image before
# Terraform runs.
# After an apply it keeps a copy of terraform.tfvars next to the state (it
# holds no secret), and a later session without one starts from that copy.
set -euo pipefail
cd "$(dirname "$0")"

die() { echo "cloudshell.sh: $*" >&2; exit 1; }
action="${1:-}"
case "$action" in plan | apply) ;; *) die "usage: $0 plan | apply" ;; esac

command -v gcloud >/dev/null || die "needs gcloud (Cloud Shell has it)"
command -v terraform >/dev/null || die "needs terraform (Cloud Shell has it)"
[ -n "$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null)" ] ||
  die "not signed in: run gcloud auth login, then gcloud auth application-default login"
gcloud auth application-default print-access-token >/dev/null 2>&1 ||
  die "Terraform has no credentials: run gcloud auth application-default login"

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
[ -n "$PROJECT_ID" ] || die "set PROJECT_ID, or gcloud config set project <project>"
STATE_BUCKET="${STATE_BUCKET:-$PROJECT_ID-fireside-tfstate}"
STATE_PREFIX="${STATE_PREFIX:-fireside}"

if [ ! -f terraform.tfvars ] &&
  gcloud storage cp "gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars" terraform.tfvars >/dev/null 2>&1; then
  echo "using the terraform.tfvars saved with the state; edit it here if anything changed"
fi
[ -f terraform.tfvars ] || die "no terraform.tfvars: cp terraform.tfvars.example terraform.tfvars and fill it in"

# tfvar NAME prints the variable as Terraform resolves it ("" for null or
# unset), the last one set winning: TF_VAR_<NAME>, then terraform.tfvars, then
# terraform.tfvars.json, then *.auto.tfvars and *.auto.tfvars.json together in
# file name order. This script passes Terraform no -var or -var-file; one added
# through TF_CLI_ARGS, or a setting it can't read exactly (an expression, a
# template, a heredoc, a file HCL's lexer would reject), stops here rather than
# guessing. .tfvars files are lexed as HCL is, so a setting inside a comment
# (#, //, /* */) doesn't count and comment marks inside a string do.
tfvar() {
  python3 - "$1" <<'PY'
import json, os, re, sys

NAME = sys.argv[1]
WHAT = "path" if NAME == "release_manifest" else "string"

for name in ("TF_CLI_ARGS", "TF_CLI_ARGS_plan", "TF_CLI_ARGS_apply"):
    if re.search(r"(^|\s)--?var(-file)?(=|\s|$)", os.environ.get(name, "")):
        sys.exit(f"{name} passes -var or -var-file, which this check cannot follow: unset it and put {NAME} in terraform.tfvars")

def plain(path, value):
    if value is None or (isinstance(value, str) and "${" not in value and "%{" not in value):
        return value
    sys.exit(f"{path}: set {NAME} to a plain {WHAT + ' ' if WHAT == 'path' else ''}string or null")

class Hcl:
    """Reads a .tfvars file's top-level settings as Terraform's HCL lexer does:
    # and // line comments, /* */ block comments, quoted strings (escapes and
    ${ } / %{ } templates, where comment marks are text), heredocs and
    brackets. Anything it can't follow exactly stops the check."""

    IDENT = re.compile(r"[^\W\d][\w-]*")
    HEREDOC = re.compile(r"<<-?([^\W\d][\w-]*)\r?\n")
    ESCAPES = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\"}
    PAIRS = {"(": ")", "[": "]", "{": "}"}

    def __init__(self, path):
        self.path, self.s, self.i, self.line = path, open(path, encoding="utf-8").read(), 0, 1

    def fail(self, why, line=None):
        sys.exit(f"{self.path}:{line or self.line}: {why}")

    def tokens(self, template=False):
        # (kind, value, line); kind is name, =, nl, str, open, close or other.
        out, stack, s = [], [], self.s
        while self.i < len(s):
            c, i = s[self.i], self.i
            if c in " \t\r":
                self.i += 1
            elif c == "\n":
                out.append(("nl", None, self.line))
                self.i += 1
                self.line += 1
            elif c == "#" or s.startswith("//", i):
                end = s.find("\n", i)
                self.i = len(s) if end < 0 else end
            elif s.startswith("/*", i):
                end = s.find("*/", i + 2)
                if end < 0:
                    self.fail("a /* comment is never closed")
                self.line += s.count("\n", i, end)
                self.i = end + 2
            elif c == '"':
                out.append(("str", self.string(), self.line))
            elif self.HEREDOC.match(s, i):
                m, start = self.HEREDOC.match(s, i), self.line
                self.i, self.line = m.end(), self.line + 1
                while True:
                    if self.i >= len(s):
                        self.fail(f"a <<{m.group(1)} heredoc is never closed", start)
                    end = s.find("\n", self.i)
                    end = len(s) if end < 0 else end
                    body = s[self.i:end].strip()
                    self.i = end
                    if body == m.group(1):
                        break
                    self.i, self.line = end + 1, self.line + 1
                out.append(("other", "heredoc", start))
            elif c in self.PAIRS:
                stack.append(self.PAIRS[c])
                out.append(("open", c, self.line))
                self.i += 1
            elif c in ")]}":
                if not stack and template and c == "}":
                    self.i += 1
                    return out
                if not stack or stack.pop() != c:
                    self.fail(f"unmatched {c}")
                out.append(("close", c, self.line))
                self.i += 1
            elif self.IDENT.match(s, i):
                m = self.IDENT.match(s, i)
                out.append(("name", m.group(), self.line))
                self.i = m.end()
            elif c == "=" and s[i + 1:i + 2] not in ("=", ">"):
                out.append(("=", None, self.line))
                self.i += 1
            else:
                out.append(("other", c, self.line))
                self.i += 1
        if template:
            self.fail("a ${ or %{ in a string is never closed")
        if stack:
            self.fail(f"a bracket is never closed (expected {stack[-1]})")
        return out

    def string(self):
        # The string's value, or None when it holds a template.
        s, buf, templated = self.s, [], False
        self.i += 1
        while True:
            if self.i >= len(s) or s[self.i] == "\n":
                self.fail("a quoted string is never closed")
            c, i = s[self.i], self.i
            if c == '"':
                self.i += 1
                return None if templated else "".join(buf)
            if c == "\\":
                e = s[i + 1:i + 2]
                width = {"u": 4, "U": 8}.get(e)
                if e in self.ESCAPES:
                    buf.append(self.ESCAPES[e])
                    self.i += 2
                elif width and re.fullmatch(r"[0-9A-Fa-f]+", s[i + 2:i + 2 + width] or "-"):
                    buf.append(chr(int(s[i + 2:i + 2 + width], 16)))
                    self.i += 2 + width
                else:
                    self.fail(f"unknown escape \\{e} in a string")
            elif s.startswith("$${", i) or s.startswith("%%{", i):
                buf.append(s[i + 1:i + 3])
                self.i += 3
            elif s.startswith("${", i) or s.startswith("%{", i):
                templated = True
                self.i += 2
                self.tokens(template=True)
            else:
                buf.append(c)
                self.i += 1

def from_hcl(path):
    # A .tfvars file is name = value lines; a value runs to the end of its line
    # unless a bracket keeps it open. Only top-level settings count.
    hcl = Hcl(path)
    toks, pos, found = hcl.tokens(), 0, []
    while pos < len(toks):
        kind, name, line = toks[pos]
        if kind == "nl":
            pos += 1
            continue
        if kind != "name" or pos + 1 >= len(toks) or toks[pos + 1][0] != "=":
            hcl.fail("expected a setting (name = value); this check reads only what it can follow exactly", line)
        end, depth = pos + 2, 0
        while end < len(toks) and not (toks[end][0] == "nl" and depth == 0):
            depth += {"open": 1, "close": -1}.get(toks[end][0], 0)
            end += 1
        value = toks[pos + 2:end]
        if name == NAME:
            if len(value) == 1 and value[0][0] == "str" and value[0][1] is not None:
                found.append(value[0][1])
            elif len(value) == 1 and value[0][:2] == ("name", "null"):
                found.append(None)
            else:
                hcl.fail(f"set {NAME} to a plain quoted {WHAT} or null", line)
        pos = end
    if len(found) > 1:
        sys.exit(f"{path}: {NAME} is set more than once")
    return found

def from_json(path):
    def pairs(items):
        keys = [k for k, _ in items]
        if len(keys) != len(set(keys)):
            sys.exit(f"{path}: a key is set more than once")
        return dict(items)
    try:
        doc = json.load(open(path, encoding="utf-8"), object_pairs_hook=pairs)
    except ValueError as e:
        sys.exit(f"{path}: not valid JSON ({e})")
    if not isinstance(doc, dict):
        sys.exit(f"{path}: not a JSON object")
    return [plain(path, doc[NAME])] if NAME in doc else []

value = os.environ.get(f"TF_VAR_{NAME}")
files = ["terraform.tfvars", "terraform.tfvars.json"]
files += sorted(f for f in os.listdir(".") if f.endswith((".auto.tfvars", ".auto.tfvars.json")))
for path in files:
    if os.path.isfile(path):
        found = (from_json if path.endswith(".json") else from_hcl)(path)
        if found:
            value = found[0]
print(value or "")
PY
}

# Terraform's project_id must be the project the state bucket goes in.
tf_project="$(tfvar project_id)" || die "can't read project_id (above)"
[ "$tf_project" = "$PROJECT_ID" ] ||
  die "Terraform's project_id is ${tf_project:-unset}, not $PROJECT_ID: fix one of them"

# The release manifest Terraform will read: release_manifest, or
# fireside-release.json here when null, unset or "" (main.tf's coalesce).
manifest="$(tfvar release_manifest)" || die "can't read release_manifest (above)"
manifest="${manifest:-fireside-release.json}"
[ -f "$manifest" ] ||
  die "no $manifest here: download the release's fireside-release.json, or set release_manifest in terraform.tfvars"

# The VM boots the release's Compute Engine image, which Fireworks shares with
# each customer's principal (cd_rom_share_release.yml). Before apply creates
# anything, check that Terraform's own credentials (Application Default
# Credentials, or GOOGLE_OAUTH_ACCESS_TOKEN when set: a token or a file holding
# one, as the Google provider reads them) may use it:
# compute.images.useReadOnly, what creating the VM's disk from it needs.
vm_image="$(python3 -c 'import json, re, sys
g = json.load(open(sys.argv[1]))["vm_images"]["gcp"]
assert re.fullmatch(r"[a-z][a-z0-9-]{4,28}[a-z0-9]", g["project"]) and re.fullmatch(r"[a-z]([-a-z0-9]{0,61}[a-z0-9])?", g["image"])
print(g["project"] + " " + g["image"])' "$manifest" 2>/dev/null)" ||
  die "$manifest has no valid vm_images.gcp: use the release's own fireside-release.json"
read -r image_project image_name <<<"$vm_image"
image="projects/$image_project/global/images/$image_name"
token="${GOOGLE_OAUTH_ACCESS_TOKEN:-$(gcloud auth application-default print-access-token 2>/dev/null)}" ||
  die "Terraform has no credentials: run gcloud auth application-default login"
# Like the provider, read GOOGLE_OAUTH_ACCESS_TOKEN that names a file (a
# leading ~ is your home) as that file's contents.
if [ -n "${GOOGLE_OAUTH_ACCESS_TOKEN:-}" ]; then
  token_file="$token"
  case "$token_file" in \~ | \~/*) token_file="$HOME${token_file:1}" ;; esac
  if [ -e "$token_file" ]; then
    token="$(<"$token_file")" || die "can't read the token file GOOGLE_OAUTH_ACCESS_TOKEN names"
  fi
fi
[ -n "$token" ] || die "Terraform has no credentials: run gcloud auth application-default login"
# The token goes to curl on stdin, never in an argument or the log.
if ! answer="$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
  curl -sS -K - -X POST -H 'Content-Type: application/json' \
    --data '{"permissions":["compute.images.useReadOnly"]}' -w '\n%{http_code}' \
    "https://compute.googleapis.com/compute/v1/$image/testIamPermissions" 2>&1)"; then
  die "couldn't check access to the release's VM image $image (network or API failure, not a denial): $(tail -n 1 <<<"$answer"); run this again"
fi
unset token
status="$(tail -n 1 <<<"$answer")"
body="$(sed '$d' <<<"$answer")"
case "$status" in
  200)
    grep -q '"compute.images.useReadOnly"' <<<"$body" ||
      die "Terraform's credentials can see the release's VM image $image but may not use it (compute.images.useReadOnly).
Fireworks shares each release's image with the account or group that deploys it. Send Fireworks the principal you deploy as (the account of gcloud auth application-default login, or a group such as group:ml-platform@example.com) and run this again." ;;
  403 | 404)
    die "Terraform's credentials can't use the release's VM image $image (HTTP $status: not shared with you, or no such image).
Fireworks shares each release's image with the account or group that deploys it. Send Fireworks the principal you deploy as (the account of gcloud auth application-default login, or a group such as group:ml-platform@example.com) and run this again." ;;
  *) die "couldn't check access to the release's VM image $image (HTTP $status from the Compute API, not a denial); run this again" ;;
esac

# The state bucket's location when new: the region, not the US multi-region,
# since org location policies (gcp.resourceLocations) often refuse multi-regions.
STATE_LOCATION="${STATE_LOCATION:-$(tfvar region)}" || die "can't read region (above)"
STATE_LOCATION="${STATE_LOCATION:-US}"

# The state bucket: private, versioned (an earlier state can be restored), and
# in your project. Created once; reused by every later apply and upgrade.
if ! gcloud storage buckets describe "gs://$STATE_BUCKET" --project "$PROJECT_ID" >/dev/null 2>&1; then
  echo "creating state bucket gs://$STATE_BUCKET in $PROJECT_ID ($STATE_LOCATION)"
  gcloud storage buckets create "gs://$STATE_BUCKET" --project "$PROJECT_ID" --location "$STATE_LOCATION" \
    --uniform-bucket-level-access --public-access-prevention
  gcloud storage buckets update "gs://$STATE_BUCKET" --versioning
fi

# Terraform merges *_override.tf into main.tf: this adds the backend without
# changing the quickstart. Not checked in (.gitignore).
cat >backend_override.tf <<'EOF'
terraform {
  backend "gcs" {}
}
EOF
terraform init -input=false -reconfigure \
  -backend-config="bucket=$STATE_BUCKET" -backend-config="prefix=$STATE_PREFIX"
if [ "$action" = plan ]; then
  terraform plan -input=false
  exit 0
fi

# Apply exactly the plan shown, once someone approves it: Terraform itself
# can't ask with -input=false, and refuses to apply unapproved changes.
plan="$(mktemp "${TMPDIR:-/tmp}/fireside-plan.XXXXXX")"
trap 'rm -f "$plan"' EXIT
changes=0
terraform plan -input=false -detailed-exitcode -out="$plan" || changes=$?
case "$changes" in
  0) echo "No changes to apply." ;;
  2)
    if [ "${AUTO_APPROVE:-}" != 1 ]; then
      [ -t 0 ] || die "nothing applied: no terminal to approve the plan above. Review it, then rerun with AUTO_APPROVE=1 (install.sh --yes)"
      read -r -p "Apply this plan? Only 'yes' applies it: " answer
      [ "$answer" = yes ] || die "nothing applied"
    fi
    [ -z "${APPLY_PROGRESS:-}" ] || echo started >"$APPLY_PROGRESS"
    terraform apply -input=false "$plan"
    [ -z "${APPLY_PROGRESS:-}" ] || echo applied >"$APPLY_PROGRESS"
    ;;
  *) die "terraform plan failed (exit $changes): nothing applied" ;;
esac
gcloud storage cp terraform.tfvars "gs://$STATE_BUCKET/$STATE_PREFIX/terraform.tfvars" >/dev/null
