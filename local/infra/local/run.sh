#!/bin/bash
# The runtime host on a laptop: the same container and the same contract as a
# GCP or AWS VM (infra/common/runtime_host), with a folder instead of a
# work disk and a shell variable instead of a secret manager. The one-line
# install (infra/install.sh local, docs/install-paths.md) runs it from a
# release's install repository; it runs from a checkout too.
#
#   infra/local/run.sh start     write the configuration, start the runtime
#   infra/local/run.sh stop      stop it (running jobs keep their containers
#                                and are picked up again on the next start;
#                                the first start of a release that runs every
#                                job as uid 10001 is refused while an earlier
#                                release's training jobs run: see start below)
#   infra/local/run.sh logs      follow the runtime's logs
#   infra/local/run.sh status    the runtime's and the jobs' containers
#   infra/local/run.sh images    the runtime and job images start would run
#   infra/local/run.sh pair      with API_TLS=self: the link (address and
#                                certificate pin) a client connects with;
#                                pair --pem prints the certificate
#   infra/local/run.sh refresh   keyless (below): renew the key now
#   infra/local/run.sh refresh-off  keyless: remove the key's renewal
#
# Settings (environment):
#   RELEASE_MANIFEST       a release's fireside-release.json (a file): the
#                          images come from it (docs/release-manifest.md)    unset
#                          and are checked against its signature beside it
#                          (fireside-release.json.sigstore.json)
#   WORKLOAD               the jobs the runtime runs: training, batch or     the installed
#                          both, each with the manifest's job image for it   one, else both
#                          (job_images). Fixed at installation: a start      (without
#                          with another one is refused                       RELEASE_MANIFEST
#                                                                            or BATCH_JOB_IMAGE:
#                                                                            training)
#   RELEASE_JOB_IMAGE      with RELEASE_MANIFEST: one job image by name, for
#                          example fireside-bij, run as before workloads
#                          (the runtime's default, training); not with
#                          WORKLOAD                                           unset
#   RELEASE_REGISTRY       with RELEASE_MANIFEST: ecr pulls the release's
#                          copies in the release ECR (ecr_images) with a
#                          Fireworks OIDC token for FIREWORKS_ACCOUNT_ID,
#                          minted with your API key; needs the AWS CLI        unset (images)
#   FIRESIDE_REGISTRY_ROLE_ARN  with RELEASE_REGISTRY=ecr: the role the token
#                          is exchanged for          fireside-release-ecr-pull in the ECR's account
#   FIRESIDE_REGISTRY_AUTH api-key: start pulls the images from Fireworks'     unset (your own
#                          release registry by digest with a short-lived      Docker login)
#                          token your API key gets (registry-login.sh). Not
#                          with RELEASE_REGISTRY, whose ECR login is its own
#   FIRESIDE_RELEASE_REGISTRY  with FIRESIDE_REGISTRY_AUTH: Fireworks' release
#                          registry, <location>-docker.pkg.dev/<project>/<repository>,
#                          where the release workflow promotes a release's
#                          images (its variable of the same name). The token
#                          is for it alone, and every image must be a digest
#                          in it                     us-docker.pkg.dev/fw-fireside-images/fireside
#   RUNTIME_IMAGE          the Fireside runtime image (runtime/Dockerfile)    required without
#                                                                             RELEASE_MANIFEST
#   JOB_IMAGE              the customer-hosted job service image              required without
#                          (training with API_PORT: the baked training image  RELEASE_MANIFEST
#                          from the same fireside commit, or the API refuses
#                          training creates); with WORKLOAD=batch, the batch
#                          image
#   BATCH_JOB_IMAGE        with WORKLOAD=both: the batch image                required with it,
#                                                                             without RELEASE_MANIFEST
#   FIREWORKS_ACCOUNT_ID   your Fireworks account id                          required
#   KEY_SOURCE             where the jobs' Fireworks key comes from: api-key  the installed
#                          (your API key, copied in), or keyless from your    one, else api-key
#                          cloud sign-in, gcloud:<service-account-email> or
#                          aws (Keyless, below)
#   FIREWORKS_API_KEY_VAR  api-key: the shell variable holding your API key;
#                          only its name is kept (as in the Fireside apps)    FIREWORKS_API_KEY
#   FIREWORKS_SERVICE_ACCOUNT  keyless: the Fireworks service account whose   the installed
#                          keys the exchange mints, <id> or                   one; required
#                          accounts/<FIREWORKS_ACCOUNT_ID>/users/<id>         otherwise
#   API_AUTH_ROLE          keyless with API_PORT: who may call the API with   the installed
#                          a `firectl signin` token, member or admin          one, else member
#   FIRESIDE_HOME          where the configuration, key, jobs and work live   ~/.fireside
#   ARTIFACT_ROOT          where job records live                             $FIRESIDE_HOME/jobs
#   FIREWORKS_BASE_URL     a proxy or broker in front of the API              unset
#   MAX_CONCURRENT         jobs at once                                       2
#   NAME                   the runtime container's name (another container   fireside
#                          of that name is refused, never replaced)
#   API_PORT               serve the Gateway API on 127.0.0.1:<port>          unset (no API)
#   ALLOW_UNSIGNED_IMAGES  1: start images that are not from a signed release
#                          (development builds); see docs/supply-chain.md     unset
#   API_TLS                self: serve the API over TLS with a certificate
#                          the runtime makes and keeps; `run.sh pair` prints
#                          the link a client connects with                    unset (plain text)
#   DATASET_DIRS           folders, comma-separated, whose .jsonl files the
#                          API's datasets may name where they are (external_url);
#                          mounted read-only into the runtime and every job   unset
#
# A local ARTIFACT_ROOT is written by the runtime (the API's datasets) and by
# the jobs (their records and outputs). Every container that reaches it runs
# as one user, uid 10001 (JOB_USER below), whatever the job image's own user,
# so on Linux its files belong to that uid (Docker Desktop maps ownership on
# macOS). The root itself is that uid's and in your group: your group and
# others keep the read and search they had (a root you made 0700 stays closed
# to others), never write, and your group can always search it, as start's
# check of the root needs (own_for_jobs). A job you submit by hand through the
# job image's `create` must run as that user too: docker run --user
# 10001:10001 ... It must be a folder of its own: never /, your home folder,
# FIRESIDE_HOME, or a folder above them; and inside FIRESIDE_HOME, which is
# yours alone (below), only the default, $FIRESIDE_HOME/jobs, whose files only
# you and the containers then reach: for another account to read the jobs'
# outputs, put the root outside FIRESIDE_HOME.
#
# FIRESIDE_HOME must be a folder of yours, and start makes it yours alone
# (0700), saying so if your group or others could reach it: it holds the
# copies of your API key, owned by uid 10001, which another account on this
# machine may hold. One they could reach that holds anything but Fireside's
# files, or nothing, is refused instead (make_home).
#
# DATASET_DIRS are only read, by the runtime and the jobs (uid 10001): on
# Linux their files must be readable by that uid (chmod -R a+rX, say). Each
# must be a folder of its own too: never /, your home folder, FIRESIDE_HOME, a
# folder above them, or a folder inside FIRESIDE_HOME (the key lives there).
#
# A job image runs on the Docker daemon's own platform when the manifest lists
# a build for it (images.<name>.platforms, or no list at all). On an arm64
# daemon (Apple silicon), one the manifest lists for linux/amd64 only (the
# training image, until a release builds it for arm64) is pulled for
# linux/amd64 and runs under Docker's emulation, more slowly; a later release
# with an arm64 build runs it natively, with no change to the installation.
# An image with neither build is refused.
#
# start changes nothing the running runtime uses until the new images are
# pulled and verified (stage) and, for a key that turns keyless, its renewal
# has run (first_renewal): a start that fails before its switch-over leaves
# it and its jobs as they were. Only the new runtime's docker run comes after
# that, and it fails on an API_PORT another program holds, which install.sh
# local checks before it downloads anything. The start that first hands the
# installation's files to JOB_USER (a new installation, or one an
# earlier release made) stops the running runtime first, refuses while jobs
# an earlier release started still run as their image's user (its training
# jobs), and starts the runtime again when it stops before it begins the
# hand-over, during the runtime's stop too (quiesce_for_job_user). Once it
# has begun, a start that stops (a failure, Ctrl-C) leaves that runtime
# stopped and says to run start again, which finishes the hand-over: an
# earlier release's runtime would start its jobs as their image's user, on
# files handed to uid 10001 (HANDING_OVER). For the same reason install.sh
# local refuses to go back to such a release then, as it does once the
# hand-over is done: $FIRESIDE_HOME/config/handing-over says it has begun,
# runtime.env's JOB_USER that it is done.
# FIRESIDE_REGISTRY_AUTH's login hands the Docker daemon a registry token, so
# it refuses a daemon reached over plain TCP (check_docker_endpoint).
#
# Keyless (KEY_SOURCE=gcloud:<service-account-email> or aws): no API key is
# kept on this machine. The jobs' key is a five-minute key of a Fireworks
# service account, which your own cloud sign-in mints the way a GCP or AWS VM
# mints its own (runtime_host's fetch-api-key.sh, docs/install-paths.md):
# gcloud:<sa> impersonates that Google service account with your gcloud
# sign-in for an ID token; aws takes your AWS CLI session's web identity
# token; Fireworks exchanges it, through the account's workload identity
# binding, for a key of FIREWORKS_SERVICE_ACCOUNT (role user: the release
# logins need more than inference-user). start mints one, with the same
# script and settings the renewals run (refresh-key.sh, keyless.env in
# $FIRESIDE_HOME/keyless), uses it for the release logins, and installs a
# renewal that runs as you every minute, waking with the machine: a launchd
# agent on a Mac, a systemd user timer on Linux (with linger, so it runs when
# you are logged out, as the runtime does). The key the runtime switches over
# to is the renewal's first run's, so a renewal that can't run stops the
# start before anything changes (first_renewal; on an upgrade of a keyless
# installation, whose renewal is in place, start mints a fresh key after the
# pulls and checks the renewal once the runtime runs). Each renewal renames
# the new key into KEY_DIR (and BATCH_KEY_DIR), 0444 and yours: FIRESIDE_HOME,
# yours alone, is what keeps other accounts out, and the renewal writes
# nothing when it is not. A renewal that fails leaves the key in place, which
# expires within five minutes: signing out of gcloud or AWS stops the runtime
# calling Fireworks. So does a sleep or a logout longer than that (Linux
# without linger is refused), and a job calling Fireworks then may fail. With
# API_PORT, nobody holds the runtime's key, so its API takes `firectl signin`
# tokens of any member of FIREWORKS_ACCOUNT_ID (API_AUTH=fireworks;
# API_AUTH_ROLE=admin: only its admins'), never API keys. `run.sh refresh` renews
# now, status shows the last renewal, a start with KEY_SOURCE=api-key goes
# back to your API key (and removes the renewal), and `run.sh refresh-off`
# removes the renewal alone.
set -euo pipefail

NAME="${NAME:-fireside}"
FIRESIDE_HOME="${FIRESIDE_HOME:-$HOME/.fireside}"
CONFIG_DIR="$FIRESIDE_HOME/config"
KEY_DIR="$FIRESIDE_HOME/key"
WORK_DIR="$FIRESIDE_HOME/work"
# WORKLOAD=both: the batch jobs get a key copy and a work folder of their
# own, as on a VM (runtime_host's both.sh), where the batch image's user is
# not the training image's.
BATCH_KEY_DIR="$FIRESIDE_HOME/key-batch"
BATCH_WORK_DIR="$FIRESIDE_HOME/work-batch"
# Keyless: the renewal's scripts and settings (refresh-key.sh). install.sh
# local reads this line, at the start of a line, in a release's run.sh: one
# without it has no keyless renewal, and going back to it from a keyless
# installation is refused.
KEYLESS_DIR="$FIRESIDE_HOME/keyless"
ARTIFACT_ROOT="${ARTIFACT_ROOT:-$FIRESIDE_HOME/jobs}"
FIRESIDE_RELEASE_REGISTRY="${FIRESIDE_RELEASE_REGISTRY:-us-docker.pkg.dev/fw-fireside-images/fireside}"
DATA_VOLUME="$NAME-temporal"
# The runtime container carries this label, its installation's configuration
# folder (path_id): start replaces, and stops for the hand-over, only a
# container named $NAME that is this installation's runtime (check_name).
RUNTIME_LABEL=fireside.runtime.config
# Set by check_name: this installation's configuration folder as the label
# holds it, and whether a container named $NAME is this installation's
# runtime.
RUNTIME_ID=
RUNTIME_PRESENT=
RUNTIME_UID=10001
# Every container that reads or writes this installation's files runs as
# this one user: the runtime (--user) and each job container (runtime.env's
# JOB_USER, which the runtime's job launcher passes as --user, whatever the
# job image's own user). Needs a runtime of the same release, one that reads
# JOB_USER. install.sh local reads this line, at the start of a line, in a
# release's run.sh: one without it is from before JOB_USER, and going back to
# it is refused on Linux.
JOB_USER="$RUNTIME_UID:$RUNTIME_UID"
# The label a runtime image carries when its job launcher runs every job as
# runtime.env's JOB_USER (runtime/Dockerfile). start runs no other runtime
# (check_runtime_job_user).
RUNTIME_JOB_USER_LABEL=fireside.runtime.job-user
# Set by pick_key_source: api-key, gcloud:<sa> or aws; for keyless, the
# service account (accounts/<account>/users/<id>), the API's sign-in role and
# the renewal's settings (keyless.env's other lines) and, on Linux, the bash
# its systemd unit runs (check_scheduler).
RUN_KEY_SOURCE=
RUN_SERVICE_ACCOUNT=
RUN_API_AUTH_ROLE=
KEYLESS_ENV=()
UNIT_BASH=
# Set only from RELEASE_MANIFEST (read_manifest), never from the shell: the
# release's version, and its job images this daemon runs under emulation
# (pulled for linux/amd64).
RELEASE_VERSION=
EMULATED_IMAGES=
# The workload start writes into runtime.env (pick_workload); empty for
# RELEASE_JOB_IMAGE, which runs one job image as before workloads.
RUN_WORKLOAD=
# The installed runtime's workload, release and jobs' user (runtime.env), if
# there is one.
INSTALLED_WORKLOAD=
INSTALLED_VERSION=
INSTALLED_JOB_USER=
# Set when start stopped the running runtime (quiesce_for_job_user), which
# on_exit starts again unless the start replaced it or had begun the
# hand-over (HANDING_OVER).
RUNTIME_STOPPED=
# Set once the start that first runs every job as JOB_USER begins to hand the
# files over (own_for_jobs), until it replaces the runtime. The runtime it
# stopped is an earlier release's: its jobs run as their image's user, who can
# no longer write what was handed over, so on_exit leaves it stopped, and says
# to run start again. That start is the first as JOB_USER too (runtime.env is
# not yet replaced), and finishes the hand-over.
HANDING_OVER=
# Keyless: set while the renewal start installed before its switch-over
# (first_renewal) is not yet the installation's, which on_exit then removes.
KEYLESS_FIRST=

