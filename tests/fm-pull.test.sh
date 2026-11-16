#!/usr/bin/env bash
# tests/fm-pull.test.sh - a pull-queue task as an ordinary firstmate dispatch:
# bin/fm-pull.sh enqueue, status, check, land and teardown, and the backend=pull
# carve-outs in crew-state, teardown, reap, the done gate and the backend
# validator. The queue store is the fake; gh and gh-axi are stubs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pull)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
CONFIG="$HOME_DIR/config"
mkdir -p "$STATE" "$DATA" "$CONFIG" "$HOME_DIR/projects"
touch "$STATE/.last-watcher-beat"
printf '%s\n' manual > "$CONFIG/backlog-backend"
export FM_PULL_FAKE_DIR="$TMP_ROOT/store"
export FM_PULL_STORE="$ROOT/tests/pull-fake-store.sh"
export FM_STUB_PRSTATE="$TMP_ROOT/stub-prstate"

cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in *"pr view"*) cat "${FM_STUB_PRSTATE:-/dev/null}"; exit 0 ;; esac
exit 0
SH
cat > "$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"pr view"*) printf 'state: %s\n' "$(cat "${FM_STUB_PRSTATE:-/dev/null}")"; exit 0 ;;
esac
echo "prs[0]:"
SH
chmod +x "$FAKEBIN/gh" "$FAKEBIN/gh-axi"

env_run() {
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" FM_REAP_MIN_AGE_SECS=0 "$@"
}
pull() { env_run bash "$ROOT/bin/fm-pull.sh" "$@"; }

printf 'Add a greeting to the demo.\n' > "$TMP_ROOT/intent.md"
printf 'Edit src/greet.sh only.\n' > "$TMP_ROOT/spec.md"
PR_URL="https://github.com/acme/widgets/pull/9"

