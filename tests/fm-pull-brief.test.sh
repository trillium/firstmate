#!/usr/bin/env bash
# tests/fm-pull-brief.test.sh - bin/fm-pull-brief.sh renders the portable brief:
# byte-identical on any machine, no absolute paths, refuses machine-specific input.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pull-brief)
mkdir -p "$TMP_ROOT/a/home" "$TMP_ROOT/b/home" "$TMP_ROOT/a/cwd" "$TMP_ROOT/b/cwd"
printf 'Add a greeting to the demo.\n' > "$TMP_ROOT/intent.md"
printf 'Edit src/greet.sh only.\nKeep the change small.\n' > "$TMP_ROOT/spec.md"

render() {  # <machine: a|b> [extra args...]
  local m=$1
  shift
  (
    cd "$TMP_ROOT/$m/cwd" || exit 1
    HOME="$TMP_ROOT/$m/home" FM_HOME="$TMP_ROOT/$m/fm" TMPDIR="$TMP_ROOT/$m" TZ=$([ "$m" = a ] && echo UTC || echo Asia/Tokyo) \
      LC_ALL=C bash "$ROOT/bin/fm-pull-brief.sh" --task demo-1 --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md" "$@"
  )
}

test_renders_identically_on_any_machine() {
  local a b
  a=$(render a) || fail "render on machine a failed"
  b=$(render b) || fail "render on machine b failed"
  assert_equals "$a" "$b" "two machines with different home, cwd, tmp and timezone render the same bytes"
  assert_contains "$a" "Ship branch: fm/demo-1" "the default branch is fm/<task>"
  assert_contains "$a" "created from \`main\`" "the default base is main"
  assert_contains "$a" "Add a greeting to the demo." "the intent is carried verbatim"
  assert_contains "$a" "Edit src/greet.sh only." "the spec is carried verbatim"
  pass "the brief renders byte-identically across machines"
}

test_renders_no_machine_specific_content() {
  local out
  out=$(render a) || fail "render failed"
  if printf '%s\n' "$out" | grep -Eq "$FM_PULL_PATH_RE"; then fail "the brief must contain no absolute or home path"; fi
  if printf '%s\n' "$out" | grep -Eq "$FM_PULL_ACCOUNT_RE"; then fail "the brief must contain no account"; fi
  assert_not_contains "$out" "$TMP_ROOT" "the brief never leaks the render location"
  assert_not_contains "$out" "status" "the brief names no status file to append to"
  assert_not_contains "$out" "inbox" "the brief names no steering inbox"
  fm_pull_doc_valid "$(fm_pull_doc_compose demo-1 demo main fm/demo-1 'Demo' <(printf '%s\n' "$out"))" 2>"$TMP_ROOT/err" \
    || fail "the rendered brief must make a valid task document: $(cat "$TMP_ROOT/err")"
  pass "the brief carries no path, account or local record and fits the task schema"
}

test_branch_and_base_options() {
  local out
  out=$(render a --base release --branch-prefix 'pull/') || fail "render with options failed"
  assert_contains "$out" "Ship branch: pull/demo-1" "the branch prefix applies"
  assert_contains "$out" "created from \`release\`" "the base applies"
  pass "base and branch prefix are honoured"
}

test_stdin_intent() {
  local out
  out=$(printf 'From stdin.\n' | bash "$ROOT/bin/fm-pull-brief.sh" --task demo-2 --repo demo --intent - --spec "$TMP_ROOT/spec.md") \
    || fail "stdin intent failed"
  assert_contains "$out" "From stdin." "the intent can come from stdin"
  pass "the intent can be read from stdin"
}

refuses() {  # <label> <needle> <args...>
  local label=$1 needle=$2 out rc=0
  shift 2
  out=$(bash "$ROOT/bin/fm-pull-brief.sh" "$@" 2>&1) || rc=$?
  assert_equals 2 "$rc" "$label: exits 2"
  assert_contains "$out" "$needle" "$label: names the problem"
}

test_refusals() {
  printf 'Edit /Users/someone/repo/file.\n' > "$TMP_ROOT/bad-path.md"
  printf 'token ghp_abcdefghijklmnopqrstuvwxyz0123456789\n' > "$TMP_ROOT/bad-token.md"
  printf 'Captain wants a greeting.\n' > "$TMP_ROOT/bad-captain.md"
  : > "$TMP_ROOT/empty.md"
  local ok=(--task t1 --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md")
  refuses "no task" "valid task id" --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md"
  refuses "repo as path" "logical name" --task t1 --repo /srv/repo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md"
  refuses "repo as url" "logical name" --task t1 --repo https://example.invalid/r --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/spec.md"
  refuses "missing intent" "--intent is required" --task t1 --repo demo --spec "$TMP_ROOT/spec.md"
  refuses "empty intent" "intent is empty" --task t1 --repo demo --intent "$TMP_ROOT/empty.md" --spec "$TMP_ROOT/spec.md"
  refuses "path in intent" "absolute or home path" --task t1 --repo demo --intent "$TMP_ROOT/bad-path.md" --spec "$TMP_ROOT/spec.md"
  refuses "token in spec" "token-shaped" --task t1 --repo demo --intent "$TMP_ROOT/intent.md" --spec "$TMP_ROOT/bad-token.md"
  refuses "captain address" "Captain label" --task t1 --repo demo --intent "$TMP_ROOT/bad-captain.md" --spec "$TMP_ROOT/spec.md"
  refuses "bad base" "plain branch names" "${ok[@]}" --base '../x'
  refuses "unknown flag" "unknown argument" "${ok[@]}" --model opus
  pass "machine-specific, empty and mis-addressed input is refused with exit 2"
}

fm_test_run \
  test_renders_identically_on_any_machine \
  test_renders_no_machine_specific_content \
  test_branch_and_base_options \
  test_stdin_intent \
  test_refusals
