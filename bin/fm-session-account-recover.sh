#!/usr/bin/env bash
# fm-session-account-recover.sh - move one Claude second mate onto a named,
# working Claude account in one step, so another firstmate session (or any
# agent acting for it) can recover a mate whose account died.
#
# Usage:
#   fm-session-account-recover.sh <secondmate-id> <account>
#   fm-session-account-recover.sh --host-pin <secondmate-id> <account|absent>
#   fm-session-account-recover.sh --host-restore <secondmate-id> <value|absent>
#   fm-session-account-recover.sh --host-verify <secondmate-id> <account>
#
# <account> uses the config/claude-account value grammar: `ordinary`, one
# absolute config-root path, or token:<absolute path of a setup-token file>
# (docs/configuration.md "Per-secondmate account pins"). No other schema is
# read or written.
#
# The first form runs in the parent home that owns state/<id>.meta for a
# kind=secondmate record, and does exactly what a manual recovery does:
#   1. Check the account is well formed and signed in where the mate runs
#      (bin/fm-worker-account-lib.sh's own resolve and sign-in check), before
#      anything changes.
#   2. Repin the mate: write config/secondmate-accounts/<id>/claude-account in
#      the home whose config governs its relaunch, remembering the prior pin.
#   3. Relaunch through the existing owner: bin/fm-control.sh <id> relaunch for
#      a local mate, or bin/fm-remote-secondmate-relaunch.sh with the parent's
#      recorded harness, model, and effort for a remote one. That relaunch
#      exits the old agent (interrupting it first when busy) and launches the
#      replacement in the same home, preserving every file in it.
#   4. If the relaunch refuses because the composer visibly holds pending text,
#      clear it with two Escape presses through the existing key path
#      (bin/fm-send.sh --key locally, the remote control `key` verb remotely)
#      and retry the relaunch once. The refusal has already saved the screen it
#      read under that home's data/<id>/composer-refusals/, and the control
#      plane re-proves an empty composer before typing anything, so a press
#      that does not clear it refuses again instead of concatenating text.
#   5. Verify: bin/fm-account-fingerprint.sh's fingerprint of the relaunched
#      record must equal the fingerprint the requested account yields, and
#      neither may be unknown.
#   6. Print one outcome line: `recovered <id> onto <account> fingerprint=<fp>`.
#
# For a remote mate, steps 1, 2, and 5 run on its host through bin/fm-on.sh
# using the --host-pin and --host-verify forms, because a remote mate's pin
# lives in its own home's config there and a primary-side per-secondmate pin
# refuses for a remote route. That host's Firstmate code root must therefore
# include this script. --host-pin prints `previous=<value|absent>`; `absent`
# removes the pin. --host-restore writes a recorded prior value back without
# the sign-in check, since that prior account is usually the dead one.
# --host-verify prints `expected=<fp>` and `live=<fp>`.
#
# Refusals (exit 1, nothing changed unless stated):
#   - the id has no kind=secondmate record in this home;
#   - the mate does not run on Claude;
#   - the account is malformed, missing, or not signed in;
#   - the existing pin is not a regular file (left untouched);
#   - the relaunch fails: the prior pin is restored (without re-checking its
#     sign-in) and the relaunch's own diagnostic is relayed. A remote relaunch
#     whose host already confirmed the new route keeps the new pin, is still
#     verified by fingerprint, and then reports that the parent record could
#     not be updated;
#   - the fingerprints differ or are unknown after relaunch: the new pin stays
#     in place and both fingerprints are printed.
# It never removes a home, worktree, task record, or local change, and never
# passes --force to anything.
#
# Collaborator overrides for tests: FM_SAR_CONTROL, FM_SAR_SEND, FM_SAR_ON,
# FM_SAR_REMOTE_RELAUNCH, FM_SAR_FINGERPRINT, FM_SAR_CLAUDE.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

CONTROL=${FM_SAR_CONTROL:-$SCRIPT_DIR/fm-control.sh}
SEND=${FM_SAR_SEND:-$SCRIPT_DIR/fm-send.sh}
ON=${FM_SAR_ON:-$SCRIPT_DIR/fm-on.sh}
REMOTE_RELAUNCH=${FM_SAR_REMOTE_RELAUNCH:-$SCRIPT_DIR/fm-remote-secondmate-relaunch.sh}
FINGERPRINT=${FM_SAR_FINGERPRINT:-$SCRIPT_DIR/fm-account-fingerprint.sh}
CLAUDE_BIN=${FM_SAR_CLAUDE:-claude}

# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

meta_get() { # <file> <key>: last value wins, like fm_meta_get
  sed -n "s/^$2=//p" "$1" | tail -1
}

valid_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $1" ;; esac
}

# check_account <account>: well formed, present, and signed in on this host.
check_account() {
  local account=$1 selection declared root
  fm_worker_account_value_valid "$account" \
    || die "account must be 'ordinary', one absolute path, or token:<absolute path>: $account"
  selection=$(fm_worker_account_resolve_declared claude "$account" "account" "$account" "") \
    || die "account $account is not usable"
  declared=${selection%%$'\t'*}
  root=${selection#*$'\t'}
  root=${root%%$'\t'*}
  fm_worker_account_check claude "$declared" "$root" "$CLAUDE_BIN" "" "account" \
    || die "account $account is not signed in"
}

# pin_write <config-dir> <id> <account|absent>: prints previous=<value|absent>.
pin_write() {
  local config=$1 id=$2 value=$3 dir pin previous=absent tmp
  dir="$config/secondmate-accounts/$id"
  pin="$dir/claude-account"
  if [ -e "$pin" ] || [ -L "$pin" ]; then
    [ -f "$pin" ] && [ ! -L "$pin" ] && [ -r "$pin" ] \
      || die "existing pin $pin is not a readable regular file; leaving it untouched"
    previous=$(head -n 1 "$pin")
    [ -n "$previous" ] || previous=absent
  fi
  if [ "$value" = absent ]; then
    rm -f -- "$pin"
  else
    mkdir -p -- "$dir"
    tmp=$(mktemp "$dir/.claude-account.XXXXXX") || die "cannot stage the pin in $dir"
    printf '%s\n' "$value" > "$tmp"
    chmod 0600 "$tmp"
    mv -f -- "$tmp" "$pin"
  fi
  printf 'previous=%s\n' "$previous"
}

# fingerprint_of <state-dir> <config-dir> <id>: prints the recorded fingerprint.
fingerprint_of() {
  FM_STATE_OVERRIDE=$1 FM_CONFIG_OVERRIDE=$2 "$FINGERPRINT" "$3" --json </dev/null \
    | jq -r '.fingerprint // "unknown"'
}

# verify <state-dir> <config-dir> <id> <account>: prints expected= and live=.
# The expected fingerprint comes from the same tool reading a stand-in record
# that names only the requested account, so both sides share one derivation.
verify() {
  local state=$1 config=$2 id=$3 account=$4 tmp expected live
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-sar.XXXXXX")
  printf 'harness=claude\nkind=secondmate\naccount=%s\naccount_request=%s\n' \
    "$account" "$account" > "$tmp/$id.meta"
  expected=$(fingerprint_of "$tmp" "$config" "$id") || expected=unknown
  rm -rf -- "$tmp"
  live=$(fingerprint_of "$state" "$config" "$id") || live=unknown
  printf 'expected=%s\nlive=%s\n' "${expected:-unknown}" "${live:-unknown}"
}

host_home_check() {
  [ -f "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ] \
    || die "$FM_HOME is not a seeded secondmate home"
}

case "${1:-}" in
  -h|--help) usage ;;
  --host-pin)
    [ "$#" -eq 3 ] || usage
    valid_id "$2"
    host_home_check
    [ "$3" = absent ] || check_account "$3"
    pin_write "$CONFIG" "$2" "$3"
    exit 0
    ;;
  --host-restore)
    [ "$#" -eq 3 ] || usage
    valid_id "$2"
    host_home_check
    pin_write "$CONFIG" "$2" "$3"
    exit 0
    ;;
  --host-verify)
    [ "$#" -eq 3 ] || usage
    valid_id "$2"
    host_home_check
    verify "$FM_HOME/state/parent-route" "$CONFIG" "$2" "$3"
    exit 0
    ;;
  -*) usage ;;
esac

[ "$#" -eq 2 ] || usage
ID=$1
ACCOUNT=$2
valid_id "$ID"
META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || die "unknown target: no record for $ID in $STATE"
[ "$(meta_get "$META" kind)" = secondmate ] || die "unknown target: $ID is not a second mate in this home"
HARNESS=$(meta_get "$META" harness)
[ "$HARNESS" = claude ] \
  || die "$ID runs on ${HARNESS:-an unrecorded harness}, not Claude; this recovery moves Claude accounts only"
