#!/bin/bash
# Fireside in one command (docs/install-paths.md):
#
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- gcp --project <project> --fireworks-account <account>
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- aws --region us-east-1 --fireworks-account <account>
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- local --fireworks-account <account>
#
# The first word says where the runtime goes: gcp, aws, or local for this
# machine (help lists them). Without one it is gcp, so commands from before
# the word keep working.
#
# The install repository holds each release's Terraform package as its tree
# at a tag: gcp's at vX.Y.Z, aws's at aws/vX.Y.Z. local installs gcp's
# releases, whose tree also holds the laptop's runtime host (local/) and the
# release's signed manifest (sbom/). The script on its main installs the
# newest release of either; the one at a release's tag
# (.../fireside-install/refs/tags/aws/v0.2.0/install.sh) installs that release
# of that product by default.
#
# gcp and aws download the package into
# ~/.fireside/<target>/releases/<owner>/<repo>/v<version> (kept as downloaded),
# fetch a checksummed Terraform when yours is missing or too old (gcp: older
# than 1.9; aws: older than 1.10, for the S3 backend's lockfile), and
# run the package's <target>/examples/quickstart/install.sh with your
# arguments from a fresh copy, ~/.fireside/<target>/runs/<time>: every flag
# that script takes works here (--help lists them).
#
# Run the same command again, from this machine or another, to upgrade or
# change a setting. Terraform's state and the settings it applied are in a
# bucket in your project or account, and each run starts from those, so a run
# never applies settings an older run left on this machine. If an apply stops
# partway, use the command it prints instead: it resumes from its run's
# directory with the settings you approved.
#
# Before you run it:
#   gcp: gcloud auth login && gcloud auth application-default login
#   aws: sign the AWS CLI in to the account (aws sso login, or credentials in
#        the environment); Fireworks must have shared the release's AMI with it
#
# local, on a Mac with Docker Desktop or on Linux with Docker Engine (its
# system daemon, not rootless, without userns-remap), with your Fireworks API
# key exported in FIREWORKS_API_KEY (local --help lists the options): downloads
# the gcp release's tree into ~/.fireside/local/releases/<owner>/<repo>/v<version>
# and starts the runtime with its infra/local/run.sh. run.sh pulls the
# manifest's images with a short-lived token your API key gets and checks them
# against the manifest's signature; the runtime runs training and batch jobs
# (--workload picks one) and serves the Gateway API on 127.0.0.1. On Apple
# silicon, a job image the release builds for linux/amd64 only (the training
# image, for now) runs under Docker's emulation, more slowly. The install ends
# with the link a client pairs with and the commands that stop, check and
# upgrade it. Run it again to upgrade: running jobs keep running. The first
# upgrade to a release that runs every job as uid 10001, the runtime's user,
# is the exception: it is refused while training jobs an earlier release
# started still run (run it again once they have ended). On Linux, going back
# to a release from before that is refused.
#
# Settings (environment):
#   FIRESIDE_VERSION       the release to install, X.Y.Z    this script's release for
#                          (--version X.Y.Z does the same)  its product; the newest
#                                                           final release for the other
#   FIRESIDE_HOME          where packages and Terraform go  ~/.fireside
#                          (local: and the runtime's files)
#   FIRESIDE_INSTALL_REPO  the install repository           https://github.com/fw-ai-external/fireside-install
#   FIRESIDE_START_TIMEOUT local: seconds to wait for the   300
#                          runtime's API after it starts
#   FIREWORKS_API_KEY_VAR  local: the name of the exported  FIREWORKS_API_KEY
#                          variable holding your API key
#                          (--api-key-var NAME does the same)
# local --key-source gcloud:<service-account-email> or aws keeps no API key on
# this machine: the runtime's key is a five-minute key of a Fireworks service
# account (--fireworks-service-account), minted from your gcloud or AWS
# sign-in and renewed every minute (infra/local/run.sh, Keyless).
# local passes run.sh's own settings on (NAME, ARTIFACT_ROOT, MAX_CONCURRENT,
# DATASET_DIRS, FIREWORKS_BASE_URL; infra/local/run.sh), but not WORKLOAD or
# API_PORT: --workload and --api-port set those.
#
# The release packaging (ci/release_packages.py) stamps the package's product
# and version below. Unstamped (from the repository) it looks up the newest
# release, like main's copy does for the other product.
set -euo pipefail

RELEASE_PRODUCT="aws"
RELEASE_VERSION="0.1.5"
TERRAFORM_VERSION=1.17.2
# terraform_<version>_SHA256SUMS from releases.hashicorp.com.
terraform_sha256() {
  case "$1" in
    darwin_amd64) echo 66b472dcc36cf770d83757ed4d002c476174842c05c68637b40a7e99519cf3e1 ;;
    darwin_arm64) echo da0c7ef278a911347862758e7573a5907365e66485c2637cf5c217c5e227992e ;;
    linux_amd64) echo e6f16b2f0b137ee5729caa8c4e79a3bae4ee261acd198a1fcfa8584a6296605b ;;
    linux_arm64) echo 858e08c181a76b6b223e8c767a8e983922eebe2d062db949a2de66ce040c368c ;;
    *) return 1 ;;
  esac
}

die() { echo "fireside install: $*" >&2; exit 1; }
say() { echo "fireside install: $*" >&2; }

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

