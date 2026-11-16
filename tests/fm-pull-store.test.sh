#!/usr/bin/env bash
# tests/fm-pull-store.test.sh - the pull-queue store contract
# (bin/fm-pull-store-lib.sh owns it) and its portable task document guard.
# Runs against tests/pull-fake-store.sh by default; point FM_PULL_STORE at
# another adapter (with its own isolation env) to run the same contract on it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pull-store)
export FM_PULL_FAKE_DIR="$TMP_ROOT/store"
export FM_PULL_STORE="${FM_PULL_STORE:-$ROOT/tests/pull-fake-store.sh}"
unset FM_PULL_FAKE_NOW

good_doc() {  # <task> [<extra-body-line>]
  printf 'schema=fm-pull-task/1\ntask=%s\nkind=ship\nrepo=demo\nbase=main\nbranch=fm/%s\ndelivery=pr\ntitle=Say hello\n\n# Task\nAdd a greeting.\n%s\n' "$1" "$1" "${2:-}"
}

fresh() { rm -rf "$FM_PULL_FAKE_DIR"; }

new_task() {  # <task> -> store id
  good_doc "$1" | fm_pull_store create
}

test_create_ready_show() {
  local id out
  fresh
  id=$(new_task t-a) || fail "create failed"
  assert_equals "$id" "$(fm_pull_store ready)" "a new task is ready"
  out=$(fm_pull_store show "$id")
  assert_equals open "$(fm_pull_kv status "$(fm_pull_show_meta "$out")")" "a new task is open"
  assert_equals 0 "$(fm_pull_kv attempts "$(fm_pull_show_meta "$out")")" "a new task has no attempts"
  assert_equals "schema=fm-pull-task/1" "$(fm_pull_show_doc "$out" | head -n 1)" "show returns the task document after the separator"
  assert_equals "t-a" "$(fm_pull_kv task "$(fm_pull_doc_header "$(fm_pull_show_doc "$out")")")" "the document survives the round trip"
  pass "create, ready and show round-trip a task document"
}

test_claim_is_exclusive_and_lease_is_visible() {
  local id out meta rc
  fresh
  id=$(new_task t-b)
  out=$(fm_pull_store claim "$id" alpha 60) || fail "first claim must succeed"
  assert_contains "$out" "lease_expires=" "claim reports the lease expiry"
  fm_pull_store claim "$id" beta 60 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a second claim is refused"
  meta=$(fm_pull_show_meta "$(fm_pull_store show "$id")")
  assert_equals claimed "$(fm_pull_kv status "$meta")" "a claimed task shows claimed"
  assert_equals alpha "$(fm_pull_kv holder "$meta")" "the holder is visible"
  assert_not_equals "" "$(fm_pull_kv lease_expires "$meta")" "the lease expiry is visible"
  assert_not_equals "" "$(fm_pull_kv heartbeat_at "$meta")" "the heartbeat time is visible"
  assert_equals 1 "$(fm_pull_kv attempts "$meta")" "a claim counts one attempt"
  case "$(fm_pull_store ready)" in *"$id"*) fail "a claimed task must not be ready" ;; esac
  pass "claim is exclusive and the lease is visible to every reader"
}

test_heartbeat_is_owner_only_and_extends() {
  local id before after rc
  fresh
  id=$(new_task t-c)
  before=$(fm_pull_store claim "$id" alpha 60 | sed 's/^lease_expires=//')
  FM_PULL_FAKE_NOW=$((before + 30)) fm_pull_store heartbeat "$id" beta 60 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a non-holder cannot heartbeat"
  after=$(FM_PULL_FAKE_NOW=$((before + 30)) fm_pull_store heartbeat "$id" alpha 60 | sed 's/^lease_expires=//')
  [ "$after" -gt "$before" ] || fail "heartbeat must push the expiry forward ($before -> $after)"
  pass "heartbeat is owner-only and extends the lease"
}

