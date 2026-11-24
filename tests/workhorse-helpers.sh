#!/usr/bin/env bash
# tests/workhorse-helpers.sh - fixtures shared by the fm-workhorse-*.test.sh suites.
#
# Source after tests/lib.sh. It builds a throwaway world: a pinned task store
# directory, a decoy store in a different cwd, a fake `task` CLI that keeps its
# beads in $BEADS_DIR/store.json (so the store a call really reached is
# observable) and logs every call's cwd and BEADS_DIR, and an isolated copy of
# the workhorse scripts whose sibling fm-send.sh is a recording fake.
#
# The fake keeps the real store's actor rules (bd 1.3.4, observed against a
# real store): the acting actor is BEADS_ACTOR, else BD_ACTOR, else the
# ambient user, here `ambient-user`; `close` refuses a bead whose assignee is
# not that actor, while `update` and `comments add` accept any actor, and
# `create --assignee` leaves the bead open with that assignee. Each
# write records who made it (claimed_by, comment_authors, closed_by), and the
# world starts with no actor or mate identity inherited from the caller.
# It also keeps the real store's two answers the scripts tell apart: `show` of
# an absent bead exits 1 exactly as an unreachable store does, while
# `list --id` answers `[]` from a store that is up. FAKE_STORE_DOWN=1 makes
# every call fail as an unreachable store. `where --json` reports the store a
# call reached; FAKE_TASK_FIXED_STORE=<dir> turns the fake into a wrapper that
# ignores the caller's BEADS_DIR, and FAKE_WHERE_RC makes `where` fail.
# FAKE_CREATE_DROPS_ASSIGNEE=1 makes `create` lose the assignee it was given.
#
# wh_world <root> sets: WH_STORE (pinned .beads dir), WH_DECOY (decoy cwd that
# holds its own .beads), WH_FAKEBIN, WH_BIN (isolated script copy), WH_LOG
# (task call log), WH_SEND_LOG (fake fm-send call log), WH_HOME (a fake mate
# home that records no mate identity), WH_WRAPPER_STORE and WH_WRAPPER_LOG (the
# store and call log wh_ignoring_wrapper uses). The fake fm-send exits
# WH_SEND_RC (default 0).

