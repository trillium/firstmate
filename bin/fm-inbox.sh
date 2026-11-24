#!/usr/bin/env bash
# fm-inbox.sh - the captain's out-of-band capture surface.
#
# Solves three DIFFERENT problems with three different mechanisms, because they
# are not the same problem:
#
#   note    Queue an idea for firstmate while firstmate is mid-turn and cannot
#           answer. Writes a durable record and appends ONE `check` wake, so the
#           note survives a crash and is presented at firstmate's next drain.
#           `announce` may append that same wake for an already-saved note.
#           These two are the only subcommands that touch firstmate's wake queue.
#   say     Same as `note`, but the body comes from spoken audio on stdin.
#           Speech is an INPUT METHOD here, not an architecture: it transcribes
#           and then takes exactly the `note` path.
#   status  Answer "what is happening" from durable records ONLY. Reads no
#           network and appends NO wake, so it never interrupts work and is safe
#           to run in a loop.
#   ask     Answer a side question with a one-shot model call that never touches
#           firstmate, the backlog, or the wake queue. A side question is not
#           fleet work and must not become fleet work.
#
# Usage:
#   fm-inbox.sh note [--request-id <id>] [--json] [--] <text>...
#   fm-inbox.sh note [--request-id <id>] [--json] -   (body from stdin)
#   fm-inbox.sh announce [--json] <id>
#   fm-inbox.sh reply [--json] <id> <text>... | reply [--json] <id> -
#   fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]
#   fm-inbox.sh ready
#   fm-inbox.sh say  [<file.wav>]       (default: audio on stdin)
#   fm-inbox.sh status
#   fm-inbox.sh ask  <question>...
#   fm-inbox.sh list [--ids] [--max-notes <n>] [--max-lines <n>]
#   fm-inbox.sh drain [--ack <id>...]
#   fm-inbox.sh claim <id>
#   fm-inbox.sh shared list|sync
#
# `note --request-id` is the idempotent capture path: a repeat of the same
# request id returns the original note instead of creating a second one, and
# prints `replay` (or JSON `"outcome":"replay"`) so a first submission and a
# retry are distinguishable. The binding is recorded before announcement, so a
# crash between save and wake still replays the original note. Without
# --request-id the historical one-note-per-call behaviour is unchanged.
# `announce` repairs the wake for an already-saved note without creating another.
# A note already acknowledged (in handled/) gets no wake from `announce` or a
# request-id replay; both report it as acknowledged and exit 0.
# It refuses a note whose announcement state is UNKNOWN: a note written before
# this home tracked announcement markers already appended its own wake at
# creation, and there is no record to prove it, so announcing it again would be
# the duplicate wake this contract exists to remove. Notes written from here on
# carry `announce_marker=1`, which is what makes a missing marker mean "not
# announced" rather than "not known". Receipts report that state as null.
# A note body is text, not options: only the flags above are parsed, anything
# else starting with `--` begins the body, and `--` ends option parsing.
# Human `note`/`list`/`drain` output and exit conventions stay as they were when
# those flags are omitted: a saved note whose wake fails still exits 1. With
# --request-id or --json, a saved-but-unannounced note exits 3 so a caller can
# tell it from a genuine failure (exit 1, nothing saved) and repair rather than
# enqueue again. The announce and the reply-sequence claim wait at most
# FM_INBOX_LOCK_WAIT_SECS (default 30) for a lock another process holds, so a
# wedged holder leaves the note saved-but-unannounced for `announce` to repair
# instead of hanging the writer. The announce also holds the wake-queue lock for
# at most FM_INBOX_LOCK_HOLD_SECS (default 15), so a slow announcer on a loaded
# host cannot starve the watcher's startup lock wait; an overrun leaves the note
# saved-but-unannounced the same way.
# `receipts` is the bounded JSON view of pending and handled notes, their
# acknowledgement, announcement, and any recorded reply. Default bounds omit
# rather than implying the first page is everything; omitted[] names the
# surface and how to reveal it, the same convention as fm-bearings-snapshot.sh.
# `reply` is how the primary publishes its actual answer against a note id.
# Each reply is stamped with a durable per-home sequence, so the receipts cursor
# is a strict total order and two replies recorded in the same second are both
# readable. One reply per note: a second one is refused.
# `list` prints every pending (unacknowledged) note with its body in id order,
# which is capture-second order.
# `--ids` prints only the pending ids, one per line, for a caller that must
# account for each note. `--max-notes` and `--max-lines` bound the human view
# for the session-start digest: notes past the bound are still named by id and
# a cut body says how many lines it omitted, so a bounded listing never hides
# that a note exists.
# `ready` is the read-only primary-readiness projection (lock, wake-consumer
# health, away posture, observation time). It never acquires the session lock
# and never infers liveness from a lock file, a session, or a pane.
#
# Shared captain inbox (opt-in, off by default). When config/inbox-shared-repo
# or FM_INBOX_SHARED_REPO names a git repository that several homes can push
# to, the captain inbox becomes claimable across them:
#   - `note` mirrors each new note into that repository as refs/inbox/<item>,
#     where <item> is the note's request id, so two homes capturing the same
#     upstream item (for example one brain inbox entry, noted with
#     --request-id brain:<entry-id>) land on one shared item. A note without a
#     request id is its own item, <peer>.<note-id>.
#   - `claim <id>` takes the item for this home by compare-and-swap on its ref
#     before firstmate acts on the note. Exit 0 `claimed <id>`: act on it. Exit 4
#     `claimed-elsewhere <id> by <peer>`: another home acts, so only ack it here.
#     Exit 5: the repository could not be reached and nothing was claimed, so
#     do not act yet. Of any set of homes racing for one item exactly one wins.
#   - `drain --ack` records "handled" as a commit on the item once this home
#     holds it, printing `shared-handled <id>` (or `shared-held-elsewhere <id>
#     by <peer>`). The local acknowledgement always happens first and stands.
#   - With the shared inbox on, the note's wake and the `list` view say to claim
#     before acting. `shared list` prints every shared item as `<item> open`,
#     `<item> claimed <peer>`, or `<item> handled <peer>`; `shared sync`
#     retries a mirror or handled record that could not reach the repository.
# A shared step that cannot reach the repository never fails the local note
# or acknowledgement: the home's own inbox stays authoritative, a pending marker
# under state/inbox/.shared/ records the step, and stderr says so. With the
# setting absent or empty every subcommand's output is byte-for-byte what it
# was without this feature and no git command runs. Turning the setting off is
# the whole reversal: each home falls back to its own inbox.
# The mirrored record is the local note file itself; claims and handled records
# carry only the peer name, a time, and the local note id.
#
# Configuration. A region, a model id and an AWS profile name somebody's account
# and somebody's choices, so this file carries no default for any of them. Each is
# read from the home's gitignored config/ directory, or from the matching
# environment variable, and the model-backed subcommands refuse with the path to
# write rather than reaching for a value that belongs to another home. That
# configuration is also the opt-in: `say` and `ask` are off until it exists.
#
#   config/inbox-region     FM_INBOX_REGION     AWS region.            required
#   config/inbox-stt-model  FM_INBOX_STT_MODEL  speech-to-text model.  required by say
#   config/inbox-ask-model  FM_INBOX_ASK_MODEL  side-question model.   required by ask
#   config/inbox-profile    FM_INBOX_PROFILE    AWS profile.           optional
#
# The shared captain inbox is configured the same way and is off without it:
#
#   config/inbox-shared-repo  FM_INBOX_SHARED_REPO  git URL or path.  opt-in
#   config/inbox-shared-peer  FM_INBOX_SHARED_PEER  this home's name. optional
#
# An explicitly empty FM_INBOX_SHARED_REPO turns it off for one run. The peer
# name defaults to <short-host>-<home-directory-name>.
# FM_INBOX_SHARED_TIMEOUT_SECS (default 20) bounds each network git call.
#
# An absent profile means the call uses whatever credentials are already in the
# environment, which is also what FM_INBOX_PROFILE= (empty) forces.
#
# `note`, `announce`, `reply`, `receipts`, `ready`, `status`, `list` and `drain`
# need NO configuration at all, because they make no model call. The voice
# handover depends on `note`, so it keeps working in a home that has configured
# nothing. `--json` / `receipts` / `ready` require python3, which a firstmate
# home already uses for other tools.
#
# Environment:
#   FM_HOME              operational home whose state/ and data/ are used.
#
# PRIVACY: `say` sends your audio and `ask` sends your question to Bedrock.
# With a shared inbox configured, `note` pushes the note record and `claim`,
# `drain --ack` and `shared` reach that git repository.
# Otherwise `note`, `announce`, `reply`, `receipts`, `ready`, `status`, `list`
# and `drain` make no network call at all.
#
# `note` is also the queueing half of the spoken interface: when the voice agent
# in bin/fm-voice-relay.py hands real work over to firstmate, it runs this
# subcommand rather than carrying a second queue of its own. Keep the `note`
# contract stable for that caller. `status` is the HUMAN view of the records;
# bin/fm_voice_records.py owns the scope-controlled machine view the voice agent
# reads, because the voice agent must be able to answer without record free text
# ever reaching a model.
set -euo pipefail