test_reclaim_honours_grace_and_frees_the_task() {
  local id exp out rc
  fresh
  id=$(new_task t-d)
  exp=$(fm_pull_store claim "$id" alpha 60 | sed 's/^lease_expires=//')
  out=$(FM_PULL_FAKE_NOW=$((exp - 1)) fm_pull_store reclaim 0)
  assert_equals "" "$out" "a live lease is never reclaimed"
  out=$(FM_PULL_FAKE_NOW=$((exp + 5)) fm_pull_store reclaim 30)
  assert_equals "" "$out" "an expired lease inside the grace window is left alone"
  out=$(FM_PULL_FAKE_NOW=$((exp + 30)) fm_pull_store reclaim 30)
  assert_equals "$id" "$out" "a lease expired past the grace window is reclaimed"
  assert_equals "$id" "$(fm_pull_store ready)" "a reclaimed task is ready again"
  assert_equals 1 "$(fm_pull_kv attempts "$(fm_pull_show_meta "$(fm_pull_store show "$id")")")" "reclaim keeps the attempt count"
  FM_PULL_FAKE_NOW=$((exp + 31)) fm_pull_store heartbeat "$id" alpha 60 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "the dead holder's heartbeat fails once reclaimed"
  pass "reclaim honours the grace window and frees the task"
}

test_release_and_finish_are_owner_checked() {
  local id rc meta
  fresh
  id=$(new_task t-e)
  fm_pull_store claim "$id" alpha 60 >/dev/null
  fm_pull_store release "$id" beta "x" >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a non-holder cannot release"
  fm_pull_store finish "$id" beta "done" "pr=x" >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a non-holder cannot finish"
  fm_pull_store release "$id" alpha "no network" || fail "the holder can release"
  assert_equals "$id" "$(fm_pull_store ready)" "a released task is ready again"
  fm_pull_store claim "$id" alpha 60 >/dev/null
  fm_pull_store finish "$id" alpha "done" "pr=https://forge.invalid/p/1 branch=fm/t-e head=abc" || fail "the holder can finish"
  meta=$(fm_pull_show_meta "$(fm_pull_store show "$id")")
  assert_equals "done" "$(fm_pull_kv status "$meta")" "a finished task is done"
  assert_equals "pr=https://forge.invalid/p/1 branch=fm/t-e head=abc" "$(fm_pull_kv result "$meta")" "the result is recorded"
  assert_equals "" "$(fm_pull_kv holder "$meta")" "a finished task has no holder"
  fm_pull_store claim "$id" alpha 60 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a finished task cannot be claimed again"
  pass "release and finish are owner-checked and terminal states stick"
}

test_cancel_is_terminal() {
  local id rc
  fresh
  id=$(new_task t-f)
  fm_pull_store cancel "$id" "attempts exhausted" || fail "cancel an open task"
  assert_equals "" "$(fm_pull_store ready)" "a cancelled task is not ready"
  assert_equals cancelled "$(fm_pull_kv status "$(fm_pull_show_meta "$(fm_pull_store show "$id")")")" "status shows cancelled"
  fm_pull_store cancel "$id" again >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "a final task cannot be cancelled again"
  pass "cancel is terminal and owner-free"
}

test_unknown_id_and_usage() {
  local rc
  fm_pull_store show q999 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "an unknown id is refused"
  fm_pull_store frobnicate >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "an unknown operation is a usage error"
  (unset FM_PULL_STORE; fm_pull_store ready >/dev/null 2>&1); rc=$?
  assert_equals 3 "$rc" "no adapter reads as store unavailable"
  pass "unknown ids, unknown operations and a missing adapter report distinct exits"
}

test_ready_is_oldest_first_and_limited() {
  local a b c
  fresh
  a=$(new_task t-g1); b=$(new_task t-g2); c=$(new_task t-g3)
  assert_equals "$a"$'\n'"$b"$'\n'"$c" "$(fm_pull_store ready)" "ready lists oldest first"
  assert_equals "$a" "$(fm_pull_store ready 1)" "ready honours a limit"
  pass "ready is oldest first and honours a limit"
}