usage() {
  cat <<'EOF'
Fireside in one command (docs/install-paths.md):

  curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
    bash -s -- <target> [options]

Targets:
  gcp     a runtime VM in your Google Cloud project, from a machine with gcloud
          signed in to it; the default when the first argument is an option:
            bash -s -- gcp --project <project> --fireworks-account <account>
          gcp --help lists its options (it downloads the release first).
  aws     a runtime VM in your AWS account, from a machine with the AWS CLI
          signed in to it:
            bash -s -- aws --region <region> --fireworks-account <account>
          aws --help lists its options (it downloads the release first).
  local   the runtime on this machine, in Docker (Docker Desktop on a Mac),
          with your Fireworks API key exported in FIREWORKS_API_KEY:
            bash -s -- local --fireworks-account <account>
          local --help lists its options.

Each takes --version X.Y.Z, the release to install (default: this script's
own, for its product; otherwise the newest). local installs gcp's releases.
EOF
}

local_usage() {
  cat <<'EOF'
Fireside on this machine, in Docker:

  export FIREWORKS_API_KEY=<your Fireworks API key>
  curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
    bash -s -- local --fireworks-account <account>

Needs Docker running (Docker Desktop on a Mac; on Linux, Docker Engine's
system daemon, not rootless Docker, without userns-remap), python3, and a
Fireworks account with Fireside enabled. On Apple silicon, training jobs run
under Docker's emulation, more slowly, until a release builds the training
image for arm64.

Options:
  --fireworks-account ID   your Fireworks account id (required)
  --api-key-var NAME       the exported variable holding your API key
                           (default: FIREWORKS_API_KEY_VAR from the
                           environment, else FIREWORKS_API_KEY); only its
                           name is kept
  --key-source SOURCE      where the runtime's Fireworks key comes from:
                           api-key (your API key, the default for a new
                           runtime), or keyless: gcloud:<service-account-email>
                           (your gcloud sign-in impersonates that Google
                           service account) or aws (your AWS CLI session's
                           web identity token); an upgrade keeps the
                           installed one
  --fireworks-service-account ID
                           keyless: the Fireworks service account (role user)
                           whose keys your account's workload identity binding
                           mints for your identity (default: the installed one)
  --workload W             both (the default for a new runtime), training or
                           batch; a runtime keeps the one it was installed with
  --api-port PORT          the Gateway API's port on 127.0.0.1 (default 8443,
                           or the installed runtime's); one another program
                           holds is refused
  --version X.Y.Z          the gcp release (default: this script's own if it
                           is a gcp release's, as the one on the install
                           repository's main is; otherwise the newest)

From the environment, the runtime takes NAME, FIRESIDE_HOME, ARTIFACT_ROOT,
MAX_CONCURRENT, DATASET_DIRS and FIREWORKS_BASE_URL (infra/local/run.sh; the
upgrade command repeats them), FIREWORKS_API_KEY_VAR names the key's variable
as --api-key-var does, and the install waits FIRESIDE_START_TIMEOUT seconds
(300) for its API. FIRESIDE_HOME (~/.fireside) holds copies of your API key:
it must be a folder of yours, and is made yours alone (0700); one your group
or others can reach that holds anything but Fireside's files is refused.

Keyless (--key-source gcloud:<sa> or aws) needs no API key in your shell:
an admin of your Fireworks account first sets up the service account and the
binding (docs/install-paths.md, Keyless). The key is renewed every minute by
a launchd agent (Mac) or a systemd user timer (Linux, with loginctl
enable-linger), as you, and the Gateway API takes firectl sign-in tokens of
the account's admins instead of API keys.

Run it again to upgrade: running jobs keep running. The first upgrade to
a release that runs every job as uid 10001, the runtime's user, is the
exception: it is refused while training jobs an earlier release started
still run: run it again once they have ended. On Linux, going back to a
release from before that is refused.
EOF
}

# Terraform MIN (X.Y.Z) or later on PATH, or a pinned one fetched into $home/bin.
ensure_terraform() {
  local home="$1" min="$2" have
  # `terraform version -json` prints terraform_version only from Terraform
  # (Cloud Shell's placeholder `terraform` prints how to install it).
  have="$(terraform version -json 2>/dev/null | sed -n 's/.*"terraform_version": *"\([0-9][0-9.]*\)".*/\1/p' | head -1)" || true
  if [ -n "$have" ] && [ "$(printf '%s\n' "$min" "$have" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$min" ]; then
    return
  fi
  local bin="$home/bin/terraform-$TERRAFORM_VERSION"
  if [ ! -x "$bin/terraform" ]; then
    local os arch want zip tmp
    case "$(uname -s)" in Darwin) os=darwin ;; Linux) os=linux ;; *) die "no Terraform build for $(uname -s): install Terraform ${min%.0} or later yourself" ;; esac
    case "$(uname -m)" in x86_64 | amd64) arch=amd64 ;; arm64 | aarch64) arch=arm64 ;; *) die "no Terraform build for $(uname -m): install Terraform ${min%.0} or later yourself" ;; esac
    want="$(terraform_sha256 "${os}_$arch")"
    command -v unzip >/dev/null || die "needs unzip to unpack Terraform (or install Terraform ${min%.0} or later yourself)"
    say "fetching Terraform $TERRAFORM_VERSION into $bin"
    tmp="$(mktemp -d)"
    zip="$tmp/terraform.zip"
    curl -fsSL -o "$zip" "https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_${os}_$arch.zip" ||
      die "couldn't download Terraform $TERRAFORM_VERSION"
    [ "$(sha256 "$zip")" = "$want" ] || die "Terraform $TERRAFORM_VERSION's download doesn't match its published SHA-256; not using it"
    unzip -q -o "$zip" terraform -d "$tmp"
    mkdir -p "$bin"
    mv "$tmp/terraform" "$bin/terraform"
    rm -rf "$tmp"
  fi
  PATH="$bin:$PATH"
  # The quickstart puts it back on PATH in the commands it prints.
  FIRESIDE_TERRAFORM_DIR="$bin"
  export PATH FIRESIDE_TERRAFORM_DIR
}