# A non-interactive `ssh host fm-inbox.sh ...` does NOT get a login shell, so it
# does not get ~/.toolbox/bin on PATH. The AWS profile's credential_process is
# the bare word `ada`, so without this the model-backed subcommands fail with
# "[Errno 2] No such file or directory: 'ada'" while note/status still work.
# Verified: this is exactly what happens over SSH without the fix.
for _extra in "$HOME/.toolbox/bin" "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_extra:"*) ;;
    *) [ -d "$_extra" ] && PATH="$_extra:$PATH" ;;
  esac
done
unset _extra
export PATH

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
INBOX="$STATE/inbox"

CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

die() { printf 'fm-inbox: %s\n' "$*" >&2; exit 1; }

# First non-comment, non-blank line of a config file, or nothing.
read_setting() {  # <file-name>
  local path="$CONFIG/$1" line
  [ -r "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s' "$line"
    return 0
  done < "$path"
}

# Refuse by naming the file to write. A model call that guessed at a region or an
# account would either fail confusingly or, worse, succeed against a stranger's.
require_setting() {  # <file-name> <env-var> <what>
  local value
  value=$(read_setting "$1")
  [ -n "$value" ] || die "no $3 is configured: write one line into $CONFIG/$1 or set $2"
  printf '%s' "$value"
}

REGION="${FM_INBOX_REGION:-}"
STT_MODEL="${FM_INBOX_STT_MODEL:-}"
ASK_MODEL="${FM_INBOX_ASK_MODEL:-}"
# Unset falls through to config; explicitly empty means "use ambient credentials".
PROFILE="${FM_INBOX_PROFILE-$(read_setting inbox-profile)}"
# Unset falls through to config; explicitly empty turns the shared inbox off.
SHARED_REPO="${FM_INBOX_SHARED_REPO-$(read_setting inbox-shared-repo)}"

# Resolved only by the subcommands that make a model call, so note, announce,
# reply, receipts, ready, status, list and drain keep working in a home that
# has configured nothing.
need_region() {
  [ -n "$REGION" ] || REGION=$(require_setting inbox-region FM_INBOX_REGION "AWS region")
}

need_stt_model() {
  need_region
  [ -n "$STT_MODEL" ] || STT_MODEL=$(require_setting inbox-stt-model \
    FM_INBOX_STT_MODEL "speech-to-text model")
}

need_ask_model() {
  need_region
  [ -n "$ASK_MODEL" ] || ASK_MODEL=$(require_setting inbox-ask-model \
    FM_INBOX_ASK_MODEL "side-question model")
}

need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# The profile's credential_process (`ada`) costs a MEASURED ~1030ms on every
# single call, which is about half the wall time of `say` and `ask`. If real
# credentials are already in the environment, skip --profile entirely and let the
# ambient ones win. Set FM_INBOX_PROFILE= (empty) to force that even without env
# credentials present.
aws_call() {
  if [ -z "$PROFILE" ] || [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then
    aws --region "$REGION" "$@"
  else
    aws --profile "$PROFILE" --region "$REGION" "$@"
  fi
}

# ---------------------------------------------------------------- note

REQUESTS="$INBOX/.requests"
ANNOUNCED_DIR="$INBOX/.announced"
REPLIES="$INBOX/.replies"

REPLY_SEQ_LOCK="$INBOX/.replies.lock"

# Longest a note announcement or reply claim waits for a lock another process
# holds (FM_INBOX_LOCK_WAIT_SECS, default 30). A bad value falls back to 30.
LOCK_WAIT_SECS=${FM_INBOX_LOCK_WAIT_SECS:-30}
case "$LOCK_WAIT_SECS" in ''|*[!0-9]*|0) LOCK_WAIT_SECS=30 ;; esac
# The announce also bounds how long it HOLDS the queue lock
# (FM_INBOX_LOCK_HOLD_SECS, default 15): on a heavily loaded host a live but slow
# holder would otherwise starve the watcher's startup lock wait and leave
# supervision unarmed. A bad value falls back to 15.
LOCK_HOLD_SECS=${FM_INBOX_LOCK_HOLD_SECS:-15}
case "$LOCK_HOLD_SECS" in ''|*[!0-9]*|0) LOCK_HOLD_SECS=15 ;; esac

SHARED_DIR="$INBOX/.shared"
SHARED_CACHE="$SHARED_DIR/repo.git"
SHARED_LOCK="$INBOX/.shared.lock"
# Longest one shared-repo network call may run (FM_INBOX_SHARED_TIMEOUT_SECS,
# default 20). A bad value falls back to 20.
SHARED_TIMEOUT=${FM_INBOX_SHARED_TIMEOUT_SECS:-20}
case "$SHARED_TIMEOUT" in ''|*[!0-9]*|0) SHARED_TIMEOUT=20 ;; esac

RECEIPTS_PENDING_BOUND=20
RECEIPTS_HANDLED_BOUND=20
RECEIPTS_REPLIES_BOUND=20

load_wake_lib() {
  local lib="$FM_ROOT/bin/fm-wake-lib.sh"
  [ "${FM_INBOX_WAKE_LIB:-}" = 1 ] && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-wake-lib.sh
  FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" STATE="$STATE" . "$lib"
  FM_INBOX_WAKE_LIB=1
}

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required for machine-readable inbox output"
}

valid_request_id() {
  case "$1" in
    ''|.*|*/*|*[[:space:]]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ] || return 1
  case "$1" in
    *[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  return 0
}

valid_note_id() {
  case "$1" in
    ''|*/*|*[[:space:]]*|*..*) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

note_path() {  # <id>
  if [ -f "$INBOX/$1.note" ]; then
    printf '%s\n' "$INBOX/$1.note"
  elif [ -f "$INBOX/handled/$1.note" ]; then
    printf '%s\n' "$INBOX/handled/$1.note"
  else
    return 1
  fi
}

note_announced() {  # <id>
  [ -f "$ANNOUNCED_DIR/$1" ]
}

mark_announced() {  # <id>
  mkdir -p "$ANNOUNCED_DIR"
  printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$ANNOUNCED_DIR/$1"
}

# true | false | unknown, for the note recorded at <path>.
# A note that carries announce_marker=1 was written by a version that keeps the
# marker, so a missing marker means it was genuinely never announced. A note
# without that header predates the marker and already appended its own wake at
# creation; nothing on disk can tell announced from unannounced for it, so it is
# unknown rather than false.
note_announce_state() {  # <id> <path>
  local marker
  if note_announced "$1"; then
    printf 'true\n'
    return 0
  fi
  marker=$(sed -n '/^--$/q;/^announce_marker=1$/p' "$2")
  if [ -n "$marker" ]; then
    printf 'false\n'
  else
    printf 'unknown\n'
  fi
}

read_note_body() {  # <file>
  awk 'found { print; next } /^--$/ { found=1 }' "$1"
}

note_summary_from_body() {
  printf '%s' "$1" | tr '\n\t' '  ' | cut -c1-100
}

write_note_file() {  # <path> <id> <source> <body> [extra] [request-id]
  local path=$1 id=$2 source=$3 body=$4 extra=${5:-} request_id=${6:-}
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'source=%s\n' "$source"
    printf 'announce_marker=1\n'
    [ -z "$request_id" ] || printf 'request_id=%s\n' "$request_id"
    [ -z "$extra" ] || printf '%s\n' "$extra"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$path"
}