die() { echo "run.sh: $*" >&2; exit 1; }

# Which jobs the runtime runs, and so which job images start needs. The
# runtime records its workload on its first start and exits on a later start
# with another one (runtime serve.go, keepWorkload), which Docker would
# restart forever. runtime.env records the installed one, so such a start is
# refused here, before anything changes. An installation from before
# workloads has no WORKLOAD line: it runs training, the runtime's default.
pick_workload() {
  local installed='' effective
  if [ -f "$CONFIG_DIR/runtime.env" ]; then
    installed="$(sed -n 's/^WORKLOAD=//p' "$CONFIG_DIR/runtime.env")"
    [ -n "$installed" ] || installed=training
    INSTALLED_VERSION="$(sed -n 's/^FIRESIDE_RELEASE_VERSION=//p' "$CONFIG_DIR/runtime.env")"
    INSTALLED_JOB_USER="$(sed -n 's/^JOB_USER=//p' "$CONFIG_DIR/runtime.env")"
  fi
  INSTALLED_WORKLOAD="$installed"
  case "${WORKLOAD:-}" in
    '' | training | batch | both) ;;
    *) die "WORKLOAD must be training, batch or both, not '$WORKLOAD'" ;;
  esac
  if [ -n "${RELEASE_MANIFEST:-}" ] && [ -n "${RELEASE_JOB_IMAGE:-}" ]; then
    [ -z "${WORKLOAD:-}" ] ||
      die "RELEASE_JOB_IMAGE and WORKLOAD can't be set together: WORKLOAD takes the job images RELEASE_MANIFEST's job_images names, RELEASE_JOB_IMAGE names one; unset one of them"
    effective=training
  elif [ -n "${WORKLOAD:-}" ]; then
    effective="$WORKLOAD"
    RUN_WORKLOAD="$WORKLOAD"
  elif [ -n "$installed" ]; then
    effective="$installed"
    RUN_WORKLOAD="$installed"
  elif [ -n "${RELEASE_MANIFEST:-}" ] || [ -n "${BATCH_JOB_IMAGE:-}" ]; then
    effective=both
    RUN_WORKLOAD=both
  else
    effective=training
    RUN_WORKLOAD=training
  fi
  if [ -n "$installed" ] && [ "$installed" != "$effective" ]; then
    die "this runtime was installed for WORKLOAD=$installed ($CONFIG_DIR/runtime.env), and a runtime's workload is fixed at installation: start it with WORKLOAD=$installed, or install another runtime for $effective with its own NAME, FIRESIDE_HOME and API_PORT"
  fi
  if [ "$effective" != both ] && [ -n "${BATCH_JOB_IMAGE:-}" ]; then
    die "BATCH_JOB_IMAGE is for WORKLOAD=both, and this start's workload is $effective: unset it"
  fi
}

# The images from a release manifest (docs/release-manifest.md): RUNTIME_IMAGE
# is images["fireside-runtime"].ref, and the job images are the ones the
# manifest's job_images names for the workload: JOB_IMAGE job_images.training
# (job_images.batch for WORKLOAD=batch) and, for both, BATCH_JOB_IMAGE
# job_images.batch. RELEASE_JOB_IMAGE names JOB_IMAGE instead. Each is
# repository@sha256:<digest> (with RELEASE_REGISTRY=ecr, ecr_images' copies of
# them in the release ECR). One set as well must be the manifest's, so a stale
# shell variable cannot mix releases. The workload's job images must each have
# a build this Docker daemon runs (see the top): EMULATED_IMAGES lists the ones
# it runs under emulation. $1 is the command, start or images (daemon_arch).
# A manifest it can't read stops it with the reason, and one without the
# workload's job image with the way out: another workload for a new runtime,
# the release it runs for an installed one, which keeps its workload.
read_manifest() {
  [ -n "${RELEASE_MANIFEST:-}" ] || return 0
  [ -f "$RELEASE_MANIFEST" ] || die "RELEASE_MANIFEST $RELEASE_MANIFEST is not a file"
  command -v python3 >/dev/null || die "reading RELEASE_MANIFEST needs python3"
  case "${RELEASE_REGISTRY:-}" in
    '' | ecr) ;;
    *) die "RELEASE_REGISTRY must be ecr or unset" ;;
  esac
  local refs runtime job batch arch=''
  if [ -z "${RELEASE_JOB_IMAGE:-}" ]; then arch="$(daemon_arch "$1")" || exit 1; fi
  # macOS's bash 3.2 reads this here-document as shell text, comments too: an
  # unpaired quote or parenthesis in it breaks the whole script there
  # (tests/test_bash32.py).
  refs="$(python3 -I - "$RELEASE_MANIFEST" "${RELEASE_REGISTRY:-}" "${RELEASE_JOB_IMAGE:-}" "$RUN_WORKLOAD" "$arch" \
    "$INSTALLED_WORKLOAD" "$INSTALLED_VERSION" <<'PY'
import json, re, sys
path, registry, job, workload, arch, installed, installed_version = sys.argv[1:8]
REF = re.compile(r"^[a-z0-9.-]+(:[0-9]+)?/[^@\s]+@sha256:[a-f0-9]{64}$")
ECR = re.compile(r"^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/")
section = "ecr_images" if registry == "ecr" else "images"
try:
    with open(path) as f:
        manifest = json.load(f)
    manifest["images"]
except (OSError, ValueError, KeyError, TypeError) as e:
    sys.exit(f"{path}: not a release manifest ({e!r})")
for key in ("images", section):
    if key in manifest and not isinstance(manifest[key], dict):
        sys.exit(f"{path}: not a release manifest: {key} is a {type(manifest[key]).__name__}, not image names and their refs")
images = manifest.get(section)
if images is None:
    hint = ": RELEASE_REGISTRY=ecr needs a release copied to the release ECR" if registry == "ecr" else ""
    sys.exit(f"{path}: has no {section}{hint}")


def ref_of(name):
    ref = images.get(name, {}).get("ref") if isinstance(images.get(name), dict) else None
    if not isinstance(ref, str) or not REF.match(ref):
        sys.exit(f"{path}: {section}[{name!r}].ref must be <registry-host>/<path>@sha256:<64 hex>, got {ref!r}; {section}: {sorted(images)}")
    if registry == "ecr" and not ECR.match(ref):
        sys.exit(f"{path}: {section}[{name!r}].ref is not in an ECR registry: {ref!r}")
    return ref


refs, emulated = [ref_of("fireside-runtime")], []
if job:
    refs.append(ref_of(job))
else:
    roles = manifest.get("job_images")
    roles = {} if roles is None else roles
    if not isinstance(roles, dict):
        sys.exit(f"{path}: not a release manifest: job_images is a {type(roles).__name__}, not job roles and their image names")
    platform = f"linux/{arch}"
    for role in ("training", "batch") if workload == "both" else (workload,):
        name = roles.get(role)
        if role in roles and (not isinstance(name, str) or not name):
            sys.exit(f"{path}: not a release manifest: job_images.{role} is {name!r}, not an image name")
        if not name:
            has = [r for r in ("training", "batch") if isinstance(roles.get(r), str) and roles.get(r)]
            if not has:
                sys.exit(f"{path}: has no job_images, so name its job image with RELEASE_JOB_IMAGE; {section}: {sorted(images)}")
            if installed:
                # A release version, not the unknown a manifest without one gave.
                known = installed_version if re.match(r"[0-9]", installed_version) else ""
                version = known or "X.Y.Z"
                at = f"v{known}, the release it runs" if known else "the release it runs"
                sys.exit(f"{path}: has no job_images.{role}, which this runtime runs: it was installed for WORKLOAD={workload}, which it keeps, and this release runs WORKLOAD={has[0]} only. Stay on {at} (install.sh local --version {version}, or RELEASE_MANIFEST set to that release) until a release has job_images.{role} again")
            sys.exit(f"{path}: has no job_images.{role}, which WORKLOAD={workload} runs: it runs WORKLOAD={has[0]} only (install.sh local --workload {has[0]})")
        ref = ref_of(name)
        refs.append(ref)
        # The builds in the image index, as the staging receipt recorded them
        # (under images, whichever section start pulls from); none listed:
        # pulled as it is.
        entry = manifest["images"].get(name)
        listed = entry.get("platforms") if isinstance(entry, dict) else None
        if not isinstance(listed, dict) or not listed or platform in listed:
            continue
        if arch == "arm64" and "linux/amd64" in listed:
            emulated.append(ref)
            print(f"run.sh: the release's {role} image {name} has no {platform} build: it is pulled for linux/amd64 and runs under Docker's emulation, more slowly, until a release builds it for {arch}", file=sys.stderr)
        else:
            sys.exit(f"{path}: the release's {role} image {name} has builds for {', '.join(sorted(listed))} only, none this Docker daemon ({platform}) runs, so it can't run WORKLOAD={workload}: pick another workload (WORKLOAD; install.sh local --workload)")
print(manifest.get("version", "unknown"))
print(" ".join(emulated))
for ref in refs:
    print(ref)
PY
)" || die "cannot read RELEASE_MANIFEST (above)"
  runtime="$(sed -n 3p <<<"$refs")"
  job="$(sed -n 4p <<<"$refs")"
  batch="$(sed -n 5p <<<"$refs")"
  [ -z "${RUNTIME_IMAGE:-}" ] || [ "$RUNTIME_IMAGE" = "$runtime" ] || die "RUNTIME_IMAGE ($RUNTIME_IMAGE) is not $RELEASE_MANIFEST's ($runtime): unset it"
  [ -z "${JOB_IMAGE:-}" ] || [ "$JOB_IMAGE" = "$job" ] || die "JOB_IMAGE ($JOB_IMAGE) is not $RELEASE_MANIFEST's job image ($job): unset it"
  [ -z "${BATCH_JOB_IMAGE:-}" ] || [ "$BATCH_JOB_IMAGE" = "$batch" ] || die "BATCH_JOB_IMAGE ($BATCH_JOB_IMAGE) is not $RELEASE_MANIFEST's batch image ($batch): unset it"
  RUNTIME_IMAGE="$runtime"
  JOB_IMAGE="$job"
  BATCH_JOB_IMAGE="$batch"
  RELEASE_VERSION="$(sed -n 1p <<<"$refs")"
  EMULATED_IMAGES="$(sed -n 2p <<<"$refs")"
  echo "release $RELEASE_VERSION: $RUNTIME_IMAGE, $JOB_IMAGE${BATCH_JOB_IMAGE:+, $BATCH_JOB_IMAGE}"
}

# The Docker daemon's architecture as image platforms name it (amd64, arm64),
# for $1, the command. start pulls and runs the images on that daemon, so one
# it can't reach stops it here, before anything changes, rather than a guess
# picking the builds. images only lists them: it takes this machine's
# architecture instead (uname -m), and says so.
daemon_arch() {
  local arch
  if [ "$1" = images ]; then
    arch="$(docker version --format '{{.Server.Arch}}' 2>/dev/null </dev/null)" || arch=
    if [ -z "$arch" ]; then
      arch="$(uname -m)"
      echo "run.sh: the Docker daemon is unreachable (docker version), so these are the images for this machine's architecture, $arch (uname -m); start needs the daemon" >&2
    fi
  else
    arch="$(docker version --format '{{.Server.Arch}}' </dev/null)" ||
      die "the Docker daemon is unreachable (docker version, above), and start pulls and runs the images there: start Docker (Docker Desktop, or the Docker service) and run this again"
    [ -n "$arch" ] || die "the Docker daemon didn't say its architecture (docker version), which picks the job images' builds"
  fi
  case "$arch" in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    *) echo "$arch" ;;
  esac
}

# What start runs, from the manifest or the shell.
check_images() {
  : "${RUNTIME_IMAGE:?set RUNTIME_IMAGE or RELEASE_MANIFEST}" "${JOB_IMAGE:?set JOB_IMAGE or RELEASE_MANIFEST}"
  if [ "$RUN_WORKLOAD" = both ]; then
    : "${BATCH_JOB_IMAGE:?WORKLOAD=both runs a batch image too: set BATCH_JOB_IMAGE or RELEASE_MANIFEST}"
  fi
}

