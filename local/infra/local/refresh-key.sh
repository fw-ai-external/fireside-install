#!/bin/bash
# refresh-key.sh: the keyless local runtime's key (run.sh start with
# KEY_SOURCE=gcloud:<service-account-email> or aws). Exchanges your cloud
# sign-in for a short-lived Fireworks key with the VMs' own exchange
# (fetch-api-key.sh, identity-token.sh's token), and puts it where the jobs
# read it on every call:
#
#   refresh-key.sh              the scheduled run, every minute, as you (launchd
#                               or a systemd user timer, run.sh's
#                               install_refresher): renames the key into
#                               KEY_DIR/api-key (and BATCH_KEY_DIR/api-key),
#                               0444, while runtime.env names this folder
#                               (KEY_REFRESH=); before that, into first/ for
#                               the start that installed it, while that start
#                               runs (first/start.pid); and nothing otherwise
#   refresh-key.sh --into DIR   start's: the same exchange, once, into
#                               DIR/api-key (and DIR/api-key-batch), 0400
#
# It runs from $FIRESIDE_HOME/keyless, where start put it beside
# fetch-api-key.sh, identity-token.sh and keyless.env. keyless.env holds
# start's settings (no secret): read here as data, one KEY=value a line,
# known keys only, never sourced. The exchange runs with those settings alone
# (env -i), so start's exchange and the scheduled ones see the same
# environment, whatever the shell or the scheduler adds.
#
# A run that fails writes no key: the one in place, which lives five minutes,
# keeps working until it expires. So signing out (gcloud auth revoke, an
# expired AWS session) stops the runtime calling Fireworks within five
# minutes. The scheduled run tries again 10 seconds after a failure, for 50
# seconds at most (a hung gcloud or network is stopped), and writes the
# outcome to last.log: the time, the key's expiry and the first 12 hex digits
# of its SHA-256, never the key or a token.
set -euo pipefail
# Never traced: the key passes through files only, but a trace would show
# them being written.
set +x
umask 077

here="$(cd "$(dirname "$0")" && pwd -P)"
into=''
case "${1:-}" in
  '') ;;
  --into)
    [ $# -eq 2 ] && [ -d "$2" ] || { echo "usage: $0 [--into DIR]" >&2; exit 2; }
    into="$2"
    ;;
  *) echo "usage: $0 [--into DIR]" >&2; exit 2 ;;
esac

# The outcome, as last.log's last line (and on stderr when run by hand).
log="$here/last.log"
say() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
  if [ -n "$into" ]; then
    echo "refresh-key: $*" >&2
  else
    printf '%s\n' "$line" >>"$here/.last.log.$$"
    if [ -t 2 ]; then echo "$line" >&2; fi
  fi
}
finish() {
  if [ -z "$into" ] && [ -f "$here/.last.log.$$" ]; then mv -f "$here/.last.log.$$" "$log"; fi
}
fail() {
  say "failed: $*"
  exit 1
}

