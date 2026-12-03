#!/usr/bin/env bash
# tests/fm-inbox-launch.test.sh - the no-model inbox bead launcher and the ack gate.
#
# Covers bin/fm-inbox-launch.sh: a labelled ship and scout bead launch through
# the real fm-brief.sh and fm-project-mode.sh with the bead text verbatim as the
# intent and a `launched <task-id>` comment afterwards; every ambiguous or
# unsupported shape hands off (exit 3) without starting anything; a retry never
# launches twice; a failed spawn leaves the bead uncommented. And bin/fm-inbox.sh
# `drain --ack`: a bead note is refused while the bead has neither a linked task
# nor an agent comment, passes once it has one, and the override and the
# unreachable-store warning behave as documented. The backlog and spawn commands
# are recording fakes, because those need a live fleet; the store CLI is a fake
# that keeps beads as files so the comments really round-trip.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox-launch)
WORLD="$TMP_ROOT/world"
BIN="$WORLD/bin"
HOME_DIR="$WORLD/home"
BEADS="$WORLD/beads"
CALLS="$WORLD/calls.log"

build_world() {
  rm -rf "$WORLD"
  mkdir -p "$BIN" "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects/demo" "$BEADS"
  cp -R "$ROOT/bin/." "$BIN/"
  : >"$CALLS"
  cat >"$HOME_DIR/data/projects.md" <<'EOF'
- demo [local-only] - a demo project (added 2026-01-01)
- shiny [no-mistakes-prod-only] - conditional policy (added 2026-01-01)
- gated [direct-PR forge=forgejo] - forge bound (added 2026-01-01)
EOF
  mkdir -p "$HOME_DIR/projects/shiny" "$HOME_DIR/projects/gated"

  cat >"$BIN/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
printf 'tasks-axi %s\n' "$*" >>"$FAKE_CALLS"
SH
  cat >"$BIN/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
printf 'spawn %s\n' "$*" >>"$FAKE_CALLS"
[ -z "${FAKE_SPAWN_FAIL:-}" ] || { echo "spawn refused" >&2; exit 1; }
: >"$FM_HOME/state/$1.meta"
SH
  # The store CLI: beads live in $FAKE_BEADS/<id>.json, comments in <id>.comments (one JSON array).
  cat >"$WORLD/inbox" <<'SH'
#!/usr/bin/env bash
set -eu
dir=$FAKE_BEADS
cmd=$1 id=$2
shift 2
[ -f "$dir/$id.json" ] || exit 1
case "$cmd" in
  show) cat "$dir/$id.json" ;;
  comments) cat "$dir/$id.comments" ;;
  comment)
    jq --arg t "$1" '. + [{author: "agent", text: $t}]' "$dir/$id.comments" >"$dir/$id.tmp"
    mv "$dir/$id.tmp" "$dir/$id.comments"
    printf 'comment %s %s\n' "$id" "$1" >>"$FAKE_CALLS" ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$BIN/fm-tasks-axi.sh" "$BIN/fm-spawn.sh" "$WORLD/inbox"
}

# make_bead <id> <title> <description> <label>...
make_bead() {
  local id=$1 title=$2 desc=$3 labels
  shift 3
  labels=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map(select(. != ""))')
  jq -n --arg id "$id" --arg t "$title" --arg d "$desc" --argjson l "$labels" \
    '[{id: $id, title: $t, description: $d, status: "open", labels: $l, dependency_count: 0}]' >"$BEADS/$id.json"
  printf '[]\n' >"$BEADS/$id.comments"
}

launch() {
  FM_HOME="$HOME_DIR" FM_INBOX_BEAD_CLI="$WORLD/inbox" FAKE_BEADS="$BEADS" FAKE_CALLS="$CALLS" \
    "$BIN/fm-inbox-launch.sh" "$@"
}

bead_comment_count() { jq 'length' "$BEADS/$1.comments"; }

