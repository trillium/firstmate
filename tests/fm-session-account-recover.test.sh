#!/usr/bin/env bash
# Behavior tests for bin/fm-session-account-recover.sh, driven through its
# command line. The relaunch, key, remote-transport, fingerprint, and claude
# collaborators are stand-ins selected through the script's FM_SAR_*
# overrides, so no real session, account, or Herdr lifecycle is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-session-account-recover)
TOOL="$ROOT/bin/fm-session-account-recover.sh"
STUBS="$TMP_ROOT/stubs"
mkdir -p "$STUBS"

# claude: `auth status` succeeds unless the selected root holds a signed-out marker.
cat > "$STUBS/claude" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "auth status" ] || exit 64
[ ! -e "${CLAUDE_CONFIG_DIR:-/nonexistent}/signed-out" ]
SH

# Records the account the relaunched agent now carries, the way fm-spawn
# records account= from the pin, unless the case asks for a wrong one.
cat > "$STUBS/record-relaunch" <<'SH'
#!/usr/bin/env bash
meta=$1 pin=$2
acct=$(cat "$pin" 2>/dev/null)
[ ! -e "$CASE/relaunch-wrong" ] || acct=/somewhere/else
grep -v '^account=' "$meta" > "$meta.tmp"
printf 'account=%s\n' "$acct" >> "$meta.tmp"
mv "$meta.tmp" "$meta"
SH

# fm-control.sh stand-in for a local mate.
cat > "$STUBS/control" <<'SH'
#!/usr/bin/env bash
printf 'control %s\n' "$*" >> "$CASE/log"
if [ -e "$CASE/composer-pending" ] && [ "$(grep -c '^key Escape' "$CASE/log")" -lt 2 ]; then
  echo "error: task $1's composer visibly holds pending text; refusing to type the /exit exit command" >&2
  exit 1
fi
[ ! -e "$CASE/relaunch-fail" ] || { echo "error: launch refused" >&2; exit 1; }
"$STUBS/record-relaunch" "$CASE/home/state/$1.meta" "$CASE/home/config/secondmate-accounts/$1/claude-account"
SH

cat > "$STUBS/send" <<'SH'
#!/usr/bin/env bash
printf 'send %s\n' "$*" >> "$CASE/log"
[ "$2" = --key ] && printf 'key %s\n' "$3" >> "$CASE/log"
SH

# fm-on.sh stand-in: runs the named command in the remote home.
cat > "$STUBS/on" <<'SH'
#!/usr/bin/env bash
id=$1 cmd=$2
shift 2
printf 'on %s %s %s\n' "$id" "$cmd" "$*" >> "$CASE/log"
case "$cmd" in
  fm-session-account-recover.sh)
    FM_HOME="$CASE/remote" exec "$TOOL" "$@" ;;
  fm-remote-secondmate-control.sh)
    [ "$1" = key ] && printf 'key %s\n' "$3" >> "$CASE/log" ;;
  *) exit 97 ;;
esac
SH

cat > "$STUBS/remote-relaunch" <<'SH'
#!/usr/bin/env bash
printf 'remote-relaunch %s\n' "$*" >> "$CASE/log"
[ ! -e "$CASE/relaunch-fail" ] || { echo "error: host refused" >&2; exit 1; }
"$STUBS/record-relaunch" "$CASE/remote/state/parent-route/$1.meta" "$CASE/remote/config/secondmate-accounts/$1/claude-account"
printf 'relaunched %s\nschema=fm-remote-secondmate-control.v1\nharness=claude\n' "$1"
[ ! -e "$CASE/republish-fail" ] || { echo "error: cannot stage the updated record" >&2; exit 1; }
SH

