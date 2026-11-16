#!/usr/bin/env bash
# fm-pull-worker.sh - the small loop each of the captain's machines runs to PULL
# firstmate tasks from the queue store (bin/fm-pull-store-lib.sh owns the store
# interface and the task schema) instead of receiving them by SSH push.
#
# Usage:
#   fm-pull-worker.sh once     claim at most one ready task and carry it to a result
#   fm-pull-worker.sh drain    `once` until nothing claimable is left
#   fm-pull-worker.sh loop     `drain`, sleep FM_PULL_POLL seconds, repeat until stopped
# Exit of `once`: 0 a task was processed (its outcome is in the store), 4 idle
# (nothing claimable), 1 operational failure, 2 usage error.
#
# One task, in order:
#   1. ready, then show each candidate: a task whose logical repo has no entry in
#      this machine's repos file is skipped UNCLAIMED, so another machine can take
#      it. The first claim that wins (an atomic compare-and-swap in the store)
#      holds a lease of FM_PULL_TTL seconds.
#   2. The task document is validated (fm_pull_doc_valid); an invalid one is
#      finished failed. A task past FM_PULL_MAX_ATTEMPTS claims is finished failed.
#   3. A fresh clone of the mapped URL is made under FM_PULL_WORK_ROOT on branch
#      <branch> from origin/<base>. A commit-msg hook strips agent attribution
#      trailers (bin/fm-git-strip-ai-trailers.sh).
#   4. The agent runs headless in that clone with the portable brief. While it
#      runs this loop heartbeats the lease every FM_PULL_HEARTBEAT seconds. A
#      failed heartbeat means the lease was lost (reclaimed or cancelled): the
#      agent's whole process group is killed, nothing is pushed, and the store is
#      left alone, because another claim may already own the task.
#   5. Delivery, only when the agent exited 0 with commits on the branch, a clean
#      tracked tree and no attribution trailer: push the branch to the clone's
#      origin (the fork), open the PR, then `finish done` with
#      "pr=<url> branch=<name> head=<sha>". A timeout, a missing commit (the
#      agent's own BLOCKED line, when it wrote one, is the reason), an attribution
#      trailer or an unopened PR is `finish failed` with one reason line. Anything
#      that may be this machine's problem - a crashed agent (a machine that is
#      not logged in exits nonzero), a failed clone, a missing base branch, a
#      rejected push - is `release`d with its reason so another claim can retry,
#      and the attempt bound ends the retries.
#   The work directory is removed afterwards unless FM_PULL_KEEP_WORKDIR=1.
#
# MACHINE-LOCAL CONFIGURATION (environment; none of it is ever in a task):
#   FM_PULL_STORE        store adapter executable (required)
#   FM_PULL_WORKER       holder name in the store (default: short hostname)
#   FM_PULL_REPOS        repos file, lines "<logical-name> <clone-url>", # comments
#                        (default: <config dir>/pull-repos)
#   FM_PULL_WORK_ROOT    work directories (default: ${TMPDIR:-/tmp}/fm-pull-work)
#   FM_PULL_TTL          lease seconds (300)        FM_PULL_HEARTBEAT  (TTL/3)
#   FM_PULL_TICK         watch-loop step seconds (1)   FM_PULL_POLL  loop sleep (30)
#   FM_PULL_MAX_ATTEMPTS claims before a task is failed (3)
#   FM_PULL_AGENT_TIMEOUT agent wall-clock bound, seconds (3600)
#   FM_PULL_AGENT        agent executable. Default: `claude -p` on THIS machine's own
#                        login; no account, token or model is passed or printed.
#                        Contract: runs with the clone as its working directory,
#                        FM_PULL_BRIEF_FILE (the brief, outside the clone),
#                        FM_PULL_TASK and FM_PULL_BRANCH in its environment; its
#                        output goes to a private log, never to this loop's output;
#                        exit 0 means it finished.
#   FM_PULL_PR_OPENER    PR opener executable. Default: gh-axi against the origin's
#                        github.com slug (the fork, never its upstream). Contract:
#                        clone as working directory; FM_PULL_TASK, FM_PULL_BRANCH,
#                        FM_PULL_BASE, FM_PULL_TITLE, FM_PULL_PR_BODY_FILE in its
#                        environment; the PR url is the last line it prints.
#
# Hard rules: this script never prints or stores a token or credential, passes no
# account or model to the agent, and pushes only the task's own branch to the
# clone's origin. Operational lines go to stdout, one per event.
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
SELF_DIR="$(cd "$(dirname "$SELF")" && pwd)"
SELF="$SELF_DIR/$(basename "$SELF")"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
# shellcheck source=bin/fm-pull-store-lib.sh
. "$SELF_DIR/fm-pull-store-lib.sh"