# The same variables infra/common/runtime_host renders, into the staging
# folder (stage); switch_over moves them into CONFIG_DIR. The runtime, uid
# 10001, reads service.env through its mount of CONFIG_DIR (and the docker CLI
# it runs reads it for every job, --env-file), so both files are 0644 and
# CONFIG_DIR 0755 (switch_over), as on a VM, whatever your umask: neither
# holds a secret, and FIRESIDE_HOME is yours alone (make_home).
write_config() {
  : "${FIREWORKS_ACCOUNT_ID:?set FIREWORKS_ACCOUNT_ID}"
  case "$ARTIFACT_ROOT" in
    gs://* | s3://* | /*) ;;
    *) die "ARTIFACT_ROOT must be gs://..., s3://... or an absolute path" ;;
  esac
  mkdir -p "$CONFIG_DIR" "$WORK_DIR"
  if [ "$RUN_WORKLOAD" = both ]; then mkdir -p "$BATCH_WORK_DIR"; fi
  case "$ARTIFACT_ROOT" in /*) check_local_root ;; esac
  check_dataset_dirs
  {
    if [ -n "$RUN_WORKLOAD" ]; then echo "WORKLOAD=$RUN_WORKLOAD"; fi
    echo "IMAGE=$JOB_IMAGE"
    echo "CUSTOMER_HOSTED_ARTIFACT_ROOT=$ARTIFACT_ROOT"
    echo "SERVICE_ENV=$CONFIG_DIR/service.env"
    echo "KEY_DIR=$KEY_DIR"
    echo "WORK_DIR=$WORK_DIR"
    # Every job container's user, bucket roots included: the keys and the
    # work folders are that user's (own_for_jobs).
    echo "JOB_USER=$JOB_USER"
    # Keyless: the renewal writes the key while this line names its folder
    # (refresh-key.sh), and nothing once a start without keyless replaced it.
    if [ "$RUN_KEY_SOURCE" != api-key ]; then echo "KEY_REFRESH=$(path_id "$FIRESIDE_HOME")/keyless"; fi
    if [ "$RUN_WORKLOAD" = both ]; then
      echo "BATCH_IMAGE=$BATCH_JOB_IMAGE"
      echo "BATCH_KEY_DIR=$BATCH_KEY_DIR"
      echo "BATCH_WORK_DIR=$BATCH_WORK_DIR"
    fi
    echo "MAX_CONCURRENT=${MAX_CONCURRENT:-2}"
    echo "POLL_SECONDS=${POLL_SECONDS:-30}"
    # Local folders a dataset's external_url may name files in; the worker mounts them
    # read-only into each job at the same path.
    if [ "${#DATASET_DIR_LIST[@]}" -gt 0 ]; then
      (IFS=, && echo "DATASET_LOCATIONS=${DATASET_DIR_LIST[*]}")
    fi
    # What the API reports at /v1/runtime for clients' version check.
    if [ -n "${RELEASE_VERSION:-}" ]; then echo "FIRESIDE_RELEASE_VERSION=$RELEASE_VERSION"; fi
    # Links the API hands out to a local root's files point back at it here.
    if [ -n "${API_PORT:-}" ]; then
      case "${API_TLS:-}" in
        self) echo "API_ADDR=:8080" && echo "API_TLS=self" && echo "API_PUBLIC_URL=https://127.0.0.1:$API_PORT" ;;
        '') echo "API_ADDR=:8080" && echo "API_PUBLIC_URL=http://127.0.0.1:$API_PORT" ;;
        *) die "API_TLS must be self or unset" ;;
      esac
      # Keyless: no one holds the runtime's key, which changes every minute,
      # so the API takes the account's `firectl signin` tokens, checked with
      # Fireworks (any member's, or with API_AUTH_ROLE=admin an admin's),
      # and the console offers Fireworks sign-in.
      if [ "$RUN_KEY_SOURCE" != api-key ]; then
        echo "API_AUTH=fireworks"
        echo "API_AUTH_ROLE=$RUN_API_AUTH_ROLE"
        echo "API_AUTH_ID_TOKENS=true"
      fi
    fi
  } >"$STAGE/runtime.env"
  {
    echo "CUSTOMER_HOSTED_ARTIFACT_ROOT=$ARTIFACT_ROOT"
    echo "FIREWORKS_ACCOUNT_ID=$FIREWORKS_ACCOUNT_ID"
    echo "FIREWORKS_API_KEY_FILE=/run/fireworks/api-key"
    if [ -n "${FIREWORKS_BASE_URL:-}" ]; then echo "FIREWORKS_BASE_URL=$FIREWORKS_BASE_URL"; fi
  } >"$STAGE/service.env"
  chmod 0644 "$STAGE/runtime.env" "$STAGE/service.env"
}

# A local artifact root is handed to the jobs' user (own_for_jobs), so
# refuse one that would hand over more than the jobs' own folder: /, the home
# folder, FIRESIDE_HOME (config and key live there) or anything above them;
# and one inside FIRESIDE_HOME but the default, which can't be one of its
# other folders.
check_local_root() {
  mkdir -p "$ARTIFACT_ROOT"
  local root home fhome
  root="$(cd "$ARTIFACT_ROOT" && pwd -P)"
  home="$(cd "$HOME" && pwd -P)"
  fhome="$(cd "$FIRESIDE_HOME" && pwd -P)"
  [ "$root" != / ] || die "ARTIFACT_ROOT must not be /"
  for protected in "$home" "$fhome"; do
    case "$protected/" in
      "$root"/*) die "ARTIFACT_ROOT ($root) must be a folder of its own, not $protected or a folder above it" ;;
    esac
  done
  case "$root" in
    "$fhome/jobs") ;;
    "$fhome"/*) die "ARTIFACT_ROOT ($root) is inside FIRESIDE_HOME, which holds the key and is yours alone: leave ARTIFACT_ROOT unset for $fhome/jobs, or use a folder outside FIRESIDE_HOME" ;;
  esac
}

# DATASET_DIRS, resolved: each an existing folder of its own (see the top).
DATASET_DIR_LIST=()
check_dataset_dirs() {
  DATASET_DIR_LIST=()
  [ -n "${DATASET_DIRS:-}" ] || return 0
  local home fhome entry dir
  home="$(cd "$HOME" && pwd -P)"
  make_home
  fhome="$(cd "$FIRESIDE_HOME" && pwd -P)"
  local IFS=,
  for entry in $DATASET_DIRS; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [ -n "$entry" ] || continue
    case "$entry" in /*) ;; *) die "DATASET_DIRS: $entry is not an absolute path" ;; esac
    [ -d "$entry" ] || die "DATASET_DIRS: $entry is not a folder"
    dir="$(cd "$entry" && pwd -P)"
    case "$dir" in *:*) die "DATASET_DIRS: $dir has a ':', which docker -v cannot mount" ;; esac
    [ "$dir" != / ] || die "DATASET_DIRS must not hold /"
    for protected in "$home" "$fhome"; do
      case "$protected/" in
        "$dir"/*) die "DATASET_DIRS: $dir must be a folder of its own, not $protected or a folder above it" ;;
      esac
    done
    case "$dir/" in
      "$fhome"/*) die "DATASET_DIRS: $dir is inside FIRESIDE_HOME, which holds the key; put datasets elsewhere or under ARTIFACT_ROOT" ;;
    esac
    DATASET_DIR_LIST+=("$dir")
  done
}

# The key, from the named shell variable, never in a config file or argv:
# into the staging folder (0400), which the release logins read it from, and
# for WORKLOAD=both a copy for the batch jobs. own_for_jobs gives both to the
# jobs' user (JOB_USER, uid 10001) and switch_over moves them into KEY_DIR and
# BATCH_KEY_DIR, folders that stay yours (0711: the jobs' user may reach the
# file, not list it). The runtime never mounts them. Never traced, under
# bash -x either: the test expands to a word, not the key, and the copies are
# written with tracing off.
write_key() {
  local var="${FIREWORKS_API_KEY_VAR:-FIREWORKS_API_KEY}" file name_re='^[A-Za-z_][A-Za-z0-9_]*$' xtrace=''
  [[ "$var" =~ $name_re ]] || die "FIREWORKS_API_KEY_VAR ($var) is not a variable name"
  [ -n "${!var:+set}" ] || die "\$$var is not set: export your Fireworks API key in it, or set FIREWORKS_API_KEY_VAR to the variable that holds it"
  case "$-" in *x*) xtrace=1 && set +x ;; esac
  for file in api-key ${BATCH_JOB_IMAGE:+api-key-batch}; do
    printf '%s' "${!var}" >"$STAGE/$file"
    chmod 0400 "$STAGE/$file"
  done
  if [ -n "$xtrace" ]; then set -x; fi
}

# The installation's key is keyless once runtime.env names KEYLESS_DIR
# (KEY_REFRESH). Before that a keyless.env there is a start's that hasn't
# switched over, or that was killed before it did (first_renewal).
keyless_installed() {
  [ -f "$KEYLESS_DIR/keyless.env" ] &&
    grep -qxF "KEY_REFRESH=$(path_id "$FIRESIDE_HOME")/keyless" "$CONFIG_DIR/runtime.env" 2>/dev/null
}

# Keyless (the top): KEY_SOURCE, FIREWORKS_SERVICE_ACCOUNT and API_AUTH_ROLE
# from the shell, else the installation's (keyless.env, runtime.env), as
# pick_workload keeps WORKLOAD. Checked before start writes anything, with
# what the renewal needs on this machine (check_keyless).
pick_key_source() {
  local installed='' installed_sa='' installed_role='' sa
  local id_re='^[a-z0-9][a-z0-9-]{0,62}$'
  local sa_email_re='^gcloud:[a-z][a-z0-9-]*[a-z0-9]@[a-z][a-z0-9.-]*[a-z0-9]\.iam\.gserviceaccount\.com$'
  if keyless_installed; then
    installed="$(sed -n 's/^KEY_SOURCE=//p' "$KEYLESS_DIR/keyless.env")"
    installed_sa="$(sed -n 's/^FIREWORKS_SERVICE_ACCOUNT=//p' "$KEYLESS_DIR/keyless.env")"
  fi
  if [ -f "$CONFIG_DIR/runtime.env" ]; then
    installed_role="$(sed -n 's/^API_AUTH_ROLE=//p' "$CONFIG_DIR/runtime.env")"
  fi
  RUN_KEY_SOURCE="${KEY_SOURCE:-${installed:-api-key}}"
  case "$RUN_KEY_SOURCE" in
    api-key) return 0 ;;
    aws) ;;
    gcloud:*)
      [[ "$RUN_KEY_SOURCE" =~ $sa_email_re ]] ||
        die "KEY_SOURCE=$RUN_KEY_SOURCE: gcloud: names a service account of a Google Cloud project, <name>@<project>.iam.gserviceaccount.com, the only kind Fireworks' google binding accepts"
      ;;
    *) die "KEY_SOURCE must be api-key, gcloud:<service-account-email> or aws, not '$RUN_KEY_SOURCE'" ;;
  esac
  : "${FIREWORKS_ACCOUNT_ID:?set FIREWORKS_ACCOUNT_ID}"
  [ "$(id -u)" != 0 ] || die "KEY_SOURCE=$RUN_KEY_SOURCE as root: run start as yourself, whose sign-in mints the keys and who runs their renewal"
  sa="${FIREWORKS_SERVICE_ACCOUNT:-$installed_sa}"
  [ -n "$sa" ] ||
    die "KEY_SOURCE=$RUN_KEY_SOURCE needs FIREWORKS_SERVICE_ACCOUNT: the Fireworks service account (role user) whose keys account $FIREWORKS_ACCOUNT_ID's workload identity binding mints for your identity (docs/install-paths.md, Keyless)"
  case "$sa" in
    "accounts/$FIREWORKS_ACCOUNT_ID/users/"*) sa="${sa#"accounts/$FIREWORKS_ACCOUNT_ID/users/"}" ;;
    */*) die "FIREWORKS_SERVICE_ACCOUNT ($sa) must be <id> or accounts/$FIREWORKS_ACCOUNT_ID/users/<id>: a service account of FIREWORKS_ACCOUNT_ID" ;;
  esac
  [[ "$sa" =~ $id_re ]] || die "FIREWORKS_SERVICE_ACCOUNT ($sa) is not a service account id"
  RUN_SERVICE_ACCOUNT="accounts/$FIREWORKS_ACCOUNT_ID/users/$sa"
  RUN_API_AUTH_ROLE="${API_AUTH_ROLE:-${installed_role:-member}}"
  case "$RUN_API_AUTH_ROLE" in
    admin | member) ;;
    *) die "API_AUTH_ROLE must be admin or member, not '$RUN_API_AUTH_ROLE'" ;;
  esac
  # The API takes sign-in tokens (write_config), which the runtime checks
  # with Fireworks itself, never through a proxy that could answer for them
  # (runtime serve's API_AUTH_BASE_URL_PASSTHROUGH).
  if [ -n "${API_PORT:-}" ] && [ -n "${FIREWORKS_BASE_URL:-}" ]; then
    die "KEY_SOURCE=$RUN_KEY_SOURCE with API_PORT: the API takes firectl sign-in tokens, which the runtime checks with Fireworks itself, not through FIREWORKS_BASE_URL: unset FIREWORKS_BASE_URL, or API_PORT"
  fi
  check_keyless
}

# The renewal's unit files name these paths as they are: launchd's plist is
# XML, and systemd quotes, escapes and expands. So only plain characters.
plain_path() {
  local re='^[A-Za-z0-9 ._/+@:,=-]+$'
  [[ "$2" =~ $re ]] ||
    die "KEY_SOURCE=$RUN_KEY_SOURCE: $1 ($2) has a character the key's renewal (a launchd agent or a systemd unit) can't name: letters, digits, spaces and ._/+@:,=- only"
}

