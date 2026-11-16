# Live headless claude attempt

The smoke was also attempted with the worker's built-in agent, headless `claude -p`, through `tests/fm-pull-claude-live-e2e.test.sh` (opt-in, `FM_PULL_CLAUDE_LIVE=1`).
On the build host the run failed before any work: the worker recorded `agent exited with status 1`, pushed nothing, and the task was handled by the failure path.
Reproducing the same invocation directly with a one-word prompt printed `Not logged in` and exited 1, and `claude auth status` exits 1, so the host has no login that a headless child process can use.
No token was read, printed, or copied, and no credential was searched for.

Consequences recorded here.
The stub-agent smoke (`smoke-stub.txt`) is the end-to-end proof for this task.
The `claude -p` flags the worker uses (`-p`, `--permission-mode`, `--dangerously-skip-permissions`, `--no-session-persistence`) are all listed by the installed CLI's help, but the authenticated run is unproven until `FM_PULL_CLAUDE_LIVE=1 bash tests/fm-pull-claude-live-e2e.test.sh` passes on a logged-in machine.
The failed run showed that a machine whose agent crashes must not fail the task permanently, so a crashed agent now releases the task for another claim and the attempt bound ends the retries.
