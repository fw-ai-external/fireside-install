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
#   FIREWORKS_API_KEY  optional, with release_images = oidc: an API key of
#                  fireworks_account_id, to check access first; not saved
#   APPLY_PROGRESS a file that records how far apply got: "started" once the
#                  approved plan starts applying, "applied" once it has
#                  (install.sh reads it to tell a declined apply from one
#                  that changed something)           unset
#
# apply shows Terraform's plan and applies that saved plan once you type yes.
# It reads terraform.tfvars and fireside-release.json from this directory and,
# before Terraform runs, checks access to the release's images: with
# release_images = oidc (the default), that Fireworks entitles
# fireworks_account_id to pull them (only with FIREWORKS_API_KEY set), or with
# vm_image, that Terraform's credentials may use its VM image.
# After an apply it keeps a copy of terraform.tfvars next to the state (it
# holds no secret), and a later session without one starts from that copy.
set -euo pipefail
cd "$(dirname "$0")"

die() { echo "cloudshell.sh: $*" >&2; exit 1; }
action="${1:-}"
case "$action" in plan | apply) ;; *) die "usage: $0 plan | apply" ;; esac

command -v gcloud >/dev/null || die "needs gcloud (Cloud Shell has it)"
# How to install Terraform on Cloud Shell (Debian or Ubuntu); elsewhere, see
# https://developer.hashicorp.com/terraform/install.
# shellcheck disable=SC2016 # printed for the user to run: $(...) stays as is
install_terraform='install Terraform, then run this again. On Cloud Shell:

  wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
  sudo apt update && sudo apt install -y terraform
  terraform version

Elsewhere: https://developer.hashicorp.com/terraform/install'
command -v terraform >/dev/null || die "needs Terraform: $install_terraform"
# Cloud Shell no longer ships Terraform: its `terraform` only prints how to
# install it, and exits 0. Ask for the version as JSON, which only Terraform
# prints, before anything reads its output.
grep -q '"terraform_version"' <<<"$(terraform version -json 2>/dev/null)" ||
  die "needs Terraform: the terraform here isn't Terraform (Cloud Shell's only prints how to install it). $install_terraform"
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

# How the VM gets the release's images (main.tf release_images).
release_images="$(tfvar release_images)" || die "can't read release_images (above)"
release_images="${release_images:-oidc}"
case "$release_images" in vm_image | oidc) ;; *) die "release_images is vm_image or oidc, not $release_images" ;; esac

# release_images = oidc: the VM pulls the release images with a Fireworks OIDC
# token for fireworks_account_id. Before apply creates anything, do what the
# VM will: ask Fireworks for that token with your API key (FIREWORKS_API_KEY),
# exchange it at Google STS, and read the release's runtime image by digest.
# A refusal at any step means the account isn't entitled to Fireside (yet).
# Nothing is kept: the tokens live in a private directory removed afterwards
# (on an interrupt too), and go to curl on stdin or from files, never in an
# argument or the log. The token is only ever sent to Fireworks' release
# registry, us-docker.pkg.dev/fw-fireside-images (main.tf checks the same):
# a manifest naming another registry is refused before anything is minted.
check_oidc_access() {
  local account api runtime work status message host path
  account="$(tfvar fireworks_account_id)" || die "can't read fireworks_account_id (above)"
  [ -n "$account" ] || die "set fireworks_account_id in terraform.tfvars"
  # The check is optional: without a key, install and let the VM find out.
  if [ -z "${FIREWORKS_API_KEY:-}" ]; then
    echo "Not checking that Fireside is enabled for account $account (no FIREWORKS_API_KEY). If it isn't, the runtime won't start; to check first, export FIREWORKS_API_KEY=<an API key for account $account> and run this again." >&2
    return 0
  fi
  runtime="$(python3 -c 'import json, re, sys
ref = json.load(open(sys.argv[1]))["images"]["fireside-runtime"]["ref"]
assert re.fullmatch(r"[a-z0-9.-]+(:[0-9]+)?/[^@\s]+@sha256:[a-f0-9]{64}", ref)
print(ref)' "$manifest" 2>/dev/null)" ||
    die "$manifest has no valid images.fireside-runtime.ref: use the release's own fireside-release.json"
  [[ "$runtime" =~ ^us-docker\.pkg\.dev/fw-fireside-images/[a-z0-9-]+/[^/@]+@sha256:[a-f0-9]{64}$ ]] ||
    die "$manifest's runtime image $runtime isn't in Fireworks' release registry (us-docker.pkg.dev/fw-fireside-images), so no Fireside token is sent to it: use the release's own fireside-release.json"
  api="${FIREWORKS_API_URL:-https://api.fireworks.ai}"
  api="${api%/}"
  work="$(mktemp -d "${TMPDIR:-/tmp}/fireside-access.XXXXXX")"
  chmod 700 "$work"
  # shellcheck disable=SC2064 # expanded now: $work is local to this function.
  trap "rm -rf '$work'" EXIT
  local net=(--connect-timeout 10 --max-time 60)

  # 1. Fireworks: a token for this account, for the Fireside install.
  status="$(printf 'header = "Authorization: Bearer %s"\n' "$FIREWORKS_API_KEY" |
    curl -sS "${net[@]}" -K - -X POST -H 'Content-Type: application/json' \
      --data '{"purpose":"WORKLOAD_IDENTITY_TOKEN_PURPOSE_FIRESIDE_INSTALL"}' -o "$work/mint" -w '%{http_code}' \
      "$api/v1/accounts/$account:generateWorkloadIdentityToken" 2>"$work/err")" || status=000
  message="$(python3 -c 'import json, sys
