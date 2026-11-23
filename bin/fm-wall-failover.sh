#!/usr/bin/env bash
# Firstmate-invoked model-wall failover for a recorded local worker.
# Usage: FM_HOME=<owning-home> fm-wall-failover.sh detect <task-id> [--snapshot <path>]
#        FM_HOME=<owning-home> fm-wall-failover.sh apply <task-id>
#                                 --candidate <harness:model> [--candidate ...]
#                                 [--snapshot <path>]
#
# A wall is a model usage limit the worker cannot work past: a rate limit, a
# disabled organisation, an exhausted bucket. Instead of stalling, the same task
# resumes on the next-best candidate through fm-control.sh relaunch, keeping the
# prior conversation where the harness supports it. This command does not poll
# or wake by itself; firstmate runs it when a worker looks stuck behind a wall.
#
# detect  prints `wall screen: <line>` and/or `wall quota: <harness:model>` and
#         exits 0, or prints `clear` and exits 1. Two independent signals, either
#         is enough. screen: a vendor error string in the last 60 lines of the
#         worker's own endpoint (the list below is the whole contract; a new
#         vendor wording is added there). quota: with --snapshot (one already
#         captured quota-axi snapshot), the worker's recorded harness:model is
#         not quota-eligible per fm-quota-choose.sh.
# apply   requires detect to report a wall, drops the worker's own harness:model
#         from the candidates, picks the first remaining one, and relaunches onto
#         it. The candidate list is firstmate's resolved dispatch-profile array
#         (AGENTS.md section 4), in preference order, and this command ranks
#         nothing itself. With --snapshot it additionally skips candidates
#         fm-quota-choose.sh reports not quota-eligible, which maps each harness
#         to one provider family, so an opencode candidate is judged on that
#         family's row, not its model's provider (see that script's header).
#         opencode onto opencode passes `--resume-session continue`, so the
#         replacement continues the conversation (its sessions persist on disk
#         independent of the model) and the task record gains session_resume=.
#         Any other pair relaunches with a fresh session carrying the note, the
#         ordinary relaunch contract. Claude cross-account resume is out of
#         scope: a Claude session is tied to its account config dir.
# Remote endpoints refuse; run it in the worker's owning home. A relaunch failure
# is reported as-is and leaves fm-control.sh's own transaction record.
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() { printf 'error: %s\n' "$1" >&2; exit "${2:-1}"; }
usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  --help|-h|help) usage; exit 0 ;;
  detect|apply) VERB=$1; shift ;;
  *) die "expected detect|apply <task-id>; see --help" 2 ;;
esac
[ "$#" -ge 1 ] || die "$VERB requires a task id" 2
ID=$1
shift
SNAPSHOT=
CANDIDATES=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --snapshot) [ -n "${2-}" ] || die "--snapshot needs a path" 2; SNAPSHOT=$2; shift 2 ;;
    --candidate) [ -n "${2-}" ] || die "--candidate needs a value" 2; CANDIDATES+=("$2"); shift 2 ;;
    *) die "unexpected argument '$1'" 2 ;;
  esac
done
[ "$VERB" = apply ] || [ "${#CANDIDATES[@]}" -eq 0 ] || die "--candidate applies to apply only" 2
if [ "$VERB" = apply ]; then
  [ "${#CANDIDATES[@]}" -gt 0 ] || die "apply requires at least one --candidate <harness:model>" 2
fi
[ -z "$SNAPSHOT" ] || { [ -f "$SNAPSHOT" ] && [ ! -L "$SNAPSHOT" ]; } || die "snapshot is not a regular file: $SNAPSHOT" 2

: "${FM_HOME:?FM_HOME must explicitly name the owning home}"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
fm_refuse_if_gate_agent
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
fm_task_id_creation_valid "$ID" || die "invalid task id" 2
META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || die "no regular task record for $ID"
[ -z "$(fm_meta_get "$META" remote_host)" ] || die "invoke failover in the remote worker's owning home"
case "$(fm_meta_get "$META" kind)" in ship|scout) ;; *) die "wall failover applies to ship and scout workers only" ;; esac
HARNESS=$(fm_meta_get "$META" harness)
MODEL=$(fm_meta_get "$META" model)
[ -n "$HARNESS" ] || die "task $ID records no harness"
[ -n "$MODEL" ] || MODEL=default
if [ "$MODEL" = default ]; then OWN=$HARNESS; else OWN="$HARNESS:$MODEL"; fi