# keyless.env, read as data.
allowed=" FIRESIDE_HOME CONFIG_DIR KEY_DIR BATCH_KEY_DIR KEY_SOURCE FIREWORKS_SERVICE_ACCOUNT PATH HOME GCLOUD GCLOUD_ACCOUNT CLOUDSDK_CONFIG CLOUDSDK_ACTIVE_CONFIG_NAME CLOUDSDK_PYTHON AWS_CLI AWS_PROFILE AWS_DEFAULT_PROFILE AWS_REGION AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CA_BUNDLE AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_SESSION_NAME HTTPS_PROXY https_proxy NO_PROXY no_proxy CURL_CA_BUNDLE SSL_CERT_FILE "
# run.sh's own paths, which this reads and the exchange must not see (it has
# its own KEY_DIR, below).
own=" FIRESIDE_HOME CONFIG_DIR KEY_DIR BATCH_KEY_DIR "
seen=" "
child=()
FIRESIDE_HOME='' CONFIG_DIR='' KEY_DIR='' BATCH_KEY_DIR='' KEY_SOURCE='' FIREWORKS_SERVICE_ACCOUNT=''
trap finish EXIT
[ -f "$here/keyless.env" ] || fail "$here/keyless.env is missing: run run.sh start again"
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] || continue
  case "$line" in
    *=*) ;;
    *) fail "keyless.env: a line that is not KEY=value" ;;
  esac
  key="${line%%=*}" value="${line#*=}"
  case "$allowed" in *" $key "*) ;; *) fail "keyless.env: unknown setting $key" ;; esac
  case "$seen" in *" $key "*) fail "keyless.env: $key twice" ;; esac
  case "$value" in *$'\r'*) fail "keyless.env: $key holds a line break" ;; esac
  seen="$seen$key "
  case "$key" in
    FIRESIDE_HOME) FIRESIDE_HOME="$value" ;;
    CONFIG_DIR) CONFIG_DIR="$value" ;;
    KEY_DIR) KEY_DIR="$value" ;;
    BATCH_KEY_DIR) BATCH_KEY_DIR="$value" ;;
    KEY_SOURCE) KEY_SOURCE="$value" ;;
    FIREWORKS_SERVICE_ACCOUNT) FIREWORKS_SERVICE_ACCOUNT="$value" ;;
  esac
  case "$own" in *" $key "*) ;; *) child+=("$key=$value") ;; esac
done <"$here/keyless.env"
for key in FIRESIDE_HOME CONFIG_DIR KEY_DIR KEY_SOURCE FIREWORKS_SERVICE_ACCOUNT PATH HOME; do
  case "$seen" in *" $key "*) ;; *) fail "keyless.env has no $key: run run.sh start again" ;; esac
done

# The scheduled run writes only for the runtime start set up: runtime.env names
# this folder until a start without keyless (or an earlier release's) replaces
# it, and then this run writes nothing. Before that, the start that installed
# it waits for one run that mints the key it switches over to, into first/
# (run.sh's first_renewal), 0400, as --into does; once that start is gone (a
# kill -9 before its switch-over), nothing. It waits a minute or two, so a
# start.pid older than ten minutes is a gone start's, whose pid a reboot gave
# to another process.
first=''
if [ -z "$into" ] && ! grep -qxF "KEY_REFRESH=$here" "$CONFIG_DIR/runtime.env" 2>/dev/null; then
  if [ ! -d "$here/first" ] || [ -L "$here/first" ] ||
    ! kill -0 "$(cat "$here/first/start.pid" 2>/dev/null)" 2>/dev/null ||
    [ -z "$(find "$here/first/start.pid" -mmin -10 2>/dev/null)" ]; then
    say "inactive: $CONFIG_DIR/runtime.env doesn't name this folder (KEY_REFRESH), so no key is written"
    exit 0
  fi
  first="$here/first"
fi

# The scheduled run's key copies are 0444, yours: the jobs' user (uid 10001)
# reads them through Docker's mount of the folder, and FIRESIDE_HOME, yours
# alone, keeps every other account out. So each run checks that it still is,
# and that the key folders are yours and closed to listing (0711), and writes
# nothing otherwise. Only the access bits count: a folder made in a setgid
# folder is setgid too (s for x, S for -), which chmod 0711 keeps. On a Mac
# an ACL entry that allows lets an account in whatever the mode says, so none
# may (the Mac's ls -e lists them after the mode's line: /bin/ls, when GNU
# ls, which has no -e, comes first on your PATH). On Linux the mode's group
# bits are the ACL's mask, which caps every entry.
private() {
  local mode
  [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || return 1
  mode="$(ls -led "$1" 2>/dev/null || /bin/ls -led "$1" 2>/dev/null || ls -ld "$1")"
  case "$mode" in *$'\n'*' allow '*) return 1 ;; esac
  [ -n "$2" ] || return 0
  mode="${mode:4:6}" mode="${mode//s/x}" mode="${mode//S/-}" mode="${mode//t/x}" mode="${mode//T/-}"
  [ "$mode" = "$2" ]
}
if [ -z "$into" ]; then
  private "$FIRESIDE_HOME" ------ ||
    fail "FIRESIDE_HOME ($FIRESIDE_HOME) is not yours alone (chmod go-rwx $FIRESIDE_HOME; an ACL, on a Mac: chmod -N $FIRESIDE_HOME), and the key copies in it are readable by every account that reaches them: no key written"
