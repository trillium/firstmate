#!/usr/bin/env bash
# Behavior tests for bin/fm-fleet-readiness.sh: per-machine harness presence,
# credential presence, and self-hosted runner enrollment, driven through the
# executable with stubbed ssh, harness binaries, and gh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fleet-readiness)
TOOL="$ROOT/bin/fm-fleet-readiness.sh"
SECRET="sk-ant-never-print-this-secret-value"

new_case() {
  CASE="$TMP_ROOT/$1"
  FAKE_HOME="$CASE/home"
  FM="$CASE/fm"
  BIN="$CASE/bin"
  mkdir -p "$FAKE_HOME" "$FM/data" "$BIN" "$CASE/wf"
  rm -f "$CASE/launched"
  # Stub harnesses: executing one leaves a marker, which the tests forbid.
  for h in claude codex; do
    printf '#!/bin/sh\ntouch "%s/launched"\n' "$CASE" > "$BIN/$h"
    chmod +x "$BIN/$h"
  done
  mkdir -p "$FAKE_HOME/.claude" "$FAKE_HOME/.codex"
  printf '%s\n' "$SECRET" > "$FAKE_HOME/.claude/.credentials.json"
  # codex installed but no credential; the other harnesses are absent.
  cat > "$BIN/fake-ssh" <<SSH
#!/bin/sh
# Last argument is the remote command; the host is the argument after --.
while [ "\$1" != "--" ]; do shift; done
host=\$2
case "\$host" in
  wedged) echo "ssh: connect to host wedged port 22: Connection timed out" >&2; exit 255 ;;
  *) exec env HOME="$FAKE_HOME" PATH="$BIN:/usr/bin:/bin" CLAUDE_CODE_OAUTH_TOKEN= bash -s ;;
esac
SSH
  chmod +x "$BIN/fake-ssh"
  cat > "$FM/data/secondmates.md" <<'REG'
- alpha - remote one (host: alpha-box; root: /srv/fm; home: /srv/home; scope: x; projects: none; added 2026-01-01)
- beta - remote two (host: wedged; root: /srv/fm; home: /srv/home2; scope: y; projects: none; added 2026-01-01)
- gamma - same host as alpha (host: alpha-box; root: /srv/fm; home: /srv/home3; scope: z; projects: none; added 2026-01-01)
REG
  # gh stub: org groups, then the group's runners. GH_FAIL=1 breaks the runner call.
  cat > "$BIN/gh" <<'GH'
#!/bin/sh
case "$*" in
  *runner-groups/7/runners*)
    [ -z "${GH_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    cat <<'JSON'
{"runners":[
 {"name":"localbox","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"macOS"}]},
 {"name":"ALPHA-BOX","status":"offline","busy":false,"labels":[{"name":"self-hosted"}]},
 {"name":"orphan-runner","status":"online","busy":true,"labels":[{"name":"linux"}]}
]}
JSON
    ;;
  *runner-groups*) echo '{"runner_groups":[{"id":1,"name":"Default"},{"id":7,"name":"ci-fleet"}]}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
GH
  chmod +x "$BIN/gh"
}

run_tool() { # <args>...
  HOME="$FAKE_HOME" PATH="$BIN:/usr/bin:/bin" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$FM" \
    FM_SNAPSHOT_HOST=localbox FM_SSH_BIN="$BIN/fake-ssh" FM_GH_BIN="$BIN/gh" \
    CLAUDE_CODE_OAUTH_TOKEN='' bash "$TOOL" "$@" 2> "$CASE/stderr"
}

test_help() {
  new_case help
  local out
  out=$(run_tool --help) || fail "--help must exit 0"
  assert_contains "$out" "Line protocol" "--help prints the header"
  pass "--help prints its header"
}