# newest_release REPO PREFIX: the newest final release (X.Y.Z, no -rc) among
# the repository's tags PREFIX<X.Y.Z>, from GitHub's API (no git needed).
newest_release() {
  local refs v
  refs="$(curl -fsSL "https://api.github.com/repos/${1#https://github.com/}/git/matching-refs/tags/$2")" || return 1
  v="$(printf '%s\n' "$refs" | sed -n "s|.*\"ref\": *\"refs/tags/$2\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)\".*|\1|p" |
    sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
  [ -n "$v" ] && echo "$v"
}

# FIRESIDE_HOME, yours alone (0700, as is any folder above it this creates)
# when this creates it: local's run.sh keeps the API key's copies in it,
# owned by the user the runtime and its jobs run as (uid 10001), which on
# Linux another account may hold, and every target shares it. Containers
# reach their folders in it through Docker's mounts, never through it.
make_home() {
  (umask 077 && mkdir -p "$1")
}

# What Fireside keeps in FIRESIDE_HOME, as run.sh's fireside_s lists it: this
# script's (gcp, aws, local, bin, terraform-plugin-cache) and run.sh's
# (config, key*, keyless, work*, jobs, state, .stage.*, .docker-*).
fireside_s() {
  case "$1" in
    gcp | aws | local | bin | terraform-plugin-cache) return 0 ;;
    config | key | key-batch | keyless | work | work-batch | jobs | state | .stage.* | .docker-*) return 0 ;;
  esac
  return 1
}

# local's FIRESIDE_HOME, as run.sh's make_home checks it, before anything is
# downloaded into it or started: a folder of yours, not your home folder or a
# folder above it. One your group or others could reach is made yours alone
# (go-rwx), with a notice, when it holds Fireside's files alone (an earlier
# installer made it with your umask); one that holds something else, or
# nothing, may be theirs to use too, and is refused.
private_home() {
  local not_yours="FIRESIDE_HOME ($1) is not a folder of yours, and the runtime keeps copies of your API key in it: set FIRESIDE_HOME to a folder of yours (~/.fireside by default)"
  if [ -e "$1" ] && [ ! -d "$1" ]; then die "$not_yours"; fi
  make_home "$1" || die "cannot create FIRESIDE_HOME ($1), above"
  [ -O "$1" ] || die "$not_yours"
  local real me mode
  real="$(cd "$1" && pwd -P)"
  me="$(cd "$HOME" 2>/dev/null && pwd -P)" || me=
  # / is above every folder; the rest are compared as folders (a trailing /).
  local above=''
  case "${me:-/nonexistent}/" in "$real"/*) above=1 ;; esac
  if [ "$real" = / ] || [ -n "$above" ]; then
    die "FIRESIDE_HOME ($1) is your home folder or a folder above it, which the runtime would make yours alone: set FIRESIDE_HOME to a folder of its own (~/.fireside by default)"
  fi
  mode="$(ls -ldL "$1")"
  case "${mode:4:6}" in
    *[rwxst]*)
      local entry holds="nothing of Fireside's"
      for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        if ! fireside_s "${entry##*/}"; then
          holds="${entry##*/}, which is not Fireside's"
          break
        fi
        holds=
      done
      if [ -n "$holds" ]; then
        die "FIRESIDE_HOME ($1) is open to your group or others (${mode:0:10}) and holds $holds, so it may be theirs to use too: the runtime would make it yours alone, as the copies of your API key in it need. If nothing else needs it, make it yours alone yourself (chmod go-rwx $1) and run this again; otherwise set FIRESIDE_HOME to a folder that doesn't exist yet"
      fi
      chmod go-rwx "$1"
      say "made $1 yours alone (it was ${mode:0:10}): it holds copies of your API key, on Linux owned by uid 10001 (the runtime's user), which another account on this machine may hold"
      ;;
  esac
}

# is_release MANIFEST PRODUCT VERSION: whether a release manifest is PRODUCT's,
# at VERSION.
is_release() {
  grep -Eq "\"product\": *\"$2\"" "$1" && grep -Eq "\"version\": *\"${3//./\\.}\"" "$1"
}

# The product's tags in the install repository: gcp's are vX.Y.Z (from
# before there was a second product), every other's <product>/vX.Y.Z.
tag_prefix() {
  if [ "$1" = gcp ]; then echo v; else echo "$1/v"; fi
}