enqueue_ok() {  # <task> -> runs a successful enqueue
  local out
  out=$(pull enqueue --task "$1" --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" 2>&1) \
    || fail "enqueue $1 failed: $out"
}
store_status() { fm_pull_kv "$2" "$(fm_pull_show_meta "$(fm_pull_store show "$1")")"; }
meta_of() { printf '%s/%s.meta' "$STATE" "$1"; }

test_enqueue_refusals_touch_nothing() {
  local out rc before
  out=$(pull enqueue --task bad/id --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" 2>&1); rc=$?
  assert_equals 2 "$rc" "an invalid task id is a usage error"
  out=$(pull enqueue --task p-bad --repo https://example.invalid/r --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" 2>&1); rc=$?
  assert_equals 2 "$rc" "a url as the repo is refused"
  printf 'Edit /Users/someone/x.\n' > "$TMP_ROOT/bad.md"
  out=$(pull enqueue --task p-bad --repo demo --intent "$TMP_ROOT/bad.md" --spec "$TMP_ROOT/spec.md" 2>&1); rc=$?
  assert_equals 2 "$rc" "a machine path in the intent is refused by the brief renderer"
  assert_equals "" "$(fm_pull_store ready)" "no refused enqueue reached the store"
  assert_absent "$(meta_of p-bad)" "no refused enqueue wrote a record"
  enqueue_ok p-dup
  before=$(fm_pull_store ready)
  out=$(pull enqueue --task p-dup --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" 2>&1); rc=$?
  assert_equals 1 "$rc" "a second enqueue for the same task is refused"
  assert_contains "$out" "already has a record" "the duplicate is named"
  assert_equals "$before" "$(fm_pull_store ready)" "the duplicate did not queue a second task"
  (unset FM_PULL_STORE; pull enqueue --task p-nostore --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" >/dev/null 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an enqueue with no store must fail"
  assert_absent "$(meta_of p-nostore)" "a store failure leaves no record"
  pass "enqueue refuses bad ids, urls, machine paths, duplicates and a missing store without side effects"
}

test_enqueue_records_a_portable_task() {
  local meta doc sid
  rm -rf "$FM_PULL_FAKE_DIR"
  enqueue_ok p-one
  meta=$(meta_of p-one)
  sid=$(sed -n 's/^pull_task=//p' "$meta")
  assert_equals q1 "$sid" "the record links the store task"
  assert_grep "backend=pull" "$meta" "meta marks the pull backend"
  assert_grep "mode=direct-PR" "$meta" "meta records direct-PR delivery"
  assert_grep "branch=fm/p-one" "$meta" "meta records the ship branch"
  assert_grep "pull_repo=demo" "$meta" "meta records the logical repo"
  assert_equals 1 "$(grep -c '^spawn_gen=' "$meta")" "meta carries exactly one spawn_gen"
  assert_no_grep "window=" "$meta" "a pull task has no window"
  assert_no_grep "worktree=" "$meta" "a pull task has no worktree"
  assert_no_regex '^(account|token|host)[a-z_]*=' "$meta" "the record holds no account, token or host"
  assert_grep "queued for a machine to pull as q1" "$STATE/p-one.status" "the status log notes the queueing"
  assert_present "$DATA/p-one/brief.md" "the portable brief is kept with the task"
  doc=$(fm_pull_show_doc "$(fm_pull_store show "$sid")")
  fm_pull_doc_valid "$doc" 2>"$TMP_ROOT/err" || fail "the queued document must be portable: $(cat "$TMP_ROOT/err")"
  assert_equals "$(cat "$DATA/p-one/brief.md")" "$(fm_pull_doc_body "$doc")" "the queued body is the brief on disk"
  assert_equals "demo" "$(fm_pull_kv repo "$(fm_pull_doc_header "$doc")")" "the document names the logical repo only"
  if printf '%s\n' "$doc" | grep -Fq "$TMP_ROOT"; then fail "the queued document must not leak the home path"; fi
  assert_equals "q1" "$(fm_pull_store ready)" "the task is ready for a machine to claim"
  pass "enqueue queues a portable document and records a backend=pull task"
}

test_status_shows_the_lease() {
  local out exp
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta; enqueue_ok p-two
  out=$(pull status p-two)
  assert_contains "$out" "status=open" "a queued task reads open"
  fm_pull_store claim q1 machine-a 60 >/dev/null
  out=$(pull status p-two)
  assert_contains "$out" "status=claimed holder=machine-a" "a claimed task shows its holder"
  exp=$(store_status q1 lease_expires)
  assert_contains "$out" "lease_expires=$exp" "status shows the lease expiry"
  assert_contains "$out" "attempts=1" "status shows the attempt count"
  assert_contains "$(pull status)" "task=p-two" "status with no id lists every pull task"
  pass "status shows the store state, holder, lease expiry and attempts"
}

test_check_wakes_once_per_result() {
  local out
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"; enqueue_ok p-three
  assert_equals "" "$(pull check p-three)" "a queued task is silent"
  sed -i.bak 's#^pull_queued_at=.*#pull_queued_at=1#' "$(meta_of p-three)"; rm -f "$(meta_of p-three).bak"
  out=$(pull check p-three)
  assert_contains "$out" "no machine has claimed it" "a task queued past the limit says so"
  assert_equals "" "$(pull check p-three)" "the queued warning fires once"
  fm_pull_store claim q1 machine-a 60 >/dev/null
  assert_equals "" "$(pull check p-three)" "a claimed task is silent"
  fm_pull_store finish q1 machine-a "done" "pr=$PR_URL branch=fm/p-three head=abc123" >/dev/null
  out=$(pull check p-three)
  assert_contains "$out" "PR $PR_URL opened from fm/p-three" "a finished task wakes firstmate with its PR"
  assert_contains "$out" "bin/fm-pull.sh land p-three" "the wake names the landing hand-off"
  assert_equals "" "$(pull check p-three)" "the result is reported once"
  pass "check is silent while queued or claimed, and wakes once on a queued-too-long task and on a finished PR"
}

test_check_reports_failure_once_and_notes_it() {
  local out
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"; enqueue_ok p-four
  fm_pull_store claim q1 machine-a 60 >/dev/null
  fm_pull_store finish q1 machine-a failed "agent exited with status 3" >/dev/null
  out=$(pull check p-four)
  assert_contains "$out" "pull task p-four: failed - agent exited with status 3" "a failure wakes firstmate with its reason"
  assert_equals "" "$(pull check p-four)" "the failure is reported once"
  assert_equals 1 "$(grep -c '^failed ' "$STATE/p-four.status")" "the failure is noted once as a failed status line"
  assert_contains "$(tail -n 1 "$STATE/p-four.status")" "agent exited with status 3" "the status line carries the reason"
  pass "a failed task wakes once and is noted as a failed status line"
}

test_land_arms_the_merge_poll() {
  local out
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"; enqueue_ok p-five
  out=$(pull land p-five 2>&1); rc=$?
  assert_equals 1 "$rc" "land refuses a task with no result yet"
  fm_pull_store claim q1 machine-a 60 >/dev/null
  fm_pull_store finish q1 machine-a "done" "pr=$PR_URL branch=fm/p-five head=abc123" >/dev/null
  out=$(pull land p-five 2>&1) || fail "land failed: $out"
  assert_contains "$out" "$PR_URL" "land names the PR it armed"
  assert_grep "pr=$PR_URL" "$(meta_of p-five)" "land records the PR on the task"
  assert_grep "backend=pull" "$(meta_of p-five)" "land keeps the pull backend on the task"
  assert_equals "" "$(pull check p-five)" "once a PR is recorded the PR poll owns the task"
  pass "land hands the finished task's PR to the merge poll"
}

test_teardown_refuses_unlanded_and_retires_merged() {
  local out rc
  # state left by test_land_arms_the_merge_poll: p-five has a recorded PR.
  printf '%s\n' OPEN > "$FM_STUB_PRSTATE"
  out=$(pull teardown p-five 2>&1); rc=$?
  assert_equals 1 "$rc" "teardown refuses an unmerged PR"
  assert_contains "$out" "not merged" "the open PR is named"
  assert_present "$(meta_of p-five)" "a refused teardown keeps the record"
  printf '%s\n' MERGED > "$FM_STUB_PRSTATE"
  out=$(env_run bash "$ROOT/bin/fm-teardown.sh" p-five 2>&1) || fail "fm-teardown of a merged pull task failed: $out"
  assert_contains "$out" "teardown p-five complete" "fm-teardown delegates a backend=pull task"
  assert_absent "$(meta_of p-five)" "teardown removes the record"
  assert_absent "$STATE/p-five.check.sh" "teardown retires the PR poll"
  pass "teardown refuses unmerged work and retires a merged pull task through fm-teardown"
}

test_teardown_force_cancels_the_queued_task() {
  local out rc
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"; enqueue_ok p-six
  out=$(pull teardown p-six 2>&1); rc=$?
  assert_equals 1 "$rc" "teardown refuses a task with no recorded PR"
  assert_contains "$out" "REFUSED" "the refusal says so"
  assert_equals open "$(store_status q1 status)" "a refused teardown leaves the queued task alone"
  out=$(env_run bash "$ROOT/bin/fm-teardown.sh" p-six --record-only 2>&1); rc=$?
  assert_equals 2 "$rc" "--record-only does not apply to a pull task"
  out=$(env_run bash "$ROOT/bin/fm-teardown.sh" p-six --force 2>&1) || fail "forced teardown failed: $out"
  assert_absent "$(meta_of p-six)" "a forced teardown retires the record"
  assert_equals cancelled "$(store_status q1 status)" "a forced teardown cancels the queued task so no machine picks it up later"
  assert_equals "" "$(fm_pull_store ready)" "nothing is left ready"
  pass "a forced teardown cancels the queued task so a machine cannot claim discarded work"
}

test_crew_state_and_reap_read_a_pull_record() {
  local out
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"; enqueue_ok p-seven
  out=$(env_run bash "$ROOT/bin/fm-crew-state.sh" p-seven 2>&1) || fail "crew-state failed: $out"
  assert_contains "$out" "state: working" "crew-state shows a queued pull task working"
  assert_contains "$out" "pull task q1, repo demo" "crew-state names the store task and repo"
  out=$(env_run bash "$ROOT/bin/fm-reap.sh" scan --task p-seven 2>&1) || fail "reap scan failed: $out"
  assert_contains "$out" "p-seven ALIVE" "a queued pull task is alive to the reaper"
  assert_not_contains "$out" "DEAD-UNLANDED" "a pull task with no pane is never read as dead"
  printf 'failed [at=%s]: pull task q1 failed: boom\n' "$(date +%s)" >> "$STATE/p-seven.status"
  out=$(env_run bash "$ROOT/bin/fm-reap.sh" scan --task p-seven 2>&1)
  assert_contains "$out" "p-seven FAILED" "a failed pull task is reported, not relaunched"
  printf 'working [at=%s]: pull task q1 lease expired, requeued\n' "$(date +%s)" >> "$STATE/p-seven.status"
  echo "pr=$PR_URL" >> "$(meta_of p-seven)"
  printf '%s\n' OPEN > "$FM_STUB_PRSTATE"
  out=$(env_run bash "$ROOT/bin/fm-reap.sh" scan --task p-seven 2>&1)
  assert_contains "$out" "p-seven ALIVE" "an open PR keeps the task alive"
  printf '%s\n' MERGED > "$FM_STUB_PRSTATE"
  out=$(env_run bash "$ROOT/bin/fm-reap.sh" scan --task p-seven 2>&1)
  assert_contains "$out" "p-seven LANDED" "a merged PR is landed work"
  out=$(env_run bash "$ROOT/bin/fm-reap.sh" scan --act --task p-seven 2>&1)
  assert_absent "$(meta_of p-seven)" "the reaper retires the merged pull task through fm-teardown"
  pass "crew-state and reap read a pull record: alive while queued, failed on failure, landed on a merged PR"
}

test_done_gate_and_backend_validation_accept_pull() {
  local meta="$TMP_ROOT/gate.meta" rc
  printf '%s\n' 'backend=pull' 'kind=ship' 'mode=direct-PR' 'pull_task=q1' > "$meta"
  dod_probe() {
    bash -c '
      . "$1/bin/fm-classify-lib.sh"; . "$1/bin/fm-pr-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship direct-PR "" "" "done [at=1]: PR https://github.com/acme/widgets/pull/9" "$2" p-gate "$3" >/dev/null 2>&1
    ' _ "$ROOT" "$STATE" "$1"
  }
  dod_probe "$meta"; rc=$?
  assert_equals 0 "$rc" "the done gate accepts a pull task, which has no worktree to verify"
  grep -vx 'backend=pull' "$meta" > "$TMP_ROOT/plain.meta"
  dod_probe "$TMP_ROOT/plain.meta"; rc=$?
  assert_equals 1 "$rc" "the done gate still verifies a head for a worktree-backed task"
  out=$(bash -c '. "$1/bin/fm-backend.sh"; fm_backend_list_contains "$FM_BACKEND_KNOWN" pull && echo known; fm_backend_list_contains "$FM_BACKEND_SPAWN" pull && echo spawn; fm_backend_agent_state pull x' _ "$ROOT")
  assert_contains "$out" "known" "pull is a known backend"
  assert_not_contains "$out" "spawn" "pull is never spawn-capable"
  assert_contains "$out" "missing" "a pull task has no local agent"
  pass "the done gate and backend validator treat pull as a record-only backend"
}

fm_test_run \
  test_enqueue_refusals_touch_nothing \
  test_enqueue_records_a_portable_task \
  test_status_shows_the_lease \
  test_check_wakes_once_per_result \
  test_check_reports_failure_once_and_notes_it \
  test_land_arms_the_merge_poll \
  test_teardown_refuses_unlanded_and_retires_merged \
  test_teardown_force_cancels_the_queued_task \
  test_crew_state_and_reap_read_a_pull_record \
  test_done_gate_and_backend_validation_accept_pull