test_harness_and_credential_presence() {
  new_case presence
  local out
  out=$(run_tool --runner-group ci-fleet --org acme) || fail "tool must exit 0: $(cat "$CASE/stderr")"
  assert_contains "$out" "machine localbox reachable=yes" "local machine reachable"
  assert_contains "$out" "harness localbox claude installed=$BIN/claude credential=$FAKE_HOME/.claude/.credentials.json" "claude installed and credentialed"
  assert_contains "$out" "harness localbox codex installed=$BIN/codex credential=no" "codex installed without a credential"
  assert_contains "$out" "harness localbox grok installed=no credential=no" "absent harness"
  assert_contains "$out" "machine alpha-box reachable=yes" "remote machine probed over ssh"
  [ "$(printf '%s\n' "$out" | grep -c '^machine alpha-box ')" -eq 1 ] || fail "a host shared by two records must be probed once"
  assert_not_contains "$out" "$SECRET" "secret value is never printed"
  [ ! -e "$CASE/launched" ] || fail "a harness binary was executed"
  pass "harness and credential presence is reported without launching or reading secrets"
}

test_unreachable_is_unknown() {
  new_case unreachable
  local out
  out=$(run_tool --runner-group ci-fleet --org acme) || fail "tool must exit 0"
  assert_contains "$out" "machine wedged reachable=unknown reason=ssh: connect to host wedged" "unreachable machine reported"
  assert_contains "$out" "harness wedged claude installed=unknown credential=unknown" "harness facts unknown on unreachable machine"
  assert_contains "$out" "machine-no-runner wedged runner=unknown" "unreachable machine enrollment is unknown, not none"
  pass "an unreachable machine is unknown, never absent"
}

test_runner_enrollment() {
  new_case runners
  local out
  out=$(run_tool --runner-group ci-fleet --org acme) || fail "tool must exit 0"
  assert_contains "$out" "runner-group=ci-fleet" "group reported"
  assert_contains "$out" "runner localbox status=online busy=no labels=self-hosted,macOS machine=localbox" "online runner matched to local machine"
  assert_contains "$out" "runner ALPHA-BOX status=offline busy=no labels=self-hosted machine=alpha-box" "offline runner matched case-insensitively"
  assert_contains "$out" "runner orphan-runner status=online busy=yes labels=linux machine=none" "runner with no machine"
  assert_contains "$out" "machine-no-runner wedged runner=unknown" "machine with no runner"
  pass "runners are matched to machines by name in both directions"
}

test_group_derived_from_workflow() {
  new_case derive
  mkdir -p "$CASE/root/.github/workflows"
  cat > "$CASE/root/.github/workflows/ci.yml" <<'YML'
name: ci
concurrency:
  group: not-a-runner-group
jobs:
  build:
    runs-on:
      group: ci-fleet
      labels: [self-hosted]
YML
  local out
  out=$(HOME="$FAKE_HOME" PATH="$BIN:/usr/bin:/bin" FM_ROOT_OVERRIDE="$CASE/root" FM_HOME="$FM" \
    FM_SNAPSHOT_HOST=localbox FM_SSH_BIN="$BIN/fake-ssh" FM_GH_BIN="$BIN/gh" \
    bash "$TOOL" --org acme --local-only 2>/dev/null) || fail "tool must exit 0"
  assert_contains "$out" "runner-group=ci-fleet" "group derived from the runs-on block, not the concurrency group"
  pass "runner group is derived from workflow runs-on config"
}

test_group_gap() {
  new_case gap
  local out
  out=$(run_tool --org acme --local-only) || fail "tool must exit 0"
  assert_contains "$out" "runner-group=gap" "underivable group reported as a gap"
  assert_contains "$out" "runners=unknown" "runner facts unknown without a group"
  assert_contains "$out" "machine-no-runner localbox runner=unknown" "no guess about enrollment"
  pass "an underivable runner group is a reported gap, never a guess"
}

test_api_failure_is_unknown() {
  new_case apifail
  local out
  out=$(GH_FAIL=1 run_tool --runner-group ci-fleet --org acme --local-only) || fail "tool must exit 0"
  assert_contains "$out" "runners=unknown reason=gh api runners failed" "failed API call reported"
  assert_not_contains "$out" "runner=none" "failed API call never reads as no runner"
  pass "a failed API call is unknown for every row"
}

test_usage_error() {
  new_case usage
  run_tool --bogus >/dev/null && fail "unknown flag must fail"
  pass "unknown flags are refused"
}

fm_test_run \
  test_help \
  test_harness_and_credential_presence \
  test_unreachable_is_unknown \
  test_runner_enrollment \
  test_group_derived_from_workflow \
  test_group_gap \
  test_api_failure_is_unknown \
  test_usage_error
