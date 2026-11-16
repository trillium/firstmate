#!/usr/bin/env bash
# fm-pull.sh - firstmate's side of the pull queue: put a task in the queue store
# for one of the captain's machines to claim (bin/fm-pull-worker.sh), track it in
# a durable local record, and retire the record.
#
# Usage:
#   fm-pull.sh enqueue --task <id> --repo <logical-name> --intent <file|-> --spec <file>
#                      [--base <branch>] [--branch-prefix <prefix>] [--title <text>]
#                      [--project <dir>] [--yolo on|off]
#   fm-pull.sh status [<task-id>]
#   fm-pull.sh check <task-id>
#   fm-pull.sh land <task-id>
#   fm-pull.sh teardown <task-id> [--force]
#
# This is bin/fm-cloud.sh's counterpart for work that runs on the captain's own
# machines: nothing is launched here, the task waits in the store (the interface
# and the portable task schema are owned by bin/fm-pull-store-lib.sh) until a
# machine's worker claims it with a lease, runs headless claude on that machine's
# own login, pushes the branch to the fork, opens the PR, and reports the result
# back through the store. Delivery is therefore direct-PR to the fork.
#
# enqueue renders the portable brief (bin/fm-pull-brief.sh) into
# data/<task-id>/brief.md, composes and validates the task document, creates the
# store task, then publishes state/<task-id>.meta (backend=pull, no worktree, no
# window; pull_task and pull_repo link the store task), moves the backlog item to
# In flight with bin/fm-backlog-transition-lib.sh, and notes the queueing on the
# status log. It refuses before touching the store when the task has no backlog
# item or already has a record, and the record carries no account, token or path
# beyond the optional local project clone. --repo is a LOGICAL name: each
# machine's worker maps it to its own clone, so no url or local path is ever
# queued. Arming `check` with bin/fm-check-register.sh is Stage 2 wiring.
#
# status prints one line per pull task: the store's status, the lease holder and
# expiry (the lease visibility the store interface guarantees), the attempt
# count, and the result. It only reads the store.
#
# check <task-id> prints one line, and only when firstmate should wake: the task
# finished (PR url, with the land hand-off), failed or was cancelled (also noted
# once as a failed status line so bin/fm-reap.sh reports it), or has sat queued
# past config/pull-timeout minutes (default 240) with no machine claiming it.
# Each distinct result is reported once.
#
# land <task-id> hands the finished task's PR to bin/fm-pr-check.sh, which
# replaces the check with the ordinary merge poll; from there merge, cleanup and
# teardown are the direct-PR path.
#
# teardown <task-id> is what bin/fm-teardown.sh runs for a backend=pull task. It
# refuses unless the recorded PR is merged (--force discards the task and cancels
# it in the store when it is not yet final), then retires the records and closes
# the backlog item. Expired leases are requeued by bin/fm-pull-sweep.sh, and
# bin/fm-reap.sh clears merged records.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_DATA_OVERRIDE, FM_CONFIG_OVERRIDE
# resolve the home like the other bin/ scripts; FM_PULL_STORE names the store
# adapter. Exit: 0 ok, 1 operational failure, 2 usage error.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
PULL_STATE="$STATE/pull"

# shellcheck source=bin/fm-pull-store-lib.sh
. "$SELF_DIR/fm-pull-store-lib.sh"

die() { printf 'fm-pull: %s\n' "$*" >&2; exit 1; }
usage_die() { printf 'fm-pull: %s\n' "$*" >&2; sed -n '5,10p' "${BASH_SOURCE[0]}" >&2; exit 2; }

rec_get() {  # <file> <key>
  sed -n "s/^$2=//p" "$1" | head -n 1
}

# Libraries for the task-bound commands, as bin/fm-cloud.sh loads them.
load_task_libs() {
  [ -z "${_FM_PULL_LIBS:-}" ] || return 0
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SELF_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SELF_DIR/fm-backlog-transition-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SELF_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SELF_DIR/fm-classify-lib.sh"
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SELF_DIR/fm-pr-lib.sh"
  _FM_PULL_LIBS=1
}

# config/pull-timeout: minutes a task may sit queued before check says so.
pull_timeout_minutes() {
  local v=""
  [ ! -f "$CONFIG/pull-timeout" ] || v=$(tr -d '[:space:]' < "$CONFIG/pull-timeout")
  case "$v" in ''|*[!0-9]*) v=${FM_PULL_TIMEOUT_MINUTES:-240} ;; esac
  case "$v" in ''|*[!0-9]*) v=240 ;; esac
  printf '%s\n' "$v"
}