wh_world() {  # <root>
  local root=$1
  WH_STORE="$root/store/.beads"
  WH_DECOY="$root/decoy"
  WH_FAKEBIN="$root/fakebin"
  WH_BIN="$root/bin"
  WH_LOG="$root/task-calls.log"
  WH_SEND_LOG="$root/send-calls.log"
  WH_HOME="$root/mate-home"
  WH_WRAPPER_STORE="$root/wrapper-store/.beads"
  WH_WRAPPER_LOG="$root/wrapper-calls.log"
  mkdir -p "$WH_STORE" "$WH_DECOY/.beads" "$WH_WRAPPER_STORE" "$WH_FAKEBIN" "$WH_BIN" "$WH_HOME/data" "$WH_HOME/state" "$WH_HOME/config"
  printf '[]\n' >"$WH_STORE/store.json"
  printf '[]\n' >"$WH_DECOY/.beads/store.json"
  printf '[]\n' >"$WH_WRAPPER_STORE/store.json"
  : >"$WH_LOG"
  : >"$WH_WRAPPER_LOG"
  : >"$WH_SEND_LOG"

  cat >"$WH_FAKEBIN/task" <<'SH'
#!/usr/bin/env bash
# Fake `task`: beads live in $BEADS_DIR/store.json.
set -eu
# FAKE_TASK_FIXED_STORE makes this a wrapper that sets BEADS_DIR itself, as a
# generated one does, so the caller's pin is ignored.
[ -z "${FAKE_TASK_FIXED_STORE:-}" ] || BEADS_DIR=$FAKE_TASK_FIXED_STORE
store="${BEADS_DIR:?BEADS_DIR unset}/store.json"
actor=${BEADS_ACTOR:-${BD_ACTOR:-ambient-user}}
[ -f "$store" ] || printf '[]\n' >"$store"
printf '%s|%s|%s\n' "$PWD" "$BEADS_DIR" "$(printf '%s' "$*" | tr '\n' ' ')" >>"$FAKE_TASK_LOG"
cmd=$1
shift
if [ "$cmd" = where ]; then
  # FAKE_WHERE_RC makes `where` itself fail, as a CLI without it would.
  [ -z "${FAKE_WHERE_RC:-}" ] || exit "$FAKE_WHERE_RC"
  jq -n --arg p "$BEADS_DIR" '{path: $p, prefix: "task", schema_version: 1}'
  exit 0
fi
# FAKE_STORE_DOWN makes every store call fail the way an unreachable store
# does: exit 1 with the store's own error, for reads and writes alike.
if [ -n "${FAKE_STORE_DOWN:-}" ]; then
  echo "Error: failed to open database: dial tcp 127.0.0.1:3307: connect: connection refused" >&2
  exit 1
fi
save() { printf '%s\n' "$1" >"$store"; }
case "$cmd" in
  create)
    title=$1; shift
    desc='' labels='' meta='{}' to=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --description) desc=$2; shift 2 ;;
        --labels) labels=$2; shift 2 ;;
        --metadata) meta=$2; shift 2 ;;
        --assignee) [ -n "${FAKE_CREATE_DROPS_ASSIGNEE:-}" ] || to=$2; shift 2 ;;
        --silent) shift ;;
        *) shift ;;
      esac
    done
    n=$(jq 'length' "$store")
    id="task-b$((n + 1))"
    save "$(jq --arg id "$id" --arg t "$title" --arg d "$desc" --arg l "$labels" --arg to "$to" --argjson m "$meta" --argjson n "$n" \
      '. + [{id:$id,title:$t,description:$d,status:"open",assignee:$to,labels:($l|split(",")),metadata:$m,created_at:("2026-01-01T00:00:0\($n)Z"),comments:[]}]' "$store")"
    printf '%s\n' "$id"
    ;;
  show)
    id=$1
    jq -e --arg id "$id" '[.[] | select(.id == $id)] | if length == 0 then empty else . end' "$store" || exit 1
    ;;
  list)
    label='' status='' noassign=0 only=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --label) label=$2; shift 2 ;;
        --status) status=$2; shift 2 ;;
        --id) only=$2; shift 2 ;;
        --no-assignee) noassign=1; shift ;;
        -n) shift 2 ;;
        *) shift ;;
      esac
    done
    jq --arg l "$label" --arg s "$status" --arg only "$only" --argjson na "$noassign" '
      [.[] | select(($l == "" or (.labels | index($l)) != null)
        and ($s == "" or .status == $s)
        and ($only == "" or .id == $only)
        and ($na == 0 or .assignee == ""))]' "$store"
    ;;
  update)
    # FAKE_UPDATE_RC forces the next update to fail with that code (13 is the
    # real CLI's stale-guard exit, i.e. another claimer won).
    [ -z "${FAKE_UPDATE_RC:-}" ] || exit "$FAKE_UPDATE_RC"
    id=$1; shift
    ifa='__unset__' ifs='__unset__' assignee='__unset__' status='__unset__'
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --if-assignee) ifa=$2; shift 2 ;;
        --if-status) ifs=$2; shift 2 ;;
        --assignee) assignee=$2; shift 2 ;;
        --status) status=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    cur=$(jq -c --arg id "$id" '.[] | select(.id == $id)' "$store")
    [ -n "$cur" ] || exit 1
    if [ "$ifa" != __unset__ ] && [ "$(printf '%s' "$cur" | jq -r '.assignee')" != "$ifa" ]; then exit 13; fi
    if [ "$ifs" != __unset__ ] && [ "$(printf '%s' "$cur" | jq -r '.status')" != "$ifs" ]; then exit 13; fi
    save "$(jq --arg id "$id" --arg a "$assignee" --arg s "$status" --arg actor "$actor" '
      map(if .id == $id then
        (if $a != "__unset__" then .assignee = $a | .claimed_by = $actor else . end)
        | (if $s != "__unset__" then .status = $s else . end)
      else . end)' "$store")"
    ;;
  comments)
    [ "$1" = add ] || exit 1
    save "$(jq --arg id "$2" --arg c "$3" --arg actor "$actor" \
      'map(if .id == $id then .comments += [$c] | .comment_authors += [$actor] else . end)' "$store")"
    ;;
  close)
    [ -z "${FAKE_CLOSE_RC:-}" ] || exit "$FAKE_CLOSE_RC"
    id=$1; shift
    reason=''
    [ "${1:-}" = --reason ] && reason=$2
    holder=$(jq -r --arg id "$id" '.[] | select(.id == $id) | .assignee' "$store")
    if [ -n "$holder" ] && [ "$holder" != "$actor" ]; then
      echo "cannot close $id: assignee is \"$holder\", actor is \"$actor\"; reclaim or use --force to override" >&2
      exit 1
    fi
    save "$(jq --arg id "$id" --arg r "$reason" --arg actor "$actor" \
      'map(if .id == $id then .status = "closed" | .close_reason = $r | .closed_by = $actor else . end)' "$store")"
    ;;
  *) echo "fake task: unsupported command $cmd" >&2; exit 1 ;;