# What the renewal needs, which keyless.env records (KEYLESS_ENV) for
# refresh-key.sh, which runs with these settings alone: the tool that mints
# your token as your PATH finds it now (PATH is recorded too: a launchd
# agent's or a systemd unit's is shorter, and credential helpers are found on
# it), with the gcloud account or the AWS profile and region it uses now, so a
# later change of your default doesn't change whose sign-in renews the key;
# the proxy and CA bundle curl uses; and a scheduler that runs it every minute
# as you (check_scheduler). Every value is one line.
check_keyless() {
  local region_re='^[a-z]{2}(-[a-z]+)+-[0-9]+$' var value tool account region kind authority
  plain_path FIRESIDE_HOME "$(path_id "$FIRESIDE_HOME")"
  KEYLESS_ENV=("PATH=$PATH" "HOME=$HOME")
  case "$RUN_KEY_SOURCE" in
    gcloud:*)
      tool="$(command -v gcloud)" || die "KEY_SOURCE=$RUN_KEY_SOURCE needs gcloud on your PATH (https://cloud.google.com/sdk/docs/install)"
      account="$("$tool" config get-value account 2>/dev/null </dev/null)" || account=
      [ -n "$account" ] || die "KEY_SOURCE=$RUN_KEY_SOURCE: gcloud has no account signed in: gcloud auth login"
      case "$account" in
        *.gserviceaccount.com)
          die "KEY_SOURCE=$RUN_KEY_SOURCE: gcloud is signed in as a service account ($account), from a key file on this machine: a long-lived credential, which keyless keeps off it. Sign in as yourself (gcloud auth login)"
          ;;
      esac
      KEYLESS_ENV+=("GCLOUD=$tool" "GCLOUD_ACCOUNT=$account")
      for var in CLOUDSDK_CONFIG CLOUDSDK_ACTIVE_CONFIG_NAME CLOUDSDK_PYTHON; do
        if [ -n "${!var:-}" ]; then KEYLESS_ENV+=("$var=${!var}"); fi
      done
      ;;
    aws)
      tool="$(command -v aws)" || die "KEY_SOURCE=aws needs the AWS CLI on your PATH"
      region="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
      if [ -z "$region" ]; then region="$("$tool" configure get region 2>/dev/null </dev/null)" || region=; fi
      [[ "$region" =~ $region_re ]] ||
        die "KEY_SOURCE=aws needs an AWS region (AWS_REGION, or your profile's region): GetWebIdentityToken is regional"
      # The renewal signs in as your AWS CLI does, so not with an access key
      # kept on this machine (long-lived), nor one in the environment (which
      # launchd and systemd don't have).
      kind="$("$tool" configure list 2>/dev/null </dev/null | awk '$1 == "access_key" { print $3 }')" || kind=
      case "$kind" in
        shared-credentials-file | config-file | ec2-credentials-file | boto-config)
          die "KEY_SOURCE=aws: your AWS CLI signs in with an access key kept on this machine ($kind): a long-lived credential, which keyless keeps off it. Sign in with IAM Identity Center (aws sso login) or another role session"
          ;;
        env) die "KEY_SOURCE=aws: your AWS credentials are in the environment, which the key's renewal doesn't have: sign in with a profile (AWS_PROFILE, aws sso login)" ;;
        # A credential server this shell names (aws-vault exec --ecs-server),
        # with a token keyless.env must not keep, and gone with the shell.
        container-role) die "KEY_SOURCE=aws: your AWS CLI gets its credentials from a credential server this shell names (container-role, such as aws-vault exec), which the key's renewal can't use: sign in with a profile (AWS_PROFILE, aws sso login)" ;;
      esac
      # A role (assume-role) is only as short-lived as the profile it is
      # assumed from (source_profile, which may chain).
      local source='' next n=0
      next="$("$tool" configure get source_profile 2>/dev/null </dev/null)" || next=
      while [ -n "$next" ] && [ "$next" != "$source" ] && [ "$n" -lt 10 ]; do
        source="$next" n=$((n + 1))
        kind="$("$tool" configure list --profile "$source" 2>/dev/null </dev/null | awk '$1 == "access_key" { print $3 }')" || kind=
        case "$kind" in
          shared-credentials-file | config-file | ec2-credentials-file | boto-config)
            die "KEY_SOURCE=aws: your AWS CLI's role is assumed with an access key kept on this machine (source_profile $source): a long-lived credential, which keyless keeps off it. Sign in with IAM Identity Center (aws sso login) or another role session"
            ;;
        esac
        next="$("$tool" configure get source_profile --profile "$source" 2>/dev/null </dev/null)" || next=
      done
      KEYLESS_ENV+=("AWS_CLI=$tool" "AWS_REGION=$region")
      # With a role's web identity from the environment (its token file's
      # path, never the token), which your AWS CLI takes before a profile's.
      for var in AWS_PROFILE AWS_DEFAULT_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CA_BUNDLE \
        AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_SESSION_NAME; do
        if [ -n "${!var:-}" ]; then KEYLESS_ENV+=("$var=${!var}"); fi
      done
      ;;
  esac
  for var in HTTPS_PROXY https_proxy NO_PROXY no_proxy CURL_CA_BUNDLE SSL_CERT_FILE; do
    value="${!var:-}"
    [ -n "$value" ] || continue
    # A proxy's user name or password, with a scheme or without (curl takes
    # both).
    case "$var" in
      HTTPS_PROXY | https_proxy)
        authority="${value#*://}"
        case "${authority%%/*}" in
          *@*) die "KEY_SOURCE=$RUN_KEY_SOURCE: $var holds a user name or password, which keyless.env would keep and a failed renewal's curl could print: a proxy that takes a password is not supported with keyless" ;;
        esac
        ;;
    esac
    KEYLESS_ENV+=("$var=$value")
  done
  # The renewal runs from another folder than this shell (launchd's /,
  # systemd's your home), so the files it reads are named from / (or ~/). A
  # CLOUDSDK_PYTHON without a slash is a name your PATH finds.
  local name path
  for value in "${KEYLESS_ENV[@]}"; do
    case "$value" in
      *$'\n'* | *$'\r'*) die "KEY_SOURCE=$RUN_KEY_SOURCE: ${value%%=*} holds a line break, which keyless.env can't keep" ;;
    esac
    name="${value%%=*}" path="${value#*=}"
    case "$name" in
      CLOUDSDK_PYTHON) case "$path" in */*) ;; *) continue ;; esac ;;
      GCLOUD | AWS_CLI | CLOUDSDK_CONFIG | AWS_CONFIG_FILE | AWS_SHARED_CREDENTIALS_FILE | AWS_CA_BUNDLE | AWS_WEB_IDENTITY_TOKEN_FILE | CURL_CA_BUNDLE | SSL_CERT_FILE) ;;
      *) continue ;;
    esac
    case "$path" in
      /* | \~/*) ;;
      *) die "KEY_SOURCE=$RUN_KEY_SOURCE: $name ($path) is a relative path, which the key's renewal, run from another folder, can't follow: name it from /" ;;
    esac
  done
  check_scheduler
}

# The renewal's scheduler, before anything is written: your login session's
# launchd on a Mac (an SSH session has no gui/<uid> domain), your systemd user
# manager on Linux, with linger: without it the manager, and the renewal,
# stop when you log out, while Docker keeps the runtime and its jobs running.
#
# On a Mac the agent's bash may not open Desktop, Documents, Downloads or
# iCloud Drive (macOS's privacy settings give that to apps, such as your
# terminal, not to it), so FIRESIDE_HOME, the tool that mints your token and
# the files keyless.env names are elsewhere. On Linux the unit runs the
# system's bash (not one a Nix shell put first on your PATH, which a garbage
# collection removes), from a folder your user manager reads (systemd_dir).
check_scheduler() {
  case "$(uname -s)" in
    Darwin)
      launchctl print "gui/$(id -u)" >/dev/null 2>&1 </dev/null ||
        die "KEY_SOURCE=$RUN_KEY_SOURCE renews the key every minute with a launchd agent in your login session (gui/$(id -u)), and this shell has none (an SSH session?): run start in a terminal of your Mac's desktop session"
      plain_path "your LaunchAgents folder" "$HOME/Library/LaunchAgents"
      local entry name value target
      for entry in "FIRESIDE_HOME=$FIRESIDE_HOME" "${KEYLESS_ENV[@]}"; do
        name="${entry%%=*}" value="${entry#*=}"
        case "$name" in
          FIRESIDE_HOME | GCLOUD | AWS_CLI | CLOUDSDK_CONFIG | CLOUDSDK_PYTHON | AWS_CONFIG_FILE | AWS_SHARED_CREDENTIALS_FILE | AWS_CA_BUNDLE | AWS_WEB_IDENTITY_TOKEN_FILE | CURL_CA_BUNDLE | SSL_CERT_FILE) ;;
          *) continue ;;
        esac
        mac_reachable "$name" "$value"
        # A link (Homebrew's gcloud), by where it points.
        target="$(readlink "$value" 2>/dev/null)" || continue
        case "$target" in /*) ;; *) target="$(dirname "$value")/$target" ;; esac
        mac_reachable "$name" "$target"
      done
      ;;
    Linux)
      { command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 </dev/null; } ||
        die "KEY_SOURCE=$RUN_KEY_SOURCE renews the key every minute with your systemd user manager (systemctl --user), which this shell can't reach (no systemd, or a shell from su or sudo): run start as yourself in your login session, or use KEY_SOURCE=api-key"
      [ "$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null </dev/null)" = yes ] ||
        die "KEY_SOURCE=$RUN_KEY_SOURCE needs linger for your user (loginctl enable-linger $(id -un)): without it your systemd user manager, and the key's renewal, stop when you log out, while the runtime and its jobs keep running on a key that expires within five minutes"
      for UNIT_BASH in /bin/bash /usr/bin/bash /run/current-system/sw/bin/bash "$BASH"; do
        if [ -x "$UNIT_BASH" ]; then break; fi
      done
      plain_path bash "$UNIT_BASH"
      local dir
      if ! dir="$(systemd_dir)"; then
        die "KEY_SOURCE=$RUN_KEY_SOURCE: your systemd user manager reads its units from none of the folders start would put the key's renewal in ($dir, or your XDG_CONFIG_HOME's systemd/user; its UnitPath: $(systemctl --user show --property=UnitPath --value 2>/dev/null </dev/null)). Use KEY_SOURCE=api-key on this machine"
      fi
      plain_path "your systemd user folder" "$dir"
      ;;
    *) die "KEY_SOURCE=$RUN_KEY_SOURCE runs on a Mac or on Linux" ;;
  esac
}
# A Mac's folders a launchd agent's bash can't open; $2 is the path $1 names.
mac_reachable() {
  local path folder
  path="$(path_id "$(dirname "$2")")/$(basename "$2")"
  for folder in Desktop Documents Downloads "Library/Mobile Documents"; do
    case "$path/" in
      "$(path_id "$HOME/$folder")"/*)
        die "KEY_SOURCE=$RUN_KEY_SOURCE: $1 ($2) is in your $folder folder, which macOS keeps the key's renewal (a launchd agent's bash) out of: move it elsewhere (FIRESIDE_HOME: ~/.fireside by default)"
        ;;
    esac
  done
}

# Keyless: the renewal's scripts and settings, staged in $STAGE/keyless and
# renamed into KEYLESS_DIR by switch_over. keyless.env holds no secret: the
# key source, the service account, the folders the keys go in (by their
# physical paths, as refresh-key.sh finds its own) and check_keyless's
# settings.
write_keyless() {
  local home
  home="$(path_id "$FIRESIDE_HOME")"
  plain_path FIRESIDE_HOME "$home"
  mkdir "$STAGE/keyless"
  cp "$(dirname "$0")/refresh-key.sh" "$(dirname "$0")/identity-token.sh" \
    "$(dirname "$0")/../common/runtime_host/scripts/fetch-api-key.sh" "$STAGE/keyless/"
  {
    echo "KEY_SOURCE=$RUN_KEY_SOURCE"
    echo "FIREWORKS_SERVICE_ACCOUNT=$RUN_SERVICE_ACCOUNT"
    echo "FIRESIDE_HOME=$home"
    echo "CONFIG_DIR=$home/config"
    echo "KEY_DIR=$home/key"
    if [ "$RUN_WORKLOAD" = both ]; then echo "BATCH_KEY_DIR=$home/key-batch"; fi
    printf '%s\n' "${KEYLESS_ENV[@]}"
  } >"$STAGE/keyless/keyless.env"
}

# Keyless: a key from the exchange, staged as write_key stages yours
# (api-key, and api-key-batch for both), by refresh-key.sh --into, with the
# renewal's own script and settings: a start that mints one has shown that
# the renewals can. Run before the release logins, and again right before the
# key is handed over (start), since the pulls may outlast it.
stage_key() {
  if bash "$STAGE/keyless/refresh-key.sh" --into "$STAGE" </dev/null 2>"$STAGE/mint-error"; then return 0; fi
  cat "$STAGE/mint-error" >&2
  if grep -q invalid_grant "$STAGE/mint-error"; then
    die "Fireworks refused to exchange your $RUN_KEY_SOURCE token for a key (HTTP 400 invalid_grant, its answer to every refusal): check that it has turned on workload identity for account $FIREWORKS_ACCOUNT_ID, and that the account's binding for $RUN_SERVICE_ACCOUNT names your identity (docs/install-paths.md, Keyless)"
  fi
  die "cannot mint the runtime's key from $RUN_KEY_SOURCE (above)"
}

# The renewal's launchd label or systemd unit: one per installation, named
# after FIRESIDE_HOME's physical path.
refresher_id() {
  printf '%s\n' "$(path_id "$FIRESIDE_HOME")" | cksum | cut -d' ' -f1
}
launchd_label() { echo "ai.fireworks.fireside.key.$(refresher_id)"; }
launchd_plist() { echo "$HOME/Library/LaunchAgents/$(launchd_label).plist"; }
systemd_unit() { echo "fireside-key-$(refresher_id)"; }
# Your systemd user manager's folder for your units: of $XDG_CONFIG_HOME
# (yours, or the one in the environment the manager gives its units) and
# ~/.config, followed by /systemd/user, the first its UnitPath lists, as
# systemd writes paths (no repeated or trailing /). Fails, printing
# ~/.config's, when it lists neither; a systemd that prints no UnitPath gets
# the first.
systemd_dir() {
  local manager paths candidate first=''
  manager="$(systemctl --user show-environment 2>/dev/null </dev/null | sed -n 's/^XDG_CONFIG_HOME=//p')" || manager=
  paths="$(systemctl --user show --property=UnitPath --value 2>/dev/null </dev/null)" || paths=
  for candidate in ${XDG_CONFIG_HOME:+"$XDG_CONFIG_HOME"} ${manager:+"$manager"} "$HOME/.config"; do
    candidate="$(printf '%s\n' "$candidate/systemd/user" | tr -s /)"
    first="${first:-$candidate}"
    case " $paths " in
      "  ") echo "$first"; return 0 ;;
      *" $candidate "*) echo "$candidate"; return 0 ;;
    esac
  done
  echo "$candidate"
  return 1
}

# Writes $2 into the file $1 (0644, as launchd requires of an agent's plist)
# unless it holds that already; fails when it did.
put_unit() {
  if [ -f "$1" ] && [ "$(cat "$1")" = "$2" ]; then return 1; fi
  printf '%s\n' "$2" >"$1.tmp"
  chmod 0644 "$1.tmp"
  mv -f "$1.tmp" "$1"
}

# The launchd agent: refresh-key.sh every minute (an empty
# StartCalendarInterval) and when the Mac wakes; once FIRESIDE_HOME's script
# is gone, it removes its plist and unloads itself. Gone, not out of reach:
# FIRESIDE_HOME ($4) can be listed, or it is missing from a folder ($5) that
# can be listed and holds something (not the empty mount point of a volume
# that is away, or a folder macOS keeps it out of).
launchd_plist_text() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$1</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-c</string>
    <string>if [ -f "\$0" ]; then exec /bin/bash "\$0"; fi; if ! ls "\$3" &gt;/dev/null; then if [ -e "\$3" ] || ! ls -A "\$4" | grep -q .; then exit 1; fi; fi; rm -f "\${2:?}"; exec /bin/launchctl bootout "gui/\$(id -u)/\$1"</string>
    <string>$2</string>
    <string>$1</string>
    <string>$3</string>
    <string>$4</string>
    <string>$5</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict/>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/dev/null</string>
  <key>StandardErrorPath</key>
  <string>/dev/null</string>
</dict>
</plist>
EOF
}

# Keyless: the renewal, as you: before the switch-over for a key that is not
# keyless yet (first_renewal), and after the runtime starts. Its files name
# KEYLESS_DIR's refresh-key.sh alone, so a later start leaves them as they
# are. It runs every minute and when the machine wakes from sleep (launchd's
# StartCalendarInterval, systemd's OnCalendar with Persistent), and stops
# itself once FIRESIDE_HOME's script is gone. It is run once now and must
# renew the key: a Mac's Login Items setting can keep an agent from running,
# which would leave the runtime with a key that expires within five minutes.
install_refresher() {
  local home script parent before last now outcome="the runtime's key expires within five minutes"
  if [ -n "$KEYLESS_FIRST" ]; then outcome="nothing was changed"; fi
  home="$(path_id "$FIRESIDE_HOME")"
  script="$home/keyless/refresh-key.sh" parent="$(dirname "$home")"
  before="$(cat "$KEYLESS_DIR/last.log" 2>/dev/null)" || before=
  case "$(uname -s)" in
    Darwin)
      local uid label plist
      uid="$(id -u)" label="$(launchd_label)" plist="$(launchd_plist)"
      mkdir -p "$HOME/Library/LaunchAgents"
      if put_unit "$plist" "$(launchd_plist_text "$label" "$script" "$plist" "$home" "$parent")"; then
        launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 </dev/null || true
      fi
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        launchctl print "gui/$uid/$label" >/dev/null 2>&1 </dev/null && break
        launchctl bootstrap "gui/$uid" "$plist" >/dev/null 2>&1 </dev/null && break
        sleep 1
      done
      launchctl print "gui/$uid/$label" >/dev/null 2>&1 </dev/null ||
        die "cannot load the key's renewal (launchctl bootstrap gui/$uid $plist): $outcome. Run start again"
      # From here: the bootout stopped a run in flight, which says so.
      before="$(cat "$KEYLESS_DIR/last.log" 2>/dev/null)" || before=
      launchctl kickstart "gui/$uid/$label" >/dev/null 2>&1 </dev/null || true
      # One run takes seconds; one that retries, about a minute.
      for _ in $(seq 1 90); do
        now="$(cat "$KEYLESS_DIR/last.log" 2>/dev/null)" || now=
        [ "$now" = "$before" ] || break
        sleep 1
      done
      ;;
    Linux)
      local dir unit changed=''
      dir="$(systemd_dir)" unit="$(systemd_unit)"
      mkdir -p "$dir"
      # Once the script is gone (as the launchd agent tells), the service
      # turns its timer off.
      if put_unit "$dir/$unit.service" "[Unit]
Description=Renew the Fireside runtime's Fireworks key ($script)

[Service]
Type=oneshot
ExecStart=\"$UNIT_BASH\" -c 'if [ -f \"\$\$0\" ]; then exec \"\$\$BASH\" \"\$\$0\"; fi; if ! ls \"\$\$2\" >/dev/null 2>&1; then if [ -e \"\$\$2\" ] || ! ls -A \"\$\$3\" 2>/dev/null | grep -q .; then exit 1; fi; fi; exec systemctl --user disable --now \"\$\$1\"' \"$script\" $unit.timer \"$home\" \"$parent\"
TimeoutStartSec=58"; then changed=1; fi
      if put_unit "$dir/$unit.timer" "[Unit]
Description=Renew the Fireside runtime's Fireworks key every minute ($script)

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Persistent=true

[Install]
WantedBy=timers.target"; then changed=1; fi
      if [ -n "$changed" ]; then systemctl --user daemon-reload </dev/null; fi
      systemctl --user enable --now "$unit.timer" >/dev/null 2>&1 </dev/null ||
        die "cannot turn on the key's renewal (systemctl --user enable --now $unit.timer): $outcome. Run start again"
      # A oneshot's start waits for its run.
      systemctl --user start "$unit.service" >/dev/null 2>&1 </dev/null || true
      ;;
  esac
  now="$(cat "$KEYLESS_DIR/last.log" 2>/dev/null)" || now=
  last="$(printf '%s\n' "$now" | tail -n 1)"
  if [ "$now" != "$before" ]; then
    case "$last" in *" ok: "*) return 0 ;; esac
  fi
  local how
  how="journalctl --user -u $(systemd_unit).service"
  if [ "$(uname -s)" = Darwin ]; then how="is bash allowed in System Settings > General > Login Items, under Allow in the Background?"; fi
  if [ -z "$last" ] || [ "$now" = "$before" ]; then last="it did not run"; fi
  die "the key's renewal didn't renew it ($last; $how): $outcome. Fix that and run start again"
}

# Keyless, when the running installation's key isn't (a new installation, or
# one with your API key): the renewal goes in before anything changes, with
# its files in KEYLESS_DIR, which runtime.env doesn't name yet, so it writes
# no key in the key folders (refresh-key.sh); its first run mints the key
# the runtime switches over to into KEYLESS_DIR/first instead, while this
# start runs (first/start.pid: one that was killed leaves a renewal that
# writes nothing, which the next start replaces or removes). A scheduler
# that won't run it (a Mac's Login Items) or a sign-in that fails where it
# runs stops the start here, and on_exit removes the renewal and KEYLESS_DIR:
# the running installation keeps its key and runtime.
first_renewal() {
  KEYLESS_FIRST=1
  (umask 077 && mkdir -p "$KEYLESS_DIR")
  chmod 0700 "$KEYLESS_DIR"
  rm -rf "${KEYLESS_DIR:?}/first"
  local file
  for file in refresh-key.sh identity-token.sh fetch-api-key.sh keyless.env; do
    cp "$STAGE/keyless/$file" "$KEYLESS_DIR/$file"
  done
  mkdir "$KEYLESS_DIR/first"
  echo "$$" >"$KEYLESS_DIR/first/start.pid"
  install_refresher
  mv -f "$KEYLESS_DIR/first/api-key" "$STAGE/api-key"
  if [ -f "$KEYLESS_DIR/first/api-key-batch" ]; then mv -f "$KEYLESS_DIR/first/api-key-batch" "$STAGE/api-key-batch"; fi
  rm -rf "${KEYLESS_DIR:?}/first"
}

# Removes the renewal: before a start with your API key replaces the keyless
# installation's files (switch_over), and for refresh-off. A run in flight
# ends first: launchd's bootout stops it, systemd's stop waits for it. Fails,
# saying why, when the scheduler can't be reached or keeps it.
remove_refresher() {
  case "$(uname -s)" in
    Darwin)
      local uid label plist
      uid="$(id -u)" label="$(launchd_label)" plist="$(launchd_plist)"
      if [ -f "$plist" ] && ! launchctl print "gui/$uid" >/dev/null 2>&1 </dev/null; then
        echo "run.sh: cannot remove the key's renewal from this shell, which can't reach your login session's launchd (gui/$uid; an SSH session?): run this in a terminal of your Mac's desktop session" >&2
        return 1
      fi
      rm -f "${plist:?}"
      launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 </dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        launchctl print "gui/$uid/$label" >/dev/null 2>&1 </dev/null || return 0
        sleep 1
      done
      echo "run.sh: cannot remove the key's renewal (launchctl bootout gui/$uid/$label): run this in a terminal of your Mac's desktop session" >&2
      return 1
      ;;
    Linux)
      local dir unit
      if ! { command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 </dev/null; }; then
        echo "run.sh: cannot remove the key's renewal: this shell can't reach your systemd user manager (systemctl --user), which runs it (a shell from su or sudo?): run this as yourself in your login session" >&2
        return 1
      fi
      dir="$(systemd_dir)" unit="$(systemd_unit)"
      [ -f "$dir/$unit.timer" ] || [ -f "$dir/$unit.service" ] || return 0
      systemctl --user disable --now "$unit.timer" >/dev/null 2>&1 </dev/null || true
      systemctl --user stop "$unit.service" >/dev/null 2>&1 </dev/null || true
      if systemctl --user is-active --quiet "$unit.timer" </dev/null; then
        echo "run.sh: cannot remove the key's renewal: systemctl --user disable --now $unit.timer left it running" >&2
        return 1
      fi
      rm -f "${dir:?}/${unit:?}.timer" "${dir:?}/${unit:?}.service"
      systemctl --user daemon-reload >/dev/null 2>&1 </dev/null || true
      ;;
  esac
}
# Whether the renewal is installed, as remove_refresher finds it.
refresher_installed() {
  case "$(uname -s)" in
    Darwin) [ -f "$(launchd_plist)" ] ;;
    Linux) [ -f "$(systemd_dir)/$(systemd_unit).timer" ] ;;
    *) return 1 ;;
  esac
}

# The renewal as its scheduler has it: on (the agent loaded, the timer
# active), off, or unknown, from a shell that can't reach the scheduler (SSH
# on a Mac, su or sudo on Linux).
refresher_state() {
  refresher_installed || { echo off; return 0; }
  case "$(uname -s)" in
    Darwin)
      launchctl print "gui/$(id -u)" >/dev/null 2>&1 </dev/null || { echo unknown; return 0; }
      if launchctl print "gui/$(id -u)/$(launchd_label)" >/dev/null 2>&1 </dev/null; then echo on; else echo off; fi
      ;;
    *)
      systemctl --user show-environment >/dev/null 2>&1 </dev/null || { echo unknown; return 0; }
      if systemctl --user is-active --quiet "$(systemd_unit).timer" </dev/null; then echo on; else echo off; fi
      ;;
  esac
}

# status's line on the key: its source and the last renewal's outcome.
key_status() {
  keyless_installed || return 0
  local last renewal="renewed every minute"
  last="$(tail -n 1 "$KEYLESS_DIR/last.log" 2>/dev/null)" || last=
  case "$(refresher_state)" in
    off) renewal="renewal off ($0 start turns it on)" ;;
    unknown) renewal="renewal unknown (this shell can't reach your login session's scheduler)" ;;
  esac
  echo "key: keyless, $(sed -n 's/^KEY_SOURCE=//p' "$KEYLESS_DIR/keyless.env"), $renewal; last: ${last:-none yet}"
}

# start stages the new configuration and key in a folder of its own,
# $FIRESIDE_HOME/.stage.* (0700), and the running installation's files stay
# as they are while it logs in, pulls and verifies the images. Only then does
# own_for_jobs give the staged keys to the jobs' user, and switch_over
# move the files into CONFIG_DIR and the key folders, with the owner and mode
# they were given, right before the runtime is replaced. A start that stops
# before that (a refused login, pull or verification, Ctrl-C) leaves the
# runtime and its jobs running with the configuration and key they had, and
# the folder is removed on exit.
#
# FIRESIDE_HOME is the barrier: on Linux the key copies and the work folders
# belong to uid 10001, the user the runtime and its jobs run as, which another
# account may hold, so the folder must be yours, and yours alone (0700, as is
# any folder above it start creates). One that exists is made so, with a
# notice, if your group or others could reach it and it holds Fireside's
# files alone (an earlier release made it with your umask; fireside_s). Any
# other they could reach, one that holds something else or nothing, may be
# theirs to use too: it is refused, not closed. Nothing else needs to go
# through it: the runtime and the jobs reach their folders through Docker's
# mounts (Docker Desktop's file sharing reads them as you), the jobs' outputs
# are read through the API or by you, and a DATASET_DIRS folder or an
# ARTIFACT_ROOT but the default can't be inside it. A folder that isn't yours,
# or that is your home folder or a folder above it (which this would close),
# is refused before anything is written in it.
#
# What Fireside keeps in FIRESIDE_HOME: run.sh's files (config, key*, keyless,
# work*, jobs, state, and start's .stage.* and .docker-* while it runs) and
# install.sh's (gcp, aws, local, bin, terraform-plugin-cache), as install.sh's
# fireside_s lists them too.
fireside_s() {
  case "$1" in
    config | key | key-batch | keyless | work | work-batch | jobs | state | .stage.* | .docker-*) return 0 ;;
    gcp | aws | local | bin | terraform-plugin-cache) return 0 ;;
  esac
  return 1
}
make_home() {
  local not_yours="FIRESIDE_HOME ($FIRESIDE_HOME) is not a folder of yours, and the copies of your API key go in it: set FIRESIDE_HOME to a folder of yours (~/.fireside by default)"
  if [ -e "$FIRESIDE_HOME" ] && [ ! -d "$FIRESIDE_HOME" ]; then die "$not_yours"; fi
  (umask 077 && mkdir -p "$FIRESIDE_HOME") || die "cannot create FIRESIDE_HOME ($FIRESIDE_HOME), above"
  [ -O "$FIRESIDE_HOME" ] || die "$not_yours"
  local fhome home mode
  fhome="$(cd "$FIRESIDE_HOME" && pwd -P)"
  home="$(cd "$HOME" 2>/dev/null && pwd -P)" || home=
  # / is above every folder; the rest are compared as folders (a trailing /).
  local above=''
  case "${home:-/nonexistent}/" in "$fhome"/*) above=1 ;; esac
  if [ "$fhome" = / ] || [ -n "$above" ]; then
    die "FIRESIDE_HOME ($FIRESIDE_HOME) is your home folder or a folder above it, which start would make yours alone: set FIRESIDE_HOME to a folder of its own (~/.fireside by default)"
  fi
  mode="$(ls -ldL "$FIRESIDE_HOME")"
  case "${mode:4:6}" in
    *[rwxst]*)
      local entry holds="nothing of Fireside's"
      for entry in "$FIRESIDE_HOME"/* "$FIRESIDE_HOME"/.[!.]* "$FIRESIDE_HOME"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        if ! fireside_s "${entry##*/}"; then
          holds="${entry##*/}, which is not Fireside's"
          break
        fi
        holds=
      done
      if [ -n "$holds" ]; then
        die "FIRESIDE_HOME ($FIRESIDE_HOME) is open to your group or others (${mode:0:10}) and holds $holds, so it may be theirs to use too: start would make it yours alone, as the copies of your API key in it need. If nothing else needs it, make it yours alone yourself (chmod go-rwx $FIRESIDE_HOME) and run this again; otherwise set FIRESIDE_HOME to a folder that doesn't exist yet"
      fi
      chmod go-rwx "$FIRESIDE_HOME"
      echo "run.sh: made $FIRESIDE_HOME yours alone (it was ${mode:0:10}): it holds copies of your API key, on Linux owned by uid $RUNTIME_UID (the runtime's user), which another account on this machine may hold" >&2
      ;;
  esac
}
STAGE=
stage() {
  make_home
  STAGE="$(mktemp -d "$FIRESIDE_HOME/.stage.XXXXXX")"
  trap on_exit EXIT
}

