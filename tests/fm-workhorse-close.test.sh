#!/usr/bin/env bash
# tests/fm-workhorse-close.test.sh - fm-workhorse-close.sh evidence-gated close.
#
# Covers: closing only when every evidence kind the bead names is supplied and
# well formed (PR link, report path, command output), the comment and close
# reason recorded on success, and every refusal - missing, malformed, or
# unrelated evidence, an unclaimed or already closed bead, an unlabelled or
# evidence-less bead, a bad id, an absent store - each of which must write
# nothing to the bead. A comment that lands before a failed close is reported,
# and a store that cannot be read is a store failure rather than a missing bead.
# The close acts as the mate that claimed the bead with no actor exported by
# hand: the default mate, and a mate whose id comes from --as,
# FM_WORKHORSE_MATE, or the home's config/workhorse-mate; a bead another mate
# claimed is refused before anything is written.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/workhorse-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/workhorse-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-workhorse-close)
wh_world "$TMP_ROOT/w"
CLOSE="$WH_BIN/fm-workhorse-close.sh"
PR_URL="https://github.com/example/demo-project/pull/42"

close() {
  (cd "$WH_DECOY" && "$CLOSE" "$@")
}

bead_field() {  # <bead-id> <jq-field>
  jq -r --arg id "$1" ".[] | select(.id == \$id) | $2" "$WH_STORE/store.json"
}

claim_directly() {  # <bead-id> [<mate-id>] - default: the default mate
  BEADS_DIR="$WH_STORE" task update "$1" --if-assignee '' --assignee "${2:-workhorse-mate}" --status in_progress
}

report_bead() {  # <title> - file a bead that closes on a report path, print its id
  wh_file_no_evidence --title "$1" --evidence "report:the written findings report" 2>/dev/null
}

# expect_untouched <label> <bead-id>: nothing written, bead still claimed.
expect_untouched() {
  assert_equals "in_progress" "$(bead_field "$2" .status)" "$1 must not close the bead"
  assert_equals "0" "$(bead_field "$2" '.comments | length')" "$1 must not comment"
}

# A bead naming a PR link and command output, one naming only a report path.
PR_CMD_BEAD=$(wh_file_valid --title "Bead that wants a PR and command output" 2>/dev/null)
REPORT_BEAD=$(wh_file_no_evidence --title "Bead that wants only a report path" \
  --evidence "report:the written findings report" 2>/dev/null)
claim_directly "$PR_CMD_BEAD"
claim_directly "$REPORT_BEAD"

