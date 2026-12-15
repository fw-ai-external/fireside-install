#!/bin/bash
# Prints the "Open in Cloud Shell" link for a release: Cloud Shell clones the
# repository at the release's tag, opens this directory and starts
# cloudshell-tutorial.md, which applies the quickstart with the user's own
# credentials and its state in their project (design §4.3 item 4).
#
#   cloudshell-link.sh <github-or-bitbucket-repo-url> <tag> [<dir>]
#
# <dir> is this directory's path in that repository: cd_rom/infra/gcp/quickstart
# here, gcp/examples/quickstart in a release's Terraform package
# (fireside-infra-gcp-<ver>.tar.gz) published as its own repository.
#
# Cloud Shell clones only public GitHub and Bitbucket repositories, and opens
# one from outside Google in a temporary home without the user's credentials.
set -euo pipefail
[ $# -eq 2 ] || [ $# -eq 3 ] || { echo "usage: $0 <repo-url> <tag> [<dir>]" >&2; exit 2; }
repo="$1" tag="$2" dir="${3:-cd_rom/infra/gcp/quickstart}"
[[ "$repo" =~ ^https://(github\.com|bitbucket\.org)/[A-Za-z0-9_./-]+$ ]] ||
  { echo "repo must be https://github.com/... or https://bitbucket.org/..., got $repo" >&2; exit 1; }
[[ "$tag" =~ ^[A-Za-z0-9~_./:-]+$ ]] || { echo "not a tag: $tag" >&2; exit 1; }
[[ "$dir" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ && "$dir" != *..* ]] || { echo "not a relative directory: $dir" >&2; exit 1; }
# The values hold only characters Cloud Shell allows unescaped, except "/"
# and ":" in the repository URL, which go escaped.
enc() { local s="${1//:/%3A}"; printf '%s' "${s//\//%2F}"; }
echo "https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=$(enc "$repo")&cloudshell_git_branch=$(enc "$tag")&cloudshell_workspace=$(enc "$dir")&cloudshell_tutorial=cloudshell-tutorial.md&show=ide%2Cterminal"