# A folder as the runtime's label holds it and as check_name compares a
# mount's destination (which Docker reports cleaned: no repeated or trailing
# /) with it: its physical path when it exists, else the path cleaned.
path_id() {
  if [ -d "$1" ]; then
    (cd "$1" && pwd -P)
  else
    local p
    p="$(printf '%s\n' "$1" | tr -s /)"
    if [ "$p" != / ]; then p="${p%/}"; fi
    printf '%s\n' "$p"
  fi
}
# start replaces the container named $NAME, and stops it for the hand-over
# (quiesce_for_job_user): only if it is this installation's runtime, labeled
# with its configuration folder (RUNTIME_LABEL), or one from before the label
# that mounts both this installation's configuration folder and its Temporal
# volume, $NAME-temporal. Any other container of that name is refused before
# anything is minted, pulled or changed: another installation's runtime (the
# default NAME is everyone's), or a container that isn't a runtime at all.
check_name() {
  local seen label type rest legacy=''
  # FIRESIDE_HOME exists (stage): its physical path, so the ID is the same
  # before and after CONFIG_DIR is first created.
  RUNTIME_ID="$(path_id "$FIRESIDE_HOME")/config"
  # shellcheck disable=SC2016 # a Go template, for docker
  if ! seen="$(docker inspect --type container --format '{{index .Config.Labels "'"$RUNTIME_LABEL"'"}}{{println}}{{range .Mounts}}{{.Type}} {{if eq .Type "volume"}}{{.Name}}{{end}} {{.Destination}}{{println}}{{end}}' "$NAME" 2>"$STAGE/inspect-error" </dev/null)"; then
    if grep -qiE 'no such (container|object)' "$STAGE/inspect-error"; then return 0; fi
    cat "$STAGE/inspect-error" >&2
    die "cannot tell whether the container named $NAME is this installation's runtime (docker inspect, above), which start would replace"
  fi
  label="$(head -n 1 <<<"$seen")"
  if [ -n "$label" ]; then
    if [ "$label" = "$RUNTIME_ID" ] || [ "$(path_id "$label")" = "$RUNTIME_ID" ]; then
      RUNTIME_PRESENT=1
      return 0
    fi
  elif grep -qxF "volume $DATA_VOLUME /var/lib/fireside/temporal" <<<"$seen"; then
    while read -r type rest; do
      if [ "$type" = bind ] && [ "$(path_id "$rest")" = "$RUNTIME_ID" ]; then legacy=1; fi
    done <<<"$seen"
    if [ -n "$legacy" ]; then
      RUNTIME_PRESENT=1
      return 0
    fi
  fi
  local volume=''
  if grep -q "^volume $DATA_VOLUME " <<<"$seen"; then
    volume=" and its Temporal volume, which this runtime would otherwise take over (docker volume rm $DATA_VOLUME)"
  fi
  die "a container named $NAME exists and is not this installation's runtime (${label:+it is the runtime of $label; }this one's configuration is $RUNTIME_ID), and start would replace it: give this runtime another NAME (and, with install.sh local, another --api-port), or, if you no longer need that container, remove it yourself (docker rm -f $NAME)$volume, then run this again"
}
stage_remove() {
  [ -n "$STAGE" ] || return 0
  rm -rf "$STAGE"
  STAGE=
}
# Each a rename within FIRESIDE_HOME, so a file is either the old one or the
# new one, never half written. Once runtime.env has JOB_USER, it says the
# hand-over is done: the file that said it had begun goes (own_for_jobs).
switch_over() {
  mkdir -p "$KEY_DIR"
  chmod 0711 "$KEY_DIR"
  chmod 0755 "$CONFIG_DIR"
  mv -f "$STAGE/runtime.env" "$CONFIG_DIR/runtime.env"
  # From here runtime.env names first_renewal's renewal: the installation's.
  KEYLESS_FIRST=''
  rm -f "$CONFIG_DIR/handing-over"
  mv -f "$STAGE/service.env" "$CONFIG_DIR/service.env"
  mv -f "$STAGE/api-key" "$KEY_DIR/api-key"
  if [ -f "$STAGE/api-key-batch" ]; then
    mkdir -p "$BATCH_KEY_DIR"
    chmod 0711 "$BATCH_KEY_DIR"
    mv -f "$STAGE/api-key-batch" "$BATCH_KEY_DIR/api-key"
  fi
  # Keyless: the renewal's files, each renamed (a run in flight keeps reading
  # the script it started), beside its last.log; else none.
  if [ -d "$STAGE/keyless" ]; then
    (umask 077 && mkdir -p "$KEYLESS_DIR")
    chmod 0700 "$KEYLESS_DIR"
    local file
    for file in refresh-key.sh identity-token.sh fetch-api-key.sh keyless.env; do
      mv -f "$STAGE/keyless/$file" "$KEYLESS_DIR/$file"
    done
  elif [ -d "$KEYLESS_DIR" ]; then
    rm -rf "${KEYLESS_DIR:?}"
  fi
  stage_remove
}
# What start leaves behind on exit (success, failure, Ctrl-C or TERM): the
# release pulls' Docker config, the staging folder, and a renewal it installed
# before a switch-over it didn't reach (KEYLESS_FIRST); and a runtime it
# stopped and did not replace is started again, unless the hand-over had
# begun (HANDING_OVER).
on_exit() {
  pull_config_remove
  stage_remove
  if [ -n "$KEYLESS_FIRST" ]; then
    remove_refresher || echo "run.sh: the renewal stays installed until its next run, which finds its script gone and turns itself off" >&2
    rm -rf "${KEYLESS_DIR:?}" || echo "run.sh: $KEYLESS_DIR stays, and the next start replaces it" >&2
    KEYLESS_FIRST=
  fi
  if [ -n "$HANDING_OVER" ]; then
    local stopped=''
    if [ -n "$RUNTIME_STOPPED" ]; then
      stopped=" The earlier release's runtime ($NAME) stays stopped until then: it would start jobs as their image's user, who can no longer write those files."
    fi
    echo "run.sh: this start stopped while it handed the installation's files to uid $RUNTIME_UID, the user this release runs every job as, before it replaced the runtime: run start again to finish.$stopped" >&2
    HANDING_OVER=
  elif [ -n "$RUNTIME_STOPPED" ]; then
    docker start "$NAME" >/dev/null 2>&1 ||
      echo "run.sh: this start stopped the runtime ($NAME) and could not start it again: docker start $NAME" >&2
  fi
  RUNTIME_STOPPED=
}

