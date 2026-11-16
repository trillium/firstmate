#!/usr/bin/env bash
# tests/fm-pull-worker.test.sh - bin/fm-pull-worker.sh against the fake store, a
# local bare repository standing in for the fork, a stub agent and a stub PR
# opener. No network, no GitHub, no real claude.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"

fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-pull-worker)
export FM_PULL_FAKE_DIR="$TMP_ROOT/store"
export FM_PULL_STORE="$ROOT/tests/pull-fake-store.sh"
REMOTE="$TMP_ROOT/fork.git"
SEED="$TMP_ROOT/seed"
fm_git_init_commit "$SEED"
git clone -q --bare "$SEED" "$REMOTE"
printf 'demo file://%s\n' "$REMOTE" > "$TMP_ROOT/pull-repos"
printf '# the logical repo name maps to this machine'"'"'s own clone url\n' >> "$TMP_ROOT/pull-repos"
MAIN_SHA=$(git -C "$REMOTE" rev-parse refs/heads/main)

cat > "$TMP_ROOT/agent.sh" <<'SH'
#!/usr/bin/env bash
# Stub agent. STUB_MODE: ok | trailer | none | blocked | fail | sleep
echo "SECRET-IN-AGENT-LOG"
[ -f "$FM_PULL_BRIEF_FILE" ] || exit 9
case "$(pwd -P)" in "$FM_PULL_BRIEF_FILE"*) exit 9 ;; esac
case "${STUB_MODE:-ok}" in
  ok | trailer | bypass)
    printf 'hello from %s\n' "$FM_PULL_TASK" > greeting.txt
    git add greeting.txt
    if [ "$STUB_MODE" = trailer ]; then
      git commit -q -m "Add greeting" -m "Co-Authored-By: Claude <noreply@anthropic.com>"
    elif [ "$STUB_MODE" = bypass ]; then
      git -c core.hooksPath=/dev/null commit -q -m "Add greeting" -m "Co-Authored-By: Claude <noreply@anthropic.com>"
    else
      git commit -q -m "Add greeting"
    fi ;;
  none) : ;;
  blocked) echo "BLOCKED: the spec contradicts the code" ;;
  fail) exit 3 ;;
  sleep) echo $$ > "$STUB_PIDFILE"; exec sleep 60 ;;
esac
SH
cat > "$TMP_ROOT/opener.sh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s\n' "$FM_PULL_TASK" "$FM_PULL_BRANCH" "$FM_PULL_BASE" "$FM_PULL_TITLE" "$(cat "$FM_PULL_PR_BODY_FILE")" >> "$STUB_PRLOG"
[ "${STUB_PR:-ok}" = ok ] || exit 1
echo "noise before the url"
echo "https://forge.invalid/demo/pull/$(wc -l < "$STUB_PRLOG" | tr -d ' ')"
SH
chmod +x "$TMP_ROOT/agent.sh" "$TMP_ROOT/opener.sh"
export STUB_PRLOG="$TMP_ROOT/prlog" STUB_PIDFILE="$TMP_ROOT/agent.pid"

worker() {  # <subcommand> -> runs the worker with the stubbed machine config
  FM_PULL_REPOS="${TEST_REPOS:-$TMP_ROOT/pull-repos}" FM_PULL_WORKER=machine-a FM_PULL_WORK_ROOT="$TMP_ROOT/work" \
    FM_PULL_AGENT="$TMP_ROOT/agent.sh" FM_PULL_PR_OPENER="$TMP_ROOT/opener.sh" \
    FM_PULL_TTL=3 FM_PULL_HEARTBEAT=1 FM_PULL_TICK=0.2 FM_PULL_RETRY_SLEEP=0 \
    bash "$ROOT/bin/fm-pull-worker.sh" "$@"
}