# The store id bound to a task record: prints it, or dies.
task_store_id() {  # <task-id>
  local task=$1 meta
  fm_pull_valid_id "$task" || usage_die "invalid task id: $task"
  meta="$STATE/$task.meta"
  [ -f "$meta" ] || die "no task record for $task"
  [ "$(rec_get "$meta" backend)" = pull ] || die "task $task is not a pull task"
  rec_get "$meta" pull_task
}

# store_meta <store-id>: print the store-owned lines (status, holder, lease, attempts,
# result); returns 1 when the store cannot be read.
store_meta() {
  local out
  out=$(fm_pull_store show "$1" 2>/dev/null) || return 1
  fm_pull_show_meta "$out"
}

cmd_enqueue() {
  local task="" repo="" intent="" spec="" base=main prefix="fm/" title="" project="" yolo=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) [ $# -ge 2 ] || usage_die "--task needs a value"; task=$2; shift 2 ;;
      --repo) [ $# -ge 2 ] || usage_die "--repo needs a value"; repo=$2; shift 2 ;;
      --intent) [ $# -ge 2 ] || usage_die "--intent needs a value"; intent=$2; shift 2 ;;
      --spec) [ $# -ge 2 ] || usage_die "--spec needs a value"; spec=$2; shift 2 ;;
      --base) [ $# -ge 2 ] || usage_die "--base needs a value"; base=$2; shift 2 ;;
      --branch-prefix) [ $# -ge 2 ] || usage_die "--branch-prefix needs a value"; prefix=$2; shift 2 ;;
      --title) [ $# -ge 2 ] || usage_die "--title needs a value"; title=$2; shift 2 ;;
      --project) [ $# -ge 2 ] || usage_die "--project needs a value"; project=$2; shift 2 ;;
      --yolo) [ $# -ge 2 ] || usage_die "--yolo needs a value"; yolo=$2; shift 2 ;;
      *) usage_die "unknown enqueue option: $1" ;;
    esac
  done
  fm_pull_valid_id "$task" || usage_die "--task must be a valid task id"
  case "$repo" in '' | *[!A-Za-z0-9._-]* | .*) usage_die "--repo must be a logical name (letters, digits, dot, dash, underscore), not a url or path" ;; esac
  [ -n "$intent" ] && [ -n "$spec" ] || usage_die "--intent and --spec are required"
  case "$yolo" in ''|on|off) ;; *) usage_die "--yolo takes on or off" ;; esac
  [ -n "$title" ] || title="Task $task"
  case "$title" in *$'\n'*) usage_die "--title must be one line" ;; esac
  load_task_libs
  [ ! -e "$STATE/$task.meta" ] && [ ! -L "$STATE/$task.meta" ] || die "task $task already has a record at $STATE/$task.meta; refusing a second enqueue"
  [ ! -e "$STATE/$task.backlog-close" ] || die "task $task has a pending backlog close; finish it before enqueueing"
  # Prove the row is transitionable BEFORE anything is queued, as fm-spawn does.
  local gate=0 row_state backlog_transition=0
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship || gate=$?
  if [ "$gate" -eq 0 ]; then
    backlog_transition=1
    if fm_backlog_row_probe "$DATA" "$task"; then
      row_state=$FM_BACKLOG_ROW_STATE
    elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      die "task $task has no backlog item in this home, so queueing it would leave work no record owns; add it first (bin/fm-tasks-axi.sh add $task '<title>') and re-run"
    else
      die "task $task's backlog item could not be read before queueing ($FM_BACKLOG_ROW_ERROR)"
    fi
    fm_backlog_row_dispatchable "$row_state" || die "backlog item $task is not dispatchable in state $row_state; refusing to enqueue"
  elif [ "$gate" -eq 2 ]; then
    die "task $task cannot be queued because its backlog is unavailable ($FM_BACKLOG_TRANSITION_ERROR)"
  fi
  if [ -z "$yolo" ]; then
    yolo=$("$SELF_DIR/fm-project-mode.sh" "$repo" 2>/dev/null | awk '{print $2}' || true)
    [ "$yolo" = on ] || yolo=off
  fi
  if [ -z "$project" ] && [ -d "$PROJECTS/$repo" ]; then project="$PROJECTS/$repo"; fi

  mkdir -p "$DATA/$task"
  local brief="$DATA/$task/brief.md" doc store_id errs rc
  # The renderer names its own refusal; its exit status (2 for bad input) is ours.
  "$SELF_DIR/fm-pull-brief.sh" --task "$task" --repo "$repo" --intent "$intent" --spec "$spec" \
    --base "$base" --branch-prefix "$prefix" > "$brief.tmp" || { rc=$?; rm -f "$brief.tmp"; rmdir "$DATA/$task" 2>/dev/null || true; exit "$rc"; }
  mv -f "$brief.tmp" "$brief"
  doc=$(fm_pull_doc_compose "$task" "$repo" "$base" "$prefix$task" "$title" "$brief")
  errs=$(fm_pull_doc_valid "$doc" 2>&1) || die "the task document is not portable: $(printf '%s' "$errs" | tr '\n' ';')"
  store_id=$(printf '%s\n' "$doc" | fm_pull_store create) || die "the queue store refused the task; nothing was recorded"
  [ -n "$store_id" ] || die "the queue store returned no id; nothing was recorded"
  printf 'queued: %s as %s in repo %s\n' "$task" "$store_id" "$repo"
  if ! bind_task "$task" "$store_id" "$repo" "$project" "$prefix$task" "$yolo" "$backlog_transition"; then
    fm_pull_store cancel "$store_id" "enqueue could not record the task locally" >/dev/null 2>&1 || true
    die "the task record for $task could not be published; the queued task $store_id was cancelled"
  fi
  printf 'task: %s (in flight; a machine claims it from the queue, check: fm-pull.sh check %s)\n' "$task" "$task"
}