REMOTE_HOST=$(meta_get "$META" remote_host)

host_leg() { "$ON" "$ID" fm-session-account-recover.sh "$@" </dev/null; }

repin() { # <account|absent>: prints previous=<...>
  if [ -n "$REMOTE_HOST" ]; then
    host_leg --host-pin "$ID" "$1"
  else
    [ "$1" = absent ] || check_account "$1"
    pin_write "$CONFIG" "$ID" "$1"
  fi
}

relaunch() {
  local model effort
  if [ -n "$REMOTE_HOST" ]; then
    model=$(meta_get "$META" model)
    effort=$(meta_get "$META" effort)
    "$REMOTE_RELAUNCH" "$ID" "$HARNESS" "${model:-default}" "${effort:-default}" </dev/null
  else
    "$CONTROL" "$ID" relaunch </dev/null
  fi
}

press_escape() {
  if [ -n "$REMOTE_HOST" ]; then
    "$ON" "$ID" fm-remote-secondmate-control.sh key "$ID" Escape </dev/null
  else
    "$SEND" "$ID" --key Escape </dev/null
  fi
}

PIN_OUT=$(repin "$ACCOUNT") || exit 1
PREVIOUS=$(printf '%s\n' "$PIN_OUT" | sed -n 's/^previous=//p' | tail -1)
[ -n "$PREVIOUS" ] || die "repin of $ID reported no prior pin; refusing to continue without a restore point"

restore_pin() { # <value|absent>: writes the recorded prior pin back unchecked
  if [ -n "$REMOTE_HOST" ]; then
    host_leg --host-restore "$ID" "$1"
  else
    pin_write "$CONFIG" "$ID" "$1"
  fi
}

restore_and_die() {
  if (restore_pin "$PREVIOUS") >/dev/null; then
    die "$1; restored the prior pin ($PREVIOUS)"
  fi
  die "$1; could not restore the prior pin ($PREVIOUS), so $ID's pin now names $ACCOUNT"
}

rc=0
OUT=$(relaunch 2>&1) || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$OUT" | grep -q 'composer visibly holds pending text'; then
  printf '%s\n' "$OUT" >&2
  if ! press_escape >/dev/null 2>&1 || ! press_escape >/dev/null 2>&1; then
    restore_and_die "relaunch of $ID refused on pending composer text, and the clearing key could not be delivered"
  fi
  rc=0
  OUT=$(relaunch 2>&1) || rc=$?
fi
STALE_NOTE=
if [ "$rc" -ne 0 ]; then
  printf '%s\n' "$OUT" >&2
  if [ -n "$REMOTE_HOST" ] \
    && printf '%s\n' "$OUT" | grep -qx 'schema=fm-remote-secondmate-control.v1'; then
    STALE_NOTE="; this parent's record of $ID could not be updated (relaunch exit $rc)"
  else
    restore_and_die "relaunch of $ID failed (exit $rc)"
  fi
fi

if [ -n "$REMOTE_HOST" ]; then
  VERIFY=$(host_leg --host-verify "$ID" "$ACCOUNT") || die "relaunched $ID, but its host could not report fingerprints$STALE_NOTE"
else
  VERIFY=$(verify "$STATE" "$CONFIG" "$ID" "$ACCOUNT")
fi
EXPECTED=$(printf '%s\n' "$VERIFY" | sed -n 's/^expected=//p' | tail -1)
LIVE=$(printf '%s\n' "$VERIFY" | sed -n 's/^live=//p' | tail -1)
case "$EXPECTED:$LIVE" in
  :*|*:|unknown:*|*:unknown)
    die "relaunched $ID onto pin $ACCOUNT, but its fingerprint cannot be proven (expected=${EXPECTED:-unknown} live=${LIVE:-unknown}); the new pin stays in place$STALE_NOTE" ;;
esac
[ "$EXPECTED" = "$LIVE" ] \
  || die "relaunched $ID, but its live fingerprint $LIVE does not match $ACCOUNT's $EXPECTED; the new pin stays in place$STALE_NOTE"
[ -z "$STALE_NOTE" ] \
  || die "the host relaunched $ID onto $ACCOUNT (fingerprint=$LIVE); the new pin stays in place$STALE_NOTE"
printf 'recovered %s onto %s fingerprint=%s\n' "$ID" "$ACCOUNT" "$LIVE"