# The runtime start runs must be one whose job launcher passes JOB_USER as
# --user (RUNTIME_JOB_USER_LABEL on its image): an earlier release's runtime
# runs each job as its image's user (uid 1000 in the training image), who
# can't read the keys or write the job folders start hands to JOB_USER. A
# RELEASE_MANIFEST from such a release names one. Refused whatever the
# workload and on a Mac too: run.sh and its runtime are one release's. Read
# from the image start pulled and verified, before it runs anything from it,
# stops the running runtime or hands anything over. On Linux, once this
# installation's files are handed to JOB_USER (runtime.env, or a start that
# began to: config/handing-over), an earlier release's run.sh can't take them
# back either, as install.sh local refuses going back: the advice differs.
check_runtime_job_user() {
  local labels version='' digit_re='^[0-9]' what why advice older='that runtime'
  labels="$(docker image inspect --format '{{json .Config.Labels}}' "$RUNTIME_IMAGE")" ||
    die "cannot read the labels of $RUNTIME_IMAGE (above)"
  case "$labels" in *"\"$RUNTIME_JOB_USER_LABEL\":\"1\""*) return 0 ;; esac
  if [[ "$RELEASE_VERSION" =~ $digit_re ]]; then version="$RELEASE_VERSION" older="release $RELEASE_VERSION"; fi
  what="$RUNTIME_IMAGE${version:+, the runtime of release $version ($RELEASE_MANIFEST),} has no $RUNTIME_JOB_USER_LABEL=1 label"
  why="it is from before JOB_USER and runs each job as its image's user (uid 1000 in the training image), not as uid ${JOB_USER%%:*}, the user this run.sh hands the installation's keys and job files to"
  if [ "$(uname -s)" = Linux ] && { [ "$INSTALLED_JOB_USER" = "$JOB_USER" ] || grep -qs '^JOB_USER=.' "$CONFIG_DIR/handing-over"; }; then
    advice="This installation's files are already handed to uid ${JOB_USER%%:*} (or a start began to hand them over), so on Linux that runtime's training jobs could no longer write them, whichever run.sh starts it. Start a release whose runtime has the label (this run.sh's own, or a later one), or $older as another runtime, with its own NAME, FIRESIDE_HOME, API_PORT and ARTIFACT_ROOT (unset, or a folder of its own)"
  elif [ -n "$version" ]; then
    advice="Start release $version with its own run.sh, from a checkout of its release tag, or this run.sh with its own release's manifest"
  else
    advice="Build the runtime from this checkout (runtime/Dockerfile), or start that image with its own release's run.sh"
  fi
  die "$what: $why. $advice. Nothing was stopped or handed over"
}

# The first run of a job image, as the jobs' user: one this daemon can't run
# (an emulated one without emulation) stops the start here, before anything
# changes. What it prints is not read.
runs_as_job_user() {
  local hint=''
  case " $EMULATED_IMAGES " in
    *" $1 "*) hint=": this Docker daemon has no linux/amd64 emulation for it (Docker Desktop has; on Linux, install QEMU's binfmt handlers), or pick a workload without it (WORKLOAD; install.sh local --workload)" ;;
  esac
  docker run --rm --user "$JOB_USER" --entrypoint id "$1" -u >/dev/null || die "cannot run $1 (above)$hint"
}

# The start that first runs every job as JOB_USER (runtime.env's differs: a
# new installation, or one an earlier release made, whose jobs ran as their
# images' users) hands their files to it (own_for_jobs). The running runtime
# is stopped first, so it starts no job as its image's user while the files
# change hands. A job an earlier release started that still runs as its
# image's user would keep writing files the others can't reach, so start
# refuses while one does: a job container whose /work is this installation's
# work folder (another installation's jobs mount their own). An earlier
# release's batch jobs already run as JOB_USER, so only its training jobs hold
# the start up. A start that stops before the hand-over, during the runtime's
# stop included (Ctrl-C, a failed docker stop), starts the runtime again
# (on_exit; docker start leaves a running one as it is).
quiesce_for_job_user() {
  [ "$INSTALLED_JOB_USER" != "$JOB_USER" ] || return 0
  if [ -n "$RUNTIME_PRESENT" ] && [ -n "$(docker ps -q --filter "name=^/$NAME\$")" ]; then
    echo "stopping the runtime ($NAME, up to 60 s) to hand its files to uid $RUNTIME_UID, the user this release runs every job as"
    RUNTIME_STOPPED=1
    docker stop --time 60 "$NAME" >/dev/null
  fi
  local ids info user source name home blocking=''
  ids="$(docker ps -q --filter 'name=^/fireside-(training|batch)-')"
  [ -n "$ids" ] || return 0
  home="$(path_id "$FIRESIDE_HOME")"
  # A container that ended since ps listed it is gone (a job's cleanup
  # container, run with --rm; another installation's job, which its runtime
  # removed): inspect prints the others and fails, which is no reason to stop.
  # shellcheck disable=SC2086 # one container ID per word
  info="$(docker container inspect --format '{{.Config.User}}|{{range .Mounts}}{{if eq .Destination "/work"}}{{.Source}}{{end}}{{end}}|{{.Name}}' $ids 2>/dev/null)" || true
  while IFS='|' read -r user source name; do
    [ "$user" != "$JOB_USER" ] || continue
    [ -n "$source" ] || continue
    # Docker reports the path a job was given cleaned (no repeated or
    # trailing /), maybe resolved: its folder, FIRESIDE_HOME, is compared by
    # its physical path (the work folder itself may be another user's, 0700),
    # so a FIRESIDE_HOME given through a link or with a trailing / matches.
    case "$(path_id "${source%/*}")/${source##*/}" in
      "$home/${WORK_DIR##*/}" | "$home/${BATCH_WORK_DIR##*/}") blocking="$blocking, ${name#/}" ;;
    esac
  done <<<"$info"
  [ -z "$blocking" ] ||
    die "jobs an earlier release started still run as their image's user (${blocking#, }): this release runs every job as uid $RUNTIME_UID and hands their files to it. Wait until they end ($0 status) or cancel them, then start again."
}

