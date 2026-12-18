#!/bin/bash
# Fireside in one command (docs/install-paths.md):
#
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- gcp --project <project> --fireworks-account <account>
#   curl -fsSL https://raw.githubusercontent.com/fw-ai-external/fireside-install/main/install.sh |
#     bash -s -- aws --region us-east-1 --fireworks-account <account>
#
# The first word says where the runtime goes: gcp or aws (local isn't
# published yet). Without one it is gcp, so commands from before the word
# keep working.
#
# The install repository holds each release's Terraform package as its tree
# at a tag: gcp's at vX.Y.Z, aws's at aws/vX.Y.Z. The script on its main
# installs the newest release of either; the one at a release's tag
# (.../fireside-install/refs/tags/aws/v0.2.0/install.sh) installs that release
# of that product by default. It downloads the package into
# ~/.fireside/<target>/releases/<owner>/<repo>/v<version> (kept as downloaded),
# fetches a checksummed Terraform when yours is missing or too old (gcp: older
# than 1.9; aws: older than 1.10, for the S3 backend's lockfile), and
# runs the package's <target>/examples/quickstart/install.sh with your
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
# Settings (environment):
#   FIRESIDE_VERSION       the release to install, X.Y.Z    this script's release for
#                          (--version X.Y.Z does the same)  its product; the newest
#                                                           final release for the other
#   FIRESIDE_HOME          where packages and Terraform go  ~/.fireside
#   FIRESIDE_INSTALL_REPO  the install repository           https://github.com/fw-ai-external/fireside-install
#
# The release packaging (ci/release_packages.py) stamps the package's product
# and version below. Unstamped (from the repository) it looks up the newest
# release, like main's copy does for the other product.
set -euo pipefail

RELEASE_PRODUCT="gcp"
RELEASE_VERSION="0.1.6"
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

# Everything runs from here, called on the last line: a download cut short
# runs nothing.
main() {
  local target=gcp version="${FIRESIDE_VERSION:-}" args=()
  # Where to install: the first word, before any flag.
  case "${1:-}" in
    gcp | aws)
      target="$1"
      shift
      ;;
    local) die "local isn't in the install repository yet: ask your Fireworks contact for the local runtime" ;;
    "" | -*) ;;
    *) die "unknown target: $1 (gcp or aws, before any flag)" ;;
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
  local repo="${FIRESIDE_INSTALL_REPO:-https://github.com/fw-ai-external/fireside-install}"
  [[ "$repo" =~ ^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ && "${repo##*/}" != . && "${repo##*/}" != .. ]] ||
    die "FIRESIDE_INSTALL_REPO must be https://github.com/<owner>/<repo>, not $repo"
  # The product's tags in the install repository: gcp's are vX.Y.Z (from
  # before there was a second product), every other's <product>/vX.Y.Z.
  local tag_prefix="v"
  [ "$target" = gcp ] || tag_prefix="$target/v"
  local cli=gcloud cli_help=https://cloud.google.com/sdk/docs/install
  [ "$target" = gcp ] || { cli=aws; cli_help=https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html; }
  for c in curl tar "$cli"; do
    command -v "$c" >/dev/null || die "needs $c$([ "$c" = "$cli" ] && echo ": $cli_help")"
  done

  if [ -z "$version" ] && [ "$target" = "$RELEASE_PRODUCT" ]; then
    version="$RELEASE_VERSION"
  fi
  if [ -z "$version" ]; then
    version="$(newest_release "$repo" "$tag_prefix")" ||
      die "couldn't find a published $target release in $repo: pass --version X.Y.Z"
  fi
  version="${version#v}"
  [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.(0|[1-9][0-9]*))?$ ]] ||
    die "not a release version: $version (X.Y.Z or X.Y.Z-rc.N)"
  local home="${FIRESIDE_HOME:-$HOME/.fireside}"

  # The package: the install repository's tree at the release's tag, which is
  # write-once (a release manager pushes it once the publish workflow has
  # checked it against the release's signed manifest). Kept as downloaded, so
  # a rerun of the same release reuses it; nothing runs in it. Keyed by the
  # repository too: another FIRESIDE_INSTALL_REPO's v<version> is another package.
  local releases="$home/$target/releases/${repo#https://github.com/}"
  local dir="$releases/v$version" tag="$tag_prefix$version"
  if [ ! -f "$dir/fireside-release.json" ]; then
    say "downloading Fireside $target v$version from $repo"
    mkdir -p "$releases"
    local tmp
    tmp="$(mktemp -d "$releases/.v$version.XXXXXX")"
    curl -fsSL "$repo/archive/refs/tags/$tag.tar.gz" | tar -xz -C "$tmp" --strip-components=1 ||
      { rm -rf "$tmp"; die "couldn't download $tag from $repo (is it a published release?)"; }
    rm -rf "$dir"
    mv "$tmp" "$dir"
  fi
  # The package is this release of the target's product, not another.
  if ! grep -Eq "\"product\": *\"$target\"" "$dir/fireside-release.json" ||
    ! grep -Eq "\"version\": *\"${version//./\\.}\"" "$dir/fireside-release.json"; then
    die "$dir/fireside-release.json isn't Fireside $target $version; remove $dir and run this again"
  fi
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
