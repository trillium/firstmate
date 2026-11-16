# Half-hour checks: lease visibility and ready and claim semantics

Checked against bd 1.3.4, the only bead store on the build host, in a throwaway store under the scratchpad.
The brain, task, and nightshift-tasks store commands are absent on this host, and no brain reclaim code exists in this repository; `bd reclaim` is the equivalent contract.

- Leases are visible. `bd ready --claim` and `bd update --claim` are atomic and set the assignee, in_progress, `lease_expires_at` (5 minute default), `heartbeat_at`, and `lease_granted_node`, all readable in `bd show` and `bd list` JSON.
- A second claim is refused ("issue already claimed by workerA"). `bd heartbeat` is owner-only and errors once the lease is lost. `bd reclaim --older-than <grace>` reverts expired leases to open. `bd unclaim --if-assignee` is a compare-and-swap release.
- Leases are node-local. They live in an ephemeral table that is only enforceable on the granting replica; reclaim skips foreign-replica leases unless `--any-replica`, and only status and assignee sync across machines. The sweeper therefore runs beside the store.
- `bin/fm-lint.sh` bans direct `bd` calls in core `bin/` scripts, so the real adapter is an executable outside `bin/` behind the store interface in `bin/fm-pull-store-lib.sh`.
- `bin/fm-cloud.sh` precedent: a record-only backend is special-cased in five places (fm-backend validate and agent state, fm-crew-state, fm-teardown, fm-dod-lib, fm-reap), so `backend=pull` adds the same hooks and changes no existing backend.
- `bin/fm-brief.sh` bakes absolute status, inbox, and data paths into every brief, so `bin/fm-pull-brief.sh` renders the same sections from only the task id, logical repo, base, intent, and spec.
