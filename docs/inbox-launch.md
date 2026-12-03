# Launching captain inbox beads

A captain inbox bead is a request, and a request must end in a started worker or a first-mate decision, never in an acknowledgement alone.
`bin/fm-inbox-launch.sh` does the mechanical part with no model, and `fm-inbox.sh drain --ack` refuses to release a note whose bead nothing has acted on.
The scripts' own headers own flags, exit codes, and mechanics; this page owns the label convention and the reasoning.

## Why a script can launch it

Launching a worker has two judgment calls and four mechanical steps.
Intake is the first judgment: which project, and whether the request is a ship or a scout.
The second is answering a worker's questions later, which this page does not touch.
Everything else is fixed: the project's registered posture comes from `data/projects.md`, the backlog item and brief are templates, and `bin/fm-spawn.sh` already refuses unsafe states by itself.
A label on the bead removes the intake judgment, so labelled beads can launch without a first mate in the loop.

## Label convention

A bead is launchable when it carries exactly one label of each kind.

| Label | Value | Meaning |
| ----- | ----- | ------- |
| `project:<name>` | a project registered in `data/projects.md` and cloned under `projects/<name>` | which repository the work belongs to |
| `kind:<ship\|scout>` | `ship` or `scout` | a change to the project, or a report with no change |

The bead's own title and description become the task's `## Captain's intent` verbatim.
The delivery mode, yolo posture, and branch prefix come from the project's registry entry and are never read from the bead.
The task id is the bead id, so a retry finds its own earlier work.

## What hands off instead

The launcher exits 3 and prints `HANDOFF <bead>: <reason>`, starting nothing, when a first-mate decision is needed:

- a missing, repeated, or unknown `project:` or `kind:` label;
- a project that is unregistered, has no clone, is `no-mistakes-prod-only` (a per-task surface call), or has a forge or `pr=manual` binding;
- configured crew dispatch rules (`config/crew-dispatch.json`), because choosing a worker profile is judgment;
- a task record or brief for the bead that already exists without a launch comment.

Handing off is not dropping: the first mate treats it as an unlabelled request and does the intake itself.
A failure after the backlog item is added exits 1 and names the step, leaving the bead without a launch comment.

## The launch comment and the ack gate

A successful launch comments `launched <task-id> ...` on the bead.
That comment is what `fm-inbox.sh drain --ack` looks for.
For a note whose request id is `parlay-inbox-<bead>`, the ack is refused unless the bead has a linked task (a `task:` label or a dependency) or an agent comment.
A note for the bead's Nth comment (`parlay-inbox-<bead>-c<N>`) needs a comment beyond the captain's N.
Refusal lists the bead and the two ways forward: dispatch it, or ack with `--allow-undispatched` when it truly needs no action.
Notes that are not inbox beads are never gated, and a store that cannot be read produces a loud warning and still acks, so a broken store cannot strand the queue.

Both scripts read the store command from `FM_INBOX_BEAD_CLI` (default `inbox`).
`tests/fm-inbox-launch.test.sh` is the regression for the launcher and the gate.
