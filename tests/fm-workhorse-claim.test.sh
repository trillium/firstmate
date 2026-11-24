#!/usr/bin/env bash
# tests/fm-workhorse-claim.test.sh - fm-workhorse-claim.sh list and claim.
#
# Covers: list of unclaimed workhorse beads (claimed, closed, and unlabelled
# beads excluded; legacy one-line beads flagged incomplete), the guarded claim
# and its lost-race exit, the brief seeded from the bead through the real
# fm-brief.sh, the claim released when the scaffold fails, oldest-first pick
# when no id is named, and every refusal, each of which must leave the bead
# unclaimed (a store that cannot be read exits 1, an absent bead 2). The
# claiming mate's id comes from --as, FM_WORKHORSE_MATE, the home's
# config/workhorse-mate, or the default, in that order, and the claim is
# written to the store as that mate. A bead addressed to one mate is listed
# and claimed only by that mate, an unaddressed one by any, and a released
# claim goes back to the addressee it had. The real scripts run against a fake
# `task` store pinned away from the cwd.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/workhorse-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/workhorse-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-workhorse-claim)
wh_world "$TMP_ROOT/w"
CLAIM="$ROOT/bin/fm-workhorse-claim.sh"

claim() {
  (cd "$WH_DECOY" && FM_HOME="$WH_HOME" "$CLAIM" "$@")
}

bead_field() {  # <bead-id> <jq-field>
  jq -r --arg id "$1" ".[] | select(.id == \$id) | $2" "$WH_STORE/store.json"
}

file_bead() {  # <title> [overrides...] - file a full-brief bead, print its id
  local title=$1
  shift
  wh_file_valid --title "$title" "$@" 2>/dev/null
}

test_list_with_no_beads() {
  local out
  out=$(claim list) || fail "list on an empty store should succeed"
  assert_equals "no unclaimed workhorse beads" "$out" "an empty queue says so"
  pass "list reports an empty queue plainly"
}

test_list_shows_only_unclaimed_workhorse_beads() {
  local full legacy claimed out
  full=$(file_bead "First full workhorse brief for listing")
  legacy=$(wh_seed "A legacy one-line workhorse bead" "workhorse")
  claimed=$(file_bead "Second brief that gets claimed away")
  BEADS_DIR="$WH_STORE" task update "$claimed" --if-assignee '' --assignee someone --status in_progress
  wh_seed "An unrelated ordinary bead here" "fleet:firstmate" >/dev/null
  out=$(claim list) || fail "list should succeed"
  assert_contains "$out" "unclaimed $full brief=ok First full workhorse brief for listing" "a full brief lists as ok"
  assert_contains "$out" "unclaimed $legacy brief=incomplete A legacy one-line workhorse bead" "a one-line bead lists as incomplete"
  assert_not_contains "$out" "$claimed" "a claimed bead is not listed"
  assert_not_contains "$out" "unrelated" "an unlabelled bead is not listed"
  assert_equals "2" "$(printf '%s\n' "$out" | grep -c .)" "exactly the two unclaimed workhorse beads"
  pass "list shows unclaimed workhorse beads, flags incomplete briefs, and skips claimed or unlabelled ones"
}

test_claim_refusals_leave_the_bead_unclaimed() {
  local legacy out rc plain
  legacy=$(jq -r '.[] | select(.title == "A legacy one-line workhorse bead") | .id' "$WH_STORE/store.json")
  plain=$(jq -r '.[] | select(.title == "An unrelated ordinary bead here") | .id' "$WH_STORE/store.json")

  rc=0; out=$(claim claim "$legacy" 2>&1) || rc=$?
  expect_code 2 "$rc" "claiming a one-line bead" "$out"
  assert_contains "$out" "not a complete brief" "the incomplete brief is named"
  assert_contains "$out" "bin/fm-workhorse-file.sh" "the fix is named"
  assert_equals "open" "$(bead_field "$legacy" .status)" "the incomplete bead stays open"
  assert_equals "" "$(bead_field "$legacy" .assignee)" "the incomplete bead stays unassigned"

  rc=0; out=$(claim claim "$plain" 2>&1) || rc=$?
  expect_code 2 "$rc" "claiming an unlabelled bead" "$out"
  assert_contains "$out" "does not carry the 'workhorse' label" "the label rule is named"

  rc=0; out=$(claim claim task-nope 2>&1) || rc=$?
  expect_code 2 "$rc" "claiming an absent bead" "$out"

  rc=0; out=$(claim claim --as "bad mate" 2>&1) || rc=$?
  expect_code 2 "$rc" "a bad --as" "$out"
  rc=0; out=$(claim claim --bogus 2>&1) || rc=$?
  expect_code 2 "$rc" "an unknown flag" "$out"
  rc=0; out=$(claim bogus 2>&1) || rc=$?
  expect_code 2 "$rc" "an unknown verb" "$out"
  rc=0; out=$(cd "$WH_DECOY" && env -u FM_HOME "$CLAIM" claim 2>&1) || rc=$?
  expect_code 2 "$rc" "no FM_HOME" "$out"
  assert_contains "$out" "set FM_HOME" "the missing home is named"
  rc=0; out=$(FM_WORKHORSE_BEADS_DIR="$TMP_ROOT/nowhere/.beads" claim list 2>&1) || rc=$?
  expect_code 1 "$rc" "an absent pinned store" "$out"
  assert_contains "$out" "refusing to fall back" "no fallback store"
  assert_absent "$WH_HOME/data/wh-$plain" "a refused claim scaffolds no brief"
  pass "claim refusals (incomplete, unlabelled, absent, bad flags, no home, no store) leave beads untouched"
}