emit_note_json() {  # <outcome> <id> <request-id> <saved> <announced> <path> [acknowledged]
  need_python
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "${7:-0}" <<'PY'
import json, sys
outcome, note_id, request_id, saved, announced, path, acknowledged = sys.argv[1:8]
json.dump({
    "schema": "fm-inbox-note.v1",
    "outcome": outcome,
    "id": note_id,
    "request_id": request_id or None,
    "saved": saved == "1",
    "announced": True if announced == "1" else False if announced == "0" else None,
    "acknowledged": acknowledged == "1",
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# Append exactly one wake so firstmate picks the note up at its next drain.
# Failure to wake is NOT allowed to lose the note: the record is already on
# disk, so we report the wake failure and still exit non-zero loudly.
#
# The marker test, the append and the marker write all happen under the
# wake-queue lock. Two retries of the same request id run this concurrently -
# the second replays the reservation while the first is still inside the
# append - and without that exclusion both would read "not announced" and one
# note would produce two wake rows.
#
# Returns 2 without waking when the note is no longer pending: firstmate has
# already acknowledged it, so a wake would only spend a turn on an empty inbox.
announce_note() {  # <id> <summary>
  local id=$1 summary=$2 lib="$FM_ROOT/bin/fm-wake-lib.sh" status=0 reason
  reason="check: captain inbox note $id - $summary"
  shared_enabled && reason="$reason (shared inbox: fm-inbox.sh claim $id before acting)"
  if note_announced "$id"; then
    return 0
  fi
  [ -f "$INBOX/$id.note" ] || return 2
  if [ ! -r "$lib" ]; then
    printf 'fm-inbox: note saved but NOT announced (missing %s)\n' "$lib" >&2
    return 1
  fi
  load_wake_lib || return 1
  # Bounded: a holder that wedges inside the queue lock must not strand the
  # writer forever. The note is already on disk, so a timeout reports it as
  # saved but not announced and `announce <id>` repairs it later.
  if ! fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" "$LOCK_WAIT_SECS"; then
    printf 'fm-inbox: note saved but NOT announced (wake queue lock busy for %ss)\n' "$LOCK_WAIT_SECS" >&2
    return 1
  fi
  if note_announced "$id"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if [ ! -f "$INBOX/$id.note" ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 2
  fi
  # The locked section runs in a subshell under a hold deadline. An overrun is
  # killed and the lock released here; the note stays saved but unannounced and
  # `announce <id>` repairs it. A kill between the append and the marker write
  # leaves a wake row without its marker, so the repair can queue a second wake for the same note; a duplicate wake is harmless.
  ( FM_WAKE_APPEND_MARKER_WAIT_SECS=$LOCK_WAIT_SECS fm_wake_append_locked check "inbox:$id" "$reason" \
    && mark_announced "$id" ) &
  local work=$! watchdog
  # A caller that started this writer with SIGTERM ignored (nohup, some launchd
  # jobs) would shrug off the TERM and spin in the marker-lock wait forever
  # while holding the queue lock, so an overrun is escalated to KILL after a
  # short grace. The dead subshell's lock records are reclaimed as stale.
  ( sleep "$LOCK_HOLD_SECS"; kill -TERM "$work" 2>/dev/null; sleep 1; kill -KILL "$work" 2>/dev/null ) >/dev/null 2>&1 </dev/null &
  watchdog=$!
  wait "$work" 2>/dev/null || status=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  if [ "$status" -ne 0 ] && ! note_announced "$id"; then
    printf 'fm-inbox: note saved but NOT announced (wake queue lock hold exceeded %ss or append failed)\n' "$LOCK_HOLD_SECS" >&2
    status=1
  else
    status=0
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

finish_note_result() {  # <outcome> <id> <request-id> <json> <strict-exit> <summary>
  local outcome=$1 id=$2 request_id=$3 json=$4 strict=$5 summary=$6
  local announced=0 acknowledged=0 path="$INBOX/$id.note" rc=0
  announce_note "$id" "$summary" || rc=$?
  shared_enabled && shared_after_note "$id" "$outcome"
  case "$rc" in
    0) announced=1 ;;
    2) acknowledged=1 ;;
  esac
  [ -f "$INBOX/handled/$id.note" ] && path="$INBOX/handled/$id.note"
  if [ "$json" -eq 1 ]; then
    emit_note_json "$outcome" "$id" "$request_id" 1 "$announced" "$path" "$acknowledged"
  else
    if [ "$outcome" = replay ]; then
      printf 'replay %s\n' "$id"
    else
      printf 'queued %s\n' "$id"
    fi
    printf '  %s\n' "$summary"
    if [ "$announced" -eq 1 ]; then
      printf '  firstmate will pick this up at its next check.\n'
    elif [ "$acknowledged" -eq 1 ]; then
      printf '  firstmate has already acknowledged this note.\n'
    fi
  fi
  if [ "$announced" -eq 1 ] || [ "$acknowledged" -eq 1 ]; then
    return 0
  fi
  if [ "$strict" -eq 1 ]; then
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

claim_request_id() {  # <request-id> <note-id>  -> 0 claimed, 1 already exists
  local request_id=$1 note_id=$2 reserved
  reserved="$REQUESTS/$request_id"
  mkdir -p "$REQUESTS"
  if ( set -C; printf '%s\n' "$note_id" >"$reserved" ) 2>/dev/null; then
    return 0
  fi
  return 1
}

publish_from_reservation() {  # <request-id> <source> <body> <extra>
  local request_id=$1 source=$2 body=$3 extra=$4
  local reserved="$REQUESTS/$request_id" id tmp
  [ -f "$reserved" ] || return 1
  id=$(tr -d '\r' <"$reserved")
  id=${id%%$'\n'*}
  valid_note_id "$id" || return 1
  if [ ! -f "$INBOX/$id.note" ] && [ ! -f "$INBOX/handled/$id.note" ]; then
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id"
    mv "$tmp" "$INBOX/$id.note"
  fi
  printf '%s\n' "$id"
}

queue_note() {
  local source=$1 body=$2 extra=${3:-} request_id=${4:-} json=${5:-0}
  local strict=0
  if [ -n "$request_id" ] || [ "$json" -eq 1 ]; then
    strict=1
  fi
  case "$body" in *[![:space:]]*) ;; *) die "refusing to queue an empty note" ;; esac
  mkdir -p "$INBOX"

  local tmp id summary staging_name reserved

  if [ -n "$request_id" ]; then
    reserved="$REQUESTS/$request_id"
    if [ -f "$reserved" ]; then
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    staging_name=$(basename "$tmp")
    id="$(date +%s)-${staging_name#.staging-}"
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id"
    if ! claim_request_id "$request_id" "$id"; then
      rm -f "$tmp"
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    mv "$tmp" "$INBOX/$id.note"
    summary=$(note_summary_from_body "$body")
    finish_note_result created "$id" "$request_id" "$json" "$strict" "$summary"
    return $?
  fi

  tmp=$(mktemp "$INBOX/.staging-XXXXXX")
  staging_name=$(basename "$tmp")
  id="$(date +%s)-${staging_name#.staging-}"
  write_note_file "$tmp" "$id" "$source" "$body" "$extra" ""
  mv "$tmp" "$INBOX/$id.note"
  summary=$(note_summary_from_body "$body")
  finish_note_result created "$id" "" "$json" "$strict" "$summary"
}

cmd_note() {
  local body json=0 request_id=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --request-id)
        [ "$#" -ge 2 ] || die "usage: fm-inbox.sh note [--request-id <id>] [--json] [--] <text>... (or: note -)"
        request_id=$2
        valid_request_id "$request_id" \
          || die "invalid request id (use 1-128 characters: A-Za-z0-9._:-)"
        shift 2
        ;;
      --) shift; break ;;
      -h|--help) die "usage: fm-inbox.sh note [--request-id <id>] [--json] [--] <text>... (or: note -)" ;;
      *) break ;;
    esac
  done
  if [ "$#" -eq 0 ]; then
    die "usage: fm-inbox.sh note [--request-id <id>] [--json] [--] <text>... (or: note -)"
  elif [ "$1" = "-" ]; then
    [ "$#" -eq 1 ] || die "usage: fm-inbox.sh note [--request-id <id>] [--json] -"
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  queue_note text "$body" "" "$request_id" "$json"
}