test_ship_bead_launches_with_verbatim_intent_and_a_comment() {
  build_world
  make_bead inbox-a1 "Fix the flux loader" $'Make the loader read flux.\nSecond line stays.' project:demo kind:ship
  local out rc=0
  out=$(launch inbox-a1 2>&1) || rc=$?
  expect_code 0 "$rc" "a labelled ship bead launches" "$out"
  assert_contains "$out" "launched inbox-a1 as inbox-a1" "the launch is reported"
  assert_contains "$(cat "$CALLS")" "tasks-axi add inbox-a1 Fix the flux loader --kind ship --repo demo" "the backlog item is added with the bead title"
  assert_contains "$(cat "$CALLS")" "spawn inbox-a1 $HOME_DIR/projects/demo --mode local-only --yolo off --branch-prefix fm/" "spawn gets the registry posture"
  local brief="$HOME_DIR/data/inbox-a1/brief.md"
  assert_contains "$(cat "$brief")" $'Fix the flux loader\n\nMake the loader read flux.\nSecond line stays.' "the bead text is the intent verbatim"
  assert_contains "$(cat "$brief")" "Delivery contract: mode=local-only" "the brief carries the registered mode"
  assert_not_contains "$(cat "$brief")" "{TASK}" "no task placeholder is left"
  assert_not_contains "$(cat "$brief")" "{FIRSTMATE_SPEC}" "no spec placeholder is left"
  assert_equals "1" "$(bead_comment_count inbox-a1)" "the bead gets exactly one comment"
  assert_contains "$(jq -r '.[0].text' "$BEADS/inbox-a1.comments")" "launched inbox-a1 (ship, project demo, mode local-only)" "the comment names the task"
  pass "a ship bead launches with posture from the registry, the bead text as intent, and a launched comment"
}

test_scout_bead_launches_as_a_scout() {
  build_world
  make_bead inbox-b2 "Audit the thing" "Report what is wrong." project:demo kind:scout
  local out rc=0
  out=$(launch inbox-b2 2>&1) || rc=$?
  expect_code 0 "$rc" "a labelled scout bead launches" "$out"
  assert_contains "$(cat "$CALLS")" "spawn inbox-b2 $HOME_DIR/projects/demo --scout" "a scout spawn carries no mode or yolo"
  assert_contains "$(cat "$CALLS")" "--kind scout" "the backlog kind is scout"
  assert_contains "$(cat "$HOME_DIR/data/inbox-b2/brief.md")" "Report what is wrong." "the scout brief carries the bead text"
  pass "a scout bead launches through the scout contract"
}

# expect_handoff <label> <fragment>: the bead must hand off and start nothing.
expect_handoff() {
  local label=$1 fragment=$2 id=$3 out rc=0
  out=$(launch "$id" 2>&1) || rc=$?
  expect_code 3 "$rc" "$label" "$out"
  assert_contains "$out" "HANDOFF $id:" "$label names the bead"
  assert_contains "$out" "$fragment" "$label states its reason"
  assert_equals "" "$(cat "$CALLS")" "$label starts nothing"
  assert_equals "0" "$(bead_comment_count "$id")" "$label comments nothing"
  assert_absent "$HOME_DIR/data/$id" "$label scaffolds nothing"
}

test_ambiguous_beads_hand_off_and_start_nothing() {
  build_world
  make_bead h1 "No labels" "Do something." ""
  expect_handoff "an unlabelled bead" "no project:<name> label" h1
  make_bead h2 "No kind" "Do something." project:demo
  expect_handoff "a bead without a kind" "no kind:ship|scout label" h2
  make_bead h3 "Two projects" "Do something." project:demo project:shiny kind:ship
  expect_handoff "a bead with two projects" "more than one project:" h3
  make_bead h4 "Odd kind" "Do something." project:demo kind:docs
  expect_handoff "an unknown kind" "kind:docs is not ship or scout" h4
  make_bead h5 "Unknown project" "Do something." project:nowhere kind:ship
  expect_handoff "an unregistered project" "not registered" h5
  make_bead h6 "Prod only" "Do something." project:shiny kind:ship
  expect_handoff "a prod-only project" "no-mistakes-prod-only" h6
  make_bead h7 "Forge bound" "Do something." project:gated kind:ship
  expect_handoff "a forge-bound project" "forge=forgejo" h7
  make_bead h8 "Empty" "" project:demo kind:ship
  jq '.[0].title = ""' "$BEADS/h8.json" >"$BEADS/h8.tmp" && mv "$BEADS/h8.tmp" "$BEADS/h8.json"
  expect_handoff "a bead with no text" "no title or description" h8
  printf '{"rules": []}\n' >"$HOME_DIR/config/crew-dispatch.json"
  make_bead h9 "Dispatch rules" "Do something." project:demo kind:ship
  expect_handoff "configured dispatch rules" "dispatch rules are configured" h9
  rm -f "$HOME_DIR/config/crew-dispatch.json"
  rmdir "$HOME_DIR/projects/demo"
  make_bead h10 "No clone" "Do something." project:demo kind:ship
  expect_handoff "a project with no clone" "no clone" h10
  pass "every ambiguous or unsupported bead hands off with its reason and starts nothing"
}

