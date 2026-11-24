# fm-send silent-success: branch notes (fm/task-fm-send-ack)

## Changed
- bin/fm-send.sh: every exit-0 path now prints exactly one stdout line.
  - inbox plane:  `sent: <task> recorded seq=<NNN>`  (remote secondmate: `seq=remote`)
  - typed plane:  `sent: <target> submitted`
  - --key:        `sent: <target> key=<key>`
  - reply-bearing sends append ` corr=<id>`.
  Failure paths and exit codes (1, 3) unchanged; nothing new on stdout on failure.
  The remote --key leg's stdout is discarded so the one line is not doubled.
- AGENTS.md section 7: one line (judge by exit code, never pipe through tail/head).
- tests/fm-send-inbox.test.sh: new test_success_prints_one_sent_line.

## Audit of the other state-changing scripts (no change made)
Already print a stable confirmation on success, so NOT the silent-success shape:
- fm-control.sh: interrupt-delivered / <exit result> / relaunched lines.
- fm-captain-hold.sh: hold prints the id; answer/bind/unbind/complete/reconcile print outcome lines.
- fm-inbox.sh: queued/replay, replied, acked/already-acked, announced.
- fm-teardown.sh: `teardown <id> complete (...)`.
- fm-tasks-axi.sh: passthrough; output comes from the external tasks-axi binary.

## Follow-ups (candidates, unverified or out of the named set)
- Callers that capture fm-send stdout now see the sent line: fm-backlog-handoff.sh
  (re-prints captured output on success), fm-secondmate-restart.sh, fm-bootstrap.sh.
  They already tolerate output; consider silencing if it proves noisy.
- fm-config-push.sh and fm-secondmate-reconcile.sh discard/ignore fm-send stdout; no change needed.
- Remaining bin/fm-*.sh state-changers not in the requested audit set (e.g. fm-note.sh,
  fm-reap.sh, fm-fleet-sync.sh, fm-spawn.sh sub-steps) were not inspected for silent success.
- Remote inbox seq is `remote` because the remote leg does not return the record name;
  returning it from fm-remote-secondmate-control.sh send-stdin would let the line carry the real seq.