# pick_version PRODUCT REPO: the release of PRODUCT to install, in the caller's
# version: the one asked for (--version, FIRESIDE_VERSION), else this script's
# own when it is PRODUCT's, else PRODUCT's newest final release in REPO.
pick_version() {
  local product="$1" repo="$2" prefix
  prefix="$(tag_prefix "$product")"
  if [ -z "$version" ] && [ "$product" = "$RELEASE_PRODUCT" ]; then
    version="$RELEASE_VERSION"
  fi
  if [ -z "$version" ]; then
    version="$(newest_release "$repo" "$prefix")" ||
      die "couldn't find a published $product release in $repo: pass --version X.Y.Z"
  fi
  check_version
}

# check_version: the caller's version, a release's (X.Y.Z or X.Y.Z-rc.N),
# without the v in front if it had one.
check_version() {
  version="${version#v}"
  local version_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.(0|[1-9][0-9]*))?$'
  [[ "$version" =~ $version_re ]] || die "not a release version: $version (X.Y.Z or X.Y.Z-rc.N)"
}

# fetch_release BASE PRODUCT VERSION REPO: the package, the install
# repository's tree at the release's tag, which is write-once (a release
# manager pushes it once the publish workflow has checked it against the
# release's signed manifest), in BASE/releases/<owner>/<repo>/v<version>. Kept
# as downloaded, so a rerun of the same release reuses it; nothing runs in it.
# Keyed by the repository too: another FIRESIDE_INSTALL_REPO's v<version> is
# another package. Sets the caller's dir.
fetch_release() {
  local base="$1" product="$2" version="$3" repo="$4"
  local releases="$base/releases/${repo#https://github.com/}"
  local tag
  tag="$(tag_prefix "$product")$version"
  dir="$releases/v$version"
  if [ ! -f "$dir/fireside-release.json" ]; then
    say "downloading Fireside $product v$version from $repo"
    mkdir -p "$releases"
    local tmp
    tmp="$(mktemp -d "$releases/.v$version.XXXXXX")"
    curl -fsSL "$repo/archive/refs/tags/$tag.tar.gz" | tar -xz -C "$tmp" --strip-components=1 ||
      { rm -rf "$tmp"; die "couldn't download $tag from $repo (is it a published release?)"; }
    rm -rf "$dir"
    mv "$tmp" "$dir"
  fi
  # The package is this release of the product, not another.
  is_release "$dir/fireside-release.json" "$product" "$version" ||
    die "$dir/fireside-release.json isn't Fireside $product $version; remove $dir and run this again"
}