# Publish the task record, move the backlog item to In flight, note the queueing.
bind_task() {  # <task> <store-id> <repo> <project> <branch> <yolo> <backlog-transition>
  local task=$1 store_id=$2 repo=$3 project=$4 branch=$5 yolo=$6 transition=$7
  local gen tmp lock
  gen="s$(date +%s).$$.$RANDOM"
  tmp="$STATE/.$task.meta.spawn.$$"
  lock=$(fm_meta_lock_path "$STATE/$task.meta") || { echo "fm-pull: cannot resolve the task record lock" >&2; return 1; }
  fm_lock_acquire_wait "$lock"
  {
    echo "endpoint_task_id=$task"
    [ -z "$project" ] || echo "project=$project"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=direct-PR"
    echo "yolo=$yolo"
    echo "branch=$branch"
    echo "model=default"
    echo "effort=default"
    echo "spawn_gen=$gen"
    echo "backend=pull"
    echo "pull_task=$store_id"
    echo "pull_repo=$repo"
    echo "pull_queued_at=$(date +%s)"
  } > "$tmp" || { fm_lock_release "$lock"; return 1; }
  if ! fm_backlog_atomic_transition publish "$tmp" "$STATE/$task.meta" "task record" "$STATE"; then
    rm -f "$tmp"; fm_lock_release "$lock"
    echo "fm-pull: task record for $task could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    return 1
  fi
  if [ "$transition" = 1 ] && ! fm_backlog_atomic_transition dispatch "$STATE/$task.meta" "$DATA" "$task" "$STATE"; then
    fm_backlog_record_remove "$STATE/$task.meta" "provisional task record" "$STATE" || true
    fm_lock_release "$lock"
    echo "fm-pull: backlog item $task could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    return 1
  fi
  fm_lock_release "$lock"
  printf 'working [at=%s]: queued for a machine to pull as %s (repo %s)\n' "$(date +%s)" "$store_id" "$repo" >> "$STATE/$task.status"
}

status_one() {  # <task-id>
  local task=$1 sid meta
  sid=$(task_store_id "$task")
  if ! meta=$(store_meta "$sid"); then
    printf 'task=%s store=%s status=unavailable\n' "$task" "$sid"; return 0
  fi
  printf 'task=%s store=%s status=%s holder=%s lease_expires=%s attempts=%s result=%s\n' \
    "$task" "$sid" "$(fm_pull_kv status "$meta")" "$(fm_pull_kv holder "$meta")" \
    "$(fm_pull_kv lease_expires "$meta")" "$(fm_pull_kv attempts "$meta")" "$(fm_pull_kv result "$meta")"
}