test_claim_takes_the_oldest_and_seeds_the_brief() {
  local out first brief
  first=$(jq -r '.[] | select(.title == "First full workhorse brief for listing") | .id' "$WH_STORE/store.json")
  out=$(claim claim --as bench-mate 2>&1) || fail "claim should succeed: $out"
  assert_contains "$out" "claimed $first as bench-mate" "the oldest unclaimed full brief is taken"
  assert_equals "in_progress" "$(bead_field "$first" .status)" "status becomes in_progress"
  assert_equals "bench-mate" "$(bead_field "$first" .assignee)" "assignee is the claimer"
  assert_equals "bench-mate" "$(bead_field "$first" .claimed_by)" "the claim is written to the store as the claimer"
  assert_contains "$out" "task-id: wh-$first" "the task id is derived from the bead"
  assert_contains "$out" "project: demo-project" "the project is passed on"
  assert_contains "$out" "mode: local-only" "the delivery mode is passed on"
  assert_contains "$out" "yolo: off" "the yolo posture is passed on"
  assert_contains "$out" "answer-to: porter" "the filing mate is passed on"
  brief=$(printf '%s\n' "$out" | sed -n 's/^brief: //p')
  assert_equals "$WH_HOME/data/wh-$first/brief.md" "$brief" "the brief lands under the mate's data"
  assert_not_contains "$(cat "$brief")" "{TASK}" "the intent placeholder is filled"
  assert_not_contains "$(cat "$brief")" "{FIRSTMATE_SPEC}" "the spec placeholder is filled"
  assert_contains "$(cat "$brief")" "Make the flux capacitor configurable for each project." "the bead's intent is in the brief"
  assert_contains "$(cat "$brief")" "Add a config key that the loader reads at startup." "the bead's spec is in the brief"
  assert_contains "$(cat "$brief")" "Anything touching the billing code paths." "out of scope is in the brief"
  assert_contains "$(cat "$brief")" "Tests cover the new key and its refusal path." "the definition of done is in the brief"
  assert_contains "$(cat "$brief")" "- PR link: the merged pull request link" "the evidence the bead requires is in the brief"
  assert_contains "$(cat "$brief")" "bin/fm-workhorse-close.sh $first" "the brief names the closing command"
  assert_contains "$(cat "$brief")" "Delivery contract: mode=local-only" "the scaffold's delivery contract is intact"
  pass "claim takes the oldest unclaimed full brief, claims it, and seeds the worker brief from it"
}

test_claimed_bead_is_not_claimable_again() {
  local first out rc=0
  first=$(jq -r '.[] | select(.title == "First full workhorse brief for listing") | .id' "$WH_STORE/store.json")
  out=$(claim claim "$first" 2>&1) || rc=$?
  expect_code 2 "$rc" "re-claiming a claimed bead" "$out"
  assert_contains "$out" "not unclaimed" "the claimed state is named"
  assert_equals "bench-mate" "$(bead_field "$first" .assignee)" "the first claimer keeps it"
  pass "a claimed bead cannot be claimed again"
}