print(json.load(open(sys.argv[1])).get("message", ""))' "$work/mint" 2>/dev/null || true)"
  case "$status" in
    200) ;;
    401) rm -rf "$work"; die "Fireworks didn't accept FIREWORKS_API_KEY (HTTP 401${message:+: $message}): use an API key of account $account" ;;
    403) rm -rf "$work"; die "not entitled: Fireworks won't issue a Fireside token for account $account (HTTP 403${message:+: $message}). Ask Fireworks to enable Fireside for the account, then run this again." ;;
    404) rm -rf "$work"; die "Fireworks has no account $account (HTTP 404): check fireworks_account_id" ;;
    000) message="$(tail -n 1 "$work/err")"; rm -rf "$work"; die "couldn't reach $api to check Fireside access (${message:-network failure}, not a denial); run this again" ;;
    *) rm -rf "$work"; die "couldn't check Fireside access: $api returned HTTP $status${message:+ ($message)}, not a denial; run this again" ;;
  esac
  python3 -c 'import json, sys
m = json.load(open(sys.argv[1]))
open(sys.argv[2], "w").write(m["token"])
assert m["audience"].startswith("//iam.googleapis.com/")
print(m["audience"])' "$work/mint" "$work/token" >"$work/audience" 2>/dev/null ||
    { rm -rf "$work"; die "Fireworks' answer had no Fireside token and audience; run this again, or contact Fireworks"; }

  # 2. Google STS: the token for an access token on Fireworks' provider.
  status="$(curl -sS "${net[@]}" -X POST -o "$work/sts" -w '%{http_code}' \
    --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
    --data-urlencode "audience=$(cat "$work/audience")" \
    --data-urlencode "scope=https://www.googleapis.com/auth/cloud-platform" \
    --data-urlencode "requested_token_type=urn:ietf:params:oauth:token-type:access_token" \
    --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:jwt" \
    --data-urlencode "subject_token@$work/token" \
    "${GOOGLE_STS_URL:-https://sts.googleapis.com/v1/token}" 2>"$work/err")" || status=000
  if [ "$status" != 200 ]; then
    message="$(python3 -c 'import json, sys
e = json.load(open(sys.argv[1]))
print(e.get("error", ""), e.get("error_description", ""))' "$work/sts" 2>/dev/null || tail -n 1 "$work/err")"
    rm -rf "$work"
    case "$status" in
      400 | 401 | 403) die "not entitled: Google STS refused account $account's Fireside token (HTTP $status: $message). Fireworks' access for the account isn't active yet; contact Fireworks." ;;
      *) die "couldn't exchange the Fireside token at Google STS (HTTP $status: $message), not a denial; run this again" ;;
    esac
  fi
  python3 -c 'import json, sys