test_retry_never_launches_twice_and_closed_beads_are_skipped() {
  build_world
  make_bead inbox-c3 "Once only" "Launch me once." project:demo kind:ship
  launch inbox-c3 >/dev/null 2>&1 || fail "the first launch should succeed"
  local before out rc=0
  before=$(cat "$CALLS")
  out=$(launch inbox-c3 2>&1) || rc=$?
  expect_code 0 "$rc" "a retry is a success" "$out"
  assert_contains "$out" "already-launched inbox-c3" "the retry says so"
  assert_equals "$before" "$(cat "$CALLS")" "a retry adds, spawns, and comments nothing"
  make_bead inbox-c4 "Done already" "Nothing to do." project:demo kind:ship
  jq '.[0].status = "closed"' "$BEADS/inbox-c4.json" >"$BEADS/inbox-c4.tmp" && mv "$BEADS/inbox-c4.tmp" "$BEADS/inbox-c4.json"
  out=$(launch inbox-c4 2>&1) || fail "a closed bead is a success: $out"
  assert_contains "$out" "closed inbox-c4" "a closed bead is reported skipped"
  pass "a retry or a closed bead launches nothing"
}

test_failed_spawn_leaves_the_bead_uncommented() {
  build_world
  make_bead inbox-d4 "Spawn will fail" "Do it." project:demo kind:ship
  local out rc=0
  out=$(FAKE_SPAWN_FAIL=1 launch inbox-d4 2>&1) || rc=$?
  expect_code 1 "$rc" "a failed spawn is a failure" "$out"
  assert_contains "$out" "spawning the worker failed" "the failing step is named"
  assert_equals "0" "$(bead_comment_count inbox-d4)" "a failed launch leaves no launched comment"
  rc=0
  out=$(launch inbox-d4 2>&1) || rc=$?
  expect_code 3 "$rc" "a retry over leftovers hands off rather than doubling up" "$out"
  assert_contains "$out" "already exists" "the leftovers are named"
  pass "a failed spawn is loud, leaves the bead uncommented, and a retry hands off"
}

test_dry_run_changes_nothing() {
  build_world
  make_bead inbox-e5 "Preview only" "Do it." project:demo kind:ship
  local out
  out=$(launch --dry-run inbox-e5 2>&1) || fail "dry-run should succeed: $out"
  assert_contains "$out" "WOULD-LAUNCH inbox-e5 kind=ship project=demo mode=local-only yolo=off" "dry-run names the launch"
  assert_equals "" "$(cat "$CALLS")" "dry-run runs nothing"
  assert_absent "$HOME_DIR/data/inbox-e5" "dry-run scaffolds nothing"
  pass "dry-run only reports"
}

# ---- the ack gate

write_note() {  # <id> <request-id>
  mkdir -p "$HOME_DIR/state/inbox"
  printf 'id=%s\nat=2026-12-03T00:00:00Z\nsource=text\nannounce_marker=1\nrequest_id=%s\n--\nbody\n' "$1" "$2" >"$HOME_DIR/state/inbox/$1.note"
}

ack() {
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_INBOX_BEAD_CLI="${ACK_CLI:-$WORLD/inbox}" FAKE_BEADS="$BEADS" FAKE_CALLS="$CALLS" \
    "$BIN/fm-inbox.sh" drain --ack "$@"
}

test_ack_refuses_an_undispatched_bead_note() {
  build_world
  make_bead inbox-f6 "Unstarted" "Nobody did this." project:demo kind:ship
  write_note n1 parlay-inbox-inbox-f6
  local out rc=0
  out=$(ack n1 2>&1) || rc=$?
  expect_code 1 "$rc" "an undispatched bead note is refused" "$out"
  assert_contains "$out" "REFUSED n1: bead inbox-f6 has no linked task" "the refusal names the bead"
  assert_present "$HOME_DIR/state/inbox/n1.note" "the refused note stays pending"
  assert_absent "$HOME_DIR/state/inbox/handled/n1.note" "the refused note is not handled"
  pass "ack refuses a bead note whose bead has no task and no reply"
}

