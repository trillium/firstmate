#!/usr/bin/env bash
# tests/fm-pull-claude-live-e2e.test.sh - the pull-queue smoke with the worker's
# built-in agent: headless `claude -p` on THIS host's own login. It submits a
# prompt, so it is opt-in (FM_PULL_CLAUDE_LIVE=1 or FM_LIVE=1); a requested run
# with no claude installed fails rather than skipping. It uses the same
# throwaway local fork, fake store and recording PR opener as the stub smoke
# (tests/pull-smoke-lib.sh), so no GitHub or upstream is contacted, and no token
# is printed, copied or stored: claude authenticates on its own.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_PULL_CLAUDE_LIVE claude
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"
# shellcheck source=tests/pull-smoke-lib.sh
. "$ROOT/tests/pull-smoke-lib.sh"

printf '1..1\n'
claude --version >/dev/null 2>&1 || fail "claude is installed but --version failed on $(command -v claude)"
pull_smoke_flow claude "${FM_PULL_SMOKE_PROOF_DIR:-}"
printf 'FM_TEST_COMPLETE\n'