fi
# Before the switch-over (first/), the key folders there already (an
# installation on your API key's) must be yours with no such ACL entry, which
# the switch-over keeps: it sets their mode alone.
if [ -z "$into" ]; then
  for dir in "$KEY_DIR" ${BATCH_KEY_DIR:+"$BATCH_KEY_DIR"}; do
    if [ -z "$first" ]; then
      private "$dir" --x--x || fail "$dir is not a folder of yours, 0711 with no ACL: no key written (run.sh start sets it up; an ACL, on a Mac: chmod -N $dir)"
    elif [ -e "$dir" ] || [ -L "$dir" ]; then
      private "$dir" '' || fail "$dir is not a folder of yours with no ACL, which its runtime's key would be renamed into: no key written (an ACL, on a Mac: chmod -N $dir)"
    fi
  done
fi

# Scratch for the token and the key: a folder per run, under this 0700
# folder, removed on exit, Ctrl-C and TERM (bash runs the EXIT trap on a
# signal only if it is trapped). One a killed run left is removed after ten
# minutes.
mkdir -p "$here/scratch"
find "$here/scratch" -mindepth 1 -maxdepth 1 -mmin +10 -exec rm -rf {} + 2>/dev/null || true
work="$(mktemp -d "$here/scratch/run.XXXXXX")"
# An attempt runs in a process group of its own (attempt, below), which a
# signal to this script does not reach: stopped here, with its watchdog.
# A stopped process (SIGTSTP, SIGTTIN) acts on TERM only once it continues.
pid='' dog=''
stop_group() {
  kill -TERM -- "-$1" 2>/dev/null || true
  kill -CONT -- "-$1" 2>/dev/null || true
}
stop_attempt() {
  if [ -n "$pid" ]; then stop_group "$pid"; fi
  if [ -n "$dog" ]; then stop_group "$dog"; fi
}
trap 'rm -rf "$work"; finish' EXIT
trap 'stop_attempt; say "failed: stopped (SIGINT)"; exit 130' INT
trap 'stop_attempt; say "failed: stopped (SIGTERM)"; exit 143' TERM
trap 'stop_attempt; say "failed: stopped (SIGHUP)"; exit 129' HUP