reset() {
  rm -rf "$FM_PULL_FAKE_DIR" "$TMP_ROOT/work" "$STUB_PRLOG" "$STUB_PIDFILE"
  git -C "$REMOTE" for-each-ref --format='%(refname)' 'refs/heads/fm/*' | while read -r r; do git -C "$REMOTE" update-ref -d "$r"; done
  rm -f "$REMOTE/hooks/pre-receive"
  unset STUB_MODE STUB_PR
}

enqueue() {  # <task> [<extra-brief-line>] -> sets ENQ_ID (not a subshell, so fail stops the test)
  local brief doc
  brief=$(printf 'Add a greeting.\n' | bash "$ROOT/bin/fm-pull-brief.sh" --task "$1" --repo demo --intent - --spec <(printf 'Create greeting.txt.\n%s\n' "${2:-}")) \
    || fail "brief render failed"
  doc=$(fm_pull_doc_compose "$1" demo main "fm/$1" "Greeting for $1" <(printf '%s\n' "$brief"))
  ENQ_ID=$(printf '%s\n' "$doc" | fm_pull_store create) || fail "enqueue of $1 failed"
}

status_of() { fm_pull_kv "$2" "$(fm_pull_show_meta "$(fm_pull_store show "$1")")"; }

test_happy_path_delivers_a_branch_and_a_pr() {
  reset
  local id out head
  enqueue t-1; id=$ENQ_ID
  out=$(worker once 2>&1); rc=$?
  assert_equals 0 "$rc" "a processed task exits 0 ($out)"
  assert_equals "done" "$(status_of "$id" status)" "the task is finished done"
  head=$(git -C "$REMOTE" rev-parse refs/heads/fm/t-1) || fail "the branch must be pushed to the fork"
  assert_equals "pr=https://forge.invalid/demo/pull/1 branch=fm/t-1 head=$head" "$(status_of "$id" result)" "the result names the PR, branch and head"
  assert_equals "$MAIN_SHA" "$(git -C "$REMOTE" rev-parse refs/heads/main)" "the base branch is untouched"
  assert_equals "hello from t-1" "$(git -C "$REMOTE" show "refs/heads/fm/t-1:greeting.txt")" "the agent's commit is what was pushed"
  assert_equals "t-1|fm/t-1|main|Greeting for t-1|Task t-1, delivered by a pull-queue worker." "$(cat "$STUB_PRLOG")" "the opener got the task, branch, base, title and body"
  assert_not_contains "$out" "SECRET-IN-AGENT-LOG" "agent output never reaches the loop's output"
  assert_absent "$TMP_ROOT/work/machine-a/$id" "the work directory is removed afterwards"
  assert_equals 1 "$(status_of "$id" attempts)" "one claim, one attempt"
  pass "a claimed task is cloned, worked, pushed to the fork, opened as a PR and finished done"
}

test_idle_and_unmapped_repo() {
  reset
  local id rc
  worker once >/dev/null 2>&1; rc=$?
  assert_equals 4 "$rc" "an empty queue is idle (exit 4)"
  enqueue t-2; id=$ENQ_ID
  : > "$TMP_ROOT/pull-repos.empty"
  TEST_REPOS="$TMP_ROOT/pull-repos.empty" worker once >/dev/null 2>&1; rc=$?
  assert_equals 4 "$rc" "a task whose repo this machine does not map is idle here"
  assert_equals open "$(status_of "$id" status)" "the unmapped task stays open"
  assert_equals 0 "$(status_of "$id" attempts)" "the unmapped task was never claimed"
  pass "an empty queue is idle and a task for an unmapped repo is left for another machine"
}

test_invalid_document_is_failed() {
  reset
  local id
  id=$(printf 'schema=fm-pull-task/1\ntask=t-3\nkind=ship\nrepo=demo\nbase=main\nbranch=fm/t-3\ndelivery=pr\ntitle=T\n\nWork in /Users/someone/x\n' | fm_pull_store create)
  worker once >/dev/null 2>&1
  assert_equals failed "$(status_of "$id" status)" "an invalid document is failed, never run"
  assert_contains "$(status_of "$id" result)" "invalid task document" "the reason is recorded"
  assert_equals "" "$(git -C "$REMOTE" for-each-ref 'refs/heads/fm/*')" "nothing was pushed"
  pass "a document with a machine path is failed without running anything"
}