test_ack_passes_once_the_bead_is_dispatched_or_answered() {
  build_world
  make_bead inbox-g7 "Launched" "Do." project:demo kind:ship
  write_note n2 parlay-inbox-inbox-g7
  launch inbox-g7 >/dev/null 2>&1 || fail "launch should succeed"
  ack n2 >/dev/null 2>&1 || fail "ack should pass after the launch comment"
  assert_present "$HOME_DIR/state/inbox/handled/n2.note" "the note is handled after a launch"

  make_bead inbox-g8 "Linked" "Do." project:demo kind:ship task:something
  write_note n3 parlay-inbox-inbox-g8
  ack n3 >/dev/null 2>&1 || fail "a task label should satisfy the gate"
  make_bead inbox-g9 "Depends" "Do." project:demo kind:ship
  jq '.[0].dependency_count = 1' "$BEADS/inbox-g9.json" >"$BEADS/inbox-g9.tmp" && mv "$BEADS/inbox-g9.tmp" "$BEADS/inbox-g9.json"
  write_note n4 parlay-inbox-inbox-g9
  ack n4 >/dev/null 2>&1 || fail "a linked dependency should satisfy the gate"
  pass "ack passes once the bead carries a launch comment, a task label, or a link"
}

test_comment_notes_need_a_reply_beyond_the_captains_comment() {
  build_world
  make_bead inbox-h1 "Commented" "Do." project:demo kind:ship
  printf '[{"author":"captain","text":"also do X"}]\n' >"$BEADS/inbox-h1.comments"
  write_note n5 parlay-inbox-inbox-h1-c1
  local out rc=0
  out=$(ack n5 2>&1) || rc=$?
  expect_code 1 "$rc" "the captain's own comment is not a reply" "$out"
  printf '[{"author":"captain","text":"also do X"},{"author":"agent","text":"on it"}]\n' >"$BEADS/inbox-h1.comments"
  ack n5 >/dev/null 2>&1 || fail "a second comment is a reply"
  assert_present "$HOME_DIR/state/inbox/handled/n5.note" "the comment note is handled after a reply"
  pass "a comment note needs a comment past the captain's own"
}

test_ack_override_non_bead_notes_and_unreachable_store() {
  build_world
  make_bead inbox-i1 "Needs nothing" "Informational." project:demo kind:ship
  write_note n6 parlay-inbox-inbox-i1
  ack --allow-undispatched n6 >/dev/null 2>&1 || fail "the override should ack"
  assert_present "$HOME_DIR/state/inbox/handled/n6.note" "the override acks an undispatched note"

  write_note n7 "voice-abc"
  ack n7 >/dev/null 2>&1 || fail "a non-bead note is never gated"
  assert_present "$HOME_DIR/state/inbox/handled/n7.note" "a non-bead note is acked"

  write_note n8 parlay-inbox-inbox-gone
  local out rc=0
  out=$(ack n8 2>&1) || rc=$?
  expect_code 0 "$rc" "an unreadable bead warns but acks" "$out"
  assert_contains "$out" "WARNING n8" "the unverified ack is loud"
  assert_contains "$out" "NOT verified" "the warning says the dispatch was not verified"

  write_note n9 parlay-inbox-inbox-i1
  write_note n10 parlay-inbox-inbox-g7-extra
  rc=0
  out=$(ack n9 n10 2>&1) || rc=$?
  expect_code 1 "$rc" "one refused note makes the command fail" "$out"
  assert_present "$HOME_DIR/state/inbox/handled/n10.note" "the passing note in the same call is still acked"
  assert_present "$HOME_DIR/state/inbox/n9.note" "the refused note stays pending"
  pass "the override, non-bead notes, an unreachable store, and mixed batches behave as documented"
}

fm_test_run \
  test_ship_bead_launches_with_verbatim_intent_and_a_comment \
  test_scout_bead_launches_as_a_scout \
  test_ambiguous_beads_hand_off_and_start_nothing \
  test_retry_never_launches_twice_and_closed_beads_are_skipped \
  test_failed_spawn_leaves_the_bead_uncommented \
  test_dry_run_changes_nothing \
  test_ack_refuses_an_undispatched_bead_note \
  test_ack_passes_once_the_bead_is_dispatched_or_answered \
  test_comment_notes_need_a_reply_beyond_the_captains_comment \
  test_ack_override_non_bead_notes_and_unreachable_store