# Vendor wall wordings, matched case-insensitively against the endpoint tail.
WALL_RE='usage limit|rate[ _-]?limit|rate_limit_error|too many requests|(status|http|error)[ :]*429|quota (exceeded|exhausted)|exceeded your (current )?quota|insufficient_quota|resource_exhausted|credit balance is too low|you.ve hit your limit|organization (has been|is) disabled'

fm_backend_validate_task_endpoint "$META" "$ID" >/dev/null || exit 1
T=$FM_BACKEND_VALIDATED_TARGET
BACKEND=$(fm_backend_of_meta "$META")

wall_found=0
screen=$(fm_backend_capture "$BACKEND" "$T" 60 2>/dev/null) || screen=
hit=$(printf '%s\n' "$screen" | grep -Eiv '^[[:space:]]*$' | grep -Ei "$WALL_RE" | tail -1 || true)
if [ -n "$hit" ]; then
  printf 'wall screen: %s\n' "$(printf '%s' "$hit" | sed 's/^[[:space:]│]*//; s/[[:space:]│]*$//' | cut -c1-160)"
  wall_found=1
fi
if [ -n "$SNAPSHOT" ]; then
  if [ "$("$SCRIPT_DIR/fm-quota-choose.sh" --snapshot "$SNAPSHOT" --candidate "$OWN" 2>/dev/null || true)" = none ]; then
    printf 'wall quota: %s\n' "$OWN"
    wall_found=1
  fi
fi
if [ "$wall_found" -eq 0 ]; then
  echo clear
  exit 1
fi
[ "$VERB" = apply ] || exit 0

remaining=()
for c in "${CANDIDATES[@]}"; do
  [ "$c" = "$OWN" ] || remaining+=(--candidate "$c")
done
[ "${#remaining[@]}" -gt 0 ] || die "every candidate is the worker's own $OWN; nothing to fail over to"
if [ -n "$SNAPSHOT" ]; then
  choice=$("$SCRIPT_DIR/fm-quota-choose.sh" --snapshot "$SNAPSHOT" "${remaining[@]}") \
    || die "no candidate is quota-eligible; $ID stays on $OWN"
  NEW_HARNESS=${choice%% *}
  NEW_MODEL=${choice#* }
  [ "$NEW_MODEL" != "$choice" ] || NEW_MODEL=default
else
  choice=${remaining[1]}
  NEW_HARNESS=${choice%%:*}
  NEW_MODEL=${choice#*:}
  [ "$NEW_MODEL" != "$choice" ] || NEW_MODEL=default
fi

if [ "$NEW_MODEL" = default ]; then TARGET=$NEW_HARNESS; else TARGET="$NEW_HARNESS:$NEW_MODEL"; fi
args=(--harness "$NEW_HARNESS")
[ "$NEW_MODEL" = default ] || args+=(--model "$NEW_MODEL")
if [ "$HARNESS" = opencode ] && [ "$NEW_HARNESS" = opencode ]; then
  args+=(--resume-session continue)
  how="continuing the same opencode conversation"
else
  how="starting a fresh session from the brief"
fi
note="Model wall: $OWN hit a usage limit. This task moved to $TARGET, $how. Check git status and the last commits, then carry on with the assigned task from where the work stands."
"$SCRIPT_DIR/fm-control.sh" "$ID" relaunch "${args[@]}" --note "$note" \
  || die "wall detected on $OWN but the relaunch onto $TARGET failed; reconcile through fm-control (the task record is unchanged unless it reports otherwise)"
printf 'wall failover: %s moved %s -> %s (%s)\n' "$ID" "$OWN" "$TARGET" "$how"