test_agent_outcomes() {
  reset
  local id
  enqueue t-4; id=$ENQ_ID; STUB_MODE=fail worker once >/dev/null 2>&1
  assert_equals open "$(status_of "$id" status)" "a crashed agent releases the task so another claim can retry"
  assert_contains "$(status_of "$id" result)" "agent exited with status 3" "the exit status is recorded"
  assert_equals 1 "$(status_of "$id" attempts)" "the crash counts as an attempt"
  fm_pull_store cancel "$id" "test cleanup" >/dev/null  # a released task would be claimed again first
  enqueue t-5; id=$ENQ_ID; STUB_MODE=none worker once >/dev/null 2>&1
  assert_equals "agent made no commits" "$(status_of "$id" result)" "no commits is failed"
  enqueue t-6; id=$ENQ_ID; STUB_MODE=blocked worker once >/dev/null 2>&1
  assert_equals "BLOCKED: the spec contradicts the code" "$(status_of "$id" result)" "a BLOCKED line becomes the reason"
  assert_equals "" "$(git -C "$REMOTE" for-each-ref 'refs/heads/fm/*')" "no failed task pushed anything"
  pass "a crashed agent is released for retry; no commits and a BLOCKED line fail the task with a reason; none push anything"
}

test_attribution_trailer_is_stripped() {
  reset
  local id msg
  enqueue t-7; id=$ENQ_ID; STUB_MODE=trailer worker once >/dev/null 2>&1
  assert_equals "done" "$(status_of "$id" status)" "the task still delivers"
  msg=$(git -C "$REMOTE" log -1 --format=%B refs/heads/fm/t-7)
  assert_not_contains "$msg" "Co-Authored-By" "the pushed commit carries no agent trailer"
  enqueue t-7b; id=$ENQ_ID; STUB_MODE=bypass worker once >/dev/null 2>&1
  assert_equals failed "$(status_of "$id" status)" "a commit that bypassed the strip hook fails the task"
  assert_contains "$(status_of "$id" result)" "attribution trailer" "the reason names the trailer"
  assert_equals "" "$(git -C "$REMOTE" for-each-ref 'refs/heads/fm/t-7b')" "the bypassing commit is never pushed"
  pass "an agent attribution trailer is stripped before the push, and a bypassed hook fails the task"
}

test_lease_loss_stops_the_agent_and_pushes_nothing() {
  reset
  local id out pid i
  enqueue t-8; id=$ENQ_ID
  (
    for i in $(seq 1 100); do [ -s "$STUB_PIDFILE" ] && break; sleep 0.1; done
    FM_PULL_FAKE_NOW=$(( $(date +%s) + 1000 )) fm_pull_store reclaim 0 >/dev/null
  ) &
  out=$(export STUB_MODE=sleep; worker once 2>&1)
  wait
  pid=$(cat "$STUB_PIDFILE")
  assert_contains "$out" "lease lost" "the worker reports the lost lease"
  if kill -0 "$pid" 2>/dev/null; then fail "the agent must be stopped when the lease is lost"; fi
  assert_equals open "$(status_of "$id" status)" "the store is left to whoever reclaimed it"
  assert_equals "" "$(git -C "$REMOTE" for-each-ref 'refs/heads/fm/*')" "nothing was pushed after the lease was lost"
  pass "a lost lease kills the agent, pushes nothing and leaves the store alone"
}

test_agent_timeout_is_failed() {
  reset
  local id
  enqueue t-9; id=$ENQ_ID
  STUB_MODE=sleep FM_PULL_AGENT_TIMEOUT=2 worker once >/dev/null 2>&1
  assert_equals failed "$(status_of "$id" status)" "an agent past its bound fails the task"
  assert_equals "agent timed out after 2s" "$(status_of "$id" result)" "the bound is recorded"
  kill -0 "$(cat "$STUB_PIDFILE")" 2>/dev/null && fail "the timed-out agent must be stopped"
  pass "an agent past its wall-clock bound is stopped and the task failed"
}