test_lost_race_exits_5_and_other_failures_exit_1() {
  local id out rc=0
  id=$(file_bead "A third brief for the race checks")
  out=$(FAKE_UPDATE_RC=13 claim claim "$id" 2>&1) || rc=$?
  expect_code 5 "$rc" "a lost race" "$out"
  assert_contains "$out" "claimed by someone else first" "the lost race is named"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead is unchanged"
  rc=0
  out=$(FAKE_UPDATE_RC=1 claim claim "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "a store failure on claim" "$out"
  assert_absent "$WH_HOME/data/wh-$id" "no brief is scaffolded when the claim fails"
  pass "a lost claim race exits 5 and a store failure exits 1, both leaving no brief"
}

test_scaffold_failure_releases_the_claim() {
  local id out rc=0
  id=$(file_bead "A fourth brief whose scaffold will fail")
  mkdir -p "$WH_HOME/data/wh-$id"
  : >"$WH_HOME/data/wh-$id/brief.md"
  out=$(claim claim "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "a scaffold failure" "$out"
  assert_contains "$out" "claim released" "the release is reported"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead is open again"
  assert_equals "" "$(bead_field "$id" .assignee)" "the bead is unassigned again"
  pass "a failed scaffold gives the bead back"
}

test_store_outage_is_a_store_failure_not_a_missing_bead() {
  local id out rc=0
  id=$(file_bead "A brief read while the store is down")
  out=$(FAKE_STORE_DOWN=1 claim claim "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "claiming while the store cannot be read" "$out"
  assert_contains "$out" "store failure" "the outage is named as a store failure"
  assert_contains "$out" "connection refused" "the store's own error is shown"
  assert_not_contains "$out" "was not found" "an outage is never reported as a missing bead"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead is unchanged"
  assert_absent "$WH_HOME/data/wh-$id" "no brief is scaffolded"
  rc=0; out=$(claim claim task-nope 2>&1) || rc=$?
  expect_code 2 "$rc" "an absent bead on a store that is up" "$out"
  assert_contains "$out" "was not found" "the absent bead is named"
  pass "a store outage exits 1 with the store's error, while an absent bead exits 2"
}

test_refuses_a_task_cli_that_does_not_reach_the_pinned_store() {
  local id out rc=0
  id=$(file_bead "A brief behind a wrapper that ignores the pin")
  out=$(wh_ignoring_wrapper claim list 2>&1) || rc=$?
  wh_expect_wrapper_refusal "list through a wrapper that ignores the pin" "$rc" "$out"
  rc=0; out=$(wh_ignoring_wrapper claim claim "$id" 2>&1) || rc=$?
  wh_expect_wrapper_refusal "claim through a wrapper that ignores the pin" "$rc" "$out"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead in the pinned store is unchanged"
  assert_absent "$WH_HOME/data/wh-$id" "no brief is scaffolded"
  pass "a task wrapper that ignores the pin is refused before anything is listed or claimed"
}

# claim_from <home> <args...> - claim with FM_HOME naming <home>.
claim_from() {
  local home=$1
  shift
  (cd "$WH_DECOY" && FM_HOME="$home" "$CLAIM" claim "$@")
}

test_mate_identity_resolves_in_order() {
  local id out marked configured
  marked=$(wh_mate_home marked-home some-secondmate)
  configured=$(wh_mate_home configured-home some-secondmate workhorse-configured)

  id=$(file_bead "A brief claimed by the default mate")
  out=$(claim claim "$id" 2>&1) || fail "the default mate should claim: $out"
  assert_contains "$out" "claimed $id as workhorse-mate" "with no source naming a mate the default is unchanged"
  assert_equals "workhorse-mate" "$(bead_field "$id" .claimed_by)" "the default mate is the store actor"

  id=$(file_bead "A brief claimed from a seeded home with no config")
  out=$(claim_from "$marked" "$id" 2>&1) || fail "a seeded home with no config should claim: $out"
  assert_contains "$out" "claimed $id as workhorse-mate" "a home's secondmate marker never renames the mate"

  id=$(file_bead "A brief claimed from a configured home")
  out=$(BEADS_ACTOR=someone-else BD_ACTOR=another-one claim_from "$configured" "$id" 2>&1) || fail "a configured home should claim: $out"
  assert_contains "$out" "claimed $id as workhorse-configured" "config/workhorse-mate names the mate"
  assert_equals "workhorse-configured" "$(bead_field "$id" .claimed_by)" "the mate, not the ambient actor, is the store actor"
  assert_contains "$out" "brief: $configured/data/wh-$id/brief.md" "the brief lands in that mate's home"

  id=$(file_bead "A brief claimed under an environment id")
  out=$(FM_WORKHORSE_MATE=workhorse-env claim_from "$configured" "$id" 2>&1) || fail "FM_WORKHORSE_MATE should claim: $out"
  assert_contains "$out" "claimed $id as workhorse-env" "FM_WORKHORSE_MATE wins over the home's config"

  id=$(file_bead "A brief claimed under an explicit id")
  out=$(FM_WORKHORSE_MATE=workhorse-env claim_from "$configured" "$id" --as workhorse-flag 2>&1) || fail "--as should claim: $out"
  assert_contains "$out" "claimed $id as workhorse-flag" "--as wins over everything"
  assert_equals "workhorse-flag" "$(bead_field "$id" .assignee)" "the assignee is the explicit id"
  pass "the claiming mate is --as, then FM_WORKHORSE_MATE, then home config, then the unchanged default"
}

# file_bead_to <mate-id> <title> - file a full-brief bead addressed to <mate-id>.
file_bead_to() {
  wh_file_valid --to "$1" --title "$2" 2>/dev/null
}

# shown_ids <claim list output> - the bead ids a list printed, one per line.
shown_ids() {
  printf '%s\n' "$1" | sed -n 's/^unclaimed \([^ ]*\) .*/\1/p'
}

test_list_shows_only_beads_this_mate_may_claim() {
  local east west shared out configured
  east=$(file_bead_to workhorse-east "A brief addressed to the east mate")
  west=$(file_bead_to workhorse-west "A brief addressed to the west mate")
  shared=$(file_bead "A brief addressed to nobody at all")
  configured=$(wh_mate_home west-home some-secondmate workhorse-west)

  out=$(claim list --as workhorse-east) || fail "list as the east mate should succeed"
  assert_contains "$out" "unclaimed $east brief=ok to=workhorse-east A brief addressed to the east mate" "a bead addressed to this mate is listed with its addressee"
  assert_contains "$out" "unclaimed $shared brief=ok A brief addressed to nobody at all" "an unaddressed line is unchanged"
  assert_not_contains "$out" "$west" "a bead addressed to another mate is not listed"

  out=$(cd "$WH_DECOY" && FM_HOME="$configured" "$CLAIM" list) || fail "list from a configured home should succeed"
  assert_contains "$(shown_ids "$out")" "$west" "the home's config names whose beads are listed"
  assert_not_contains "$(shown_ids "$out")" "$east" "and hides the other mate's"

  out=$(claim list) || fail "list as the default mate should succeed"
  assert_contains "$(shown_ids "$out")" "$shared" "the default mate still lists unaddressed beads"
  assert_not_contains "$(shown_ids "$out")" "$east" "the default mate does not list a bead addressed to east"
  assert_not_contains "$(shown_ids "$out")" "$west" "the default mate does not list a bead addressed to west"
  assert_not_contains "$out" "to=" "nothing listed for the default mate is addressed"

  local rc=0
  out=$(claim list --as "bad mate" 2>&1) || rc=$?
  expect_code 2 "$rc" "list with an invalid --as" "$out"
  rc=0; out=$(claim list extra 2>&1) || rc=$?
  expect_code 2 "$rc" "list with a stray argument" "$out"
  pass "list shows unaddressed beads and those addressed to this mate, and never another mate's"
}

test_claim_honors_the_addressee() {
  local east west out rc=0 guard
  east=$(jq -r '.[] | select(.title == "A brief addressed to the east mate") | .id' "$WH_STORE/store.json")
  west=$(jq -r '.[] | select(.title == "A brief addressed to the west mate") | .id' "$WH_STORE/store.json")

  out=$(claim claim "$east" 2>&1) || rc=$?
  expect_code 2 "$rc" "the default mate claiming a bead addressed to east" "$out"
  assert_contains "$out" "is addressed to 'workhorse-east', not to this mate 'workhorse-mate'" "both ids are named"
  rc=0; out=$(claim claim "$east" --as workhorse-west 2>&1) || rc=$?
  expect_code 2 "$rc" "the west mate claiming a bead addressed to east" "$out"
  assert_equals "open" "$(bead_field "$east" .status)" "a refused claim leaves the bead open"
  assert_equals "workhorse-east" "$(bead_field "$east" .assignee)" "and still addressed to east"
  assert_absent "$WH_HOME/data/wh-$east" "a refused claim scaffolds no brief"

  out=$(claim claim "$east" --as workhorse-east 2>&1) || fail "the addressee should claim its bead: $out"
  assert_contains "$out" "claimed $east as workhorse-east" "the addressee wins its bead"
  assert_equals "in_progress" "$(bead_field "$east" .status)" "the bead is claimed"
  assert_equals "workhorse-east" "$(bead_field "$east" .assignee)" "by its addressee"
  guard=$(grep "|update $east " "$WH_LOG" | tail -n1)
  assert_contains "$guard" "--if-assignee workhorse-east --if-status open" "the guard holds the bead to the addressee it was read with"

  out=$(claim claim --as workhorse-west 2>&1) || fail "the west mate should claim the oldest bead it may: $out"
  assert_not_contains "$out" "claimed $east " "the oldest pick never takes another mate's bead"
  assert_contains "$out" " as workhorse-west" "the west mate claimed as itself"
  pass "only the addressee claims an addressed bead, and the oldest pick skips other mates' beads"
}

test_scaffold_failure_gives_an_addressed_bead_back_addressed() {
  local id out rc=0
  id=$(file_bead_to workhorse-east "An addressed brief whose scaffold will fail")
  mkdir -p "$WH_HOME/data/wh-$id"
  : >"$WH_HOME/data/wh-$id/brief.md"
  out=$(claim claim "$id" --as workhorse-east 2>&1) || rc=$?
  expect_code 1 "$rc" "a scaffold failure on an addressed bead" "$out"
  assert_contains "$out" "claim released" "the release is reported"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead is open again"
  assert_equals "workhorse-east" "$(bead_field "$id" .assignee)" "and still addressed to the same mate"
  pass "a failed scaffold gives an addressed bead back to its addressee, not to everyone"
}

test_unusable_mate_ids_are_refused() {
  local id out rc=0 blank
  id=$(file_bead "A brief nobody may claim with a bad id")
  out=$(FM_WORKHORSE_MATE="bad mate" claim claim "$id" 2>&1) || rc=$?
  expect_code 2 "$rc" "an invalid FM_WORKHORSE_MATE" "$out"
  assert_contains "$out" "from FM_WORKHORSE_MATE is not a valid workhorse mate id" "the bad source is named"
  blank=$(wh_mate_home blank-config-home some-secondmate)
  : >"$blank/config/workhorse-mate"
  rc=0; out=$(claim_from "$blank" "$id" 2>&1) || rc=$?
  expect_code 2 "$rc" "a config file with no id" "$out"
  assert_contains "$out" "names no workhorse mate id" "an empty config is refused rather than skipped"
  rc=0; out=$(claim claim "$id" --as 2>&1) || rc=$?
  expect_code 2 "$rc" "--as with no value" "$out"
  assert_equals "open" "$(bead_field "$id" .status)" "the bead stays open"
  assert_equals "" "$(bead_field "$id" .assignee)" "the bead stays unassigned"
  pass "an invalid or empty mate id is refused and claims nothing"
}

test_every_call_was_pinned_to_the_task_store() {
  assert_not_contains "$(cut -d'|' -f1,2 "$WH_LOG" | sort -u)" "$WH_DECOY" "no call used the caller's cwd or its .beads"
  assert_equals "$WH_STORE" "$(cut -d'|' -f2 "$WH_LOG" | sort -u)" "every call carried the pinned BEADS_DIR"
  assert_contains "$(cut -d'|' -f1 "$WH_LOG" | sort -u)" "$(dirname "$WH_STORE")" "script calls ran from the store's parent"
  assert_equals "0" "$(wh_store_count "$WH_DECOY/.beads")" "the decoy store stayed empty"
  pass "every store call ran from the pinned store's parent with its BEADS_DIR"
}

fm_test_run \
  test_list_with_no_beads \
  test_list_shows_only_unclaimed_workhorse_beads \
  test_claim_refusals_leave_the_bead_unclaimed \
  test_claim_takes_the_oldest_and_seeds_the_brief \
  test_claimed_bead_is_not_claimable_again \
  test_lost_race_exits_5_and_other_failures_exit_1 \
  test_scaffold_failure_releases_the_claim \
  test_store_outage_is_a_store_failure_not_a_missing_bead \
  test_refuses_a_task_cli_that_does_not_reach_the_pinned_store \
  test_mate_identity_resolves_in_order \
  test_list_shows_only_beads_this_mate_may_claim \
  test_claim_honors_the_addressee \
  test_scaffold_failure_gives_an_addressed_bead_back_addressed \
  test_unusable_mate_ids_are_refused \
  test_every_call_was_pinned_to_the_task_store