cmd_announce() {
  local json=0 id summary path state rc=0
  if [ "${1:-}" = "--json" ]; then
    json=1
    shift
  fi
  id=${1:-}
  [ -n "$id" ] || die "usage: fm-inbox.sh announce [--json] <id>"
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  summary=$(note_summary_from_body "$(read_note_body "$path")")
  state=$(note_announce_state "$id" "$path")
  if [ "$state" != true ] && [ "$path" = "$INBOX/handled/$id.note" ]; then
    state=acknowledged
  fi
  case "$state" in
    true)
      if [ "$json" -eq 1 ]; then
        emit_note_json replay "$id" "" 1 1 "$path"
      else
        printf 'already-announced %s\n' "$id"
      fi
      return 0
      ;;
    unknown)
      if [ "$json" -eq 1 ]; then
        emit_note_json refused "$id" "" 1 unknown "$path"
      fi
      printf 'fm-inbox: note %s predates the announcement marker, so whether it was already announced is UNKNOWN; refusing to announce it again\n' \
        "$id" >&2
      exit 1
      ;;
  esac
  announce_note "$id" "$summary" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$json" -eq 1 ]; then
      emit_note_json created "$id" "" 1 1 "$path"
    else
      printf 'announced %s\n' "$id"
    fi
    return 0
  fi
  if [ "$rc" -eq 2 ] || [ "$state" = acknowledged ]; then
    path=$(note_path "$id") || path="$INBOX/handled/$id.note"
    if [ "$json" -eq 1 ]; then
      emit_note_json replay "$id" "" 1 0 "$path" 1
    else
      printf 'already-acknowledged %s\n' "$id"
    fi
    return 0
  fi
  if [ "$json" -eq 1 ]; then
    emit_note_json created "$id" "" 1 0 "$path"
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

# Claim the next reply sequence. The caller holds REPLY_SEQ_LOCK across the
# claim AND the record write, so a reply a reader can see implies every lower
# sequence is already readable: the cursor stays a strict total order.
# The claim is above both the counter and every recorded reply, and the counter
# is replaced by rename, so a torn or lost counter can never move it backwards.
next_reply_seq() {
  local seq_file="$REPLIES/.seq" seq recorded tmp
  seq=$(cat "$seq_file" 2>/dev/null || printf '0')
  case "$seq" in
    ''|*[!0-9]*) seq=0 ;;
  esac
  recorded=$(find "$REPLIES" -maxdepth 1 -type f ! -name '.*' -exec awk '
    FNR == 1 { head = 1 }
    /^--$/ { head = 0 }
    head && /^seq=[0-9]+$/ { v = substr($0, 5) + 0; if (v > max) max = v }
    END { print max + 0 }' {} + 2>/dev/null | sort -n | tail -n 1)
  case "$recorded" in
    ''|*[!0-9]*) recorded=0 ;;
  esac
  [ "$recorded" -le "$seq" ] || seq=$recorded
  seq=$((seq + 1))
  tmp=$(mktemp "$REPLIES/.seq-XXXXXX") || return 1
  if ! printf '%s\n' "$seq" >"$tmp" || ! mv "$tmp" "$seq_file"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s\n' "$seq"
}

cmd_reply() {
  local json=0 id body path staging seq
  if [ "${1:-}" = "--json" ]; then
    json=1
    shift
  fi
  id=${1:-}
  [ -n "$id" ] || die "usage: fm-inbox.sh reply [--json] <id> <text>... (or: reply [--json] <id> -)"
  shift
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  if [ "$#" -eq 0 ]; then
    die "usage: fm-inbox.sh reply [--json] <id> <text>... (or: reply [--json] <id> -)"
  elif [ "$1" = "-" ]; then
    [ "$#" -eq 1 ] || die "usage: fm-inbox.sh reply [--json] <id> -"
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  case "$body" in *[![:space:]]*) ;; *) die "refusing to record an empty reply" ;; esac
  mkdir -p "$REPLIES"
  load_wake_lib || die "the reply sequence needs $FM_ROOT/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait_max "$REPLY_SEQ_LOCK" "$LOCK_WAIT_SECS" || die "could not claim the reply sequence (lock busy for ${LOCK_WAIT_SECS}s)"
  if [ -f "$REPLIES/$id" ]; then
    fm_lock_release "$REPLY_SEQ_LOCK"
    die "reply already recorded for $id"
  fi
  if ! seq=$(next_reply_seq); then
    fm_lock_release "$REPLY_SEQ_LOCK"
    die "could not claim the reply sequence"
  fi
  staging=$(mktemp "$REPLIES/.staging-XXXXXX")
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'seq=%s\n' "$seq"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$staging"
  mv "$staging" "$REPLIES/$id"
  fm_lock_release "$REPLY_SEQ_LOCK"
  if [ "$json" -eq 1 ]; then
    need_python
    python3 - "$id" "$REPLIES/$id" <<'PY'
import json, sys
note_id, path = sys.argv[1], sys.argv[2]
json.dump({
    "schema": "fm-inbox-reply.v1",
    "outcome": "created",
    "id": note_id,
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
  else
    printf 'replied %s\n' "$id"
  fi
}

cmd_receipts() {
  local after="" all_pending=0 all_handled=0 all_replies=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after)
        [ "$#" -ge 2 ] || die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]"
        after=$2
        shift 2
        ;;
      --all-pending) all_pending=1; shift ;;
      --all-handled) all_handled=1; shift ;;
      --all-replies) all_replies=1; shift ;;
      -h|--help) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
      --*) die "unknown option for receipts: $1" ;;
      *) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
    esac
  done
  need_python
  python3 - "$INBOX" "$ANNOUNCED_DIR" "$REPLIES" "$FM_HOME" \
    "$RECEIPTS_PENDING_BOUND" "$RECEIPTS_HANDLED_BOUND" "$RECEIPTS_REPLIES_BOUND" \
    "$all_pending" "$all_handled" "$all_replies" "$after" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import json, os, sys
from pathlib import Path

inbox, announced_dir, replies_dir, home = sys.argv[1:5]
pending_bound = int(sys.argv[5])
handled_bound = int(sys.argv[6])
replies_bound = int(sys.argv[7])
all_pending = sys.argv[8] == "1"
all_handled = sys.argv[9] == "1"
all_replies = sys.argv[10] == "1"
after = sys.argv[11]
generated = sys.argv[12]

# A record that vanishes between listing and reading - drain --ack moving a
# note to handled/ - is skipped, and undecodable bytes are replaced, so one bad
# or moving file never fails the whole view.
def parse_record(path):
    try:
        text = Path(path).read_bytes().decode("utf-8", errors="replace")
    except FileNotFoundError:
        return None
    headers, sep, body = text.partition("\n--\n")
    if not sep:
        headers, sep, body = text.partition("\n--")
        if sep:
            body = body[1:] if body.startswith("\n") else body
        else:
            body = ""
    meta = {}
    for line in headers.splitlines():
        if "=" in line:
            key, val = line.split("=", 1)
            meta[key] = val
    if body.endswith("\n"):
        body = body[:-1]
    return meta, body

def list_notes(folder):
    folder = Path(folder)
    if not folder.is_dir():
        return []
    notes = []
    for path in sorted(folder.glob("*.note"), key=lambda p: p.name, reverse=True):
        if path.name.startswith("."):
            continue
        record = parse_record(path)
        if record is None:
            continue
        meta, body = record
        note_id = meta.get("id") or path.name[:-5]
        notes.append({
            "id": note_id,
            "at": meta.get("at"),
            "source": meta.get("source"),
            "request_id": meta.get("request_id"),
            "announce_marker": meta.get("announce_marker") == "1",
            "body": body,
            "path": str(path),
        })
    return notes

# The cursor is the reply sequence, a strict total order in creation order.
# Every reply is recorded with one, so a reply without a valid sequence is
# malformed: it is reported in omitted[] rather than given a made-up position.
malformed_replies = []

def reply_record(note_id):
    path = Path(replies_dir) / note_id
    if not path.is_file():
        return None
    record = parse_record(path)
    if record is None:
        return None
    meta, body = record
    raw_seq = meta.get("seq") or ""
    if not (raw_seq.isascii() and raw_seq.isdigit()):
        malformed_replies.append(note_id)
        return None
    return {
        "id": note_id,
        "at": meta.get("at"),
        "body": body,
        "cursor": "%012d" % int(raw_seq),
    }