test_push_failure_is_released_for_retry() {
  reset
  local id
  printf '#!/bin/sh\nexit 1\n' > "$REMOTE/hooks/pre-receive"; chmod +x "$REMOTE/hooks/pre-receive"
  enqueue t-10; id=$ENQ_ID
  worker once >/dev/null 2>&1
  assert_equals open "$(status_of "$id" status)" "a rejected push releases the task"
  assert_contains "$(status_of "$id" result)" "push of fm/t-10" "the reason is recorded"
  assert_equals "$id" "$(fm_pull_store ready)" "the released task is ready again"
  pass "a failed push before delivery releases the task for a retry"
}

test_unopened_pr_is_failed_with_the_branch() {
  reset
  local id
  enqueue t-11; id=$ENQ_ID
  STUB_PR=fail worker once >/dev/null 2>&1
  assert_equals failed "$(status_of "$id" status)" "an unopened PR fails the task"
  assert_contains "$(status_of "$id" result)" "branch=fm/t-11" "the pushed branch is named so a person can open the PR"
  assert_equals 3 "$(wc -l < "$STUB_PRLOG" | tr -d ' ')" "the opener is tried three times"
  git -C "$REMOTE" rev-parse refs/heads/fm/t-11 >/dev/null || fail "the pushed branch stays on the fork"
  pass "a PR that cannot be opened fails the task and names the pushed branch"
}

test_attempts_are_bounded() {
  reset
  local id
  enqueue t-12; id=$ENQ_ID
  for _ in 1 2 3; do
    fm_pull_store claim "$id" other 60 >/dev/null; fm_pull_store release "$id" other "crash" >/dev/null
  done
  worker once >/dev/null 2>&1
  assert_equals failed "$(status_of "$id" status)" "a task past the attempt bound is failed, not run again"
  assert_contains "$(status_of "$id" result)" "attempts exhausted after 3 claims (last: crash)" "the reason and the last release reason are recorded"
  pass "a task claimed more than FM_PULL_MAX_ATTEMPTS times is failed instead of run"
}

test_drain_processes_every_task() {
  reset
  local a b
  enqueue t-13; a=$ENQ_ID; enqueue t-14; b=$ENQ_ID
  worker drain >/dev/null 2>&1
  assert_equals "done" "$(status_of "$a" status)" "the first task is done"
  assert_equals "done" "$(status_of "$b" status)" "the second task is done"
  assert_equals "" "$(fm_pull_store ready)" "nothing is left ready"
  pass "drain works the queue until it is empty"
}

test_refuses_a_bad_worker_name_and_missing_store() {
  local rc
  FM_PULL_WORKER='bad name' bash "$ROOT/bin/fm-pull-worker.sh" once >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "a holder name with spaces is a usage error"
  (unset FM_PULL_STORE; bash "$ROOT/bin/fm-pull-worker.sh" once >/dev/null 2>&1); rc=$?
  assert_equals 1 "$rc" "no store adapter is an operational failure"
  bash "$ROOT/bin/fm-pull-worker.sh" bogus >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "an unknown subcommand is a usage error"
  pass "a bad holder name, a missing store and an unknown subcommand are refused"
}

fm_test_run \
  test_happy_path_delivers_a_branch_and_a_pr \
  test_idle_and_unmapped_repo \
  test_invalid_document_is_failed \
  test_agent_outcomes \
  test_attribution_trailer_is_stripped \
  test_lease_loss_stops_the_agent_and_pushes_nothing \
  test_agent_timeout_is_failed \
  test_push_failure_is_released_for_retry \
  test_unopened_pr_is_failed_with_the_branch \
  test_attempts_are_bounded \
  test_drain_processes_every_task \
  test_refuses_a_bad_worker_name_and_missing_store
