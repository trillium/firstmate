#!/usr/bin/env bash
# Behavior tests for bin/fm-whoami.sh - which Claude account is this session on.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-whoami)
TOOL="$ROOT/bin/fm-whoami.sh"
SECRET="sk-ant-oat01-whoami-secret-never-leak"

mkdir -p "$TMP_ROOT/cfg/claude-tokens"
printf '%s\n' "$SECRET" > "$TMP_ROOT/cfg/claude-tokens/matching.token"
chmod 600 "$TMP_ROOT/cfg/claude-tokens/matching.token"
printf '%s\n' "sk-ant-oat01-some-other-token" > "$TMP_ROOT/cfg/claude-tokens/other.token"
chmod 600 "$TMP_ROOT/cfg/claude-tokens/other.token"

out=$(XDG_CONFIG_HOME="$TMP_ROOT/cfg" CLAUDE_CODE_OAUTH_TOKEN="$SECRET" bash "$TOOL" 2>&1)
assert_contains "$out" "auth method: setup token" "setup-token session reports its auth method"
assert_contains "$out" "token match: matching.token" "setup-token session names the matching token file"
assert_not_contains "$out" "other.token" "non-matching token file is not reported as a match"
assert_not_contains "$out" "$SECRET" "the secret is never printed"

json=$(XDG_CONFIG_HOME="$TMP_ROOT/cfg" CLAUDE_CODE_OAUTH_TOKEN="$SECRET" bash "$TOOL" --json 2>&1)
assert_contains "$json" '"matching.token"' "json lists the matching token file"
assert_not_contains "$json" "$SECRET" "json never prints the secret"

bash "$TOOL" --bogus >/dev/null 2>&1
assert_equals "2" "$?" "unknown argument exits 2"

help=$(bash "$TOOL" --help 2>&1)
assert_contains "$help" "Matching rule" "help documents the matching rule"

echo "fm-whoami tests passed"