# announced is null - not false - for a note written before this home tracked
# announcement markers: it appended its own wake at creation and left no record
# of it, so "not announced" is not something anyone can read off this state.
def enrich(note, acknowledged):
    note_id = note["id"]
    rec = dict(note)
    rec["acknowledged"] = acknowledged
    if (Path(announced_dir) / note_id).is_file():
        rec["announced"] = True
    elif note.get("announce_marker"):
        rec["announced"] = False
    else:
        rec["announced"] = None
    rec["reply"] = reply_record(note_id)
    rec.pop("path", None)
    rec.pop("announce_marker", None)
    return rec

# Pending is listed before handled so a note acked mid-listing still appears
# in handled; one that was seen in both is reported once, as handled.
pending_notes = list_notes(inbox)
handled_notes = list_notes(Path(inbox) / "handled")
handled_ids = {n["id"] for n in handled_notes}
pending_all = [enrich(n, False) for n in pending_notes if n["id"] not in handled_ids]
handled_all = [enrich(n, True) for n in handled_notes]

def bound_list(rows, limit, unlimited):
    if unlimited or limit <= 0 or len(rows) <= limit:
        return rows, 0
    return rows[:limit], len(rows) - limit

pending, pending_omitted = bound_list(pending_all, pending_bound, all_pending)
handled, handled_omitted = bound_list(handled_all, handled_bound, all_handled)

replies_all = []
for group in (pending_all, handled_all):
    for note in group:
        if note.get("reply"):
            replies_all.append(note["reply"])
replies_all.sort(key=lambda r: r["cursor"])

if after:
    replies_all = [r for r in replies_all if r["cursor"] > after]

replies, replies_omitted = bound_list(replies_all, replies_bound, all_replies)
reply_cursor = replies[-1]["cursor"] if replies else (after or "")

omitted = []
if pending_omitted:
    omitted.append({
        "surface": "pending notes omitted by bound: %d" % pending_omitted,
        "reveal": "pass --all-pending",
    })
if handled_omitted:
    omitted.append({
        "surface": "handled notes omitted by bound: %d" % handled_omitted,
        "reveal": "pass --all-handled",
    })
if replies_omitted:
    omitted.append({
        "surface": "replies omitted by bound: %d" % replies_omitted,
        "reveal": "pass --all-replies",
    })
if malformed_replies:
    omitted.append({
        "surface": "malformed replies without a valid sequence: %d (%s)"
            % (len(malformed_replies), ", ".join(sorted(malformed_replies))),
        "reveal": "inspect %s" % replies_dir,
    })

home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-inbox-receipts.v1",
    "home": home_label,
    "generated": generated,
    "pending": pending,
    "handled": handled,
    "replies": replies,
    "reply_cursor": reply_cursor,
    "omitted": omitted,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

cmd_ready() {
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh ready"
  need_python
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SELF_DIR/fm-session-lock-lib.sh"
  load_wake_lib || true
  local lock_state=unknown lock_pid="" live_harness=unknown
  local consumer_state=unknown consumer_reason="" beacon_age=""
  local posture=unknown can_receive=unknown observed
  observed=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  fm_session_lock_inspect "$STATE"
  lock_state=$FM_LOCK_INSPECT_STATE
  lock_pid=$FM_LOCK_INSPECT_PID
  live_harness=$FM_LOCK_INSPECT_LIVE_HARNESS

  if [ -e "$STATE/.afk" ]; then
    if command -v fm_afk_mode >/dev/null 2>&1; then
      posture=$(fm_afk_mode "$STATE")
    else
      posture=unknown
    fi
  elif [ -e "$STATE/.afk-contract" ]; then
    posture=away
  else
    posture=present
  fi

  # Only ever the age of a beacon that exists: fm_path_age prints a sentinel for
  # a missing path, and a home that never ran a watcher has no observation to
  # report an age for.
  local beat="$STATE/.last-watcher-beat" watch="$SELF_DIR/fm-watch.sh"
  if [ -e "$beat" ] && command -v fm_path_age >/dev/null 2>&1; then
    beacon_age=$(fm_path_age "$beat")
    case "$beacon_age" in
      ''|*[!0-9]*) beacon_age="" ;;
    esac
  fi

  # The supervision model belongs to the INSPECTED home, not to whoever ran
  # this command. An explicit FM_SUPERVISION_MODEL still wins; otherwise
  # classify the lock-holder pid through fm-harness.sh ancestry. No holder,
  # or a walk that names nothing, is honest unknown - never the caller's
  # own harness, and never a durable per-home model record.
  local resolved_model harness anc
  resolved_model=${FM_SUPERVISION_MODEL:-}
  if [ -z "$resolved_model" ] && [ "$lock_state" = held ] && [ -n "$lock_pid" ]; then
    anc=$("$SELF_DIR/fm-harness.sh" ancestry "$lock_pid" 2>/dev/null || true)
    harness=${anc#* }
    case "$harness" in
      claude|cursor|agy) resolved_model=autoarm ;;
      pi|pi-signed|omp) resolved_model=extension ;;
      '') ;;
      unknown) ;;
      *) resolved_model=persistent ;;
    esac
  fi
  if [ -z "$resolved_model" ]; then
    consumer_state=unknown
    consumer_reason="supervision-model-unknown-for-home"
  elif ! command -v fm_watcher_supervision_verdict >/dev/null 2>&1; then
    consumer_state=unknown
    consumer_reason="no-wake-lib"
  else
    FM_SUPERVISION_MODEL=$resolved_model \
      fm_watcher_supervision_verdict "$STATE" "$watch" "${FM_GUARD_GRACE:-300}" \
        "$FM_HOME" "$FM_ROOT"
    if [ "$FM_WATCHER_VERDICT_OK" = true ]; then
      consumer_state=healthy
      consumer_reason="supervised"
    elif [ "$FM_WATCHER_VERDICT_REASON" = no-watcher ]; then
      consumer_state=unknown
      consumer_reason="no-watcher"
    elif [ -e "$beat" ]; then
      consumer_state=down
      consumer_reason="stale-beacon"
    else
      consumer_state=down
      consumer_reason="no-beacon"
    fi
  fi

  case "$lock_state:$consumer_state" in
    held:healthy) can_receive=true ;;
    free:*|stale:*|*:down) can_receive=false ;;
    *) can_receive=unknown ;;
  esac

  python3 - "$lock_state" "$lock_pid" "$live_harness" \
    "$consumer_state" "$consumer_reason" "$beacon_age" \
    "$posture" "$can_receive" "$observed" "$FM_HOME" <<'PY'
import json, sys
from pathlib import Path
(lock_state, lock_pid, live_harness, consumer_state, consumer_reason,
 beacon_age, posture, can_receive, observed, home) = sys.argv[1:11]
live_val = True if live_harness == "true" else False if live_harness == "false" else None
recv = True if can_receive == "true" else False if can_receive == "false" else "unknown"
pid_val = int(lock_pid) if lock_pid.isdigit() else None
age_val = int(beacon_age) if beacon_age.isdigit() else None
home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-primary-ready.v1",
    "home": home_label,
    "observed_at": observed,
    "lock": {
        "state": lock_state,
        "pid": pid_val,
        "live_harness": live_val,
    },
    "wake_consumer": {
        "state": consumer_state,
        "reason": consumer_reason or None,
        "beacon_age_seconds": age_val,
    },
    "posture": {"state": posture},
    "can_receive": recv,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# ---------------------------------------------------------------- say

