#!/usr/bin/env bash
# fm-pull-sweep.sh - the pull queue's reaper: requeue tasks whose worker died,
# bound how often a task is retried, and let bin/fm-reap.sh clear the records of
# finished work.
#
# Usage:
#   fm-pull-sweep.sh [--grace <seconds>] [--max-attempts <n>] [--no-reap]
#
# A worker that dies stops heartbeating (bin/fm-pull-worker.sh), its lease
# expires, and the task would otherwise stay claimed forever. One sweep:
#   1. store `reclaim <grace>` (bin/fm-pull-store-lib.sh owns the contract): every
#      task whose lease expired at least <grace> seconds ago goes back to open so
#      another claim can take it. <grace> is a margin past expiry so a worker that
#      merely paused is not robbed of live work; the default is
#      FM_PULL_SWEEP_GRACE, else 600 seconds (about twice the worker's default
#      300 second lease TTL). A lease is only meaningful on the replica that
#      granted it, so run the sweep beside the store, never from a machine that
#      merely reads it.
#   2. For each reclaimed task, read its attempt count. At --max-attempts
#      (default FM_PULL_MAX_ATTEMPTS, else 3) or more the task is cancelled in
#      the store ("attempts exhausted") instead of being offered again; below it
#      the task simply waits as ready for the next claim.
#   3. A reclaimed task that has a record in THIS home (state/<id>.meta with
#      pull_task=<store id>) gets one status line: working "lease expired,
#      requeued (attempt n of m)" or failed "attempts exhausted". Tasks other
#      homes queued are reclaimed in the store but get no local line.
#   4. Unless --no-reap, bin/fm-reap.sh scan --act runs for each local
#      backend=pull record, so a merged PR is torn down and a failure is
#      reported through the reaper's own refusals and wakes (its header owns the
#      classes; a pull record is never read as a dead endpoint to relaunch).
# Prints one line per reclaimed task, then the reaper's lines. Exit 0 unless the
# store cannot be read (1) or the arguments are invalid (2).
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_DATA_OVERRIDE, FM_CONFIG_OVERRIDE
# resolve the home; FM_PULL_STORE names the store adapter.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-pull-store-lib.sh
. "$SELF_DIR/fm-pull-store-lib.sh"

die() { printf 'fm-pull-sweep: %s\n' "$*" >&2; exit 1; }
usage_die() { printf 'fm-pull-sweep: %s\n' "$*" >&2; sed -n '2,5p' "${BASH_SOURCE[0]}" >&2; exit 2; }

GRACE=${FM_PULL_SWEEP_GRACE:-600}
MAX_ATTEMPTS=${FM_PULL_MAX_ATTEMPTS:-3}
REAP=1
while [ $# -gt 0 ]; do
  case "$1" in
    --grace) [ $# -ge 2 ] || usage_die "--grace needs a value"; GRACE=$2; shift 2 ;;
    --max-attempts) [ $# -ge 2 ] || usage_die "--max-attempts needs a value"; MAX_ATTEMPTS=$2; shift 2 ;;
    --no-reap) REAP=0; shift ;;
    -h | --help | help) sed -n '2,34p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) usage_die "unknown argument: $1" ;;
  esac
done
case "$GRACE$MAX_ATTEMPTS" in '' | *[!0-9]*) usage_die "--grace and --max-attempts take whole numbers" ;; esac
[ "$MAX_ATTEMPTS" -ge 1 ] || usage_die "--max-attempts must be at least 1"

# local_task_for <store-id>: the task id of this home's pull record for it, or nothing.
local_task_for() {
  local m
  for m in "$STATE"/*.meta; do
    [ -f "$m" ] || continue
    [ "$(sed -n 's/^backend=//p' "$m" | head -n 1)" = pull ] || continue
    [ "$(sed -n 's/^pull_task=//p' "$m" | head -n 1)" = "$1" ] || continue
    basename "$m" .meta
    return 0
  done
}

reclaimed=$(fm_pull_store reclaim "$GRACE") || die "the queue store could not reclaim expired leases (exit $?)"

for sid in $reclaimed; do
  meta=$(fm_pull_store show "$sid" 2>/dev/null | sed '/^--$/,$d') || meta=""
  attempts=$(fm_pull_kv attempts "$meta")
  case "$attempts" in '' | *[!0-9]*) attempts=0 ;; esac
  task=$(local_task_for "$sid" || true)
  if [ "$attempts" -ge "$MAX_ATTEMPTS" ]; then
    fm_pull_store cancel "$sid" "attempts exhausted after $attempts claims" >/dev/null 2>&1 || true
    printf 'reclaimed %s: attempts exhausted after %s claims, cancelled%s\n' "$sid" "$attempts" "${task:+ (task $task)}"
    [ -z "$task" ] || printf 'failed [at=%s]: pull task %s attempts exhausted after %s claims; every worker lost its lease\n' \
      "$(date +%s)" "$sid" "$attempts" >> "$STATE/$task.status"
  else
    printf 'reclaimed %s: lease expired, requeued (attempt %s of %s)%s\n' "$sid" "$attempts" "$MAX_ATTEMPTS" "${task:+ (task $task)}"
    [ -z "$task" ] || printf 'working [at=%s]: pull task %s lease expired, requeued (attempt %s of %s)\n' \
      "$(date +%s)" "$sid" "$attempts" "$MAX_ATTEMPTS" >> "$STATE/$task.status"
  fi
done

if [ "$REAP" -eq 1 ]; then
  for m in "$STATE"/*.meta; do
    [ -f "$m" ] || continue
    [ "$(sed -n 's/^backend=//p' "$m" | head -n 1)" = pull ] || continue
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SELF_DIR/fm-reap.sh" scan --act --task "$(basename "$m" .meta)" || true
  done
fi