# The one-time hand-over, on the start that sets JOB_USER (own_for_jobs):
# what an earlier release's jobs left, owned by their images' users (the
# training image's 1000, or a WORKLOAD=both root's group), goes to JOB_USER.
# It covers the jobs' folders (those with a job.json), the shared _ folders
# (_leases, _datasets, _requests, _logs) and the work folders, recursively;
# a folder of yours in the root is left alone. It runs as root in the runtime
# image, on its mounts only: symlinks are changed, not followed (find -P,
# chown -h), and -xdev keeps it on the mounts. Arguments: the owner, the
# root's mount (- for none) and the work folders' mounts.
#
# A file with more than one name (a hard link) is handed over only when every
# name is in those folders (linked), as when a job store's create, which links
# a temporary file to its name and then removes it, was cut short. One with a
# name elsewhere is another file's too, maybe one of yours a job's folder
# links to: it keeps its owner, and its path is printed, one a line, for
# own_for_jobs to name.
#
# An earlier release's batch jobs ran as their image's user, uid 10001, the
# jobs' user already, so they run on through the hand-over
# (quiesce_for_job_user) and go on writing: a file one replaces (mkstemp,
# then os.replace) or removes between find's look and chown's is gone. chown
# goes a batch at a time (each); a batch that fails is done again file by
# file, where a file no longer there is no error and one there that can't be
# changed is. Whatever such a job writes is uid 10001's, its owner, whichever
# group it gets. A create it makes meanwhile links a name and removes one:
# linked counts the names before the links, so it never takes such a file
# for another's. find runs linked once a file (-exec ... ;), whose status
# is only a test: a linked that fails runs false (-exec ... +), which fails
# find.
# shellcheck disable=SC2016 # expanded by sh in the container
REOWN='set -eu
owner=$1 root=$2
shift 2
if [ "$root" != - ]; then
  for entry in "$root"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    case "${entry##*/}" in
      _leases | _datasets | _requests | _logs) set -- "$@" "$entry" ;;
      *) if [ -e "$entry/job.json" ]; then set -- "$@" "$entry"; fi ;;
    esac
  done
fi
each='\''chown -h "$0" "$@" 2>/dev/null && exit 0
s=0
for f; do
  err=$(chown -h "$0" "$f" 2>&1) && continue
  if [ -e "$f" ] || [ -L "$f" ]; then echo "$err" >&2; s=1; fi
done
exit $s'\''
linked='\''f=$1
shift
names=$(find "$@" -xdev -ignore_readdir_race -samefile "$f" -printf x 2>/dev/null | wc -c)
links=$(find "$f" -maxdepth 0 -printf %n 2>/dev/null) && [ -n "$links" ] || exit 0
if [ "$names" -lt "$links" ]; then printf "%s\n" "$f" && exit 0; fi
exec sh -c "$each" "$0" "$f"'\''
export each
find "$@" -xdev -ignore_readdir_race ! \( -user "${owner%%:*}" -group "${owner#*:}" \) \
  \( \( -type d -o -links 1 \) -exec sh -c "$each" "$owner" {} + -o -exec sh -c "$linked" "$owner" {} "$@" \; -o -exec false {} + \)'

# The jobs run as JOB_USER, which must read the key files and write in the
# work folders and a local artifact root, where the runtime, the same user,
# writes too. One user owns them all: the keys, the work folders (0700, each
# its jobs' alone, as on a VM: prepare.sh, both.sh; the runtime only reads
# the free space, through its mount) and a local root. Only those tops are
# handed over, not their contents: the jobs and the runtime create everything
# below as that user, and a start stays fast however much they have written.
# The start that sets JOB_USER also hands over what an earlier release's jobs
# left (REOWN). Docker does it, as root in the runtime image (this daemon's
# own platform), so no sudo is needed (Docker Desktop maps ownership anyway).
# The keys are the staged ones, which switch_over then moves into place as
# they are. With WORKLOAD=both the batch jobs keep a key copy and a work
# folder of their own, as on a VM.
#
# The root is the jobs' user's and in your group (id -g). Its group and
# others keep the read and search they had: one start creates gets your
# umask's, one you made 0700 stays closed to others. Never write, which only
# its owner needs, nor setgid, as an earlier release's WORKLOAD=both root
# was. Your group can always search it: start's own check of the root
# (check_local_root) enters it, and you are no longer its owner.
#
# The start that begins the hand-over first writes CONFIG_DIR/handing-over,
# which switch_over removes once runtime.env has JOB_USER: until then a start
# that stopped has begun it, and install.sh local refuses to go back to a
# release from before JOB_USER, as it does after.
own_for_jobs() {
  local mounts=(-v "$STAGE:/stage" -v "$WORK_DIR:/work") keys=(/stage/api-key) staged=("$STAGE/api-key") dirs=(/work) root=''
  if [ "$RUN_WORKLOAD" = both ]; then
    mounts+=(-v "$BATCH_WORK_DIR:/batch-work")
    keys+=(/stage/api-key-batch)
    staged+=("$STAGE/api-key-batch")
    dirs+=(/batch-work)
  fi
  case "$ARTIFACT_ROOT" in /*) root=/jobs && mounts+=(-v "$ARTIFACT_ROOT:/jobs") ;; esac
  # From here an earlier release's runtime can no longer run its jobs.
  if [ "$INSTALLED_JOB_USER" != "$JOB_USER" ]; then
    {
      echo "JOB_USER=$JOB_USER"
      if [ -n "$RELEASE_VERSION" ]; then echo "FIRESIDE_RELEASE_VERSION=$RELEASE_VERSION"; fi
    } >"$CONFIG_DIR/handing-over"
    HANDING_OVER=1
  fi
  # Docker Desktop on a Mac keeps a container's chown of a file in your folder
  # as an extended attribute of that file, which it can write only while the
  # file is writable by you: a 0400 key would refuse it ("Permission denied").
  # So the staged keys (0400, write_key and refresh-key.sh --into) are made
  # yours to write first, and 0400 again once they are the jobs' user's.
  chmod u+w "${staged[@]}"
  docker run --rm --user 0 --entrypoint chown "${mounts[@]}" "$RUNTIME_IMAGE" "$JOB_USER" "${keys[@]}" "${dirs[@]}"
  docker run --rm --user 0 --entrypoint chmod "${mounts[@]}" "$RUNTIME_IMAGE" 0400 "${keys[@]}"
  docker run --rm --user 0 --entrypoint chmod "${mounts[@]}" "$RUNTIME_IMAGE" 0700 "${dirs[@]}"
  if [ -n "$root" ]; then
    docker run --rm --user 0 --entrypoint chown "${mounts[@]}" "$RUNTIME_IMAGE" "${JOB_USER%%:*}:$(id -g)" "$root"
    # GNU chmod keeps a directory's setgid bit unless told otherwise.
    docker run --rm --user 0 --entrypoint chmod "${mounts[@]}" "$RUNTIME_IMAGE" u=rwx,g-ws,o-w,g+x "$root"
  fi
  if [ "$INSTALLED_JOB_USER" != "$JOB_USER" ]; then
    local left path
    left="$(docker run --rm --user 0 --entrypoint sh "${mounts[@]}" "$RUNTIME_IMAGE" -c "$REOWN" sh "$JOB_USER" "${root:--}" "${dirs[@]}")"
    # The files REOWN left to their owners, by their paths in its mounts.
    while IFS= read -r path; do
      case "$path" in
        '') continue ;;
        /jobs/*) path="$ARTIFACT_ROOT/${path#/jobs/}" ;;
        /work/*) path="$WORK_DIR/${path#/work/}" ;;
        /batch-work/*) path="$BATCH_WORK_DIR/${path#/batch-work/}" ;;
      esac
      echo "run.sh: $path keeps its owner: it is a hard link to a file with a name outside the jobs' folders (one of yours, maybe), which the hand-over to uid $RUNTIME_UID leaves as it is" >&2
    done <<<"$left"
  fi
}

# The release pulls' Docker config (RELEASE_REGISTRY=ecr or
# FIRESIDE_REGISTRY_AUTH): a folder of its own, $FIRESIDE_HOME/.docker-<registry>.*,
# that the release login goes into, removed once start has pulled and on exit.
# Your own Docker credentials, a login to the same registry included, are
# neither read nor changed. Docker still reaches your daemon as you do: the
# same context, from your context store (its address and TLS settings), and
# DOCKER_HOST or DOCKER_CONTEXT if you set them, and the TLS files of
# DOCKER_TLS_VERIFY or DOCKER_TLS where Docker looks for them by default (your
# Docker config folder, which this moves: DOCKER_CERT_PATH names it for the
# pulls). For FIRESIDE_REGISTRY_AUTH (gcp), only over a channel that protects
# the token the daemon gets (check_docker_endpoint); the ECR login keeps its
# behavior.
PULL_CONFIG=
PULL_SET_CERT_PATH=
pull_config() {
  local context yours="${DOCKER_CONFIG:-$HOME/.docker}"
  # Your current context, read before DOCKER_CONFIG moves (inspect, not
  # show: Docker 20.10 has no context show). Never a guess: another context
  # would pull to another daemon.
  context="$(context_inspect '{{.Name}}')" || context=
  case "$context" in
    [a-zA-Z0-9]*) ;;
    *) die "cannot read your current Docker context (docker context inspect$(context_error)), which the release pull must use" ;;
  esac
  if [ "$1" = gcp ]; then check_docker_endpoint "$context"; fi
  PULL_SAVED_CONFIG="${DOCKER_CONFIG-}"
  make_home
  PULL_CONFIG="$(mktemp -d "$FIRESIDE_HOME/.docker-$1.XXXXXX")"
  trap on_exit EXIT
  # An auth entry: Docker then keeps logins in this file rather than in the
  # system's default credential store (the macOS keychain, which every config
  # shares). Your context store is linked, and only read.
  printf '{"auths": {"fireside.invalid": {}}, "currentContext": "%s"}\n' "$context" >"$PULL_CONFIG/config.json"
  if [ -d "$yours/contexts" ]; then ln -s "$yours/contexts" "$PULL_CONFIG/contexts"; fi
  if [ -n "${DOCKER_TLS_VERIFY:-}${DOCKER_TLS:-}" ] && [ -z "${DOCKER_CERT_PATH:-}" ]; then
    PULL_SET_CERT_PATH=1
    export DOCKER_CERT_PATH="$yours"
  fi
  export DOCKER_CONFIG="$PULL_CONFIG"
}
# docker context inspect of the context Docker uses (DOCKER_HOST's, else
# DOCKER_CONTEXT or your current one), in this format; Docker's error goes to
# the stage, for context_error.
context_inspect() {
  docker context inspect --format "$1" 2>"$STAGE/context-error" </dev/null
}
context_error() {
  local error
  error="$(grep . "$STAGE/context-error" 2>/dev/null | tail -n 1)" || true
  if [ -n "$error" ]; then printf ': %s' "$error"; fi
}
# Docker hands the daemon the registry token with every pull, so a daemon
# reached over plain TCP would get it unencrypted. Before registry-login.sh
# mints one (FIRESIDE_REGISTRY_AUTH), the endpoint must be a local socket
# (unix://, npipe://), SSH (ssh://) or TCP with verified TLS: TLS material
# that does not skip verification (DOCKER_TLS_VERIFY with DOCKER_HOST). The
# endpoint is the one Docker resolves, as docker context inspect reports it:
# DOCKER_HOST's when set (it wins over DOCKER_CONTEXT, as it does for docker;
# a bare host:port is TCP), else your context's.
check_docker_endpoint() {
  local info host skip files tls='' where="your Docker context $1"
  if [ -n "${DOCKER_HOST:-}" ]; then where=DOCKER_HOST; fi
  # shellcheck disable=SC2016 # a Go template, for docker
  info="$(context_inspect '{{.Endpoints.docker.Host}} {{.Endpoints.docker.SkipTLSVerify}}{{range $k, $v := .TLSMaterial}}{{if eq $k "docker"}}{{range $v}} {{.}}{{end}}{{end}}{{end}}')" || info=
  read -r host skip files <<<"$info"
  if [ "$skip" = false ] && [ -n "$files" ]; then tls=verified; fi
  case "$host" in
    unix://* | npipe://* | ssh://*) ;;
    tcp://*)
      [ -n "$tls" ] ||
        die "$where reaches the Docker daemon at $host without verified TLS, and the release pull would hand that daemon a registry credential over it: set DOCKER_TLS_VERIFY=1 and DOCKER_CERT_PATH for a daemon that serves TLS (or use a context with its TLS files), or reach it over unix://, npipe:// or ssh://"
      ;;
    *) die "cannot tell how $where reaches the Docker daemon ('$host'$(context_error)), so no registry credential is handed to it: use a unix://, npipe:// or ssh:// endpoint, or tcp:// with verified TLS" ;;
  esac
}
# Removes the login with its config (not what the link points to), and gives
# Docker back your config (and DOCKER_CERT_PATH as you had it).
pull_config_remove() {
  [ -n "$PULL_CONFIG" ] || return 0
  rm -rf "$PULL_CONFIG"
  PULL_CONFIG=
  if [ -n "$PULL_SAVED_CONFIG" ]; then export DOCKER_CONFIG="$PULL_SAVED_CONFIG"; else unset DOCKER_CONFIG; fi
  if [ -n "$PULL_SET_CERT_PATH" ]; then
    PULL_SET_CERT_PATH=
    unset DOCKER_CERT_PATH
  fi
}

# With RELEASE_REGISTRY=ecr: Docker logs in to the release ECR, in
# pull_config's folder, with a Fireworks OIDC token minted with the key
# write_key just staged (the helper an AWS VM runs,
# infra/common/runtime_host/scripts/fireside-ecr-login.sh).
ecr_login() {
  [ "${RELEASE_REGISTRY:-}" = ecr ] || return 0
  local registry="${RUNTIME_IMAGE%/*}"
  local host="${registry%%/*}"
  pull_config ecr
  # AWS_REGION empty: STS in the registry's region, whatever your shell's is.
  FIRESIDE_REGISTRY="$registry" \
    FIRESIDE_REGISTRY_ROLE_ARN="${FIRESIDE_REGISTRY_ROLE_ARN:-arn:aws:iam::${host%%.*}:role/fireside-release-ecr-pull}" \
    FIREWORKS_ACCOUNT_ID="$FIREWORKS_ACCOUNT_ID" FIREWORKS_API_URL="${FIREWORKS_BASE_URL:-https://api.fireworks.ai}" \
    FIREWORKS_API_KEY_FILE="$STAGE/api-key" STATE_DIR="$FIRESIDE_HOME/state" CONFIG_DIR="$CONFIG_DIR" \
    RELEASE_SIGNING_DIR="$(dirname "$0")/../common/runtime_host/release-signing" AWS_REGION='' \
    RUNTIME_IMAGE="$RUNTIME_IMAGE" JOB_IMAGE="$JOB_IMAGE" BATCH_JOB_IMAGE="${BATCH_JOB_IMAGE:-}" \
    bash "$(dirname "$0")/../common/runtime_host/scripts/fireside-ecr-login.sh" || die "cannot log in to the release ECR"
}

# docker pull [--platform P] <image>, after a line naming the image: on a
# terminal with Docker's own progress (a first start pulls several GB), quiet
# elsewhere. registry-login.sh pulls the same way.
docker_pull() {
  local image name
  for image in "$@"; do :; done
  name="${image%@*}"
  echo "pulling ${name##*/}${2:+ for $2}"
  if [ -t 1 ]; then docker pull "$@"; else docker pull --quiet "$@" >/dev/null; fi
}