cmd_say() {
  # Before the tool checks, so an unconfigured home is told what to configure
  # rather than what to install for a call it is not yet allowed to make.
  need_stt_model
  need aws
  need python3
  need base64

  local src wav raw transcript
  raw=$(mktemp /tmp/fm-inbox-audio-XXXXXX)
  wav=$(mktemp /tmp/fm-inbox-wav-XXXXXX.wav)
  # shellcheck disable=SC2064
  trap "rm -f '$raw' '$wav' '$wav.json'" EXIT

  if [ "$#" -ge 1 ] && [ "$1" != "-" ]; then
    src=$1
    [ -r "$src" ] || die "cannot read audio file: $src"
    cat "$src" >"$raw"
  else
    cat >"$raw"
  fi
  [ -s "$raw" ] || die "no audio received on stdin"

  # Accept a real WAV as-is; wrap headerless 16kHz mono s16le PCM if that is
  # what arrived. Anything else is rejected rather than silently mistranscribed.
  python3 - "$raw" "$wav" <<'PY'
import sys, wave
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
if data[:4] == b'RIFF':
    open(dst, 'wb').write(data)
    sys.stderr.write("fm-inbox: input is WAV, passing through\n")
elif data[:4] in (b'OggS', b'fLaC') or data[:3] == b'ID3':
    sys.exit("fm-inbox: got Ogg/FLAC/MP3; re-encode to WAV first")
else:
    if len(data) % 2:
        data = data[:-1]
    w = wave.open(dst, 'wb')
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(data); w.close()
    sys.stderr.write("fm-inbox: input looked like raw PCM, wrapped as 16kHz mono WAV\n")
PY

  local secs
  secs=$(python3 -c "
import wave,sys
w=wave.open('$wav'); print(round(w.getnframes()/w.getframerate(),2))")
  printf 'fm-inbox: %ss of audio, transcribing with %s in %s\n' "$secs" "$STT_MODEL" "$REGION" >&2

  python3 - "$wav" "$wav.json" <<'PY'
import base64, json, sys
b = base64.b64encode(open(sys.argv[1], 'rb').read()).decode()
json.dump([{"role": "user", "content": [
    {"audio": {"format": "wav", "source": {"bytes": b}}},
    {"text": "Transcribe the speech exactly. Output only the transcript, nothing else."},
]}], open(sys.argv[2], 'w'))
PY

  transcript=$(aws_call bedrock-runtime converse \
    --model-id "$STT_MODEL" \
    --messages "file://$wav.json" \
    --inference-config '{"maxTokens":600,"temperature":0}' \
    --query 'output.message.content[0].text' --output text) \
    || die "transcription failed"

  [ -n "${transcript//[[:space:]]/}" ] || die "transcription came back empty"
  printf 'fm-inbox: heard: %s\n' "$transcript" >&2
  queue_note voice "$transcript" "transcript_model=$STT_MODEL
audio_seconds=$secs"
}

# ---------------------------------------------------------------- shared inbox

# The shared captain inbox (stage 1 of the peer-firstmates migration). Off unless
# config/inbox-shared-repo or FM_INBOX_SHARED_REPO names a git repository; off,
# nothing below runs and no subcommand's output changes.
#
# One ref per inbox item, refs/inbox/<item>, in the shared repository. The
# item is the note's request id when it has one, so two homes that capture the
# same upstream item converge on one ref; otherwise it is <peer>.<note-id>.
# Each ref's history is the item's whole life, one commit per step, under
# captain/inbox/<item>/ in the tree:
#   note     the mirrored note record, byte-for-byte the local file
#   claim    peer=, at=, note= of the one peer that may act on it
#   handled  peer=, at=, note= once that peer acknowledged it
# Every step is a push with --force-with-lease against the tip it was built on
# (empty for the mirror, meaning "must not exist"), so exactly one of any set of
# racing peers moves the ref and the rest re-read the winner.
shared_enabled() {
  [ -n "$SHARED_REPO" ]
}

# This home's name in the shared store: config/inbox-shared-peer or
# FM_INBOX_SHARED_PEER, else <short-host>-<home-dir-name>, reduced to
# A-Za-z0-9._- so it is safe in a commit and an item key.
shared_peer() {
  local peer="${FM_INBOX_SHARED_PEER:-}"
  [ -n "$peer" ] || peer=$(read_setting inbox-shared-peer)
  if [ -z "$peer" ]; then
    peer="$(hostname -s 2>/dev/null || hostname)-$(basename "$FM_HOME")"
  fi
  printf '%s' "$peer" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-'
}

# Replaces the calling subshell with git on the cache repository, never
# prompting, so a timeout can signal git itself.
shared_git_exec() {
  export GIT_TERMINAL_PROMPT=0
  export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"
  exec git --git-dir="$SHARED_CACHE" -c user.name="$SHARED_PEER" \
    -c user.email="$SHARED_PEER@fm-inbox.invalid" "$@"
}

shared_git() {
  ( shared_git_exec "$@" )
}

# A network git call bounded by SHARED_TIMEOUT. The stderr of the latest call
# that failed is kept in .shared/last-error for diagnosis; a timeout returns
# non-zero like any failure.
shared_net() {
  local out rc=0 work watchdog
  out=$(mktemp "$SHARED_DIR/.net-XXXXXX") || return 1
  ( shared_git_exec "$@" ) >"$out" 2>"$out.err" &
  work=$!
  ( sleep "$SHARED_TIMEOUT"; kill -TERM "$work" 2>/dev/null ) >/dev/null 2>&1 </dev/null &
  watchdog=$!
  wait "$work" || rc=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  cat "$out"
  if [ "$rc" -ne 0 ]; then
    mv -f -- "$out.err" "$SHARED_DIR/last-error"
  fi
  rm -f -- "$out" "$out.err"
  return "$rc"
}

# Serialize this home's shared steps: they share one cache repository.
shared_begin() {
  SHARED_PEER=$(shared_peer)
  [ -n "$SHARED_PEER" ] || { printf 'fm-inbox: cannot name this home for the shared inbox\n' >&2; return 1; }
  mkdir -p "$SHARED_DIR" || return 1
  if [ ! -d "$SHARED_CACHE" ]; then
    git init -q --bare "$SHARED_CACHE" || return 1
  fi
  load_wake_lib || { printf 'fm-inbox: the shared inbox needs %s\n' "$FM_ROOT/bin/fm-wake-lib.sh" >&2; return 1; }
  fm_lock_acquire_wait_max "$SHARED_LOCK" "$LOCK_WAIT_SECS" \
    || { printf 'fm-inbox: shared inbox lock busy for %ss\n' "$LOCK_WAIT_SECS" >&2; return 1; }
}

shared_end() {
  fm_lock_release "$SHARED_LOCK"
}

# Sets SHARED_KEY, SHARED_REF and SHARED_PATH for local note <id> at <path>.
# A key is a request id or <peer>.<note-id>; ':' becomes '=' in the ref name
# (keys never contain '='), and a key git still rejects as a ref name is
# hex-encoded behind a '+' (keys never contain '+'), so the mapping is one to one.
shared_locate() {  # <id> <path>
  local comp
  SHARED_KEY=$(sed -n '/^--$/q;s/^request_id=//p' "$2" | head -n 1)
  [ -n "$SHARED_KEY" ] || SHARED_KEY="$SHARED_PEER.$1"
  comp=${SHARED_KEY//:/=}
  if ! git check-ref-format "refs/inbox/$comp" 2>/dev/null; then
    comp="+$(printf '%s' "$SHARED_KEY" | od -An -tx1 | tr -d ' \n')"
  fi
  SHARED_REF="refs/inbox/$comp"
  SHARED_PATH="captain/inbox/$comp"
}

# Prints the shared tip of SHARED_REF, or nothing when the item does not exist
# yet; fails when the repository cannot be read. A tip is fetched into the
# cache before it is returned, so its tree can be read.
shared_remote_tip() {
  local listed tip
  listed=$(shared_net ls-remote "$SHARED_REPO" "$SHARED_REF") || return 1
  tip=$(printf '%s\n' "$listed" | awk -v r="$SHARED_REF" '$2 == r { print $1; exit }')
  if [ -n "$tip" ] && ! shared_git cat-file -e "$tip^{commit}" 2>/dev/null; then
    shared_net fetch -q --no-tags "$SHARED_REPO" "+$SHARED_REF:$SHARED_REF" >/dev/null || return 1
  fi
  printf '%s\n' "$tip"
}

shared_field() {  # <tip> <file> <key>
  shared_git cat-file blob "$1:$SHARED_PATH/$2" 2>/dev/null | sed -n "s/^$3=//p" | head -n 1
}

# A commit whose tree is <parent>'s plus <file> under SHARED_PATH.
shared_commit() {  # <parent-or-empty> <file> <content-path> <message>
  local idx blob tree
  idx="$SHARED_DIR/.index-$$"
  rm -f -- "$idx"
  if [ -n "$1" ]; then
    GIT_INDEX_FILE=$idx shared_git read-tree "$1" || { rm -f -- "$idx"; return 1; }
  fi
  if ! blob=$(shared_git hash-object -w "$3") \
    || ! GIT_INDEX_FILE=$idx shared_git update-index --add --cacheinfo "100644,$blob,$SHARED_PATH/$2" \
    || ! tree=$(GIT_INDEX_FILE=$idx shared_git write-tree); then
    rm -f -- "$idx"
    return 1
  fi
  rm -f -- "$idx"
  if [ -n "$1" ]; then
    shared_git commit-tree "$tree" -p "$1" -m "$4"
  else
    shared_git commit-tree "$tree" -m "$4"
  fi
}

shared_push() {  # <commit> <expected-tip-or-empty>
  shared_net push -q --no-verify "--force-with-lease=$SHARED_REF:$2" "$SHARED_REPO" \
    "$1:$SHARED_REF" >/dev/null
}

shared_stamp() {  # <note-id>  -> a claim or handled record on stdout
  printf 'peer=%s\nat=%s\nnote=%s\n' "$SHARED_PEER" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1"
}

# Mirror local note <id> at <path>. Sets SHARED_TIP to the item's tip.
# 0 when the item exists now (ours, or another peer's mirror of the same key);
# 1 when the shared repository could not be read or written.
shared_mirror() {  # <id> <path>
  local commit
  shared_locate "$1" "$2"
  SHARED_TIP=$(shared_remote_tip) || return 1
  [ -z "$SHARED_TIP" ] || return 0
  commit=$(shared_commit "" note "$2" "mirror $SHARED_KEY from $SHARED_PEER") || return 1
  if shared_push "$commit" ""; then
    SHARED_TIP=$commit
    return 0
  fi
  # Lost the create race, or the push failed: the repository decides which.
  SHARED_TIP=$(shared_remote_tip) || return 1
  [ -n "$SHARED_TIP" ]
}

# Record <step> (claim or handled) for note <id> by CAS on the current tip,
# re-reading after each lost race. A handled step on an unclaimed item claims
# it first, so the claim stays the only thing that decides who acts.
# SHARED_HOLDER names the claiming peer.
# 0 this peer holds the item and <step> is recorded; 4 another peer holds it;
# 5 the shared repository could not be read or written.
shared_step() {  # <id> <path> <step>
  local attempt commit record file before
  shared_mirror "$1" "$2" || return 5
  for attempt in 1 2 3 4 5; do
    SHARED_HOLDER=$(shared_field "$SHARED_TIP" claim peer)
    if [ -n "$SHARED_HOLDER" ] && [ "$SHARED_HOLDER" != "$SHARED_PEER" ]; then
      return 4
    fi
    if [ -n "$SHARED_HOLDER" ] && { [ "$3" = claim ] \
      || [ -n "$(shared_field "$SHARED_TIP" handled peer)" ]; }; then
      return 0
    fi
    file=$3
    [ -n "$SHARED_HOLDER" ] || file=claim
    record=$(mktemp "$SHARED_DIR/.record-XXXXXX") || return 5
    shared_stamp "$1" >"$record"
    commit=$(shared_commit "$SHARED_TIP" "$file" "$record" "$file $SHARED_KEY by $SHARED_PEER") || commit=""
    rm -f -- "$record"
    [ -n "$commit" ] || return 5
    before=$SHARED_TIP
    if shared_push "$commit" "$before"; then
      SHARED_TIP=$commit
      continue
    fi
    SHARED_TIP=$(shared_remote_tip) || return 5
    # A refused push that did not move the tip was not a lost race.
    [ -n "$SHARED_TIP" ] && [ "$SHARED_TIP" != "$before" ] || return 5
  done
  return 5
}

shared_mark() {  # <kind> <id>
  mkdir -p "$SHARED_DIR/pending-$1" && : >"$SHARED_DIR/pending-$1/$2"
}

# Called after a note is saved and announced. A failure leaves the local note
# exactly as it is - the home's own inbox stays authoritative - and records a
# pending mirror that `shared sync` and `claim` retry.
shared_after_note() {  # <id> <outcome>
  local id=$1 path rc=0
  if [ "$2" = replay ] && [ ! -e "$SHARED_DIR/pending-mirror/$id" ]; then
    return 0
  fi
  path=$(note_path "$id") || return 0
  if shared_begin; then
    shared_mirror "$id" "$path" || rc=1
    shared_end
  else
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    rm -f -- "$SHARED_DIR/pending-mirror/$id"
  else
    shared_mark mirror "$id" || true
    printf 'fm-inbox: note %s is saved locally but NOT mirrored to the shared inbox; fm-inbox.sh shared sync retries\n' "$id" >&2
  fi
  return 0
}

# Record "handled" for each note this home just acknowledged. The local ack has
# already happened and stands; a shared failure only leaves a pending marker.
shared_after_ack() {  # <id>...
  local id path rc
  if ! shared_begin; then
    for id in "$@"; do shared_mark handled "$id" || true; done
    printf 'fm-inbox: shared inbox not updated; fm-inbox.sh shared sync retries\n' >&2
    return 0
  fi
  for id in "$@"; do
    path=$(note_path "$id") || continue
    rc=0
    shared_step "$id" "$path" handled || rc=$?
    case "$rc" in
      0)
        rm -f -- "$SHARED_DIR/pending-handled/$id" "$SHARED_DIR/pending-mirror/$id"
        printf 'shared-handled %s\n' "$id"
        ;;
      4)
        rm -f -- "$SHARED_DIR/pending-handled/$id" "$SHARED_DIR/pending-mirror/$id"
        printf 'shared-held-elsewhere %s by %s\n' "$id" "$SHARED_HOLDER"
        ;;
      *)
        shared_mark handled "$id" || true
        printf 'fm-inbox: %s acknowledged here but NOT marked handled in the shared inbox; fm-inbox.sh shared sync retries\n' "$id" >&2
        ;;
    esac
  done
  shared_end
}

