#!/usr/bin/env bash
# tests/fm-workhorse-seed.test.sh - fm-home-seed.sh records the workhorse mate id.
#
# Covers: seeding a home whose charter serves the workhorse queue under a
# non-default id writes config/workhorse-mate in the seeded home and in the
# seeding home, so the seeding home files to and the seeded mate claims as that
# id with nothing written or exported by hand; a default-id workhorse and a
# charter without the queue section write nothing; a seeding home that already
# names another mate is left alone and told so; a re-seed converges a seeded
# home's drifted file; and a seed that fails afterwards restores both files.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/workhorse-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/workhorse-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-workhorse-seed)
wh_world "$TMP_ROOT/w"

# seeding_home <name> - make an empty seeding (parent) home and print its path.
seeding_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/projects" "$home/data" "$home/state"
  printf '%s\n' "$home"
}

# scaffold_charter <home> <id> [--workhorse] - scaffold a filled project-less charter.
scaffold_charter() {
  FM_HOME="$1" FM_SECONDMATE_CHARTER='build the work filed to the shared queue' \
    FM_SECONDMATE_SCOPE='work filed to the shared queue' \
    "$ROOT/bin/fm-brief.sh" "$2" --secondmate --no-projects ${3:+"$3"} >/dev/null
}

# seed <home> <id> <subhome> - seed <subhome> from <home>; stderr goes to $TMP_ROOT/seed.err.
seed() {
  FM_HOME="$1" "$ROOT/bin/fm-home-seed.sh" "$2" "$3" --no-projects 2>"$TMP_ROOT/seed.err"
}

mate_file() {  # <home> - print the home's recorded workhorse mate, or "<none>"
  if [ -e "$1/config/workhorse-mate" ]; then cat "$1/config/workhorse-mate"; else echo "<none>"; fi
}

test_non_default_workhorse_id_is_recorded_in_both_homes() {
  local home sub id out
  home=$(seeding_home main-a)
  sub="$TMP_ROOT/sub-a"
  scaffold_charter "$home" workhorse-m2 --workhorse
  seed "$home" workhorse-m2 "$sub" >/dev/null || fail "seeding a workhorse home should succeed: $(cat "$TMP_ROOT/seed.err")"
  assert_equals "workhorse-m2" "$(mate_file "$sub")" "the seeded home names itself as the workhorse mate"
  assert_equals "workhorse-m2" "$(mate_file "$home")" "the seeding home names the mate it files to"
  assert_contains "$(cat "$TMP_ROOT/seed.err")" "workhorse mate id workhorse-m2 recorded in $home/config/workhorse-mate" "the seeding home's write is reported"

  : >"$WH_SEND_LOG"
  id=$(WH_FILE_HOME="$home" wh_file_valid --title "A bead filed right after seeding the mate" 2>"$TMP_ROOT/file.err") \
    || fail "the seeding home should file: $(cat "$TMP_ROOT/file.err")"
  assert_equals "open|workhorse-m2" "$(jq -r --arg id "$id" '.[] | select(.id == $id) | "\(.status)|\(.assignee)"' "$WH_STORE/store.json")" \
    "the seeding home addresses its bead to the seeded mate"
  assert_contains "$(cat "$WH_SEND_LOG")" "FM_HOME=$home|workhorse-m2 workhorse bead $id filed: " "and rings it"
  out=$(cd "$WH_DECOY" && FM_HOME="$sub" "$ROOT/bin/fm-workhorse-claim.sh" claim "$id" 2>&1) \
    || fail "the seeded mate should claim it with nothing exported: $out"
  assert_contains "$out" "claimed $id as workhorse-m2" "the seeded home claims as the recorded id"
  pass "seeding a non-default workhorse records its id in both homes, so filing and claiming need nothing written by hand"
}

test_reseed_converges_a_drifted_file_in_the_seeded_home() {
  local home="$TMP_ROOT/main-a" sub="$TMP_ROOT/sub-a"
  printf 'stale-id\n' >"$sub/config/workhorse-mate"
  seed "$home" workhorse-m2 "$sub" >/dev/null || fail "re-seeding should succeed: $(cat "$TMP_ROOT/seed.err")"
  assert_equals "workhorse-m2" "$(mate_file "$sub")" "the seeded home's file names the mate again"
  assert_equals "workhorse-m2" "$(mate_file "$home")" "the seeding home's file is unchanged"
  assert_not_contains "$(cat "$TMP_ROOT/seed.err")" "$home/config/workhorse-mate" "an already correct seeding-home file is not rewritten or noted"
  pass "a re-seed corrects a seeded home whose recorded mate id drifted"
}