# FIRESIDE_REGISTRY_AUTH picks how start logs in to Fireworks' release
# registry on Google Cloud (images, registry-login.sh). RELEASE_REGISTRY=ecr
# pulls the release ECR's copies (ecr_images) with a login of its own, so the
# two together are refused, before start writes anything.
check_registry_auth() {
  case "${FIRESIDE_REGISTRY_AUTH:-}" in
    '') return 0 ;;
    api-key) ;;
    *) die "FIRESIDE_REGISTRY_AUTH must be api-key or unset, not '$FIRESIDE_REGISTRY_AUTH'" ;;
  esac
  [ -z "${RELEASE_REGISTRY:-}" ] ||
    die "FIRESIDE_REGISTRY_AUTH and RELEASE_REGISTRY can't be set together: FIRESIDE_REGISTRY_AUTH logs in to Fireworks' release registry on Google Cloud (images), RELEASE_REGISTRY=ecr pulls the release ECR's copies (ecr_images) with its own login; unset one of them"
}

start() {
  check_registry_auth
  pick_workload
  pick_key_source
  read_manifest start
  check_images
  stage
  check_name
  write_config
  if [ "$RUN_KEY_SOURCE" = api-key ]; then
    write_key
  else
    write_keyless
    stage_key
  fi
  ecr_login
  local image
  if [ -n "${FIRESIDE_REGISTRY_AUTH:-}" ]; then
    # The images this machine lacks, from the release registry with a
    # short-lived token that registry-login.sh writes into pull_config's
    # folder, never with your own Docker login; it refuses images anywhere
    # else.
    pull_config gcp
    # Keyless: registry-login.sh mints a key for each token it asks for.
    local mint=''
    if [ "$RUN_KEY_SOURCE" != api-key ]; then mint="$STAGE/keyless/refresh-key.sh"; fi
    FIRESIDE_RELEASE_REGISTRY="$FIRESIDE_RELEASE_REGISTRY" EMULATED_IMAGES="$EMULATED_IMAGES" KEY_MINT="$mint" \
      bash "$(dirname "$0")/registry-login.sh" "$RUNTIME_IMAGE" "$JOB_IMAGE" ${BATCH_JOB_IMAGE:+"$BATCH_JOB_IMAGE"} ||
      die "cannot pull the release images (above)"
  else
    for image in "$JOB_IMAGE" ${BATCH_JOB_IMAGE:+"$BATCH_JOB_IMAGE"}; do
      # An emulated image's index has no build for this daemon: a plain pull
      # would find no match.
      local platform=()
      case " $EMULATED_IMAGES " in *" $image "*) platform=(--platform linux/amd64) ;; esac
      docker_pull ${platform[@]+"${platform[@]}"} "$image" ||
        docker image inspect "$image" >/dev/null 2>&1 || die "cannot pull $image"
    done
    docker image inspect "$RUNTIME_IMAGE" >/dev/null 2>&1 || docker_pull "$RUNTIME_IMAGE" || die "cannot find $RUNTIME_IMAGE"
  fi
  pull_config_remove
  # All must be images of the signed release, checked offline against
  # RELEASE_MANIFEST and its bundle, RELEASE_MANIFEST.sigstore.json (same
  # verifier as a VM). A failure stops the start; ALLOW_UNSIGNED_IMAGES=1
  # skips it for local builds.
  bash "$(dirname "$0")/../common/runtime_host/release-signing/verify-release.sh" \
    "${RELEASE_MANIFEST:-$FIRESIDE_HOME/no-release-manifest}" "$RUNTIME_IMAGE" "$JOB_IMAGE" ${BATCH_JOB_IMAGE:+"$BATCH_JOB_IMAGE"}
  check_runtime_job_user
  # The socket's group as containers see it (root on Docker Desktop, docker on Linux).
  local socket_gid
  socket_gid="$(docker run --rm --entrypoint stat -v /var/run/docker.sock:/var/run/docker.sock "$RUNTIME_IMAGE" -c %g /var/run/docker.sock)"
  docker volume create "$DATA_VOLUME" >/dev/null
  # The jobs' work folder is mounted read-only at its own path so the
  # console's Runtime page can report the free space on the Mac's disk: the
  # Temporal volume lives in Docker Desktop's VM, on another filesystem.
  # The runtime's API keeps datasets under a local artifact root; it runs as
  # the jobs' user (JOB_USER), so it can write there too.
  local root_mount=() dir
  case "$ARTIFACT_ROOT" in /*) root_mount=(-v "$ARTIFACT_ROOT:$ARTIFACT_ROOT") ;; esac
  # ValidateDatasetUpload reads a file in a dataset folder to check it.
  for dir in ${DATASET_DIR_LIST[@]+"${DATASET_DIR_LIST[@]}"}; do
    root_mount+=(-v "$dir:$dir:ro")
  done
  # The Gateway API, on this machine's loopback only.
  local publish=()
  if [ -n "${API_PORT:-}" ]; then
    case "$API_PORT" in '' | *[!0-9]*) die "API_PORT must be a port number" ;; esac
    publish=(-p "127.0.0.1:$API_PORT:8080")
  fi
  # Everything checked: the job images run as the jobs' user, the running
  # runtime is stopped for the start that hands the files to that user, the
  # staged keys go to it, and the new configuration and keys replace the
  # running installation's (stage).
  runs_as_job_user "$JOB_IMAGE"
  if [ "$RUN_WORKLOAD" = both ]; then runs_as_job_user "$BATCH_JOB_IMAGE"; fi
  # Keyless: a fresh key, which the pulls may have outlasted: the new
  # renewal's first run's, unless runtime.env already names it (an upgrade of
  # a keyless installation, whose renewal is in place).
  if [ "$RUN_KEY_SOURCE" != api-key ]; then
    if grep -qxF "KEY_REFRESH=$(path_id "$FIRESIDE_HOME")/keyless" "$CONFIG_DIR/runtime.env" 2>/dev/null; then
      stage_key
    else
      first_renewal
    fi
  fi
  quiesce_for_job_user
  own_for_jobs
  # Back to your API key: the renewal goes first, so none renews over it.
  # One that stays writes nothing once runtime.env no longer names its folder
  # (refresh-key.sh), and turns itself off once switch_over removes it.
  if [ "$RUN_KEY_SOURCE" = api-key ] && [ -d "$KEYLESS_DIR" ]; then
    remove_refresher || echo "run.sh: the renewal stays installed until its next run, which finds its script gone and turns itself off" >&2
  fi
  switch_over
  if [ -n "$RUNTIME_PRESENT" ]; then docker rm -f "$NAME" >/dev/null 2>&1 || true; fi
  RUNTIME_STOPPED='' HANDING_OVER=''
  docker run -d --name "$NAME" --label "$RUNTIME_LABEL=$RUNTIME_ID" --init --restart unless-stopped \
    --user "$RUNTIME_UID:$RUNTIME_UID" \
    --read-only --tmpfs /tmp:rw,nosuid,nodev,noexec,size=64m \
    --cap-drop ALL --security-opt no-new-privileges \
    --group-add "$socket_gid" \
    --env-file "$CONFIG_DIR/runtime.env" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$DATA_VOLUME:/var/lib/fireside/temporal" \
    -v "$CONFIG_DIR:$CONFIG_DIR:ro" \
    -v "$WORK_DIR:$WORK_DIR:ro" \
    ${root_mount[@]+"${root_mount[@]}"} \
    ${publish[@]+"${publish[@]}"} \
    "$RUNTIME_IMAGE" serve >/dev/null
  # Keyless: the renewal, now that runtime.env names it, renews the key in
  # the key folders, with their checks (refresh-key.sh), and the key the
  # runtime starts with, which the hand-over may have outlasted.
  if [ "$RUN_KEY_SOURCE" != api-key ]; then
    install_refresher
    echo "key: keyless, from $RUN_KEY_SOURCE for $RUN_SERVICE_ACCOUNT, renewed every minute ($0 status)"
  fi
  if [ -n "$RUN_WORKLOAD" ]; then echo "workload: $RUN_WORKLOAD"; fi
  echo "started $NAME; jobs under $ARTIFACT_ROOT. Logs: $0 logs"
  if [ -n "${API_PORT:-}" ] && [ "${API_TLS:-}" = self ]; then
    echo "the Gateway API, over TLS: https://127.0.0.1:$API_PORT. Connect a client with: $0 pair"
  elif [ -n "${API_PORT:-}" ]; then
    echo "the Gateway API (firectl and the SDK): http://127.0.0.1:$API_PORT"
  fi
  if [ -n "${API_PORT:-}" ] && [ "$RUN_KEY_SOURCE" != api-key ]; then
    local who="any member"
    if [ "$RUN_API_AUTH_ROLE" = admin ]; then who="an admin"; fi
    echo "it takes the sign-in (firectl signin) of $who of account $FIREWORKS_ACCOUNT_ID, not API keys"
  fi
}

case "${1:-}" in
  start) start ;;
  images)
    check_registry_auth
    pick_workload
    read_manifest images >/dev/null
    check_images
    echo "RUNTIME_IMAGE=$RUNTIME_IMAGE"
    echo "JOB_IMAGE=$JOB_IMAGE"
    if [ -n "${BATCH_JOB_IMAGE:-}" ]; then echo "BATCH_JOB_IMAGE=$BATCH_JOB_IMAGE"; fi
    if [ -n "$RUN_WORKLOAD" ]; then echo "WORKLOAD=$RUN_WORKLOAD"; fi
    if [ -n "$EMULATED_IMAGES" ]; then echo "EMULATED_IMAGES=$EMULATED_IMAGES"; fi
    ;;
  stop) docker stop --time 60 "$NAME" >/dev/null && echo "stopped $NAME" ;;
  logs) exec docker logs -f "$NAME" ;;
  pair) exec docker exec "$NAME" fireside-runtime pair "${@:2}" ;;
  status)
    docker ps -a --filter "name=^/$NAME\$" --format '{{.Names}}\t{{.Status}}'
    docker ps -a --filter "label=fireside.training-job" --format '{{.Names}}\t{{.Status}}'
    docker ps -a --filter "label=fireside.batch-job" --format '{{.Names}}\t{{.Status}}'
    key_status
    ;;
  refresh)
    # Its outcome is the line it adds to last.log; a run that fails without
    # adding one (a broken script, or a folder it can't write, perhaps after
    # it renewed the key) says why on stderr, rather than leave the last
    # run's line as its outcome.
    [ -f "$KEYLESS_DIR/refresh-key.sh" ] || die "this installation's key is not keyless ($KEYLESS_DIR)"
    rc=0 before="$(tail -n 1 "$KEYLESS_DIR/last.log" 2>/dev/null)" || before=
    err="$(bash "$KEYLESS_DIR/refresh-key.sh" </dev/null 2>&1 >/dev/null)" || rc=$?
    after="$(tail -n 1 "$KEYLESS_DIR/last.log" 2>/dev/null)" || after=
    if [ "$rc" -eq 0 ] || { [ -n "$after" ] && [ "$after" != "$before" ]; }; then
      [ -z "$after" ] || printf '%s\n' "$after"
    else
      die "the key's renewal exited $rc and added no line to $KEYLESS_DIR/last.log: ${err:-no message}"
    fi
    exit "$rc"
    ;;
  refresh-off)
    [ -d "$KEYLESS_DIR" ] || die "this installation's key is not keyless ($KEYLESS_DIR)"
    remove_refresher || exit 1
    if keyless_installed; then
      echo "removed the key's renewal: the runtime's key expires within five minutes. $0 start sets it up again"
    else
      echo "removed the key's renewal a keyless start that didn't finish left: the runtime's key isn't keyless, and its next start removes $KEYLESS_DIR"
    fi
    ;;
  *) die "usage: $0 start | stop | logs | status | images | pair [--pem] | refresh | refresh-off" ;;
esac
