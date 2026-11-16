#!/usr/bin/env bash
# tests/fm-pull-smoke.test.sh - the pull-queue end to end on a trivial task: enqueue,
# worker claim with a lease, agent, push to a throwaway local fork, PR recorded,
# result and sweeper. The agent is a script, so this always runs and spends no
# tokens; tests/fm-pull-claude-live-e2e.test.sh runs the same flow with headless
# claude. See tests/pull-smoke-lib.sh for what the flow touches (nothing outside
# its temporary directory, no network).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$ROOT/bin/fm-pull-store-lib.sh"
# shellcheck source=tests/pull-smoke-lib.sh
. "$ROOT/tests/pull-smoke-lib.sh"

printf '1..1\n'
pull_smoke_flow stub "${FM_PULL_SMOKE_PROOF_DIR:-}"
printf 'FM_TEST_COMPLETE\n'
