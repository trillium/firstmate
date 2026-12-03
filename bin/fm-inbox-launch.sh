#!/usr/bin/env bash
# fm-inbox-launch.sh - launch a labelled captain inbox bead as a crewmate with
# no model in the loop, or hand it to the first mate. It never drops a bead.
#
# Usage: fm-inbox-launch.sh [--dry-run] <bead-id>
#        fm-inbox-launch.sh --help
#
# WHY. An inbox bead is a request. Launching it is mostly mechanical: look up
# the project's registered posture, add the backlog item, scaffold the brief,
# spawn. Only intake (which project, ship or scout) is judgment, and a label on
# the bead removes it. This script does the mechanical steps when the labels
# make the request unambiguous and says plainly when they do not, so a bead is
# never acknowledged and then left unstarted (docs/inbox-launch.md owns the
# convention and the reasoning).
#
# LABEL CONVENTION. A bead is launchable when it carries exactly one of each:
#   project:<name>   a project registered in data/projects.md, cloned under
#                    projects/<name>
#   kind:ship|scout  ship produces a change, scout produces a report
# A ship's delivery mode, yolo posture, and branch prefix come from the
# project's registry entry (bin/fm-project-mode.sh), never from the bead.
#
# WHAT IT DOES, in order, stopping at the first refusal:
#   1. reads the bead through the store CLI (FM_INBOX_BEAD_CLI, default
#      `inbox`) and skips a bead that is closed or already carries a
#      `launched <task-id>` comment, so a retry never launches twice;
#   2. checks the labels and the registry (below), else HANDOFF;
#   3. `fm-tasks-axi.sh add` the backlog item, the bead id as task id;
#   4. `fm-brief.sh` scaffolds the brief and fills `## Captain's intent` with
#      the bead title and description VERBATIM, and `## Firstmate spec` with a
#      fixed sentence that names the bead and adds no build instruction;
#   5. `fm-spawn.sh` launches the worker (it moves the item to In flight);
#   6. comments `launched <task-id> ...` on the bead. That comment is what
#      `fm-inbox.sh drain --ack` looks for before it will release the note.
#
# HANDOFF (exit 3, `HANDOFF <bead>: <reason>` on stdout, nothing started and
# nothing commented): missing, repeated, or unknown project/kind labels; a
# project that is unregistered, has no clone, is no-mistakes-prod-only (needs a
# per-task surface call), or carries a forge or pr=manual binding; configured
# crew dispatch rules (profile choice is judgment, config/crew-dispatch.json);
# a brief or task record for this id that already exists without a launch.
# A handoff means "the first mate must decide", not "ignore".
#
# FAILURE (exit 1): a step after the backlog add failed. The message names the
# step and what was left behind; the bead gets no `launched` comment, so the
# ack gate still refuses it until someone finishes or hands it over.
#
# Exit 0 launched, already launched, or closed. Exit 2 usage.
# --dry-run runs only the read-only checks and prints `WOULD-LAUNCH <bead> ...`
# or the HANDOFF line; it adds, scaffolds, spawns, and comments nothing.
#
# Environment: FM_HOME (operational home), FM_INBOX_BEAD_CLI (store command,
# word-split, may be `ssh host inbox`), FM_DATA_OVERRIDE, FM_CONFIG_OVERRIDE,
# FM_STATE_OVERRIDE.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

DRY=0
BEAD=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help|help) usage; exit 0 ;;
    --dry-run) DRY=1; shift ;;
    -*) echo "fm-inbox-launch: unknown option: $1" >&2; exit 2 ;;
    *) [ -z "$BEAD" ] || { echo "fm-inbox-launch: one bead id only" >&2; exit 2; }; BEAD=$1; shift ;;
  esac
done
[ -n "$BEAD" ] || { usage >&2; exit 2; }
case "$BEAD" in
  *[!a-z0-9.-]*|-*|'') echo "fm-inbox-launch: '$BEAD' is not a bead id" >&2; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || { echo "fm-inbox-launch: jq is required" >&2; exit 1; }