test_document_guard_accepts_a_clean_document() {
  fm_pull_doc_valid "$(good_doc t-ok 'Edit src/lib/x.sh and bin/home/y.sh, then run tests/x.test.sh.')" 2>"$TMP_ROOT/err" \
    || fail "a clean document must validate: $(cat "$TMP_ROOT/err")"
  pass "the document guard accepts a clean portable document (repo-relative paths stay legal)"
}

refuses() {  # <label> <doc> <needle>
  local err
  if err=$(fm_pull_doc_valid "$2" 2>&1); then fail "$1: must be refused"; fi
  assert_contains "$err" "$3" "$1: the refusal names the problem"
}

test_document_guard_refuses_machine_specific_content() {
  local base=$'schema=fm-pull-task/1\ntask=t-x\nkind=ship\nrepo=demo\nbase=main\nbranch=fm/t-x\ndelivery=pr\ntitle=T\n'
  local d
  for k in account token model effort host path worktree; do
    d=$(printf '%s%s=anything\n\n# Task\nbody\n' "$base" "$k")
    refuses "header key $k" "$d" "not part of the portable schema"
  done
  refuses "absolute path /Users" "$(good_doc t-x 'edit /Users/someone/work/file')" "absolute or home path"
  refuses "absolute path /home" "$(good_doc t-x 'cd /home/ci/repo')" "absolute or home path"
  refuses "absolute path /tmp" "$(good_doc t-x 'write to /tmp/out')" "absolute or home path"
  refuses "home tilde" "$(good_doc t-x 'see ~/notes')" "absolute or home path"
  refuses "windows path" "$(good_doc t-x 'open C:\\Users\\x')" "absolute or home path"
  refuses "url credential" "$(good_doc t-x 'clone https://user:secret@example.invalid/r.git')" "account"
  refuses "ssh remote" "$(good_doc t-x 'clone git@example.invalid:owner/r.git')" "account"
  refuses "github token" "$(good_doc t-x 'ghp_abcdefghijklmnopqrstuvwxyz0123456789')" "token-shaped"
  refuses "api key" "$(good_doc t-x 'sk-abcdefghijklmnopqrstuvwxyz0123')" "token-shaped"
  refuses "private key" "$(good_doc t-x '-----BEGIN RSA PRIVATE KEY-----')" "token-shaped"
  refuses "repo as url" "$(good_doc t-x | sed 's#^repo=demo#repo=https://example.invalid/r#')" "logical name"
  refuses "empty brief" "$(printf 'schema=fm-pull-task/1\ntask=t-x\nkind=ship\nrepo=demo\nbase=main\nbranch=fm/t-x\ndelivery=pr\ntitle=T\n\n')" "brief body is empty"
  refuses "missing schema line" "$(good_doc t-x | sed '1d')" "schema=fm-pull-task/1"
  refuses "non-ship kind" "$(good_doc t-x | sed 's/^kind=ship/kind=scout/')" "kind must be ship"
  refuses "branch with dotdot" "$(good_doc t-x | sed 's#^branch=.*#branch=fm/../x#')" "plain branch name"
  pass "the document guard refuses accounts, tokens, model pins, hosts and absolute paths"
}

fm_test_run \
  test_create_ready_show \
  test_claim_is_exclusive_and_lease_is_visible \
  test_heartbeat_is_owner_only_and_extends \
  test_reclaim_honours_grace_and_frees_the_task \
  test_release_and_finish_are_owner_checked \
  test_cancel_is_terminal \
  test_unknown_id_and_usage \
  test_ready_is_oldest_first_and_limited \
  test_document_guard_accepts_a_clean_document \
  test_document_guard_refuses_machine_specific_content