# The runtime on this machine: the gcp release's infra/local/run.sh, run where
# it was downloaded, with the release's signed manifest. run.sh's files share
# FIRESIDE_HOME with this script's under other names (run.sh: config, key*,
# keyless, work*, jobs, state; this script: gcp, aws, local, bin,
# terraform-plugin-cache).
install_local() {
  local version="$1" repo="$2" home="$3" dir
  shift 3
  # The workload and the port come from the options alone, never from
  # WORKLOAD or API_PORT in your shell (names other programs use too), so an
  # upgrade keeps the installed runtime's.
  local account='' key_var="${FIREWORKS_API_KEY_VAR:-FIREWORKS_API_KEY}" key_opt='' workload='' port=''
  local source='' service_account=''
  local opt value
  while [ $# -gt 0 ]; do
    case "$1" in
      --*=*)
        opt="${1%%=*}" value="${1#*=}"
        shift
        ;;
      --fireworks-account | --api-key-var | --workload | --api-port | --key-source | --fireworks-service-account)
        [ $# -ge 2 ] || die "$1 needs a value"
        opt="$1" value="$2"
        shift 2
        ;;
      *) die "local: unknown argument $1 (local --help lists the options)" ;;
    esac
    case "$opt" in
      --fireworks-account) account="$value" ;;
      --api-key-var) key_var="$value" key_opt=1 ;;
      --workload) workload="$value" ;;
      --api-port) port="$value" ;;
      --key-source) source="$value" ;;
      --fireworks-service-account) service_account="$value" ;;
      *) die "local: unknown option $opt (local --help lists the options)" ;;
    esac
  done

  # All checked before anything is downloaded or started.
  [ -n "$account" ] || die "which Fireworks account? Pass --fireworks-account <account-id>"
  local account_re='^[A-Za-z0-9._-]+$' name_re='^[A-Za-z_][A-Za-z0-9_]*$'
  [[ "$account" =~ $account_re ]] || die "--fireworks-account $account is not an account id"
  if [[ ! "$key_var" =~ $name_re ]]; then
    [ -z "$key_opt" ] || die "--api-key-var $key_var is not a variable name"
    die "FIREWORKS_API_KEY_VAR=$key_var, from your environment, is not a variable name: set it to the name of the exported variable that holds your API key, or unset it"
  fi
  # The key source: the option's, else the installed runtime's (run.sh's
  # keyless.env, once runtime.env names its folder; run.sh keeps it too), else
  # your API key. Checked here before anything is downloaded: its form, the
  # API key or the service account it needs, the tool on your PATH, root and
  # FIREWORKS_BASE_URL. run.sh checks the rest (your sign-in, the service
  # account's account, paths, proxies, the scheduler) before it pulls
  # anything.
  local effective="$source" installed_source=''
  if grep -qs '^KEY_REFRESH=.' "$home/config/runtime.env"; then
    installed_source="$(sed -n 's/^KEY_SOURCE=//p' "$home/keyless/keyless.env" 2>/dev/null)" || installed_source=
  fi
  effective="${source:-${installed_source:-api-key}}"
  case "$effective" in
    api-key)
      [ -z "$service_account" ] || die "--fireworks-service-account is for a keyless key (--key-source gcloud:<service-account-email> or aws)"
      # Only the variable's name is passed on or printed, never its value (nor
      # traced: bash -x shows this test's word, not the key).
      [ -n "${!key_var:+set}" ] ||
        die "\$$key_var isn't set: export your Fireworks API key in it first (export $key_var=...), or name the variable that holds it with --api-key-var"
      ;;
    gcloud:?*@?*.iam.gserviceaccount.com | aws)
      [ -z "$key_opt" ] || die "--api-key-var is for --key-source api-key: a keyless key ($effective) needs no API key"
      [ "$(id -u)" != 0 ] || die "--key-source $effective as root: run this as yourself, whose sign-in mints the keys and who runs their renewal"
      if [ -z "$service_account" ] && [ -z "$installed_source" ]; then
        die "--key-source $effective needs --fireworks-service-account: the Fireworks service account (role user) whose keys your account's workload identity binding mints for your identity (docs/install-paths.md, Keyless)"
      fi
      case "$effective" in
        aws) command -v aws >/dev/null || die "--key-source aws needs the AWS CLI on your PATH" ;;
        *) command -v gcloud >/dev/null || die "--key-source $effective needs gcloud on your PATH (https://cloud.google.com/sdk/docs/install)" ;;
      esac
      [ -z "${FIREWORKS_BASE_URL:-}" ] ||
        die "--key-source $effective: the Gateway API then takes firectl sign-in tokens, which the runtime checks with Fireworks itself, not through FIREWORKS_BASE_URL: unset it"
      ;;
    *) die "--key-source must be api-key, gcloud:<service-account-email> or aws, not $effective" ;;
  esac
  case "$workload" in
    '' | both | training | batch) ;;
    *) die "--workload must be both, training or batch, not $workload" ;;
  esac
  # A runtime keeps the workload it was installed with (one from before
  # workloads runs training).
  local had=''
  if [ -f "$home/config/runtime.env" ] && had="$(sed -n 's/^WORKLOAD=//p' "$home/config/runtime.env" 2>/dev/null)"; then
    had="${had:-training}"
  fi
  if [ -n "$workload" ] && [ -n "$had" ] && [ "$workload" != "$had" ]; then
    die "the runtime on this machine was installed for --workload $had, and a runtime keeps its workload: leave out --workload to upgrade it, or install another runtime for $workload with its own NAME, FIRESIDE_HOME and --api-port"
  fi
  local timeout="${FIRESIDE_START_TIMEOUT:-300}"
  case "$timeout" in
    '' | *[!0-9]* | ???????*) die "FIRESIDE_START_TIMEOUT must be a number of seconds, not $timeout" ;;
  esac
  if [ -z "$port" ]; then
    # The installed runtime's port, so an upgrade keeps the address clients have.
    port="$(sed -n 's/^API_PUBLIC_URL=.*:\([0-9][0-9]*\)$/\1/p' "$home/config/runtime.env" 2>/dev/null)" || port=
    port="${port:-8443}"
  fi
  case "$port" in
    '' | 0* | *[!0-9]*) die "--api-port must be a port number, not $port" ;;
  esac
  if [ "${#port}" -gt 5 ] || [ "$port" -gt 65535 ]; then die "--api-port must be a port number, not $port"; fi
  # The upgrade command repeats your settings, as you gave them.
  local name='' upgrade_env='' key_flag='' var
  if [ -n "${NAME:-}" ]; then name="NAME=$(printf %q "$NAME") "; fi
  for var in NAME FIRESIDE_HOME ARTIFACT_ROOT MAX_CONCURRENT DATASET_DIRS FIREWORKS_BASE_URL FIRESIDE_INSTALL_REPO; do
    if [ -n "${!var:-}" ]; then upgrade_env="$upgrade_env$var=$(printf %q "${!var}") "; fi
  done
  if [ "$effective" != api-key ]; then
    key_flag=" --key-source $effective"
  elif [ "$key_var" != FIREWORKS_API_KEY ]; then
    key_flag=" --api-key-var $key_var"
  fi

  for c in curl tar; do
    command -v "$c" >/dev/null || die "needs $c"
  done
  # A release you name is an argument, checked here; otherwise pick_version,
  # which may ask GitHub, picks one after this machine's checks.
  local asked="$version"
  if [ -n "$asked" ]; then check_version; fi
  if ! command -v docker >/dev/null; then
    case "$(uname -s)" in
      Darwin) die "needs Docker: install Docker Desktop (https://docs.docker.com/desktop/setup/install/mac-install/), start it, and run this again" ;;
      *) die "needs Docker: install Docker Engine (https://docs.docker.com/engine/install/) and run this again" ;;
    esac
  fi
  # docker info's error names the daemon it tried (your Docker context's, or
  # DOCKER_HOST's), so it goes above the advice; its warnings when it reaches
  # one don't.
  local err
  if ! err="$(docker info 2>&1 >/dev/null </dev/null)"; then
    if [ -n "$err" ]; then printf '%s\n' "$err" >&2; fi
    case "$(uname -s)" in
      Darwin) die "Docker isn't running (docker info, above): start Docker Desktop, wait until it says it is running, and run this again; if docker info names another Docker's socket (colima, OrbStack), start that one, or use Docker Desktop's (docker context use desktop-linux)" ;;
      *) die "can't reach the Docker daemon (docker info, above): start it (sudo systemctl start docker) and make sure your user may use it (the docker group), then run this again" ;;
    esac
  fi
  # run.sh gives the runtime the daemon's socket at /var/run/docker.sock,
  # which a rootless daemon doesn't serve (its socket is your user's), and
  # under userns-remap its containers' users, root included, are other ids on
  # this machine, which may neither use that socket nor own your files: the
  # runtime couldn't start there, and only after the images are pulled.
  case "$(docker info --format '{{.SecurityOptions}}' 2>/dev/null </dev/null)" in
    *name=rootless*) die "this Docker daemon is rootless, which the local runtime doesn't support yet (it reaches the daemon at /var/run/docker.sock): use Docker Engine's system daemon, with your user in the docker group, or Docker Desktop, and run this again" ;;
    *name=userns*) die "this Docker daemon remaps containers' users (userns-remap in its daemon.json), which the local runtime doesn't support yet (its containers use the daemon's socket and own files in FIRESIDE_HOME as their own users): use a Docker daemon without userns-remap, and run this again" ;;
  esac
  # run.sh reads the manifest with python3. macOS's /usr/bin/python3 is a stub
  # until the developer tools are installed, and fails until their license is
  # accepted: what it says goes above the advice.
  if ! python3 -I -c pass >/dev/null </dev/null; then
    die "needs a working python3, which reads the release manifest (its error above; on macOS without the developer tools: xcode-select --install)"
  fi
  # The Gateway API's port: the installed runtime's own (docker port), or one
  # nothing on this machine answers on. run.sh publishes it last, after the
  # switch-over, so a port another program holds would stop the start there,
  # with the multi-GB pull done and the old runtime gone. curl's 7 is a refused
  # connection; any other outcome is a listener. -q, first, keeps your curl
  # config (~/.curlrc) out: its headers or credentials would go to whatever
  # holds the port, and some of its settings (proto = "=https", interface)
  # would make a free port look taken.
  local published probe=0
  published="$(docker port "${NAME:-fireside}" 8080/tcp 2>/dev/null </dev/null)" || published=
  if ! grep -qx "127.0.0.1:$port" <<<"$published"; then
    curl -q -s --noproxy 127.0.0.1 -o /dev/null --max-time 3 "http://127.0.0.1:$port/" </dev/null || probe=$?
    [ "$probe" -eq 7 ] ||
      die "127.0.0.1:$port, the Gateway API's port, is in use by another program on this machine: stop it, or give the runtime another port with --api-port PORT"
  fi

  # local/ ships in the gcp release's tree (ci/release_packages.py).
  pick_version gcp "$repo"
  private_home "$home"
  fetch_release "$home/local" gcp "$version" "$repo"
  local run_sh="$dir/local/infra/local/run.sh"
  if [ ! -x "$run_sh" ]; then
    [ -n "$asked" ] ||
      die "Fireside v$version, the newest gcp release, has no local runtime (its release tree has no local/): ask your Fireworks contact for the local runtime"
    die "Fireside v$version has no local runtime (its release tree has no local/): it is from before the local install, so leave out --version for the newest release"
  fi
  # Going back: a runtime that runs every job as uid 10001 (JOB_USER in its
  # runtime.env) has handed the jobs' files to that uid, and a start of such a
  # release that stopped partway through the hand-over has begun to (run.sh's
  # config/handing-over, there until a start finishes it). A release from
  # before that, whose run.sh has no JOB_USER line, runs each job as its
  # image's user (the training image's uid 1000), who on Linux can no longer
  # write them. Docker Desktop on a Mac maps ownership, so it is refused on
  # Linux only.
  if [ "$(uname -s)" = Linux ] && ! grep -q '^JOB_USER=.' "$run_sh"; then
    local state='' ran at='' back='a release that does (leave out --version for the newest)' digit_re='^[0-9]'
    if grep -qs '^JOB_USER=.' "$home/config/runtime.env"; then
      state="$home/config/runtime.env"
    elif grep -qs '^JOB_USER=.' "$home/config/handing-over"; then
      state="$home/config/handing-over"
    fi
    if [ -n "$state" ]; then
      ran="$(sed -n 's/^FIRESIDE_RELEASE_VERSION=//p' "$state")"
      if [[ "$ran" =~ $digit_re ]]; then at=" (v$ran)" back="v$ran or a later release"; fi
      case "$state" in
        */runtime.env) die "the runtime on this machine$at runs every job as uid 10001 and has handed the jobs' files to it, and Fireside v$version is from before that: it runs each job as its image's user, who on Linux can no longer write them. Install $back, or v$version as another runtime with its own NAME, FIRESIDE_HOME, --api-port and ARTIFACT_ROOT (unset, or a folder of its own)" ;;
        *) die "a start on this machine$at began to hand the jobs' files to uid 10001, the user its release runs every job as, and stopped before it finished, and Fireside v$version is from before that: it runs each job as its image's user, who on Linux can no longer write the files handed over. Install $back to finish it, or v$version as another runtime with its own NAME, FIRESIDE_HOME, --api-port and ARTIFACT_ROOT (unset, or a folder of its own)" ;;
      esac
    fi
  fi
  # Keyless needs a release whose run.sh renews the key (its KEYLESS_DIR
  # line). One from before it would leave the renewal of a keyless runtime
  # running beside its own key, or the one a keyless start that didn't
  # finish left (keyless/ while runtime.env doesn't name it).
  if ! grep -q '^KEYLESS_DIR=' "$run_sh"; then
    if [ -d "$home/keyless" ]; then
      grep -qs '^KEY_REFRESH=.' "$home/config/runtime.env" ||
        die "a keyless start on this machine stopped before it switched over and left its key's renewal ($home/keyless), which Fireside v$version, from before keyless, would leave installed: run this with --key-source api-key and the release you run (it removes the renewal) first, or install a later release"
      die "the runtime on this machine has a keyless key ($home/keyless), and Fireside v$version is from before keyless: go back to your API key with the release you run (--key-source api-key) first, or install a later release"
    fi
    [ "$effective" = api-key ] ||
      die "Fireside v$version is from before keyless keys (--key-source $effective): leave out --version for the newest release"
  fi
  # run.sh starts only images the manifest's signature (the bundle beside it)
  # covers.
  local manifest="$dir/sbom/fireside-release.json"
  if [ ! -f "$manifest" ] || [ ! -f "$manifest.sigstore.json" ]; then
    die "$dir has no signed release manifest ($manifest and its .sigstore.json); remove $dir and run this again"
  fi
  is_release "$manifest" gcp "$version" || die "$manifest isn't Fireside gcp $version; remove $dir and run this again"

  # The release's images only, checked against the release's signer and
  # pulled with a token your API key gets from Fireworks (FIREWORKS_BASE_URL,
  # if you set it) and Google, for the release registry the release's run.sh
  # names: an image, signer, registry or endpoint setting left in your shell
  # would be refused, change what is checked, or send your key or token
  # elsewhere (FIREWORKS_API_URL often names another Fireworks API). WORKLOAD
  # and API_PORT are the options' (above).
  unset RELEASE_JOB_IMAGE RELEASE_REGISTRY FIRESIDE_REGISTRY_ROLE_ARN FIRESIDE_RELEASE_REGISTRY RUNTIME_IMAGE \
    JOB_IMAGE BATCH_JOB_IMAGE ALLOW_UNSIGNED_IMAGES RELEASE_SIGNING_DIR IMAGE_TRUSTED_ROOT FIREWORKS_API_URL GOOGLE_STS_URL \
    WORKLOAD KEY_SOURCE FIREWORKS_SERVICE_ACCOUNT API_AUTH_ROLE
  if [ -n "$workload" ]; then export WORKLOAD="$workload"; fi
  # The key source as the options give it; run.sh keeps the installed one.
  if [ -n "$source" ]; then export KEY_SOURCE="$source"; fi
  if [ -n "$service_account" ]; then export FIREWORKS_SERVICE_ACCOUNT="$service_account"; fi
  export FIRESIDE_HOME="$home" RELEASE_MANIFEST="$manifest" FIRESIDE_REGISTRY_AUTH=api-key \
    FIREWORKS_ACCOUNT_ID="$account" FIREWORKS_API_KEY_VAR="$key_var" API_PORT="$port" API_TLS=self
  say "starting Fireside v$version on this machine"
  # Piped into bash, stdin is the script: nothing run.sh starts may read it.
  "$run_sh" start </dev/null || die "the runtime didn't start (above); fix that and run this again"

  # Ready once the API answers (a first start sets up Temporal first), any
  # HTTP status, 401 included: nothing is sent (-q: nor what your curl config
  # adds), and never through a proxy. The link alone doesn't say so, since an
  # upgrade keeps the runtime's certificate. A runtime that stopped or
  # restarted since it started won't serve; its logs say why. The timeout is
  # wall time, probes included.
  local link state deadline
  say "waiting for the runtime's API on https://127.0.0.1:$port (up to ${timeout}s; a first start sets up its database before it serves)"
  deadline=$(($(date +%s) + timeout))
  until curl -q -ks --noproxy 127.0.0.1 -o /dev/null --max-time 5 "https://127.0.0.1:$port/v1/runtime" </dev/null &&
    link="$("$run_sh" pair </dev/null 2>/dev/null)"; do
    state="$(docker inspect --type container --format '{{.State.Running}} {{.RestartCount}}' "${NAME:-fireside}" 2>/dev/null </dev/null)" || state=''
    if [ -n "$state" ] && [ "$state" != "true 0" ]; then
      docker logs --tail 20 "${NAME:-fireside}" </dev/null >&2 || true
      die "the runtime stopped after it started (its last logs above; all of them: $run_sh logs)"
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      docker logs --tail 20 "${NAME:-fireside}" </dev/null >&2 || true
      die "the runtime started but doesn't serve its API after ${timeout}s; its logs: $run_sh logs"
    fi
    sleep 3
  done

  local installed run keyless='' who='an admin'
  installed="$(sed -n 's/^WORKLOAD=//p' "$home/config/runtime.env" 2>/dev/null)" || installed=
  run="$name$(printf %q "$run_sh")"
  if [ "$effective" != api-key ]; then
    if grep -qx 'API_AUTH_ROLE=member' "$home/config/runtime.env" 2>/dev/null; then who='a member'; fi
    keyless="