esac
SH
  chmod +x "$WH_FAKEBIN/task"

  # shellcheck disable=SC2153  # ROOT is exported by tests/lib.sh, which every suite sources first.
  cp "$ROOT"/bin/fm-workhorse-*.sh "$WH_BIN/"
  cat >"$WH_BIN/fm-send.sh" <<'SH'
#!/usr/bin/env bash
printf 'FM_HOME=%s|%s\n' "${FM_HOME-<unset>}" "$*" >>"$WH_SEND_LOG"
exit "${WH_SEND_RC:-0}"
SH
  chmod +x "$WH_BIN/fm-send.sh"
  unset BEADS_ACTOR BD_ACTOR FM_WORKHORSE_MATE FM_WORKHORSE_HOME
  export FAKE_TASK_LOG="$WH_LOG" WH_SEND_LOG
  export FM_WORKHORSE_BEADS_DIR="$WH_STORE"
  PATH="$WH_FAKEBIN:$PATH"
  export PATH
}

# wh_file <args...> - run the isolated fm-workhorse-file.sh from the decoy cwd.
# The filing home is WH_HOME unless WH_FILE_HOME names another; an empty
# WH_FILE_HOME files with no home at all.
wh_file() {
  (cd "$WH_DECOY" && FM_HOME="${WH_FILE_HOME-$WH_HOME}" "$WH_BIN/fm-workhorse-file.sh" "$@")
}

# wh_file_valid [overrides...] - the full valid request; a later flag overrides
# an earlier one, so a case breaks exactly one field by repeating it.
wh_file_valid() {
  wh_file_no_evidence \
    --evidence "pr:the merged pull request link" \
    --evidence "command:the test run output proving it passes" \
    "$@"
}

# wh_file_no_evidence [more flags...] - the valid request without any evidence,
# for a case that names its own evidence kinds.
wh_file_no_evidence() {
  wh_file \
    --title "Add flux capacitor option to the loader" \
    --intent "Make the flux capacitor configurable for each project." \
    --spec "Add a config key that the loader reads at startup." \
    --out-of-scope "Anything touching the billing code paths." \
    --dod "Tests cover the new key and its refusal path." \
    --mode local-only --yolo off --project demo-project --answer-to porter \
    "$@"
}

# wh_mate_home <name> [<marker-id>] [<config-id>] - make a fake home under the
# world and print its path. <marker-id> writes the seeded-secondmate identity
# marker (which must never name the workhorse mate); <config-id> writes
# config/workhorse-mate. Pass '' to skip either.
wh_mate_home() {
  local home
  home="$(dirname "$WH_HOME")/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  [ -z "${2:-}" ] || printf '%s\n' "$2" >"$home/.fm-secondmate-home"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >"$home/config/workhorse-mate"
  printf '%s\n' "$home"
}

# wh_ignoring_wrapper <command...> - run <command> with the fake `task` acting
# as a wrapper that ignores the caller's BEADS_DIR and always reaches
# WH_WRAPPER_STORE; those calls are logged to WH_WRAPPER_LOG, apart from WH_LOG.
wh_ignoring_wrapper() {
  FAKE_TASK_FIXED_STORE="$WH_WRAPPER_STORE" FAKE_TASK_LOG="$WH_WRAPPER_LOG" "$@"
}

# wh_expect_wrapper_refusal <label> <rc> <output> - the refusal a script must
# give under wh_ignoring_wrapper: exit 1 naming both stores, with no store call
# beyond the `where` that proved the mismatch and nothing in the store reached.
wh_expect_wrapper_refusal() {
  expect_code 1 "$2" "$1" "$3"
  assert_contains "$3" "does not honor the caller's BEADS_DIR" "$1 names the ignored pin"
  assert_contains "$3" "reaches $WH_WRAPPER_STORE, not the pinned task store $WH_STORE" "$1 names both stores"
  assert_equals "" "$(cut -d'|' -f3 "$WH_WRAPPER_LOG" | grep -v '^where --json$' || true)" "$1 made no store call beyond the proof"
  assert_equals "0" "$(wh_store_count "$WH_WRAPPER_STORE")" "$1 wrote nothing to the store the wrapper reaches"
}

# wh_store_count <beads-dir>
wh_store_count() {
  jq 'length' "$1/store.json"
}

# wh_seed <title> <labels-csv> [description] [addressee] - add a bead straight
# to the pinned store through the fake CLI and print its id.
wh_seed() {
  BEADS_DIR="$WH_STORE" task create "$1" --description "${3:-}" --labels "$2" --assignee "${4:-}" --silent
}