# fm-account-fingerprint.sh stand-in: a fingerprint derived from account=.
cat > "$STUBS/fingerprint" <<'SH'
#!/usr/bin/env bash
acct=$(sed -n 's/^account=//p' "$FM_STATE_OVERRIDE/$1.meta" | tail -1)
fp=unknown
[ -z "$acct" ] || fp="fp-$(basename "$acct")"
printf '{"target":"%s","fingerprint":"%s"}\n' "$1" "$fp"
SH
chmod +x "$STUBS"/*

export TOOL STUBS
export FM_SAR_CLAUDE="$STUBS/claude" FM_SAR_CONTROL="$STUBS/control" FM_SAR_SEND="$STUBS/send"
export FM_SAR_ON="$STUBS/on" FM_SAR_REMOTE_RELAUNCH="$STUBS/remote-relaunch" FM_SAR_FINGERPRINT="$STUBS/fingerprint"

new_case() { # <name> [harness] [remote]
  CASE="$TMP_ROOT/$1"
  export CASE
  mkdir -p "$CASE/home/state" "$CASE/home/config" "$CASE/accounts/good" "$CASE/accounts/old"
  : > "$CASE/log"
  local -a extra=()
  if [ "${3:-}" = remote ]; then
    mkdir -p "$CASE/remote/state/parent-route" "$CASE/remote/config"
    : > "$CASE/remote/.fm-secondmate-home"
    extra=(remote_host=remote-mac model=claude-opus-5-5 effort=high)
    fm_write_meta "$CASE/remote/state/parent-route/mate.meta" kind=secondmate harness=claude "account=$CASE/accounts/old"
  fi
  fm_write_meta "$CASE/home/state/mate.meta" kind=secondmate "harness=${2:-claude}" \
    "account=$CASE/accounts/old" "${extra[@]}"
}

run_tool() { OUT=$(FM_HOME="$CASE/home" "$TOOL" "$@" 2>&1); RC=$?; }

pin_of() { cat "$CASE/$1/config/secondmate-accounts/mate/claude-account" 2>/dev/null; }

test_local_recovery() {
  new_case local
  run_tool mate "$CASE/accounts/good"
  expect_code 0 "$RC" "local recovery succeeds" "$OUT"
  assert_equals "recovered mate onto $CASE/accounts/good fingerprint=fp-good" "$OUT" "one-line outcome"
  assert_equals "$CASE/accounts/good" "$(pin_of home)" "mate repinned"
  assert_grep "control mate relaunch" "$CASE/log" "relaunched through fm-control"
  assert_no_grep "key Escape" "$CASE/log" "no key sent to an empty composer"
  pass "local mate is repinned, relaunched, and verified by fingerprint"
}

test_unknown_target() {
  new_case unknown
  run_tool ghost "$CASE/accounts/good"
  expect_code 1 "$RC" "unknown id refuses" "$OUT"
  assert_contains "$OUT" "unknown target" "names the reason"
  fm_write_meta "$CASE/home/state/ship1.meta" kind=ship harness=claude
  run_tool ship1 "$CASE/accounts/good"
  expect_code 1 "$RC" "a ship refuses" "$OUT"
  assert_contains "$OUT" "not a second mate" "names the reason"
  [ ! -s "$CASE/log" ] || fail "nothing was relaunched for an unknown target"
  pass "unknown or non-secondmate targets refuse before anything changes"
}

test_unusable_account() {
  new_case unusable
  run_tool mate "$CASE/accounts/missing"
  expect_code 1 "$RC" "missing account refuses" "$OUT"
  : > "$CASE/accounts/good/signed-out"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "signed-out account refuses" "$OUT"
  assert_contains "$OUT" "not signed in" "names the reason"
  run_tool mate relative/path
  expect_code 1 "$RC" "malformed account refuses" "$OUT"
  assert_absent "$CASE/home/config/secondmate-accounts/mate/claude-account" "no pin written"
  [ ! -s "$CASE/log" ] || fail "nothing was relaunched for an unusable account"
  pass "an unusable account refuses before the pin or the session changes"
}

test_non_claude_refuses() {
  new_case pi pi
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "pi mate refuses" "$OUT"
  assert_contains "$OUT" "not Claude" "names the reason"
  pass "a non-Claude mate refuses"
}

test_stuck_composer_cleared() {
  new_case composer
  : > "$CASE/composer-pending"
  run_tool mate "$CASE/accounts/good"
  expect_code 0 "$RC" "recovery succeeds after clearing" "$OUT"
  assert_contains "$OUT" "recovered mate onto" "outcome printed"
  assert_equals 2 "$(grep -c '^key Escape' "$CASE/log")" "two Escape presses sent"
  assert_equals 2 "$(grep -c 'control mate relaunch' "$CASE/log")" "relaunch retried once"
  pass "a stuck composer is cleared and the relaunch retried once"
}

test_relaunch_failure_restores_pin() {
  new_case fail
  mkdir -p "$CASE/home/config/secondmate-accounts/mate"
  printf '%s\n' "$CASE/accounts/old" > "$CASE/home/config/secondmate-accounts/mate/claude-account"
  : > "$CASE/relaunch-fail"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "failed relaunch refuses" "$OUT"
  assert_contains "$OUT" "restored the prior pin" "says the pin was restored"
  assert_equals "$CASE/accounts/old" "$(pin_of home)" "prior pin restored"
  rm "$CASE/home/config/secondmate-accounts/mate/claude-account"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "failed relaunch refuses again" "$OUT"
  assert_absent "$CASE/home/config/secondmate-accounts/mate/claude-account" "an absent prior pin stays absent"
  pass "a failed relaunch restores the prior pin"
}

test_restore_skips_signin_of_dead_account() {
  new_case dead-local
  mkdir -p "$CASE/home/config/secondmate-accounts/mate"
  printf '%s\n' "$CASE/accounts/old" > "$CASE/home/config/secondmate-accounts/mate/claude-account"
  : > "$CASE/accounts/old/signed-out"
  : > "$CASE/relaunch-fail"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "failed local relaunch refuses" "$OUT"
  assert_contains "$OUT" "restored the prior pin ($CASE/accounts/old)" "says the dead pin was restored"
  assert_equals "$CASE/accounts/old" "$(pin_of home)" "dead prior pin restored locally"

  new_case dead-remote claude remote
  mkdir -p "$CASE/remote/config/secondmate-accounts/mate"
  printf '%s\n' "$CASE/accounts/old" > "$CASE/remote/config/secondmate-accounts/mate/claude-account"
  : > "$CASE/accounts/old/signed-out"
  : > "$CASE/relaunch-fail"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "failed remote relaunch refuses" "$OUT"
  assert_contains "$OUT" "restored the prior pin ($CASE/accounts/old)" "says the dead pin was restored on the host"
  assert_equals "$CASE/accounts/old" "$(pin_of remote)" "dead prior pin restored on the host"
  pass "restoring a signed-out prior pin skips the sign-in check, locally and remotely"
}

test_remote_host_relaunched_but_parent_stale() {
  new_case republish claude remote
  mkdir -p "$CASE/remote/config/secondmate-accounts/mate"
  printf '%s\n' "$CASE/accounts/old" > "$CASE/remote/config/secondmate-accounts/mate/claude-account"
  : > "$CASE/republish-fail"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "a stale parent record is reported as a failure" "$OUT"
  assert_contains "$OUT" "parent's record of mate could not be updated" "names the stale parent record"
  assert_contains "$OUT" "fingerprint=fp-good" "the host relaunch was still verified"
  assert_not_contains "$OUT" "restored the prior pin" "no restore after the host relaunched"
  assert_equals "$CASE/accounts/good" "$(pin_of remote)" "new pin stays on the host"
  assert_grep "on mate fm-session-account-recover.sh --host-verify" "$CASE/log" "fingerprints verified on the host"

  new_case republish-mismatch claude remote
  : > "$CASE/republish-fail"
  : > "$CASE/relaunch-wrong"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "a mismatch after a stale parent record refuses" "$OUT"
  assert_contains "$(printf '%s\n' "$OUT" | tail -1)" "does not match" "final line names the mismatch"
  assert_contains "$(printf '%s\n' "$OUT" | tail -1)" "parent's record of mate could not be updated" "final line also names the stale parent record"
  pass "a remote relaunch the host confirmed keeps the new pin when the parent record cannot be updated"
}

test_fingerprint_mismatch() {
  new_case mismatch
  : > "$CASE/relaunch-wrong"
  run_tool mate "$CASE/accounts/good"
  expect_code 1 "$RC" "mismatch refuses" "$OUT"
  assert_contains "$OUT" "does not match" "names the mismatch"
  assert_contains "$OUT" "fp-else" "prints the live fingerprint"
  assert_equals "$CASE/accounts/good" "$(pin_of home)" "new pin stays"
  pass "a fingerprint mismatch after relaunch is reported as a failure"
}

test_remote_recovery() {
  new_case remote claude remote
  run_tool mate "$CASE/accounts/good"
  expect_code 0 "$RC" "remote recovery succeeds" "$OUT"
  assert_equals "recovered mate onto $CASE/accounts/good fingerprint=fp-good" "$OUT" "one-line outcome"
  assert_equals "$CASE/accounts/good" "$(pin_of remote)" "pin written in the remote home"
  assert_absent "$CASE/home/config/secondmate-accounts/mate/claude-account" "no primary-side pin for a remote mate"
  assert_grep "remote-relaunch mate claude claude-opus-5-5 high" "$CASE/log" "remote relaunch keeps the recorded profile"
  assert_no_grep "control " "$CASE/log" "local control plane not used for a remote mate"
  pass "a remote mate is repinned on its host, relaunched remotely, and verified there"
}

fm_test_run \
  test_local_recovery \
  test_unknown_target \
  test_unusable_account \
  test_non_claude_refuses \
  test_stuck_composer_cleared \
  test_relaunch_failure_restores_pin \
  test_restore_skips_signin_of_dead_account \
  test_remote_host_relaunched_but_parent_stale \
  test_fingerprint_mismatch \
  test_remote_recovery