open(sys.argv[2], "w").write(json.load(open(sys.argv[1]))["access_token"])' "$work/sts" "$work/access" 2>/dev/null ||
    { rm -rf "$work"; die "Google STS returned no access token; run this again"; }

  # 3. The registry: the release's runtime image, by digest.
  host="${runtime%%/*}" path="${runtime#*/}"
  status="$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "$work/access")" |
    curl -sS "${net[@]}" -K - --head -o /dev/null -w '%{http_code}' \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
      "https://$host/v2/${path%@*}/manifests/${path##*@}" 2>"$work/err")" || status=000
  message="$(tail -n 1 "$work/err")"
  rm -rf "$work"
  trap - EXIT
  case "$status" in
    200) echo "Fireside is enabled for account $account: the release images in $host are readable" ;;
    401 | 403) die "not entitled: $host refused account $account's Fireside token for $runtime (HTTP $status). Contact Fireworks." ;;
    404) die "$runtime isn't in the release registry (HTTP 404): use the release's own fireside-release.json" ;;
    *) die "couldn't read $runtime to check Fireside access (HTTP $status${message:+, $message}), not a denial; run this again" ;;
  esac
}

# release_images = oidc on a signed release: the VM checks its images against
# the release's signed manifest and won't start them without it, so stop
# before anything is created (main.tf refuses the same plan). signing.env is
# runtime_host's, as the VM gets it: ../../common/runtime_host in this
# repository, ../../modules/runtime-host in a release package.
check_signed_manifest() {
  local signing_env mode signed
  for signing_env in ../../common/runtime_host/release-signing/signing.env \
    ../../modules/runtime-host/release-signing/signing.env; do
    [ -f "$signing_env" ] && break
  done
  [ -f "$signing_env" ] || die "can't find runtime_host's release-signing/signing.env beside this quickstart: run it from the release package or repository it came in"
  mode="$(sed -n 's/^SIGNING_MODE=//p' "$signing_env")"
  [ -n "$mode" ] || return 0
  # main.tf's default: sbom/ at the top of the package or install repository.
  signed="$(tfvar signed_release_manifest)" || die "can't read signed_release_manifest (above)"
  signed="${signed:-../../../sbom/fireside-release.json}"
  # Terraform's file functions expand a leading ~/; so does this check.
  case "$signed" in \~/*) signed="$HOME${signed:1}" ;; esac
  if [ ! -f "$signed" ] || [ ! -f "$signed.sigstore.json" ]; then
    die "release_images = oidc: this release is signed ($mode), and the VM won't start images it can't check against the release's signed manifest, but $signed and $signed.sigstore.json aren't both there. Set signed_release_manifest in terraform.tfvars to the release's signed fireside-release.json, with its .sigstore.json beside it: both are attached to the release (fireside/gcp/v<version> on GitHub) and kept under sbom/ in the Cloud Shell install repository. Nothing was created."
  fi
}

if [ "$release_images" = oidc ]; then
  check_signed_manifest
  check_oidc_access
else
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
  status="$(tail -n 1 <<<"$answer")"
  body="$(sed '$d' <<<"$answer")"
  # testIamPermissions on an image answers only a caller with compute.images.list
  # on the image's project, which a share of one image (roles/compute.imageUser
  # on that image, cd_rom_share_release.yml) never gives: such a caller gets 403
  # even though it may use the image. Then read the image itself, which that
  # share allows (compute.images.get) and an unshared image refuses.
  if [ "$status" = 403 ]; then
    if ! answer="$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
      curl -sS -K - -o /dev/null -w '%{http_code}' \
        "https://compute.googleapis.com/compute/v1/$image" 2>&1)"; then
      die "couldn't check access to the release's VM image $image (network or API failure, not a denial): $(tail -n 1 <<<"$answer"); run this again"
    fi
    status="$(tail -n 1 <<<"$answer")"
    # A 200 here proves compute.images.get only, not useReadOnly: count it as
    # a grant because the share's role (roles/compute.imageUser) has both. A
    # caller with get alone would pass and fail later in Terraform's disk create.
    [ "$status" != 200 ] || body='{"permissions": ["compute.images.useReadOnly"]}'
  fi
  unset token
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
fi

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