test_refuses_when_named_evidence_is_missing() {
  local out rc=0
  out=$(close "$PR_CMD_BEAD" 2>&1) || rc=$?
  expect_code 2 "$rc" "no evidence at all" "$out"
  assert_contains "$out" "--pr <url>" "the missing PR link is named"
  assert_contains "$out" "--command-output" "the missing command output is named"
  expect_untouched "no evidence" "$PR_CMD_BEAD"

  rc=0; out=$(close "$PR_CMD_BEAD" --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 2 "$rc" "only one of two named kinds" "$out"
  assert_contains "$out" "--command-output" "the still-missing kind is named"
  assert_not_contains "$out" "--pr <url>" "the supplied kind is not re-requested"
  expect_untouched "half the evidence" "$PR_CMD_BEAD"

  printf 'a real report\n' >"$TMP_ROOT/report.md"
  rc=0; out=$(close "$PR_CMD_BEAD" --report "$TMP_ROOT/report.md" 2>&1) || rc=$?
  expect_code 2 "$rc" "an unrelated kind standing in for the named ones" "$out"
  expect_untouched "an unrelated evidence kind" "$PR_CMD_BEAD"
  pass "close refuses until every evidence kind the bead names is supplied"
}

test_refuses_malformed_evidence() {
  local out rc
  : >"$TMP_ROOT/empty.md"
  rc=0; out=$(close "$PR_CMD_BEAD" --pr "http://example.com/pull/1" --command-output "all tests passed ok" 2>&1) || rc=$?
  expect_code 2 "$rc" "a non-https PR link" "$out"
  assert_contains "$out" "full https:// URL" "the URL rule is named"
  rc=0; out=$(close "$PR_CMD_BEAD" --pr "PR 42" --command-output "all tests passed ok" 2>&1) || rc=$?
  expect_code 2 "$rc" "a bare PR number" "$out"
  rc=0; out=$(close "$PR_CMD_BEAD" --pr "$PR_URL" --command-output "ok" 2>&1) || rc=$?
  expect_code 2 "$rc" "a token command output" "$out"
  assert_contains "$out" "no real output" "the empty output is named"
  rc=0; out=$(close "$PR_CMD_BEAD" --pr "$PR_URL" --command-output "@$TMP_ROOT/no-such-file" 2>&1) || rc=$?
  expect_code 2 "$rc" "a missing output file" "$out"
  rc=0; out=$(close "$REPORT_BEAD" --report "$TMP_ROOT/no-such-report.md" 2>&1) || rc=$?
  expect_code 2 "$rc" "a missing report" "$out"
  assert_contains "$out" "not an existing, non-empty file" "the report rule is named"
  rc=0; out=$(close "$REPORT_BEAD" --report "$TMP_ROOT/empty.md" 2>&1) || rc=$?
  expect_code 2 "$rc" "an empty report" "$out"
  expect_untouched "malformed evidence" "$PR_CMD_BEAD"
  expect_untouched "a bad report" "$REPORT_BEAD"
  pass "close refuses malformed PR links, token or missing output, and missing or empty reports"
}

test_refuses_unclaimed_unlabelled_evidenceless_and_bad_ids() {
  local open_bead plain legacy out rc
  open_bead=$(wh_file_valid --title "Bead that nobody has claimed yet" 2>/dev/null)
  plain=$(wh_seed "An ordinary bead without the label" "fleet:firstmate" "body")
  legacy=$(wh_seed "A legacy one-line workhorse bead" "workhorse")
  claim_directly "$legacy"

  rc=0; out=$(close "$open_bead" --pr "$PR_URL" --command-output "all tests passed ok" 2>&1) || rc=$?
  expect_code 2 "$rc" "closing an unclaimed bead" "$out"
  assert_contains "$out" "only a claimed (in_progress)" "the claim rule is named"
  assert_equals "open" "$(bead_field "$open_bead" .status)" "the unclaimed bead stays open"

  rc=0; out=$(close "$plain" --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 2 "$rc" "closing an unlabelled bead" "$out"
  assert_contains "$out" "does not carry the 'workhorse' label" "the label rule is named"

  rc=0; out=$(close "$legacy" --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 2 "$rc" "closing a bead that names no evidence" "$out"
  assert_contains "$out" "names no evidence kind" "the missing evidence section is named"
  assert_equals "in_progress" "$(bead_field "$legacy" .status)" "the evidence-less bead stays open"

  rc=0; out=$(close "../escape" --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 2 "$rc" "a path-like bead id" "$out"
  rc=0; out=$(close 2>&1) || rc=$?
  expect_code 2 "$rc" "no bead id" "$out"
  rc=0; out=$(close "$PR_CMD_BEAD" --bogus x 2>&1) || rc=$?
  expect_code 2 "$rc" "an unknown flag" "$out"
  rc=0; out=$(close "$PR_CMD_BEAD" --pr 2>&1) || rc=$?
  expect_code 2 "$rc" "a flag with no value" "$out"
  rc=0; out=$(close task-nope --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 2 "$rc" "an absent bead" "$out"
  rc=0; out=$(FM_WORKHORSE_BEADS_DIR="$TMP_ROOT/nowhere/.beads" close "$PR_CMD_BEAD" --pr "$PR_URL" 2>&1) || rc=$?
  expect_code 1 "$rc" "an absent pinned store" "$out"
  assert_contains "$out" "refusing to fall back" "no fallback store"
  expect_untouched "these refusals" "$PR_CMD_BEAD"
  pass "close refuses unclaimed, unlabelled, evidence-less, absent, and badly addressed beads"
}

test_closes_with_the_named_evidence_and_records_it() {
  local out reason comment
  printf 'cmd: ./run-tests\n42 passed, 0 failed\n' >"$TMP_ROOT/output.txt"
  out=$(close "$PR_CMD_BEAD" --pr "$PR_URL" --command-output "@$TMP_ROOT/output.txt" --note "landed cleanly" 2>&1) \
    || fail "closing with the named evidence should succeed: $out"
  assert_contains "$out" "closed $PR_CMD_BEAD with evidence" "success is stated"
  assert_contains "$out" "answer-to: porter" "the filing mate to answer is printed"
  assert_equals "closed" "$(bead_field "$PR_CMD_BEAD" .status)" "the bead is closed"
  comment=$(bead_field "$PR_CMD_BEAD" '.comments[0]')
  assert_contains "$comment" "- PR link: $PR_URL" "the PR link is commented"
  assert_contains "$comment" "42 passed, 0 failed" "the command output is commented"
  assert_contains "$comment" "- Note: landed cleanly" "the note is commented"
  reason=$(bead_field "$PR_CMD_BEAD" .close_reason)
  assert_contains "$reason" "Evidence supplied:" "the close reason says evidence was supplied"
  assert_contains "$reason" "PR $PR_URL" "the close reason names the PR"
  assert_equals "workhorse-mate" "$(bead_field "$PR_CMD_BEAD" .closed_by)" "the close is written as the default mate"
  assert_equals "workhorse-mate" "$(bead_field "$PR_CMD_BEAD" '.comment_authors[0]')" "the evidence comment is written as the default mate"
  pass "close with the named evidence comments it, closes with a reason, and names the answer-to mate"
}

test_ambient_actor_never_decides_who_closes() {
  local bead out
  printf 'findings\n' >"$TMP_ROOT/findings.md"
  bead=$(report_bead "Bead closed under a foreign ambient actor")
  claim_directly "$bead"
  out=$(BEADS_ACTOR=someone-else BD_ACTOR=another-one close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) \
    || fail "an ambient store actor must not stop the claiming mate's close: $out"
  assert_equals "closed" "$(bead_field "$bead" .status)" "the bead is closed"
  assert_equals "workhorse-mate" "$(bead_field "$bead" .closed_by)" "the close is written as the mate, not the ambient actor"
  pass "close acts as the mate even when BEADS_ACTOR and BD_ACTOR name someone else"
}

test_non_default_mate_closes_from_each_identity_source() {
  local bead out home
  printf 'findings\n' >"$TMP_ROOT/findings.md"

  bead=$(report_bead "Bead for a mate named by the environment")
  claim_directly "$bead" workhorse-east
  out=$(FM_WORKHORSE_MATE=workhorse-east close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) \
    || fail "FM_WORKHORSE_MATE alone should let that mate close: $out"
  assert_equals "workhorse-east" "$(bead_field "$bead" .closed_by)" "FM_WORKHORSE_MATE names the closing mate"

  bead=$(report_bead "Bead for a mate named by the flag")
  claim_directly "$bead" workhorse-flag
  out=$(FM_WORKHORSE_MATE=workhorse-east close "$bead" --report "$TMP_ROOT/findings.md" --as workhorse-flag 2>&1) \
    || fail "--as should name the closing mate: $out"
  assert_equals "workhorse-flag" "$(bead_field "$bead" .closed_by)" "--as wins over FM_WORKHORSE_MATE"

  home=$(wh_mate_home configured-home some-secondmate workhorse-configured)
  bead=$(report_bead "Bead for a mate named by its home config")
  claim_directly "$bead" workhorse-configured
  out=$(FM_HOME="$home" close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) \
    || fail "config/workhorse-mate should name the closing mate: $out"
  assert_equals "workhorse-configured" "$(bead_field "$bead" .closed_by)" "the home's config names the closing mate"

  home=$(wh_mate_home marked-home some-secondmate)
  bead=$(report_bead "Bead closed from a seeded home with no config")
  claim_directly "$bead"
  out=$(FM_HOME="$home" close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) \
    || fail "a seeded home with no config should still close as the default mate: $out"
  assert_equals "workhorse-mate" "$(bead_field "$bead" .closed_by)" "a home's secondmate marker never renames the mate"
  pass "a mate whose id is not the default closes via --as, FM_WORKHORSE_MATE, or home config, and the default is unchanged otherwise"
}

test_claim_then_close_as_a_second_workhorse_with_nothing_exported() {
  local home bead out
  printf 'findings\n' >"$TMP_ROOT/findings.md"
  home=$(wh_mate_home second-workhorse some-secondmate workhorse-m2)
  bead=$(report_bead "Bead a second workhorse claims and closes")
  out=$(cd "$WH_DECOY" && FM_HOME="$home" "$ROOT/bin/fm-workhorse-claim.sh" claim "$bead" 2>&1) \
    || fail "the second workhorse should claim from its own home: $out"
  assert_contains "$out" "claimed $bead as workhorse-m2" "the claim uses the id the home's config names"
  out=$(FM_HOME="$home" close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) \
    || fail "the second workhorse should close what it claimed: $out"
  assert_equals "closed" "$(bead_field "$bead" .status)" "the bead is closed"
  assert_equals "workhorse-m2" "$(bead_field "$bead" .closed_by)" "the close is written as the second workhorse"
  pass "a second workhorse claims and closes from its configured home with no identity or actor exported"
}

test_refuses_a_bead_another_mate_claimed() {
  local bead out rc=0 home
  printf 'findings\n' >"$TMP_ROOT/findings.md"
  bead=$(report_bead "Bead claimed by a different workhorse")
  claim_directly "$bead" workhorse-other
  out=$(close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) || rc=$?
  expect_code 2 "$rc" "closing another mate's bead as the default mate" "$out"
  assert_contains "$out" "claimed by 'workhorse-other', not by this mate 'workhorse-mate'" "both ids are named"
  assert_contains "$out" "--as, FM_WORKHORSE_MATE, or config/workhorse-mate" "the ways to name the claiming mate are given"
  expect_untouched "another mate's bead" "$bead"

  rc=0; out=$(close "$bead" --report "$TMP_ROOT/findings.md" --as "bad mate" 2>&1) || rc=$?
  expect_code 2 "$rc" "an invalid --as" "$out"
  assert_contains "$out" "is not a valid workhorse mate id" "the bad id is named"
  home=$(wh_mate_home blank-config-home)
  printf '\n' >"$home/config/workhorse-mate"
  rc=0; out=$(FM_HOME="$home" close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) || rc=$?
  expect_code 2 "$rc" "a config file with no id" "$out"
  assert_contains "$out" "names no workhorse mate id" "the empty config is named rather than skipped"
  expect_untouched "an unresolvable mate id" "$bead"
  pass "close refuses a bead another mate claimed, and an invalid or empty mate id, writing nothing"
}

test_report_evidence_and_extra_kinds() {
  local out
  printf 'findings\n' >"$TMP_ROOT/findings.md"
  out=$(close "$REPORT_BEAD" --report "$TMP_ROOT/findings.md" 2>&1) || fail "a report-evidence bead should close on a report: $out"
  assert_equals "closed" "$(bead_field "$REPORT_BEAD" .status)" "the report bead is closed"
  assert_contains "$(bead_field "$REPORT_BEAD" '.comments[0]')" "- Report path: $TMP_ROOT/findings.md" "the report path is commented"
  pass "a bead naming a report closes on that report"
}

test_closed_bead_cannot_be_closed_again() {
  local out rc=0
  out=$(close "$PR_CMD_BEAD" --pr "$PR_URL" --command-output "all tests passed ok" 2>&1) || rc=$?
  expect_code 2 "$rc" "closing a closed bead" "$out"
  assert_contains "$out" "is closed" "the closed state is named"
  assert_equals "1" "$(bead_field "$PR_CMD_BEAD" '.comments | length')" "no second comment was added"
  pass "an already closed bead is refused"
}

test_store_failures_are_reported() {
  local bead out rc=0
  bead=$(wh_file_no_evidence --title "Bead for the failed close check" --evidence "report:the findings report path" 2>/dev/null)
  claim_directly "$bead"
  out=$(FAKE_CLOSE_RC=1 close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) || rc=$?
  expect_code 1 "$rc" "a close that fails after the comment" "$out"
  assert_contains "$out" "evidence is recorded" "the recorded evidence is reported"
  assert_contains "$out" "re-run this command" "the retry is named"
  assert_equals "in_progress" "$(bead_field "$bead" .status)" "the bead is not closed"
  pass "a failed close after the evidence comment is reported with the retry"
}

test_store_outage_is_a_store_failure_not_a_missing_bead() {
  local bead out rc=0
  bead=$(report_bead "Bead read while the store is down")
  claim_directly "$bead"
  out=$(FAKE_STORE_DOWN=1 close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) || rc=$?
  expect_code 1 "$rc" "closing while the store cannot be read" "$out"
  assert_contains "$out" "store failure" "the outage is named as a store failure"
  assert_contains "$out" "connection refused" "the store's own error is shown"
  assert_not_contains "$out" "was not found" "an outage is never reported as a missing bead"
  expect_untouched "an unreadable store" "$bead"
  pass "a store outage exits 1 with the store's error, while an absent bead exits 2"
}

test_refuses_a_task_cli_that_does_not_reach_the_pinned_store() {
  local bead out rc=0
  bead=$(report_bead "Bead behind a wrapper that ignores the pin")
  claim_directly "$bead"
  out=$(wh_ignoring_wrapper close "$bead" --report "$TMP_ROOT/findings.md" 2>&1) || rc=$?
  wh_expect_wrapper_refusal "a wrapper that ignores the pin" "$rc" "$out"
  expect_untouched "a wrapper that ignores the pin" "$bead"
  pass "a task wrapper that ignores the pin is refused before anything is written or closed"
}

test_store_is_pinned() {
  assert_not_contains "$(cut -d'|' -f1,2 "$WH_LOG" | sort -u)" "$WH_DECOY" "no call used the caller's cwd or its .beads"
  assert_equals "0" "$(wh_store_count "$WH_DECOY/.beads")" "the decoy store stayed empty"
  pass "close reaches only the pinned task store"
}

fm_test_run \
  test_refuses_when_named_evidence_is_missing \
  test_refuses_malformed_evidence \
  test_refuses_unclaimed_unlabelled_evidenceless_and_bad_ids \
  test_closes_with_the_named_evidence_and_records_it \
  test_ambient_actor_never_decides_who_closes \
  test_non_default_mate_closes_from_each_identity_source \
  test_claim_then_close_as_a_second_workhorse_with_nothing_exported \
  test_refuses_a_bead_another_mate_claimed \
  test_report_evidence_and_extra_kinds \
  test_closed_bead_cannot_be_closed_again \
  test_store_failures_are_reported \
  test_store_outage_is_a_store_failure_not_a_missing_bead \
  test_refuses_a_task_cli_that_does_not_reach_the_pinned_store \
  test_store_is_pinned