cmd_status() {
  local m any=0
  if [ $# -ge 1 ]; then status_one "$1"; return 0; fi
  for m in "$STATE"/*.meta; do
    [ -f "$m" ] || continue
    [ "$(rec_get "$m" backend)" = pull ] || continue
    any=1; status_one "$(basename "$m" .meta)"
  done
  [ "$any" -eq 1 ] || printf 'no pull tasks recorded\n'
}

# What the watcher would run for a pull task: print one line only when firstmate
# should wake, and never fail (a silent check is a quiet one).
cmd_check() {
  [ $# -eq 1 ] || usage_die "check needs exactly one task id"
  local task=$1 meta sid m st result sig seen age limit pr branch queued
  fm_pull_valid_id "$task" || usage_die "invalid task id: $task"
  meta="$STATE/$task.meta"
  [ -f "$meta" ] || return 0
  [ -z "$(rec_get "$meta" pr)" ] || return 0  # the PR poll owns the task now
  [ "$(rec_get "$meta" backend)" = pull ] || return 0
  sid=$(rec_get "$meta" pull_task)
  m=$(store_meta "$sid") || return 0  # store unreadable: say nothing, try again next poll
  st=$(fm_pull_kv status "$m"); result=$(fm_pull_kv result "$m")
  mkdir -p "$PULL_STATE"
  seen=""
  [ ! -f "$PULL_STATE/$task.seen" ] || seen=$(cat "$PULL_STATE/$task.seen")
  case "$st" in
    done)
      sig="done:$result"
      [ "$sig" != "$seen" ] || return 0
      printf '%s\n' "$sig" > "$PULL_STATE/$task.seen"
      pr=$(printf '%s\n' "$result" | tr ' ' '\n' | sed -n 's/^pr=//p' | head -n 1)
      branch=$(printf '%s\n' "$result" | tr ' ' '\n' | sed -n 's/^branch=//p' | head -n 1)
      printf 'pull task %s: PR %s opened from %s - hand it to the landing path with: bin/fm-pull.sh land %s\n' \
        "$task" "${pr:-unknown}" "${branch:-unknown}" "$task"
      ;;
    failed | cancelled)
      sig="$st:$result"
      [ "$sig" != "$seen" ] || return 0
      printf '%s\n' "$sig" > "$PULL_STATE/$task.seen"
      if ! tail -n 1 "$STATE/$task.status" 2>/dev/null | grep -q '^failed'; then
        printf 'failed [at=%s]: pull task %s %s: %s\n' "$(date +%s)" "$sid" "$st" "$result" >> "$STATE/$task.status"
      fi
      printf 'pull task %s: %s - %s\n' "$task" "$st" "${result:-no reason recorded}"
      ;;
    open)
      queued=$(rec_get "$meta" pull_queued_at)
      age=$(( $(date +%s) - ${queued:-$(date +%s)} ))
      limit=$(( $(pull_timeout_minutes) * 60 ))
      if [ "$age" -ge "$limit" ] && [ ! -e "$PULL_STATE/$task.stuck" ]; then
        : > "$PULL_STATE/$task.stuck"
        printf 'pull task %s: queued %s minutes and no machine has claimed it, possibly nothing is running a worker for repo %s\n' \
          "$task" "$(( age / 60 ))" "$(rec_get "$meta" pull_repo)"
      fi
      ;;
  esac
  return 0
}

cmd_land() {
  [ $# -eq 1 ] || usage_die "land needs exactly one task id"
  local task=$1 sid m result url
  load_task_libs
  sid=$(task_store_id "$task")
  m=$(store_meta "$sid") || die "cannot read the queue store"
  [ "$(fm_pull_kv status "$m")" = "done" ] || die "task $task has no finished result yet (store status: $(fm_pull_kv status "$m"))"
  result=$(fm_pull_kv result "$m")
  url=$(printf '%s\n' "$result" | tr ' ' '\n' | sed -n 's/^pr=//p' | head -n 1)
  [ -n "$url" ] || die "task $task finished without a pull request url (result: $result)"
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SELF_DIR/fm-pr-check.sh" "$task" "$url"
  printf 'landing: %s armed for merge polling\n' "$url"
}

# Retire everything a pull task owns, once its PR is merged (or --force).
cmd_teardown() {
  local task="" force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      -*) usage_die "unknown teardown option: $1" ;;
      *) [ -z "$task" ] || usage_die "teardown takes one task id"; task=$1 ;;
    esac
    shift
  done
  [ -n "$task" ] || usage_die "teardown needs a task id"
  load_task_libs
  local meta sid pr_url state_json proj lock gen args=() transition_applies=0 gate=0 st
  sid=$(task_store_id "$task")
  meta="$STATE/$task.meta"
  pr_url=$(rec_get "$meta" pr)
  if [ "$force" -ne 1 ]; then
    [ -n "$pr_url" ] || die "REFUSED: task $task has no recorded PR, so its work is not known to have landed; land it (fm-pull.sh land $task) or pass --force to discard it"
    command -v gh >/dev/null 2>&1 || die "REFUSED: gh is unavailable, so the PR state of $pr_url cannot be read"
    state_json=$(gh pr view "$pr_url" --json state -q .state 2>/dev/null) || die "REFUSED: the state of $pr_url cannot be read; nothing was changed"
    [ "$state_json" = MERGED ] || die "REFUSED: $pr_url is $state_json, not merged; nothing was changed (--force discards the task)"
  fi
  proj=$(rec_get "$meta" project)
  gen=$(rec_get "$meta" spawn_gen)
  lock=$(fm_meta_lock_path "$meta") || die "cannot resolve the task record lock"
  fm_lock_acquire_wait "$lock"
  [ -z "$pr_url" ] || args=(--pr "$pr_url")
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship || gate=$?
  if [ "$gate" -eq 0 ]; then
    transition_applies=1
    if ! fm_backlog_close_marker_write "$STATE" "$task" "$DATA" "$gen" "${args[@]+"${args[@]}"}"; then
      fm_lock_release "$lock"; die "the pending backlog close for $task could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); nothing was changed"
    fi
  elif [ "$gate" -eq 2 ]; then
    fm_lock_release "$lock"; die "backlog unavailable ($FM_BACKLOG_TRANSITION_ERROR); nothing was changed"
  fi
  # A discarded task must not be picked up later: cancel it unless it is final.
  if [ "$force" -eq 1 ]; then
    st=$(fm_pull_kv status "$(store_meta "$sid" 2>/dev/null || true)")
    case "$st" in
      open | claimed) fm_pull_store cancel "$sid" "discarded at teardown" >/dev/null 2>&1 || true ;;
    esac
  fi
  fm_pr_poll_retirement_recover_one "$STATE" "$task" "$SELF_DIR/fm-pr-poll.sh" || true
  fm_pr_poll_merge_notified_remove "$STATE" "$task" || true
  rm -f "$STATE/$task.check.sh" "$STATE/$task.check-trust" "$STATE/$task.pr-poll" \
    "$STATE/$task.pr-poll-registration" "$STATE/$task.pr-poll-retirement" "$STATE/$task.merge-authority" \
    "$PULL_STATE/$task.seen" "$PULL_STATE/$task.stuck"
  status_retire_presentation_task "$STATE" "$task" || true
  rm -rf "$STATE/$task.inbox"
  if [ "$transition_applies" -eq 1 ]; then
    if ! fm_backlog_atomic_transition close "$meta" "$(fm_backlog_close_marker_path "$STATE" "$task")" "$DATA" "$task" "$STATE" "${args[@]+"${args[@]}"}"; then
      fm_lock_release "$lock"
      die "$task is retired, but its backlog item could not be closed ($FM_BACKLOG_TRANSITION_ERROR); the pending close is recorded and the next session start retries it"
    fi
  elif ! fm_backlog_atomic_transition remove "$meta" "task record" "$STATE"; then
    fm_lock_release "$lock"
    die "$task is retired, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)"
  fi
  fm_lock_release "$lock"
  [ -z "$pr_url" ] || [ -z "$proj" ] || "$SELF_DIR/fm-fleet-sync.sh" "$proj" >/dev/null 2>&1 || true
  printf 'teardown %s complete (pull task %s retired)\n' "$task" "$sid"
}

[ $# -ge 1 ] || usage_die "missing subcommand"
sub=$1; shift
case "$sub" in
  enqueue) cmd_enqueue "$@" ;;
  status) cmd_status "$@" ;;
  check) cmd_check "$@" ;;
  land) cmd_land "$@" ;;
  teardown) cmd_teardown "$@" ;;
  -h|--help|help) sed -n '2,54p' "${BASH_SOURCE[0]}" ;;
  *) usage_die "unknown subcommand: $sub" ;;
esac
