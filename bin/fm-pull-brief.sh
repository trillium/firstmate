#!/usr/bin/env bash
# fm-pull-brief.sh - render the PORTABLE brief for a pull-queue task.
#
# Usage:
#   fm-pull-brief.sh --task <id> --repo <logical-name> --intent <file|-> --spec <file>
#                    [--base <branch>] [--branch-prefix <prefix>]
#
# bin/fm-brief.sh scaffolds a brief for ONE firstmate home, so it bakes in that
# home's absolute status-file, inbox, data and worktree paths and a worker role
# that reports through them. A pull-queue worker runs on a different machine, in
# a clone of its own, and reports through the queue store instead, so this
# renderer keeps the same section shape (Task, Setup, Rules, Definition of done)
# and takes only what a portable document may carry (bin/fm-pull-store-lib.sh
# owns that schema): the task id, the logical repo name, the base branch, and
# the captain's intent and firstmate spec text. It reads no environment, no
# working directory, no clock, and no home, so the same inputs render the same
# bytes on every machine. The branch is "<prefix><task-id>", prefix default
# "fm/".
#
# The rendered brief is the BODY of the task document. Nothing here pushes,
# opens a PR, or reports: the worker loop (bin/fm-pull-worker.sh) owns delivery
# and the result report, so the brief tells the agent to commit and stop.
#
# Refuses (exit 2) a missing or empty input, an intent that opens with a Captain
# address, and any input that would make the brief machine-specific (absolute or
# home paths, URL credentials, token-shaped strings). It never scrubs.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$SELF_DIR/fm-pull-store-lib.sh"

die() { printf 'fm-pull-brief: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

TASK="" REPO="" INTENT_SRC="" SPEC_SRC="" BASE=main PREFIX="fm/"
while [ $# -gt 0 ]; do
  case "$1" in
    --task) [ $# -ge 2 ] || die "--task needs a value"; TASK=$2; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "--repo needs a value"; REPO=$2; shift 2 ;;
    --intent) [ $# -ge 2 ] || die "--intent needs a value"; INTENT_SRC=$2; shift 2 ;;
    --spec) [ $# -ge 2 ] || die "--spec needs a value"; SPEC_SRC=$2; shift 2 ;;
    --base) [ $# -ge 2 ] || die "--base needs a value"; BASE=$2; shift 2 ;;
    --branch-prefix) [ $# -ge 2 ] || die "--branch-prefix needs a value"; PREFIX=$2; shift 2 ;;
    -h | --help | help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

fm_pull_valid_id "$TASK" || die "--task must be a valid task id"
case "$REPO" in '' | *[!A-Za-z0-9._-]* | .*) die "--repo must be a logical name, not a URL or path" ;; esac
[ -n "$INTENT_SRC" ] || die "--intent is required"
[ -n "$SPEC_SRC" ] || die "--spec is required"
[ "$INTENT_SRC" != - ] || [ "$SPEC_SRC" != - ] || die "only one of --intent and --spec may read stdin"

read_input() {  # <label> <file|->
  if [ "$2" = - ]; then cat
  else [ -r "$2" ] && [ ! -d "$2" ] || die "$1 file not found: $2"; cat "$2"; fi
}
INTENT=$(read_input intent "$INTENT_SRC")
SPEC=$(read_input spec "$SPEC_SRC")
[ -n "$(printf '%s' "$INTENT" | tr -d '[:space:]')" ] || die "the intent is empty"
[ -n "$(printf '%s' "$SPEC" | tr -d '[:space:]')" ] || die "the spec is empty"
case "$(printf '%s\n' "$INTENT" | head -n 1)" in
  Captain* | captain*) die "the intent must not open with a Captain label or address" ;;
esac

BRANCH="$PREFIX$TASK"
case "$BASE$BRANCH" in /* | *..* | *[!A-Za-z0-9._/-]*) die "--base and --branch-prefix must make plain branch names" ;; esac

for label_text in "intent:$INTENT" "spec:$SPEC"; do
  text=${label_text#*:}
  printf '%s\n' "$text" | grep -Eq "$FM_PULL_PATH_RE" && die "the ${label_text%%:*} contains an absolute or home path; use repo-relative paths only"
  printf '%s\n' "$text" | grep -Eq "$FM_PULL_ACCOUNT_RE" && die "the ${label_text%%:*} contains a URL credential or ssh-style remote"
  printf '%s\n' "$text" | grep -Eq "$FM_PULL_TOKEN_RE" && die "the ${label_text%%:*} contains a token-shaped string"
done

cat <<EOF
# Task
## Captain's intent
$INTENT

## Firstmate spec
$SPEC

# Setup
You are in a fresh clone of the \`$REPO\` repository, on branch \`$BRANCH\`, created from \`$BASE\`.
Confirm with \`git rev-parse --abbrev-ref HEAD\`; it must print \`$BRANCH\`.
If it does not, stop and say so on one line starting with \`BLOCKED:\`.

# Rules
1. Work only on branch \`$BRANCH\`, inside this clone, using repo-relative paths.
2. Commit your work on the branch.
   Never push, never open a pull request, never use another remote: the worker that launched you pushes the branch and opens the pull request after you finish.
3. Put no secrets, tokens, credentials, account names or machine-specific paths in commits, files or output.
4. Never add agent attribution of any kind to commits: no co-author trailer, no "Generated with" footer, no model name.
5. Never wait for a human or ask a question.
   If you cannot complete the task, commit nothing and end with one plain line starting with \`BLOCKED:\` that says why.
6. Edit a project's \`AGENTS.md\` or \`CLAUDE.md\` only to correct information that is factually wrong, never to add knowledge.

# Definition of done
Delivery contract: mode=direct-PR, delivered by the worker that launched you.
Ship branch: $BRANCH
The task is complete when the change is committed on that branch and the working tree is clean.
End with one line summarizing the change.
EOF
