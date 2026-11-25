# shellcheck shell=bash
# Workhorse queue helpers, sourced by bin/fm-workhorse-{file,ring,claim,close}.sh.
# Usage: . bin/fm-workhorse-lib.sh
#
# This file is the single owner of how the workhorse flow reaches its bead
# store, of who the workhorse mate is, of how a bead is addressed to one mate,
# and of how a workhorse bead's body is laid out and read back.
#
# STORE PINNING. Every call goes through `task` (the tasks federation CLI)
# with BEADS_DIR exported explicitly to the task store and with the working
# directory moved to that store's parent, so a `.beads` in the caller's cwd or
# a different wrapper resolution can never win. The pinned directory defaults
# to $HOME/data/tasks/.beads; FM_WORKHORSE_BEADS_DIR overrides it for a host
# whose task store lives elsewhere. A pinned directory that does not exist is
# refused rather than silently falling through to another store.
# Exporting BEADS_DIR is a request, not proof: a generated `task` wrapper may
# set BEADS_DIR itself and so ignore the caller's. fm_workhorse_store_check
# therefore asks `task where --json`, through the same pinned call every other
# store call uses, which store it really reaches, and refuses when that is not
# the pinned directory or cannot be learned. So FM_WORKHORSE_BEADS_DIR can
# only name the store the `task` on PATH reaches; pointing it anywhere else is
# a refusal before anything is read or written, never a write to another store.
#
# MATE IDENTITY. One id names the workhorse mate: the fm-send target a filer
# rings, the assignee a claim sets, and the store actor a claim and a close
# act as. fm_workhorse_mate_id resolves it from the first source that names
# one:
#   1. an explicit id the caller passes (file: --to <mate-id>; claim and
#      close: --as <mate-id>)
#   2. FM_WORKHORSE_MATE
#   3. the first non-blank line of <home>/config/workhorse-mate
#   4. workhorse-mate
# <home> is the home the calling script already works in (file and ring:
# FM_WORKHORSE_HOME, else FM_HOME; claim and close: FM_HOME). So a workhorse
# whose id is not the default writes that id once to config/workhorse-mate in
# its own home, and a home that files to it does the same; a home with no such
# file keeps the default. The id is never derived from a home's
# .fm-secondmate-home marker: a home's secondmate id need not be the id it
# serves the queue under. A source that names an invalid id, or a config file
# with no id in it, is refused instead of skipped.
# bin/fm-home-seed.sh writes config/workhorse-mate for a workhorse it seeds
# under a non-default id, through fm_workhorse_record_mate, so that step is not
# manual for a locally seeded home.
# fm_workhorse_task_as runs one store call as that mate by setting BEADS_ACTOR
# and BD_ACTOR for it, because the store refuses to close a bead whose assignee
# is not the acting actor and an ambient value of either variable would
# otherwise decide who the tools act as.
#
# ADDRESSING. Several workhorse mates, on one host or several, can serve the
# same store. The store's own assignee field says whose a bead is:
#   open, no assignee          unaddressed: any mate may list and claim it
#   open, assignee <mate>      addressed: only <mate> lists and claims it
#   in_progress, assignee      claimed by that mate, as before
# fm-workhorse-file.sh addresses a bead to the mate it rings when the filing
# home NAMES that mate: by --to <mate-id>, by FM_WORKHORSE_MATE, or by
# config/workhorse-mate (fm_workhorse_mate_is_named). A home that names no mate
# rings the default and files an unaddressed bead, so a fleet that never
# recorded a mate keeps one shared queue. fm-workhorse-ring.sh rings a bead's
# addressee when it has one, and fm-workhorse-claim.sh lists and claims only
# beads that are unaddressed or addressed to this mate.
# Two mates that share one id are one addressee; distinct ids are what keep
# their queues apart. A claimer that predates addressing cannot take an
# addressed bead either, because it lists and claims only beads with no
# assignee, and it still sees every unaddressed one.
#
# BEAD BODY. The description is a Markdown brief with exactly these `## `
# sections, in this order (fm-workhorse-file.sh writes them; claim and close
# read them back): Captain's intent, Firstmate spec, Out of scope, Definition
# of done, Evidence required, Delivery mode + yolo posture, Answer-to. The
# Evidence section is a list of `- PR link:`, `- Report path:`, and
# `- Command output:` lines; the kinds present are what fm-workhorse-close.sh
# requires. The delivery section carries `mode:`, `yolo:`, and `project:` lines.

FM_WORKHORSE_LABEL=workhorse
FM_WORKHORSE_DEFAULT_MATE=workhorse-mate

fm_workhorse_beads_dir() {
  printf '%s\n' "${FM_WORKHORSE_BEADS_DIR:-${HOME:-}/data/tasks/.beads}"
}

