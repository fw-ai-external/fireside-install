#!/bin/bash
# identity-token.sh: the keyless local runtime's identity (run.sh start with
# KEY_SOURCE=gcloud:<service-account-email> or aws). Prints a token from your
# own cloud sign-in, audience WIF_AUDIENCE, for the shared fetch-api-key.sh to
# exchange for a short-lived Fireworks key, as a VM's identity-token.sh does
# with the VM's identity:
#
#   gcloud:<service-account-email>  a Google ID token for that service
#       account, through impersonation with your gcloud sign-in, the account
#       start recorded (GCLOUD_ACCOUNT): you need
#       roles/iam.serviceAccountTokenCreator on it (gcloud gets an access token
#       for it first, then the ID token). --include-email:
#       Fireworks' google preset matches the account's verified email. It
#       lives an hour, the most Fireworks accepts; gcloud mints no shorter one.
#   aws  an STS web identity token for the role of your AWS CLI session
#       (AWS_PROFILE, AWS_REGION: GetWebIdentityToken is regional only).
#       The role needs sts:GetWebIdentityToken, with outbound identity
#       federation on in the account. It lives five minutes.
#
# GCLOUD and AWS_CLI name the tool as start found it on your PATH (a launchd
# agent or a systemd user unit has a shorter one). The token goes to stdout
# only: never argv, the environment or a log; the tools' own messages go to a
# file in TMPDIR (fetch-api-key.sh's scratch), and only their last line is
# printed. stdin is /dev/null, and refresh-key.sh runs this with terminal
# reads and writes failing (SIGTTIN and SIGTTOU ignored): a tool that would
# ask for a password or an MFA code fails instead of waiting.
set -euo pipefail
: "${KEY_SOURCE:?}" "${WIF_AUDIENCE:?}"
umask 077
err="$(mktemp)"
trap 'rm -f "$err"' EXIT
case "$KEY_SOURCE" in
  gcloud:?*@?*)
    sa="${KEY_SOURCE#gcloud:}"
    account=()
    if [ -n "${GCLOUD_ACCOUNT:-}" ]; then account=(--account="$GCLOUD_ACCOUNT"); fi
    if ! "${GCLOUD:-gcloud}" auth print-identity-token ${account[@]+"${account[@]}"} --impersonate-service-account="$sa" \
      --audiences="$WIF_AUDIENCE" --include-email --verbosity=error </dev/null 2>"$err"; then
      echo "gcloud could not get an ID token for $sa: $(grep . "$err" | tail -n 1). Are you signed in to gcloud (gcloud auth login), and may you impersonate $sa (roles/iam.serviceAccountTokenCreator on it)?" >&2
      exit 1
    fi
    ;;
  aws)
    : "${AWS_REGION:?}"
    if ! "${AWS_CLI:-aws}" sts get-web-identity-token --region "$AWS_REGION" --endpoint-url "https://sts.$AWS_REGION.amazonaws.com" \
      --audience "$WIF_AUDIENCE" --signing-algorithm RS256 --duration-seconds 300 \
      --query WebIdentityToken --output text </dev/null 2>"$err"; then
      if grep -qi "invalid choice" "$err"; then
        echo "your AWS CLI has no 'sts get-web-identity-token': update it" >&2
      else
        echo "sts:GetWebIdentityToken failed: $(grep . "$err" | tail -n 1). Is your AWS session current (aws sso login), may its role call sts:GetWebIdentityToken, and is outbound identity federation on in its account?" >&2
      fi
      exit 1
    fi
    ;;
  *)
    echo "KEY_SOURCE must be gcloud:<service-account-email> or aws, not $KEY_SOURCE" >&2
    exit 1
    ;;
esac