CONFIG="${FM_CONFIG_OVERRIDE:-${FM_HOME:-$FM_ROOT}/config}"
WORKER=${FM_PULL_WORKER:-$(hostname -s 2>/dev/null || echo worker)}
TTL=${FM_PULL_TTL:-300}
HEARTBEAT=${FM_PULL_HEARTBEAT:-$((TTL / 3))}
TICK=${FM_PULL_TICK:-1}
POLL=${FM_PULL_POLL:-30}
MAX_ATTEMPTS=${FM_PULL_MAX_ATTEMPTS:-3}
AGENT_TIMEOUT=${FM_PULL_AGENT_TIMEOUT:-3600}
WORK_ROOT=${FM_PULL_WORK_ROOT:-${TMPDIR:-/tmp}/fm-pull-work}
REPOS=${FM_PULL_REPOS:-$CONFIG/pull-repos}
RETRY_SLEEP=${FM_PULL_RETRY_SLEEP:-2}

die() { printf 'fm-pull-worker: %s\n' "$*" >&2; exit 1; }
fm_pull_valid_id "$WORKER" || { printf 'fm-pull-worker: FM_PULL_WORKER must be a plain name\n' >&2; exit 2; }
usage_die() { printf 'fm-pull-worker: %s\n' "$*" >&2; sed -n '2,12p' "$SELF" >&2; exit 2; }
say() { printf 'fm-pull-worker: %s\n' "$*"; }

# --- built-in agent and PR opener (self-exec subcommands) ----------------------

# Headless claude on this machine's own login. The permission posture follows
# the home's config/claude-permission-mode exactly as bin/fm-spawn.sh reads it.
cmd_run_claude() {
  local mode="" perm='--dangerously-skip-permissions'
  [ ! -f "$CONFIG/claude-permission-mode" ] || mode=$(tr -d '[:space:]' < "$CONFIG/claude-permission-mode")
  [ "$mode" != auto ] || perm='--permission-mode auto'
  [ -n "${FM_PULL_BRIEF_FILE:-}" ] && [ -f "$FM_PULL_BRIEF_FILE" ] || die "no brief file for the agent"
  # shellcheck disable=SC2086  # $perm is one flag, or flag and value, by construction.
  exec claude -p "$(cat "$FM_PULL_BRIEF_FILE")" $perm --no-session-persistence
}

cmd_open_pr_gh() {
  local url slug out
  command -v gh-axi >/dev/null 2>&1 || die "gh-axi is not installed"
  url=$(git remote get-url origin)
  slug=$(printf '%s\n' "$url" | sed -En 's#^(https?://|ssh://)?(git@)?github\.com[:/]([^/]+/[^/]+)$#\3#p' | sed 's#\.git$##' | head -n 1)
  [ -n "$slug" ] || die "origin is not a github.com repository, so the default PR opener cannot name its base repository"
  out=$(gh-axi pr create --repo "$slug" --title "$FM_PULL_TITLE" --body-file "$FM_PULL_PR_BODY_FILE" \
    --base "$FM_PULL_BASE" --head "$FM_PULL_BRANCH") || die "pull request creation failed"
  printf '%s\n' "$out" | grep -Eo 'https://github\.com/[^ ]+/pull/[0-9]+' | tail -n 1 || die "no pull request url in the forge output"
}

