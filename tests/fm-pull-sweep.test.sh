#!/usr/bin/env bash
# tests/fm-pull-sweep.test.sh - bin/fm-pull-sweep.sh requeues expired leases through
# the store's reclaim, bounds retries, notes the outcome on local records, and
# hands finished local records to bin/fm-reap.sh. The store is the fake, with its
# clock moved by FM_PULL_FAKE_NOW so no test sleeps through a lease.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pull-sweep)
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
case "$*" in *"pr view"*) printf 'state: %s\n' "$(cat "${FM_STUB_PRSTATE:-/dev/null}")"; exit 0 ;; esac
echo "prs[0]:"
SH
chmod +x "$FAKEBIN/gh" "$FAKEBIN/gh-axi"
printf 'Add a greeting.\n' > "$TMP_ROOT/intent.md"
printf 'Edit src/greet.sh only.\n' > "$TMP_ROOT/spec.md"

env_run() {
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" FM_REAP_MIN_AGE_SECS=0 "$@"
}
sweep() { env_run bash "$ROOT/bin/fm-pull-sweep.sh" "$@"; }
pull() { env_run bash "$ROOT/bin/fm-pull.sh" "$@"; }
store_status() { fm_pull_kv "$2" "$(fm_pull_show_meta "$(fm_pull_store show "$1")")"; }

reset() {
  rm -rf "$FM_PULL_FAKE_DIR" "$STATE"/*.meta "$STATE"/*.status "$STATE/pull"
}

enqueue_local() {  # <task> -> a recorded pull task
  pull enqueue --task "$1" --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" >/dev/null 2>&1 \
    || fail "enqueue $1 failed"
}

claim_and_expire() {  # <store-id> -> prints the epoch the lease expired at
  fm_pull_store claim "$1" machine-a 60 | sed 's/^lease_expires=//'
}

test_requeues_an_expired_lease_after_the_grace_window() {
  reset
  local exp out
  enqueue_local s-one
  exp=$(claim_and_expire q1)
  out=$(FM_PULL_FAKE_NOW=$((exp + 599)) sweep --no-reap 2>&1) || fail "sweep failed: $out"
  assert_equals "" "$out" "a lease inside the grace window is left alone"
  assert_equals claimed "$(store_status q1 status)" "the live-looking claim stays claimed"
  out=$(FM_PULL_FAKE_NOW=$((exp + 600)) sweep --no-reap 2>&1) || fail "sweep failed: $out"
  assert_contains "$out" "reclaimed q1: lease expired, requeued (attempt 1 of 3) (task s-one)" "an expired lease is requeued and named"
  assert_equals open "$(store_status q1 status)" "the task is ready for another claim"
  assert_equals "q1" "$(fm_pull_store ready)" "the requeued task is claimable"
  assert_contains "$(tail -n 1 "$STATE/s-one.status")" "working [at=" "the local status line is a working note"
  assert_contains "$(tail -n 1 "$STATE/s-one.status")" "lease expired, requeued (attempt 1 of 3)" "the status line names the attempt"
  pass "an expired lease is requeued only after the grace window, and the local record says so"
}

test_exhausted_attempts_are_cancelled_not_requeued() {
  reset
  local exp out n
  enqueue_local s-two
  for n in 1 2 3; do
    exp=$(claim_and_expire q1)
    if [ "$n" -lt 3 ]; then
      FM_PULL_FAKE_NOW=$((exp + 700)) sweep --no-reap >/dev/null 2>&1 || fail "sweep $n failed"
      assert_equals open "$(store_status q1 status)" "attempt $n is requeued"
    fi
  done
  out=$(FM_PULL_FAKE_NOW=$((exp + 700)) sweep --no-reap 2>&1) || fail "final sweep failed: $out"
  assert_contains "$out" "attempts exhausted after 3 claims, cancelled (task s-two)" "the third expiry is cancelled"
  assert_equals cancelled "$(store_status q1 status)" "the store task is cancelled"
  assert_equals "" "$(fm_pull_store ready)" "a cancelled task is never offered again"
  assert_contains "$(tail -n 1 "$STATE/s-two.status")" "failed [at=" "the local record notes a failure"
  assert_equals "FAILED" "$(env_run bash "$ROOT/bin/fm-reap.sh" scan --task s-two 2>/dev/null | awk '{print $2}')" "the reaper reports the failure"
  out=$(FM_PULL_FAKE_NOW=$((exp + 700)) sweep --max-attempts 5 --no-reap 2>&1)
  assert_equals "" "$out" "nothing is left to reclaim afterwards"
  pass "a task whose leases keep expiring is cancelled at the attempt bound and reported failed"
}

test_other_homes_tasks_are_reclaimed_without_a_local_line() {
  reset
  local exp out
  printf 'schema=fm-pull-task/1\ntask=elsewhere\nkind=ship\nrepo=demo\nbase=main\nbranch=fm/elsewhere\ndelivery=pr\ntitle=T\n\n# Task\nbody\n' | fm_pull_store create >/dev/null
  exp=$(claim_and_expire q1)
  out=$(FM_PULL_FAKE_NOW=$((exp + 900)) sweep --no-reap 2>&1) || fail "sweep failed: $out"
  assert_contains "$out" "reclaimed q1: lease expired, requeued (attempt 1 of 3)" "the store task is requeued"
  assert_not_contains "$out" "(task " "a task with no local record names no local task"
  assert_equals 0 "$(find "$STATE" -name '*.status' | wc -l | tr -d ' ')" "no local status line is written for it"
  pass "tasks queued by another home are requeued without touching local records"
}

test_reap_retires_a_merged_local_task() {
  reset
  local out exp
  enqueue_local s-three
  exp=$(claim_and_expire q1)
  fm_pull_store finish q1 machine-a "done" "pr=https://github.com/acme/widgets/pull/9 branch=fm/s-three head=abc" >/dev/null
  pull land s-three >/dev/null 2>&1 || fail "land failed"
  printf '%s\n' OPEN > "$FM_STUB_PRSTATE"
  out=$(FM_PULL_FAKE_NOW=$((exp + 1)) sweep 2>&1) || fail "sweep failed: $out"
  assert_present "$STATE/s-three.meta" "an open PR keeps the record"
  printf '%s\n' MERGED > "$FM_STUB_PRSTATE"
  out=$(FM_PULL_FAKE_NOW=$((exp + 1)) sweep --no-reap 2>&1) || fail "sweep failed: $out"
  assert_present "$STATE/s-three.meta" "--no-reap leaves a merged record for a later sweep"
  out=$(FM_PULL_FAKE_NOW=$((exp + 1)) sweep 2>&1) || fail "sweep failed: $out"
  assert_absent "$STATE/s-three.meta" "the sweep hands a merged pull task to the reaper, which tears it down"
  pass "the sweep reuses the reaper to retire a merged local pull task"
}

test_usage_and_store_failures() {
  local rc
  sweep --grace abc >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "a non-numeric grace is a usage error"
  sweep --max-attempts 0 >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "a zero attempt bound is a usage error"
  sweep --bogus >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "an unknown flag is a usage error"
  (unset FM_PULL_STORE; sweep >/dev/null 2>&1); rc=$?
  assert_equals 1 "$rc" "an unreadable store is an operational failure"
  pass "bad arguments exit 2 and an unreachable store exits 1"
}

fm_test_run \
  test_requeues_an_expired_lease_after_the_grace_window \
  test_exhausted_attempts_are_cancelled_not_requeued \
  test_other_homes_tasks_are_reclaimed_without_a_local_line \
  test_reap_retires_a_merged_local_task \
  test_usage_and_store_failures