# shellcheck disable=SC2206 # the store command is deliberately word-split
CLI=(${FM_INBOX_BEAD_CLI:-inbox})

handoff() {
  printf 'HANDOFF %s: %s\n' "$BEAD" "$1"
  exit 3
}

fail() {
  echo "fm-inbox-launch: $BEAD: $1" >&2
  exit 1
}

bead_json=$("${CLI[@]}" show "$BEAD" --json 2>/dev/null) || fail "could not read the bead through '${CLI[*]}'"
bead=$(printf '%s' "$bead_json" | jq -c 'if type == "array" then .[0] else . end' 2>/dev/null) || fail "unreadable bead JSON"
[ -n "$bead" ] && [ "$bead" != null ] || fail "the store returned no such bead"

status=$(printf '%s' "$bead" | jq -r '.status // ""')
if [ "$status" = closed ]; then
  echo "closed $BEAD: nothing to launch"
  exit 0
fi

comments=$("${CLI[@]}" comments "$BEAD" --json 2>/dev/null) || fail "could not read the bead's comments"
if printf '%s' "$comments" | jq -e 'any(.[]?; (.text // "") | test("^launched [a-z0-9]"))' >/dev/null 2>&1; then
  echo "already-launched $BEAD"
  exit 0
fi

title=$(printf '%s' "$bead" | jq -r '.title // ""')
desc=$(printf '%s' "$bead" | jq -r '.description // ""')
[ -n "$title$desc" ] || handoff "the bead has no title or description to use as the request"

projects=$(printf '%s' "$bead" | jq -r '(.labels // [])[] | select(startswith("project:")) | sub("^project:"; "")')
kinds=$(printf '%s' "$bead" | jq -r '(.labels // [])[] | select(startswith("kind:")) | sub("^kind:"; "")')
count_lines() { [ -n "$1" ] && printf '%s\n' "$1" | grep -c . || printf '0'; }
case "$(count_lines "$projects")" in
  1) PROJECT=$projects ;;
  0) handoff "no project:<name> label" ;;
  *) handoff "more than one project: label" ;;
esac
case "$(count_lines "$kinds")" in
  1) KIND=$kinds ;;
  0) handoff "no kind:ship|scout label" ;;
  *) handoff "more than one kind: label" ;;
esac
case "$KIND" in
  ship|scout) ;;
  *) handoff "kind:$KIND is not ship or scout" ;;
esac
case "$PROJECT" in
  *[!A-Za-z0-9._-]*|-*|.*) handoff "project:$PROJECT is not a plain project name" ;;
esac

REG="$DATA/projects.md"
[ -f "$REG" ] || handoff "this home has no project registry"
grep -Eq "^- ${PROJECT//./\\.} (\[| - )" "$REG" || handoff "project $PROJECT is not registered in data/projects.md"
PROJECT_DIR="$FM_HOME/projects/$PROJECT"
[ -d "$PROJECT_DIR" ] || handoff "project $PROJECT has no clone under projects/"

[ ! -f "$CONFIG/crew-dispatch.json" ] || handoff "crew dispatch rules are configured, so the worker profile is a first-mate choice"

MODE_TOOL="$SCRIPT_DIR/fm-project-mode.sh"
raw=$("$MODE_TOOL" --raw "$PROJECT" 2>/dev/null) || handoff "the registry entry for $PROJECT is refused by fm-project-mode.sh"
case "$raw" in
  *prod-only*) handoff "project $PROJECT is no-mistakes-prod-only, which needs a per-task surface decision" ;;