# --- helpers --------------------------------------------------------------------

repo_url() {  # <logical-name>
  [ -f "$REPOS" ] || return 0
  awk -v n="$1" '$0 !~ /^[[:space:]]*#/ && $1 == n { print $2; exit }' "$REPOS"
}

# One-line, bounded, single-line text for a store result.
one_line() { printf '%s' "$*" | tr '\n\r\t' '   ' | cut -c1-300; }

# Terminal or retry transitions never abort the loop: a refused transition means
# the lease is already gone, which is not this worker's to fix.
store_finish() {  # <id> <done|failed> <result>
  if fm_pull_store finish "$1" "$WORKER" "$2" "$(one_line "$3")" >/dev/null 2>&1; then
    say "$1 $2: $(one_line "$3")"
  else
    say "$1: could not record $2 (lease no longer held)"
  fi
}
store_release() {  # <id> <reason>
  if fm_pull_store release "$1" "$WORKER" "$(one_line "$2")" >/dev/null 2>&1; then
    say "$1 released for retry: $(one_line "$2")"
  else
    say "$1: could not release (lease no longer held)"
  fi
}

kill_group() {  # <pid>: the agent runs as its own process-group leader when perl is there.
  kill -TERM -- "-$1" 2>/dev/null || kill -TERM "$1" 2>/dev/null || true
  sleep 1
  kill -KILL -- "-$1" 2>/dev/null || kill -KILL "$1" 2>/dev/null || true
}

# attribution_left <repo-dir> <range>: 0 when any commit message in the range still
# carries an agent attribution trailer. bin/fm-git-strip-ai-trailers.sh owns what
# that means: a message it would rewrite still has one, so the commit-msg hook
# did not run on it (the agent bypassed or replaced the hook).
attribution_left() {
  local repo=$1 range=$2 c tmp left=1
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-pull-msg.XXXXXX")
  for c in $(git -C "$repo" rev-list "$range"); do
    git -C "$repo" log -1 --format=%B "$c" > "$tmp"
    cp "$tmp" "$tmp.stripped"
    "$SELF_DIR/fm-git-strip-ai-trailers.sh" "$tmp.stripped" >/dev/null 2>&1 || true
    if ! cmp -s "$tmp" "$tmp.stripped"; then left=0; break; fi
  done
  rm -f "$tmp" "$tmp.stripped"
  return "$left"
}

AGENT_RC=0 AGENT_LOST=0 AGENT_TIMED_OUT=0
# run_agent <store-id> <repo-dir> <brief-file> <log> <branch> <task>: run the
# agent with the heartbeat and the wall-clock bound watched from one loop. The
# agent sees the firstmate <task> id, the store only ever sees <store-id>.
run_agent() {
  local id=$1 repo=$2 brief=$3 log=$4 branch=$5 task=$6 apid last start now
  local -a cmd
  if [ -n "${FM_PULL_AGENT:-}" ]; then cmd=("$FM_PULL_AGENT"); else cmd=("$SELF" run-claude); fi
  AGENT_RC=0 AGENT_LOST=0 AGENT_TIMED_OUT=0
  : > "$log"; chmod 600 "$log"
  if command -v perl >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # Perl, not the shell, expands $ARGV.
    ( cd "$repo" && exec env FM_PULL_BRIEF_FILE="$brief" FM_PULL_TASK="$task" FM_PULL_BRANCH="$branch" \
        perl -e 'setpgrp(0, 0); exec { $ARGV[0] } @ARGV or exit 127' -- "${cmd[@]}" ) >"$log" 2>&1 </dev/null &
  else
    ( cd "$repo" && exec env FM_PULL_BRIEF_FILE="$brief" FM_PULL_TASK="$task" FM_PULL_BRANCH="$branch" \
        "${cmd[@]}" ) >"$log" 2>&1 </dev/null &
  fi
  apid=$!
  start=$(date +%s); last=$start
  while kill -0 "$apid" 2>/dev/null; do
    sleep "$TICK"
    now=$(date +%s)
    if [ $((now - last)) -ge "$HEARTBEAT" ]; then
      if fm_pull_store heartbeat "$id" "$WORKER" "$TTL" >/dev/null 2>&1; then
        last=$now
      else
        AGENT_LOST=1; kill_group "$apid"; break
      fi
    fi
    if [ $((now - start)) -ge "$AGENT_TIMEOUT" ]; then
      AGENT_TIMED_OUT=1; kill_group "$apid"; break
    fi
  done
  wait "$apid" 2>/dev/null || AGENT_RC=$?
  return 0
}