cmd_claim() {
  local id path rc=0
  [ "$#" -eq 1 ] || die "usage: fm-inbox.sh claim <id>"
  id=$1
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  if ! shared_enabled; then
    printf 'claimed %s (no shared inbox configured)\n' "$id"
    return 0
  fi
  if [ -f "$STATE/.handover-finishing" ] && load_wake_lib; then
    fm_finishing_guard "claim captain inbox notes" || exit 1
  fi
  shared_begin || exit 5
  shared_step "$id" "$path" claim || rc=$?
  shared_end
  case "$rc" in
    0)
      rm -f -- "$SHARED_DIR/pending-mirror/$id"
      printf 'claimed %s\n' "$id"
      ;;
    4)
      rm -f -- "$SHARED_DIR/pending-mirror/$id"
      printf 'claimed-elsewhere %s by %s\n' "$id" "$SHARED_HOLDER"
      exit 4
      ;;
    *)
      printf 'fm-inbox: the shared inbox could not be reached, so %s is NOT claimed; do not act on it yet\n' "$id" >&2
      exit 5
      ;;
  esac
}

shared_list() {
  local listed sha ref comp key holder handled state
  listed=$(shared_net ls-remote "$SHARED_REPO" 'refs/inbox/*') || return 5
  [ -n "$listed" ] || return 0
  shared_net fetch -q --no-tags "$SHARED_REPO" '+refs/inbox/*:refs/inbox/*' >/dev/null || return 5
  while read -r sha ref; do
    [ -n "$ref" ] || continue
    comp=${ref#refs/inbox/}
    case "$comp" in
      +*) key=$(printf '%b' "$(printf '%s' "${comp#+}" | sed 's/../\\x&/g')") ;;
      *) key=${comp//=/:} ;;
    esac
    SHARED_PATH="captain/inbox/$comp"
    holder=$(shared_field "$sha" claim peer)
    handled=$(shared_field "$sha" handled peer)
    if [ -n "$handled" ]; then
      state="handled $handled"
    elif [ -n "$holder" ]; then
      state="claimed $holder"
    else
      state=open
    fi
    printf '%s %s\n' "$key" "$state"
  done <<<"$listed"
}

# Retry every pending mirror and handled record. 0 when none remain.
shared_sync() {
  local f id path rc left=0 synced=0
  for f in "$SHARED_DIR"/pending-mirror/* "$SHARED_DIR"/pending-handled/*; do
    [ -e "$f" ] || continue
    id=$(basename "$f")
    rc=0
    if path=$(note_path "$id"); then
      case "$f" in
        */pending-mirror/*) shared_mirror "$id" "$path" || rc=5 ;;
        *) shared_step "$id" "$path" handled || rc=$? ;;
      esac
    fi
    if [ "$rc" -eq 5 ]; then
      left=$((left + 1))
    else
      rm -f -- "$f"
      synced=$((synced + 1))
    fi
  done
  printf 'synced %s, pending %s\n' "$synced" "$left"
  [ "$left" -eq 0 ]
}

cmd_shared() {
  local rc=0
  case "${1:-}" in
    list|sync) ;;
    *) die "usage: fm-inbox.sh shared list|sync" ;;
  esac
  shared_enabled || die "no shared inbox is configured: write its git URL into $CONFIG/inbox-shared-repo or set FM_INBOX_SHARED_REPO"
  shared_begin || exit 5
  if [ "$1" = list ]; then
    shared_list || rc=$?
    [ "$rc" -eq 0 ] || printf 'fm-inbox: the shared inbox could not be reached\n' >&2
  else
    shared_sync || rc=5
  fi
  shared_end
  return "$rc"
}

# ---------------------------------------------------------------- status

cmd_status() {
  local pending=0
  [ -d "$INBOX" ] && pending=$(find "$INBOX" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' ')

  printf '=== firstmate status (read-only, no wake sent) ===\n'
  printf 'home     %s\n' "$FM_HOME"
  printf 'time     %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'inbox    %s note(s) waiting for firstmate\n' "$pending"

  if [ -f "$DATA/backlog.md" ]; then
    printf '\n--- in flight ---\n'
    awk '/^## In flight/{f=1;next} /^## /{f=0} f && /^- \[/{print}' \
      "$DATA/backlog.md" | sed 's/^- \[ \] /  /' | cut -c1-150
  else
    printf '\n(no backlog at %s)\n' "$DATA/backlog.md"
  fi

  local any=0
  for m in "$STATE"/*.meta; do
    [ -e "$m" ] || break
    if [ "$any" -eq 0 ]; then printf '\n--- workers ---\n'; any=1; fi
    local id kind mode last
    id=$(basename "$m" .meta)
    kind=$(sed -n 's/^kind=//p' "$m" | head -1)
    mode=$(sed -n 's/^mode=//p' "$m" | head -1)
    last=""
    [ -f "$STATE/$id.status" ] && last=$(tail -1 "$STATE/$id.status" 2>/dev/null | cut -c1-100)
    printf '  %-42s %-6s %-10s %s\n' "$id" "${kind:-?}" "${mode:--}" "${last:-(no events yet)}"
  done
  [ "$any" -eq 1 ] || printf '\n(no workers on deck)\n'

  printf '\nNote: the last event line is history, not current state.\n'
}

# ---------------------------------------------------------------- ask

cmd_ask() {
  [ "$#" -gt 0 ] || die "usage: fm-inbox.sh ask <question>..."
  need_ask_model
  need aws
  need python3
  local q="$*" msg
  msg=$(mktemp /tmp/fm-inbox-ask-XXXXXX.json)
  # shellcheck disable=SC2064
  trap "rm -f '$msg'" EXIT

  Q="$q" python3 - "$msg" <<'PY'
import json, os, sys
json.dump([{"role": "user", "content": [{"text": os.environ["Q"]}]}],
          open(sys.argv[1], 'w'))
PY

  aws_call bedrock-runtime converse \
    --model-id "$ASK_MODEL" \
    --messages "file://$msg" \
    --system '[{"text":"You are a terse engineering assistant answering a side question. Be direct and concrete. No preamble. If you are not sure, say so."}]' \
    --inference-config '{"maxTokens":700,"temperature":0.2}' \
    --query 'output.message.content[0].text' --output text \
    || die "ask failed"
}

# ---------------------------------------------------------------- list / drain

cmd_list() {
  local ids_only=0 max_notes=0 max_lines=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --ids) ids_only=1; shift ;;
      --max-notes|--max-lines)
        case "${2:-}" in
          ''|*[!0-9]*) die "usage: fm-inbox.sh list [--ids] [--max-notes <n>] [--max-lines <n>]" ;;
        esac
        if [ "$1" = --max-notes ]; then max_notes=$2; else max_lines=$2; fi
        shift 2
        ;;
      *) die "usage: fm-inbox.sh list [--ids] [--max-notes <n>] [--max-lines <n>]" ;;
    esac
  done
  local any=0 shown=0 f id
  if [ -d "$INBOX" ]; then
    for f in "$INBOX"/*.note; do
      [ -e "$f" ] || break
      any=1
      id=$(basename "$f" .note)
      if [ "$ids_only" -eq 1 ]; then
        printf '%s\n' "$id"
        continue
      fi
      if [ "$max_notes" -gt 0 ] && [ "$shown" -ge "$max_notes" ]; then
        printf '%s    (body omitted by --max-notes; see fm-inbox.sh list)\n' "$id"
        continue
      fi
      shown=$((shown + 1))
      printf '%s\n' "$id"
      sed -n '/^--$/,$p' "$f" | tail -n +2 | awk -v max="$max_lines" '
        max > 0 && NR > max { cut++; next }
        { print "    " $0 }
        END { if (cut) printf "    (%d more line(s) omitted; see fm-inbox.sh list)\n", cut }'
    done
  fi
  [ "$any" -eq 1 ] || [ "$ids_only" -eq 1 ] || printf '(inbox empty)\n'
  if [ "$any" -eq 1 ] && [ "$ids_only" -eq 0 ] && shared_enabled; then
    printf '\nShared inbox on: run fm-inbox.sh claim <id> before acting on a note; claimed-elsewhere means another home acts, so only ack it here.\n'
  fi
}

cmd_drain() {
  if [ "${1:-}" = "--ack" ]; then
    shift
    if [ -f "$STATE/.handover-finishing" ] && load_wake_lib; then
      fm_finishing_guard "acknowledge captain inbox notes" || exit 1
    fi
    [ "$#" -gt 0 ] || die "usage: fm-inbox.sh drain --ack <id>..."
    mkdir -p "$INBOX/handled"
    local id shared_ids=()
    for id in "$@"; do
      if [ -f "$INBOX/$id.note" ]; then
        mv "$INBOX/$id.note" "$INBOX/handled/$id.note"
        printf 'acked %s\n' "$id"
        shared_ids+=("$id")
      else
        printf 'already-acked %s\n' "$id"
        [ ! -e "$SHARED_DIR/pending-handled/$id" ] || shared_ids+=("$id")
      fi
    done
    if shared_enabled && [ "${#shared_ids[@]}" -gt 0 ]; then
      shared_after_ack "${shared_ids[@]}"
    fi
    return 0
  fi
  cmd_list
  printf '\nAck with: fm-inbox.sh drain --ack <id>...\n'
}

# ---------------------------------------------------------------- dispatch

case "${1:-}" in
  note)     shift; cmd_note "$@" ;;
  claim)    shift; cmd_claim "$@" ;;
  shared)   shift; cmd_shared "$@" ;;
  announce) shift; cmd_announce "$@" ;;
  reply)    shift; cmd_reply "$@" ;;
  receipts) shift; cmd_receipts "$@" ;;
  ready)    shift; cmd_ready "$@" ;;
  say)      shift; cmd_say "$@" ;;
  status)   shift; cmd_status ;;
  ask)      shift; cmd_ask "$@" ;;
  list)     shift; cmd_list "$@" ;;
  drain)    shift; cmd_drain "$@" ;;
  ''|-h|--help|help)
    # The whole header block, found rather than counted: everything after the
    # shebang up to the first line that is not a comment. A fixed line range
    # silently truncates this help the next time the header grows, and the last
    # thing to fall off the end is the PRIVACY paragraph, which is the one place
    # a new operator is told which subcommands send anything off this host.
    awk 'NR == 1 { next }
         /^#/ { sub(/^# ?/, ""); print; next }
         { exit }' "${BASH_SOURCE[0]}" ;;
  *) die "unknown subcommand: $1 (try --help)" ;;
esac