test_default_id_and_plain_charters_write_nothing() {
  local home sub
  home=$(seeding_home main-b)
  sub="$TMP_ROOT/sub-b"
  scaffold_charter "$home" workhorse-mate --workhorse
  seed "$home" workhorse-mate "$sub" >/dev/null || fail "seeding the default workhorse should succeed: $(cat "$TMP_ROOT/seed.err")"
  assert_equals "<none>" "$(mate_file "$sub")" "a default-id workhorse home records no id"
  assert_equals "<none>" "$(mate_file "$home")" "its seeding home records none either, so its beads stay unaddressed"

  sub="$TMP_ROOT/sub-plain"
  scaffold_charter "$home" helper-m2
  seed "$home" helper-m2 "$sub" >/dev/null || fail "seeding a plain secondmate should succeed: $(cat "$TMP_ROOT/seed.err")"
  assert_equals "<none>" "$(mate_file "$sub")" "a charter without the queue section records no id in the seeded home"
  assert_equals "<none>" "$(mate_file "$home")" "or in the seeding home"
  pass "a default-id workhorse and a charter that does not serve the queue write no workhorse-mate file"
}

test_a_seeding_home_that_names_another_mate_is_left_alone() {
  local home sub err
  home=$(seeding_home main-c)
  sub="$TMP_ROOT/sub-c"
  mkdir -p "$home/config"
  printf 'workhorse-old\n' >"$home/config/workhorse-mate"
  scaffold_charter "$home" workhorse-new --workhorse
  seed "$home" workhorse-new "$sub" >/dev/null || fail "seeding a second workhorse should succeed: $(cat "$TMP_ROOT/seed.err")"
  err=$(cat "$TMP_ROOT/seed.err")
  assert_equals "workhorse-old" "$(mate_file "$home")" "the seeding home keeps the mate it already names"
  assert_equals "workhorse-new" "$(mate_file "$sub")" "the new home still names itself"
  assert_contains "$err" "already names 'workhorse-old'" "the kept mate is reported"
  assert_contains "$err" "--to workhorse-new" "and how to file to the new one"
  pass "a seeding home that already names a workhorse mate keeps it and is told how to reach the new one"
}

test_a_failed_seed_restores_both_files() {
  local home sub rc=0
  home=$(seeding_home main-d)
  sub="$TMP_ROOT/sub-d"
  scaffold_charter "$home" workhorse-d --workhorse
  # The registry write is the step after the mate id is recorded; a data
  # directory that cannot take the new registry fails the seed there.
  chmod 555 "$home/data"
  seed "$home" workhorse-d "$sub" >/dev/null || rc=$?
  chmod 755 "$home/data"
  [ "$rc" -ne 0 ] || fail "a seed whose registry cannot be written should fail"
  assert_contains "$(cat "$TMP_ROOT/seed.err")" "recorded in $home/config/workhorse-mate" "the failure came after the id was recorded"
  assert_equals "<none>" "$(mate_file "$home")" "the seeding home's file is removed again"
  assert_absent "$sub" "the new home is removed with its file"

  # An existing seeded home keeps the file it had before the failed re-seed.
  home="$TMP_ROOT/main-a"
  sub="$TMP_ROOT/sub-a"
  printf 'stale-id\n' >"$sub/config/workhorse-mate"
  rc=0
  chmod 555 "$home/data"
  seed "$home" workhorse-m2 "$sub" >/dev/null || rc=$?
  chmod 755 "$home/data"
  [ "$rc" -ne 0 ] || fail "a re-seed whose registry cannot be written should fail"
  assert_contains "$(cat "$TMP_ROOT/seed.err")" "recorded in $sub/config/workhorse-mate" "the failure came after the existing home's file was rewritten"
  assert_equals "stale-id" "$(mate_file "$sub")" "the existing home's file is put back as it was"
  assert_equals "workhorse-m2" "$(mate_file "$home")" "a seeding-home file this run did not write is untouched"
  pass "a seed that fails after recording the mate id restores both homes' files"
}

fm_test_run \
  test_non_default_workhorse_id_is_recorded_in_both_homes \
  test_reseed_converges_a_drifted_file_in_the_seeded_home \
  test_default_id_and_plain_charters_write_nothing \
  test_a_seeding_home_that_names_another_mate_is_left_alone \
  test_a_failed_seed_restores_both_files