# Print <dir> with symlinks resolved, or unchanged when it cannot be entered.
fm_workhorse_physical_dir() {  # <dir>
  (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
}

# Fail unless the pinned store exists and is the store `task` really reaches;
# prints the refusal and returns 1.
fm_workhorse_store_check() {
  local dir reached
  dir=$(fm_workhorse_beads_dir)
  case "$dir" in
    /*) ;;
    *) echo "error: the pinned task store must be an absolute path (got '$dir'); set FM_WORKHORSE_BEADS_DIR" >&2; return 1 ;;
  esac
  [ -d "$dir" ] || {
    echo "error: pinned task store $dir does not exist; refusing to fall back to any other beads store (set FM_WORKHORSE_BEADS_DIR if this host keeps it elsewhere)" >&2
    return 1
  }
  command -v task >/dev/null 2>&1 || {
    echo "error: the task store CLI 'task' is not on PATH" >&2
    return 1
  }
  reached=$(fm_workhorse_task where --json 2>/dev/null | jq -r '.path // empty' 2>/dev/null) || reached=
  [ -n "$reached" ] || {
    echo "error: 'task where --json' did not say which store it reaches, so the pinned task store $dir is unproven; refusing to read or write a store nobody chose" >&2
    return 1
  }
  [ "$(fm_workhorse_physical_dir "$reached")" = "$(fm_workhorse_physical_dir "$dir")" ] || {
    echo "error: the 'task' on PATH reaches $reached, not the pinned task store $dir (it does not honor the caller's BEADS_DIR); nothing was read or written. Unset FM_WORKHORSE_BEADS_DIR or point it at the store 'task' reaches" >&2
    return 1
  }
}

# Run `task <args>` against the pinned store from the store's own parent dir.
fm_workhorse_task() {
  local dir
  dir=$(fm_workhorse_beads_dir)
  (
    cd "$(dirname "$dir")" || exit 1
    BEADS_DIR="$dir" exec task "$@"
  )
}

# Run `task <args>` against the pinned store as <mate-id>: the store's actor is
# that mate for this one call, whatever the caller's environment holds.
fm_workhorse_task_as() {  # <mate-id> <task args...>
  local mate=$1 dir
  shift
  dir=$(fm_workhorse_beads_dir)
  (
    cd "$(dirname "$dir")" || exit 1
    BEADS_DIR="$dir" BEADS_ACTOR="$mate" BD_ACTOR="$mate" exec task "$@"
  )
}

fm_workhorse_valid_mate_id() {  # <id>
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$'
}

# Print the first non-blank line of <file> without surrounding whitespace.
fm_workhorse_first_line() {  # <file>
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' "$1" 2>/dev/null | head -n1
}

# Print the workhorse mate's id (see MATE IDENTITY above). <home> may be empty
# when the caller has none. Prints the refusal and returns 1 when the winning
# source does not hold a valid id.
fm_workhorse_mate_id() {  # <home> [<explicit-id>]
  local home=$1 id=${2:-} from='the explicit mate id'
  if [ -z "$id" ] && [ -n "${FM_WORKHORSE_MATE:-}" ]; then
    id=$FM_WORKHORSE_MATE
    from=FM_WORKHORSE_MATE
  fi
  if [ -z "$id" ] && [ -n "$home" ] && [ -e "$home/config/workhorse-mate" ]; then
    from="$home/config/workhorse-mate"
    id=$(fm_workhorse_first_line "$from")
    [ -n "$id" ] || {
      echo "error: $from names no workhorse mate id; write the id on its first line or remove the file" >&2
      return 1
    }
  fi
  if [ -z "$id" ]; then
    id=$FM_WORKHORSE_DEFAULT_MATE
    from='the default'
  fi
  fm_workhorse_valid_mate_id "$id" || {
    echo "error: '$id' from $from is not a valid workhorse mate id" >&2
    return 1
  }
  printf '%s\n' "$id"
}

# Record <mate-id> as the workhorse mate of <home>: write it as the one line of
# <home>/config/workhorse-mate, replacing the file whole. Returns 1, leaving
# any existing file as it was, when the id is not valid or cannot be written.
fm_workhorse_record_mate() {  # <home> <mate-id>
  local file="$1/config/workhorse-mate" tmp
  fm_workhorse_valid_mate_id "$2" || return 1
  mkdir -p "$1/config" 2>/dev/null || return 1
  tmp="$file.tmp.$$"
  if printf '%s\n' "$2" >"$tmp" 2>/dev/null && mv -f -- "$tmp" "$file" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null
  return 1
}

# 0 when a source names the workhorse mate for <home> (an explicit id,
# FM_WORKHORSE_MATE, or <home>/config/workhorse-mate), 1 when the id would fall
# to the default. It mirrors fm_workhorse_mate_id's sources and says nothing
# about whether the named id is valid; resolve the id first.
fm_workhorse_mate_is_named() {  # <home> [<explicit-id>]
  [ -n "${2:-}" ] || [ -n "${FM_WORKHORSE_MATE:-}" ] \
    || { [ -n "$1" ] && [ -e "$1/config/workhorse-mate" ]; }
}

# Print the mate an unclaimed bead is addressed to, or nothing when it is
# unaddressed or no longer open (see ADDRESSING above).
fm_workhorse_addressee() {  # <bead-json>
  printf '%s' "$1" | jq -r 'if .status == "open" then (.assignee // "") else "" end'
}

# A bead id is a lowercase slug; this rejects anything that could be read as a
# flag or smuggle shell or path text into later commands.
fm_workhorse_valid_bead_id() {  # <id>
  printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9._-]{0,63}$'
}

# 0 when the pinned store answers and holds no bead <bead-id>; 1 when it holds
# one or could not be asked. This is the independent question that tells an
# absent bead from a store that is down: `show` fails the same way for both,
# while a list filtered to the id answers `[]` only from a store that is up.
fm_workhorse_store_lacks() {  # <bead-id>
  local id=$1 out
  out=$(fm_workhorse_task list --id "$id" --all --json -n 0 2>/dev/null) || return 1
  printf '%s' "$out" | jq -e --arg id "$id" 'type == "array" and all(.[]; .id != $id)' >/dev/null 2>&1
}

# Print the bead as one JSON object. Returns 2, a refused request, when the id
# is not valid, the pinned store holds no such bead, or the bead does not carry
# the workhorse label; returns 1, a store failure, when the store could not be
# read or answered with no readable record, printing the store's own error.
# Callers exit with the code this returns.
fm_workhorse_bead_json() {  # <bead-id>
  local id=$1 out err rc=0
  fm_workhorse_valid_bead_id "$id" || {
    echo "error: '$id' is not a valid bead id" >&2
    return 2
  }
  err=$(mktemp "${TMPDIR:-/tmp}/fm-workhorse-show.XXXXXX") || {
    echo "error: cannot create a temporary file to read bead $id" >&2
    return 1
  }
  out=$(fm_workhorse_task show "$id" --json 2>"$err") || rc=$?
  if [ "$rc" -ne 0 ]; then
    if fm_workhorse_store_lacks "$id"; then
      rm -f "$err"
      echo "error: bead $id was not found in the pinned task store $(fm_workhorse_beads_dir)" >&2
      return 2
    fi
    {
      echo "error: the pinned task store $(fm_workhorse_beads_dir) could not be read for bead $id (store failure, exit $rc); this is not a missing bead"
      sed -n '1,5p' "$err"
    } >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  out=$(printf '%s' "$out" | jq -c 'if type == "array" then .[0] else . end' 2>/dev/null) || out=
  { [ -n "$out" ] && [ "$out" != null ]; } || {
    echo "error: bead $id returned no readable record from the pinned task store" >&2
    return 1
  }
  printf '%s' "$out" | jq -e --arg l "$FM_WORKHORSE_LABEL" --arg id "$id" \
    '.id == $id and ((.labels // []) | index($l)) != null' >/dev/null 2>&1 || {
    echo "error: bead $id does not carry the '$FM_WORKHORSE_LABEL' label" >&2
    return 2
  }
  printf '%s\n' "$out"
}

# Print the body of one `## <heading>` section of a bead description, without
# its leading and trailing blank lines.
fm_workhorse_section() {  # <description-text> <heading>
  printf '%s\n' "$1" | awk -v h="## $2" '
    $0 == h { grab = 1; next }
    grab && /^## / { exit }
    grab { lines[n++] = $0 }
    END {
      s = 0; e = n - 1
      while (s <= e && lines[s] ~ /^[[:space:]]*$/) s++
      while (e >= s && lines[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print lines[i]
    }
  '
}

# Print the value of `<key>: <value>` inside the delivery section.
fm_workhorse_delivery_field() {  # <description-text> <key>
  fm_workhorse_section "$1" "Delivery mode + yolo posture" \
    | sed -n "s/^$2:[[:space:]]*//p" | head -n1
}

# Print the evidence kinds a body names, one of pr, report, command per line.
fm_workhorse_evidence_kinds() {  # <description-text>
  fm_workhorse_section "$1" "Evidence required" | sed -n \
    -e 's/^- PR link:.*/pr/p' \
    -e 's/^- Report path:.*/report/p' \
    -e 's/^- Command output:.*/command/p'
}