# --- one task ---------------------------------------------------------------------

# deliver <id> <doc> <wd>: everything after the claim. Returns 0 when it recorded
# an outcome (or deliberately left the store alone after a lost lease).
deliver() {
  local id=$1 doc=$2 wd=$3
  local header task repo base branch title url repo_dir brief log hooks head count why pr_body pr_url="" try
  header=$(fm_pull_doc_header "$doc")
  task=$(fm_pull_kv task "$header")
  repo=$(fm_pull_kv repo "$header"); base=$(fm_pull_kv base "$header")
  branch=$(fm_pull_kv branch "$header"); title=$(fm_pull_kv title "$header")
  url=$(repo_url "$repo")
  repo_dir="$wd/repo"; brief="$wd/brief.md"; log="$wd/agent.log"; hooks="$wd/hooks"
  mkdir -p "$wd"
  fm_pull_doc_body "$doc" > "$brief"

  if ! git clone --quiet -- "$url" "$repo_dir" >/dev/null 2>&1; then
    store_release "$id" "clone of the mapped url for $repo failed"; return 0
  fi
  if ! git -C "$repo_dir" checkout -q -b "$branch" "origin/$base" >/dev/null 2>&1; then
    store_release "$id" "base branch $base is not on the clone's origin"; return 0
  fi
  mkdir -p "$hooks"
  printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$SELF_DIR/fm-git-strip-ai-trailers.sh" > "$hooks/commit-msg"
  chmod 755 "$hooks/commit-msg"
  git -C "$repo_dir" config core.hooksPath "$hooks"

  say "$id agent starting on $branch"
  run_agent "$id" "$repo_dir" "$brief" "$log" "$branch" "$task"
  if [ "$AGENT_LOST" -eq 1 ]; then
    say "$id lease lost; agent stopped, nothing pushed, store left alone"; return 0
  fi
  if [ "$AGENT_TIMED_OUT" -eq 1 ]; then
    store_finish "$id" failed "agent timed out after ${AGENT_TIMEOUT}s"; return 0
  fi
  if [ "$AGENT_RC" -ne 0 ]; then
    store_release "$id" "agent exited with status $AGENT_RC"; return 0
  fi
  count=$(git -C "$repo_dir" rev-list --count "origin/$base..HEAD" 2>/dev/null || echo 0)
  if [ "$count" -eq 0 ]; then
    why=$(grep -E '^BLOCKED:' "$log" | tail -n 1 || true)
    store_finish "$id" failed "${why:-agent made no commits}"; return 0
  fi
  if [ -n "$(git -C "$repo_dir" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    store_finish "$id" failed "agent left uncommitted changes to tracked files"; return 0
  fi
  if attribution_left "$repo_dir" "origin/$base..HEAD"; then
    store_finish "$id" failed "a commit message carries an agent attribution trailer"; return 0
  fi
  head=$(git -C "$repo_dir" rev-parse HEAD)
  if ! git -C "$repo_dir" push --quiet origin "refs/heads/$branch:refs/heads/$branch" >/dev/null 2>&1; then
    store_release "$id" "push of $branch to the clone's origin was rejected or failed"; return 0
  fi
  say "$id pushed $branch ($head)"
  pr_body="$wd/pr-body.md"
  printf 'Task %s, delivered by a pull-queue worker.\n' "$task" > "$pr_body"
  local -a opener
  if [ -n "${FM_PULL_PR_OPENER:-}" ]; then opener=("$FM_PULL_PR_OPENER"); else opener=("$SELF" open-pr-gh); fi
  for try in 1 2 3; do
    if pr_url=$(cd "$repo_dir" && FM_PULL_TASK="$task" FM_PULL_BRANCH="$branch" FM_PULL_BASE="$base" \
        FM_PULL_TITLE="$title" FM_PULL_PR_BODY_FILE="$pr_body" "${opener[@]}" 2>/dev/null | tail -n 1) \
        && [ -n "$pr_url" ]; then
      break
    fi
    pr_url=""
    [ "$try" -ge 3 ] || sleep "$RETRY_SLEEP"
  done
  if [ -z "$pr_url" ]; then
    store_finish "$id" failed "branch=$branch head=$head pushed, but the pull request could not be opened"; return 0
  fi
  store_finish "$id" "done" "pr=$pr_url branch=$branch head=$head"
  return 0
}

cmd_once() {
  local ids id show meta doc header repo attempts why wd claimed=""
  ids=$(fm_pull_store ready) || die "cannot read the ready list from the store"
  for id in $ids; do
    show=$(fm_pull_store show "$id" 2>/dev/null) || continue
    doc=$(fm_pull_show_doc "$show")
    header=$(fm_pull_doc_header "$doc")
    repo=$(fm_pull_kv repo "$header")
    if [ -n "$repo" ] && [ -z "$(repo_url "$repo")" ]; then
      say "$id skipped: no clone configured here for repo $repo"
      continue
    fi
    if fm_pull_store claim "$id" "$WORKER" "$TTL" >/dev/null 2>&1; then claimed=$id; break; fi
    say "$id was claimed elsewhere first"
  done
  [ -n "$claimed" ] || { say "idle: nothing claimable"; return 4; }
  id=$claimed
  say "$id claimed by $WORKER (lease ${TTL}s)"
  show=$(fm_pull_store show "$id") || { say "$id: cannot re-read the claimed task"; return 0; }
  meta=$(fm_pull_show_meta "$show"); doc=$(fm_pull_show_doc "$show")
  attempts=$(fm_pull_kv attempts "$meta")
  if [ "${attempts:-1}" -gt "$MAX_ATTEMPTS" ]; then
    store_finish "$id" failed "attempts exhausted after $((attempts - 1)) claims (last: $(fm_pull_kv result "$meta"))"; return 0
  fi
  if ! why=$(fm_pull_doc_valid "$doc" 2>&1); then
    store_finish "$id" failed "invalid task document: $(printf '%s' "$why" | head -n 1)"; return 0
  fi
  wd="$WORK_ROOT/$WORKER/$id"
  rm -rf "$wd"; ( umask 077; mkdir -p "$wd" )
  deliver "$id" "$doc" "$wd"
  [ "${FM_PULL_KEEP_WORKDIR:-0}" = 1 ] || rm -rf "$wd"
  return 0
}

cmd_drain() {
  local rc
  while :; do
    rc=0; cmd_once || rc=$?
    [ "$rc" -eq 0 ] || return 0
  done
}

cmd_loop() {
  trap 'say "stopping"; exit 0' TERM INT
  while :; do
    cmd_drain
    sleep "$POLL"
  done
}

[ $# -ge 1 ] || usage_die "missing subcommand"
sub=$1; shift
case "$sub" in
  once) [ $# -eq 0 ] || usage_die "once takes no arguments"; cmd_once ;;
  drain) cmd_drain ;;
  loop) cmd_loop ;;
  run-claude) cmd_run_claude ;;
  open-pr-gh) cmd_open_pr_gh ;;
  -h | --help | help) sed -n '2,12p' "$SELF" ;;
  *) usage_die "unknown subcommand: $sub" ;;
esac
