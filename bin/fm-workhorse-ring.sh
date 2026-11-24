#!/usr/bin/env bash
# fm-workhorse-ring.sh - ring the workhorse mate about one filed workhorse bead.
#
# Usage: fm-workhorse-ring.sh <bead-id>
#
# Reads the bead back from the pinned task store first (bin/fm-workhorse-lib.sh)
# and refuses a bead that is absent or lacks the `workhorse` label, so a
# doorbell is never rung for nothing; a store that cannot be read is a store
# failure, not a missing bead. It then sends one line through
# bin/fm-send.sh to the workhorse mate, with FM_HOME explicit: the home that
# records the mate is FM_WORKHORSE_HOME, else FM_HOME, and neither being set
# is refused, because fm-send would otherwise resolve the target against a
# home nobody chose. The mate rung is the bead's addressee when it has one
# (bin/fm-workhorse-lib.sh's ADDRESSING section), since no other mate can
# claim it; otherwise it is the one the lib's MATE IDENTITY section resolves
# for that home (workhorse-mate unless the environment or the home names
# another). An id that is not valid is refused before anything is sent.
#
# The send is an ordinary marked secondmate request, not fire-and-forget, so
# the parent's pending-reply recovery and escalation re-ring a doorbell the
# mate never answers; fm-send's exit 0 means the steer is durably recorded in
# the mate's inbox. Any other exit is reported as unconfirmed with fm-send's
# own output, and this script exits 3 so the caller never mistakes a lost
# doorbell for a delivered one. Exit 2 is a refused request (no home, an
# unusable id, an absent or unlabelled bead) and 1 a store failure.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-workhorse-lib.sh
. "$SCRIPT_DIR/fm-workhorse-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help|help) usage; exit 0 ;;
esac
[ "$#" -eq 1 ] || { usage >&2; exit 2; }
BEAD=$1

fm_workhorse_valid_bead_id "$BEAD" || {
  echo "fm-workhorse-ring: '$BEAD' is not a valid bead id" >&2
  exit 2
}

HOME_DIR=${FM_WORKHORSE_HOME:-${FM_HOME:-}}
[ -n "$HOME_DIR" ] || {
  echo "fm-workhorse-ring: set FM_WORKHORSE_HOME or FM_HOME to the firstmate home that records the workhorse mate; fm-send will not guess one" >&2
  exit 2
}
MATE=$(fm_workhorse_mate_id "$HOME_DIR") || exit 2

fm_workhorse_store_check || exit 1
REC=$(fm_workhorse_bead_json "$BEAD") || exit $?
TO=$(fm_workhorse_addressee "$REC")
if [ -n "$TO" ]; then
  fm_workhorse_valid_mate_id "$TO" || {
    echo "fm-workhorse-ring: bead $BEAD is addressed to '$TO', which is not a valid workhorse mate id; nothing was rung" >&2
    exit 2
  }
  MATE=$TO
fi

LINE="workhorse bead $BEAD filed: run bin/fm-workhorse-claim.sh list, claim it, and build it"
out=$(FM_HOME="$HOME_DIR" "$SCRIPT_DIR/fm-send.sh" "$MATE" "$LINE" 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 0 ]; then
  {
    echo "fm-workhorse-ring: doorbell for $BEAD to $MATE is UNCONFIRMED (fm-send exit $rc); the mate was not confirmed notified"
    [ -z "$out" ] || printf '%s\n' "$out"
    echo "fm-workhorse-ring: re-run bin/fm-workhorse-ring.sh $BEAD once the mate is reachable"
  } >&2
  exit 3
fi
echo "fm-workhorse-ring: rang $MATE for $BEAD (delivery recorded in its inbox)"