# fetch-api-key.sh as a VM runs it, with a state folder of its own (its key's
# owner: you) and no BATCH_KEY_DIR (this writes the batch copy itself). The
# token goes to Fireworks' API only: its URL is fetch-api-key.sh's default,
# never one from the environment.
mkdir "$work/state" "$work/key"
id -u >"$work/state/container-uid"
id -g >"$work/state/container-gid"
# Its process group is in the background of your terminal, if you have one
# (start, run.sh refresh): a tool that would prompt on /dev/tty (an MFA code,
# a credential helper) gets an error instead of being stopped by it.
exchange() {
  trap '' TTIN TTOU
  env -i ${child[@]+"${child[@]}"} \
    STATE_DIR="$work/state" KEY_DIR="$work/key" CONFIG_DIR="$here" BATCH_KEY_DIR='' TMPDIR="$work" \
    WIF_AUDIENCE=https://api.fireworks.ai CREDENTIAL_TTL_SECONDS=300 CREDENTIAL_REFRESH_MINUTES=1 \
    FIREWORKS_SERVICE_ACCOUNT="$FIREWORKS_SERVICE_ACCOUNT" KEY_SOURCE="$KEY_SOURCE" \
    CLOUDSDK_CORE_DISABLE_FILE_LOGGING=1 CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1 \
    "$BASH" "$here/fetch-api-key.sh"
}
# One attempt, stopped after $1 seconds: in a process group of its own (set
# -m), which the watchdog stops whole, gcloud or curl included, and notes
# (in a file of its own: the attempt may still be writing to out). macOS has
# no timeout(1).
attempt() {
  local rc=0
  rm -f "$work/stopped"
  set -m
  exchange </dev/null >"$work/out" 2>&1 &
  pid=$!
  (sleep "$1" && echo "stopped after $1 seconds" >"$work/stopped" && kill -TERM -- "-$pid" && kill -CONT -- "-$pid") </dev/null >/dev/null 2>&1 &
  dog=$!
  set +m
  wait "$pid" || rc=$?
  kill -TERM -- "-$dog" 2>/dev/null || true
  wait "$dog" 2>/dev/null || true
  pid='' dog=''
  return "$rc"
}
# Why an attempt failed: the watchdog's note, else its last two lines
# (fetch-api-key.sh's, after identity-token.sh's or curl's reason).
reason() {
  if [ -s "$work/stopped" ]; then
    cat "$work/stopped"
  else
    grep . "$work/out" | tail -n 2 | tr '\n' ' ' | sed 's/ $//'
  fi
}

if [ -n "$into" ]; then
  # start: once, with longer than a scheduled run has; its own message.
  attempt 120 || fail "$(reason)"
else
  # Within the systemd unit's 58 seconds: each attempt has the time left,
  # and another starts only if it would have 10 seconds or more. SECONDS
  # follows the clock, which a Mac's sleep or a clock change moves: a time
  # left outside 10 to 40 seconds after the pause ends the run instead.
  deadline=$((SECONDS + 50)) left=50
  until attempt "$left"; do
    [ $((SECONDS + 20)) -le "$deadline" ] || fail "$(reason)"
    sleep 10
    left=$((deadline - SECONDS))
    [ "$left" -ge 10 ] && [ "$left" -le 40 ] || fail "$(reason)"
  done
fi
[ -s "$work/key/api-key" ] || fail "the exchange wrote no key"

# The key's fingerprint for last.log (C5 in docs/credential-rotation.md): the
# first 12 hex digits of its SHA-256.
fingerprint() {
  if command -v sha256sum >/dev/null; then
    sha256sum <"$1"
  elif command -v shasum >/dev/null; then
    shasum -a 256 <"$1"
  else
    openssl dgst -sha256 <"$1" | sed 's/^.*= *//'
  fi | cut -c1-12
}
ready="$(grep '^API key ready' "$work/out" | tail -n 1)" || ready=''

if [ -n "$into$first" ]; then
  # Renamed over a copy an earlier --into left (0400, which even its owner
  # can't write).
  for name in api-key ${BATCH_KEY_DIR:+api-key-batch}; do
    tmp="$(mktemp "${into:-$first}/.$name.XXXXXX")"
    cat "$work/key/api-key" >"$tmp"
    chmod 0400 "$tmp"
    mv -f "$tmp" "${into:-$first}/$name"
  done
  if [ -n "$into" ]; then exit 0; fi
else
  # Each copy renamed into place: a job reads the old key or the new one,
  # never half of one.
  for dir in "$KEY_DIR" ${BATCH_KEY_DIR:+"$BATCH_KEY_DIR"}; do
    tmp="$(mktemp "$dir/.api-key.XXXXXX")"
    cat "$work/key/api-key" >"$tmp"
    chmod 0444 "$tmp"
    mv -f "$tmp" "$dir/api-key"
  done
fi
say "ok: key sha256:$(fingerprint "$work/key/api-key") (${ready#API key ready: })"