Its key is keyless ($effective), renewed every minute ($run status). The
Gateway API takes the account's sign-in instead of API keys: firectl signin,
as $who of $account.
"
  fi
  cat <<EOF

Fireside v$version runs on this machine (workload ${installed:-training}), its Gateway API on https://127.0.0.1:$port.
$keyless
$link

  status:   $run status
  logs:     $run logs
  stop:     $run stop   (running jobs keep running; docker start ${NAME:-fireside} starts it again)
  pair:     $run pair
  upgrade:  curl -fsSL https://raw.githubusercontent.com/${repo#https://github.com/}/main/install.sh |
              ${upgrade_env}bash -s -- local --fireworks-account $account$key_flag
            (--version X.Y.Z installs that release)
EOF
}

# Everything runs from here, called on the last line: a download cut short
# runs nothing.
main() {
  local target=gcp version="${FIRESIDE_VERSION:-}" args=()
  # Where to install: the first word, before any flag.
  case "${1:-}" in
    gcp | aws | local)
      target="$1"
      shift
      ;;
    help)
      usage
      return 0
      ;;
    "" | -*) ;;
    *) die "unknown target: $1 (gcp, aws or local, before any flag; help lists them)" ;;
  esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --version)
        [ $# -ge 2 ] || die "--version needs a release, X.Y.Z"
        version="$2"
        shift 2
        ;;
      --version=*)
        version="${1#--version=}"
        shift
        ;;
      *)
        args+=("$1")
        shift
        ;;
    esac
  done
  if [ "$target" = local ]; then
    # No release needed to read the options.
    case " ${args[*]-} " in
      *" -h "* | *" --help "*)
        local_usage
        return 0
        ;;
    esac
  fi
  local repo="${FIRESIDE_INSTALL_REPO:-https://github.com/fw-ai-external/fireside-install}"
  local repo_re='^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+$'
  [[ "$repo" =~ $repo_re && "${repo##*/}" != . && "${repo##*/}" != .. ]] ||
    die "FIRESIDE_INSTALL_REPO must be https://github.com/<owner>/<repo>, not $repo"
  local home="${FIRESIDE_HOME:-$HOME/.fireside}"
  if [ "$target" = local ]; then
    install_local "$version" "$repo" "$home" ${args[@]+"${args[@]}"}
    return
  fi
  local cli=gcloud cli_help=https://cloud.google.com/sdk/docs/install
  [ "$target" = gcp ] || { cli=aws; cli_help=https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html; }
  for c in curl tar "$cli"; do
    command -v "$c" >/dev/null || die "needs $c$([ "$c" = "$cli" ] && echo ": $cli_help")"
  done

  pick_version "$target" "$repo"
  local dir
  make_home "$home"
  fetch_release "$home/$target" "$target" "$version" "$repo"
  [ -x "$dir/$target/examples/quickstart/install.sh" ] ||
    die "$dir/$target/examples/quickstart/install.sh is missing (a package from before the one-line installer?): remove $dir and run this again"

  local terraform_min=1.9.0
  [ "$target" = gcp ] || terraform_min=1.10.0
  ensure_terraform "$home" "$terraform_min"

  # Each run works in its own copy, so no terraform.tfvars from an earlier run
  # here shadows the settings saved with the state (another machine may have
  # changed them since): the quickstart starts from the state's copy. The
  # copy stays, with what the run wrote (fireside-ca.pem, a stopped apply's
  # settings), and the commands the run prints point into it.
  mkdir -p "$home/$target/runs"
  local run
  run="$(mktemp -d "$home/$target/runs/$(date -u +%Y%m%dT%H%M%SZ)-v$version.XXXXXX")"
  cp -R "$dir/." "$run/"
  local quickstart="$run/$target/examples/quickstart"

  # One provider cache for every run: Terraform links the providers into each
  # run's .terraform instead of copying them, so runs don't pile up copies.
  # A cache you set (TF_PLUGIN_CACHE_DIR, or plugin_cache_dir in your CLI
  # configuration) is left alone. The cache isn't safe for two inits at once:
  # run one install at a time on a machine.
  local cli_config="${TF_CLI_CONFIG_FILE:-$HOME/.terraformrc}"
  if [ -z "${TF_PLUGIN_CACHE_DIR:-}" ] && ! grep -qs '^[[:space:]]*plugin_cache_dir' "$cli_config"; then
    TF_PLUGIN_CACHE_DIR="$home/terraform-plugin-cache"
    mkdir -p "$TF_PLUGIN_CACHE_DIR"
    export TF_PLUGIN_CACHE_DIR
  fi

  # Piped into bash, stdin is the script; Terraform's prompts read the terminal.
  if [ ! -t 0 ] && { true </dev/tty; } 2>/dev/null; then
    exec </dev/tty
  fi
  say "installing from $quickstart"
  exec "$quickstart/install.sh" ${args[@]+"${args[@]}"}
}

main "$@"