esac
forge=$("$MODE_TOOL" --forge "$PROJECT" 2>/dev/null) || handoff "the forge binding for $PROJECT is refused"
[ "$forge" = none ] || handoff "project $PROJECT has forge=$forge, which needs first-mate handling"
pr=$("$MODE_TOOL" --pr "$PROJECT" 2>/dev/null) || handoff "the PR-text binding for $PROJECT is refused"
[ "$pr" = auto ] || handoff "project $PROJECT has pr=$pr, which needs first-mate handling"
read -r MODE YOLO < <("$MODE_TOOL" "$PROJECT" 2>/dev/null) || handoff "could not resolve the posture for $PROJECT"
PREFIX=$("$MODE_TOOL" --branch-prefix "$PROJECT" 2>/dev/null) || handoff "could not resolve the branch prefix for $PROJECT"

TASK_ID=$BEAD
if [ -e "$STATE/$TASK_ID.meta" ] || [ -e "$DATA/$TASK_ID/brief.md" ]; then
  handoff "a task record or brief for $TASK_ID already exists but the bead carries no launch comment"
fi

if [ "$DRY" -eq 1 ]; then
  printf 'WOULD-LAUNCH %s kind=%s project=%s mode=%s yolo=%s task=%s\n' "$BEAD" "$KIND" "$PROJECT" "$MODE" "$YOLO" "$TASK_ID"
  exit 0
fi

# ---- from here on a failure leaves the bead uncommented, so the ack gate holds.

"$SCRIPT_DIR/fm-tasks-axi.sh" add "$TASK_ID" "$title" --kind "$KIND" --repo "$PROJECT" \
  --body "Launched from inbox bead $BEAD by fm-inbox-launch.sh." >/dev/null \
  || fail "adding the backlog item failed; nothing else was started"

if [ "$KIND" = scout ]; then
  brief_args=(--scout)
else
  brief_args=(--mode "$MODE" --branch-prefix "$PREFIX")
fi
out=$("$SCRIPT_DIR/fm-brief.sh" "$TASK_ID" "$PROJECT" "${brief_args[@]}" 2>&1) \
  || fail "scaffolding the brief failed (the backlog item $TASK_ID exists): $out"
BRIEF="$DATA/$TASK_ID/brief.md"
[ -f "$BRIEF" ] || fail "fm-brief did not create $BRIEF (the backlog item $TASK_ID exists): $out"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-inbox-launch.XXXXXX") || fail "no temp directory"
trap 'rm -rf "$tmp"' EXIT
{ printf '%s\n' "$title"; [ -z "$desc" ] || printf '\n%s\n' "$desc"; } >"$tmp/intent"
printf 'This task was launched from inbox bead %s; the intent above is that bead verbatim. Do the work it describes and report through the normal channels. Do not close or edit the bead.\n' "$BEAD" >"$tmp/spec"
awk -v intent="$tmp/intent" -v spec="$tmp/spec" '
  function dump(path,   line) { while ((getline line < path) > 0) print line; close(path) }
  $0 == "{TASK}" { dump(intent); next }
  $0 == "{FIRSTMATE_SPEC}" { dump(spec); next }
  { print }
' "$BRIEF" >"$tmp/brief" || fail "filling the brief at $BRIEF failed (the backlog item $TASK_ID exists)"
cat "$tmp/brief" >"$BRIEF" || fail "writing the filled brief to $BRIEF failed (the backlog item $TASK_ID exists)"

if [ "$KIND" = scout ]; then
  spawn_args=(--scout)
else
  spawn_args=(--mode "$MODE" --yolo "$YOLO" --branch-prefix "$PREFIX")
fi
"$SCRIPT_DIR/fm-spawn.sh" "$TASK_ID" "$PROJECT_DIR" "${spawn_args[@]}" \
  || fail "spawning the worker failed (the backlog item $TASK_ID and brief $BRIEF exist)"

"${CLI[@]}" comment "$BEAD" "launched $TASK_ID ($KIND, project $PROJECT$([ "$KIND" = ship ] && printf ', mode %s' "$MODE")) by fm-inbox-launch.sh" >/dev/null \
  || fail "the worker is running as $TASK_ID but commenting on the bead failed; comment 'launched $TASK_ID' on $BEAD by hand"

printf 'launched %s as %s (%s, project %s)\n' "$BEAD" "$TASK_ID" "$KIND" "$PROJECT"
