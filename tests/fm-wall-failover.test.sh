#!/usr/bin/env bash
# Behavior tests for bin/fm-wall-failover.sh: wall detection (endpoint error
# strings, quota snapshot) and the failover relaunch it drives through
# fm-control.sh. Lifecycle control is stubbed so no real worker is touched; the
# relaunch transaction itself is covered by tests/fm-control-relaunch.test.sh.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-wall-failover)
BIN="$TMP_ROOT/bin"
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$BIN" "$FAKEBIN"
# The real script and every library it sources, with only lifecycle control
# replaced by a stub that logs its argv.
for f in "$ROOT"/bin/*; do ln -s "$f" "$BIN/$(basename "$f")"; done
rm "$BIN/fm-control.sh"
cat > "$BIN/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/control.log"
[ "${FAIL_CONTROL:-0}" != 1 ]
SH
chmod +x "$BIN/fm-control.sh"
# A tmux whose window exists and whose screen is whatever the case wrote.
cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  capture-pane) cat "$FM_HOME/screen" ;;
  list-windows) cat "$FM_HOME/windows" ;;
esac
exit 0
SH
chmod +x "$FAKEBIN/tmux"

new_home() {  # <name> <harness> <model> <screen-text> -> echoes the home
  local home="$TMP_ROOT/$1" wt="$TMP_ROOT/$1-wt" proj="$TMP_ROOT/$1-proj"
  fm_git_worktree "$proj" "$wt" "task-$1"
  mkdir -p "$home/state" "$home/data"
  {
    echo "window=fmses:fm-task"
    echo "endpoint_task_id=task"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$2"
    echo "kind=ship"
    echo "model=$3"
  } > "$home/state/task.meta"
  printf '%s\n' "fm-task" > "$home/windows"
  printf '%s\n' "$4" > "$home/screen"
  printf '%s\n' "$home"
}

wall() {  # <home> <args...>
  local home=$1; shift
  env -u TMUX -u FM_SUPERVISION_ACTOR PATH="$FAKEBIN:$PATH" FM_HOME="$home" \
    FM_FAKE_SENTINEL=1 "$BIN/fm-wall-failover.sh" "$@" 2>&1
}

# One provider row per quota-axi snapshot schema 5; codex (opencode's family)
# exhausted, claude healthy.
snapshot() {  # <file> <codex-pct> <claude-pct>
  local codex_run=through_reset claude_run=through_reset
  [ "$2" != 0 ] || codex_run=exhausted_now
  [ "$3" != 0 ] || claude_run=exhausted_now
  cat > "$1" <<JSON
{"generatedAt":"2030-01-01T00:00:00Z","schemaVersion":5,"providers":[
 {"provider":"codex","windows":[],"quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":$2,"runway":{"status":"$codex_run"}}]}},
 {"provider":"claude","windows":[],"quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":$3,"runway":{"status":"$claude_run"}}]}}
]}
JSON
}

test_detects_an_endpoint_error_string() {
  local home out rc=0
  home=$(new_home screen opencode default $'working...\nError: You have hit your usage limit. Try again later.')
  out=$(wall "$home" detect task) || rc=$?
  expect_code 0 "$rc" "a usage-limit screen is a wall"
  assert_contains "$out" "wall screen:" "the screen signal is named"
  assert_contains "$out" "usage limit" "the matched line is shown"
  pass "detect reports a wall from a vendor error string on the endpoint"
}

test_quiet_endpoint_is_clear() {
  local home out rc=0
  home=$(new_home clear opencode default $'all good\nediting files')
  out=$(wall "$home" detect task) || rc=$?
  expect_code 1 "$rc" "an ordinary screen is not a wall"
  assert_equals "clear" "$out" "clear is the whole answer"
  pass "detect reports clear with no wall signal"
}

test_detects_an_exhausted_quota_bucket() {
  local home out rc=0
  home=$(new_home quota opencode default 'idle')
  snapshot "$home/q.json" 0 90
  out=$(wall "$home" detect task --snapshot "$home/q.json") || rc=$?
  expect_code 0 "$rc" "an exhausted bucket is a wall even with a quiet screen"
  assert_contains "$out" "wall quota: opencode" "the quota signal names the worker's own harness"
  snapshot "$home/q2.json" 40 90
  rc=0
  out=$(wall "$home" detect task --snapshot "$home/q2.json") || rc=$?
  expect_code 1 "$rc" "a healthy bucket and a quiet screen are clear"
  pass "detect reports a wall from the quota snapshot alone"
}

test_apply_resumes_opencode_onto_the_next_candidate() {
  local home out rc=0
  home=$(new_home resume opencode anthropic/claude-x 'HTTP 429 rate limit exceeded')
  out=$(wall "$home" apply task --candidate opencode:anthropic/claude-x --candidate opencode:openai/gpt-y --candidate claude:fable) || rc=$?
  expect_code 0 "$rc" "apply should succeed"$'\n'"$out"
  assert_contains "$out" "wall failover: task moved opencode:anthropic/claude-x -> opencode:openai/gpt-y" "the transition is reported"
  assert_grep "task relaunch --harness opencode --model openai/gpt-y --resume-session continue --note" "$home/control.log" \
    "opencode onto opencode must keep the conversation"
  assert_grep "Model wall:" "$home/control.log" "the replacement is told what happened"
  pass "apply relaunches opencode onto the next candidate resuming the session"
}

test_apply_uses_the_quota_snapshot_to_skip_candidates() {
  local home out rc=0
  home=$(new_home skip opencode default 'rate_limit_error')
  snapshot "$home/q.json" 50 80
  # The own entry is dropped; codex-family candidates are fine, so the first
  # remaining opencode candidate wins; with codex exhausted claude wins.
  out=$(wall "$home" apply task --snapshot "$home/q.json" --candidate opencode --candidate opencode:other/m --candidate claude:fable) || rc=$?
  expect_code 0 "$rc" "$out"
  assert_grep "--harness opencode --model other/m --resume-session continue" "$home/control.log" "first eligible candidate"
  : > "$home/control.log"
  snapshot "$home/q.json" 0 80
  out=$(wall "$home" apply task --snapshot "$home/q.json" --candidate opencode --candidate opencode:other/m --candidate claude:fable) || rc=$?
  assert_grep "--harness claude --model fable --note" "$home/control.log" "an exhausted family is skipped"
  assert_no_grep "resume-session" "$home/control.log" "a harness switch carries the note, not a session"
  pass "apply honours the quota snapshot and only resumes within opencode"
}

test_apply_refuses_without_a_wall() {
  local home out rc=0
  home=$(new_home nowall opencode default 'all good')
  out=$(wall "$home" apply task --candidate claude:fable) || rc=$?
  expect_code 1 "$rc" "no wall, no failover"
  assert_contains "$out" clear "the detect verdict is the answer"
  [ ! -e "$home/control.log" ] || fail "a clear worker must not be relaunched"
  pass "apply refuses and relaunches nothing when no wall is detected"
}

test_apply_with_only_the_own_candidate_refuses() {
  local home out rc=0
  home=$(new_home own opencode default 'usage limit reached')
  out=$(wall "$home" apply task --candidate opencode) || rc=$?
  expect_code 1 "$rc" "nothing to fail over to"
  assert_contains "$out" "nothing to fail over to" "the reason is named"
  [ ! -e "$home/control.log" ] || fail "no relaunch without a different candidate"
  pass "apply refuses when the only candidate is the worker's own"
}

test_apply_reports_a_failed_relaunch() {
  local home out rc=0
  home=$(new_home fail opencode default 'usage limit reached')
  out=$(FAIL_CONTROL=1 wall "$home" apply task --candidate claude:fable) || rc=$?
  expect_code 1 "$rc" "a failed relaunch is a failure"
  assert_contains "$out" "relaunch onto claude:fable failed" "the failure is reported plainly"
  pass "apply reports a failed relaunch instead of claiming a move"
}

fm_test_run \
  test_detects_an_endpoint_error_string \
  test_quiet_endpoint_is_clear \
  test_detects_an_exhausted_quota_bucket \
  test_apply_resumes_opencode_onto_the_next_candidate \
  test_apply_uses_the_quota_snapshot_to_skip_candidates \
  test_apply_refuses_without_a_wall \
  test_apply_with_only_the_own_candidate_refuses \
  test_apply_reports_a_failed_relaunch
