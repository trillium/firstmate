#!/usr/bin/env bash
# fm-pull-store-lib.sh - the pull-queue store interface and the portable task
# schema (one owner).
#
# WHY. Pull-queue Stage 1 lets the captain's own machines PULL firstmate tasks
# from a shared queue instead of receiving them by SSH push. The queue is a
# bead-style store; the real store is not on every host, so every consumer here
# (bin/fm-pull.sh, bin/fm-pull-worker.sh, bin/fm-pull-sweep.sh) talks to it only
# through the interface below, and tests run the same code against a fake
# (tests/pull-fake-store.sh). bin/fm-lint.sh's backend-purity check bans direct
# Beads CLI calls in bin/, so a real adapter is an executable OUTSIDE core bin/
# that implements these operations. tests/fm-pull-store.test.sh is the contract
# suite: point FM_PULL_STORE at an adapter and it exercises it unchanged.
#
# STORE INTERFACE. FM_PULL_STORE names an executable; fm_pull_store <op> [args]
# runs it. Nine operations, line-oriented, no JSON:
#   create                    task document on stdin; prints the new store id;
#                             the task starts status=open.
#   ready [<limit>]           ids of claimable tasks, oldest first, one per line:
#                             open, unclaimed, unblocked, not held.
#   show <id>                 key=value lines, then a line "--", then the task
#                             document. Keys: id status holder lease_expires
#                             heartbeat_at attempts result. status is one of
#                             open claimed done failed cancelled. holder,
#                             lease_expires (epoch seconds) and heartbeat_at are
#                             empty unless status=claimed - this is the LEASE
#                             VISIBILITY every reader (worker, sweeper, check)
#                             relies on.
#   claim <id> <holder> <ttl> atomic compare-and-swap open -> claimed with a
#                             lease of <ttl> seconds; bumps attempts; prints
#                             lease_expires=<epoch>. Exit 1 when the task is
#                             not open (someone else holds it, or it is final).
#   heartbeat <id> <holder> <ttl>
#                             owner-only lease extension; prints
#                             lease_expires=<epoch>. Exit 1 once the lease was
#                             lost (reclaimed, finished, cancelled, other
#                             holder), which tells the worker to stop.
#   release <id> <holder> [<reason>]
#                             owner-only compare-and-swap claimed -> open.
#   finish <id> <holder> <done|failed> <result>
#                             owner-only terminal transition; <result> is one
#                             line (done: "pr=<url> branch=<name> head=<sha>").
#   cancel <id> <reason>      terminal, owner-free: status=cancelled, result is
#                             the reason. Used by the sweeper and teardown.
#   reclaim <grace>           every claimed task whose lease expired at least
#                             <grace> seconds ago goes back to open (holder and
#                             lease cleared, attempts kept); prints the ids.
#                             Leases are meaningful only on the replica that
#                             granted them, so the adapter reclaims only leases
#                             it granted and the sweeper runs beside the store.
# Exit codes: 0 ok, 1 refused (not claimable, not the holder, unknown id),
# 2 usage, 3 store unavailable. stderr carries one human line per refusal.
#
# TASK DOCUMENT. header lines key=value, one blank line, then the portable brief
# (bin/fm-pull-brief.sh). The header key set is CLOSED:
#   schema=fm-pull-task/1  task=<id>  kind=ship  repo=<logical-name>
#   base=<branch>  branch=<branch>  delivery=pr  title=<one line>
# repo is a LOGICAL name each machine maps to its own clone URL (the worker's
# repos file), so the document carries no account, token, model pin, effort,
# host, or absolute/local path anywhere, header or brief. fm_pull_doc_valid
# enforces that: unknown header keys, absolute or home paths, URL credentials,
# ssh-style remotes, and token-shaped strings are refused, never scrubbed.
#
# Sourced, never executed. No side effects on source. set -u / set -e safe.

FM_PULL_DOC_SCHEMA='fm-pull-task/1'
FM_PULL_DOC_KEYS='schema task kind repo base branch delivery title'

# fm_pull_store <op> [args...]: run the configured adapter. Exit 3 when no
# adapter is configured or it is not executable.
fm_pull_store() {
  if [ -z "${FM_PULL_STORE:-}" ] || [ ! -x "$FM_PULL_STORE" ]; then
    echo "fm-pull: no usable store adapter (FM_PULL_STORE='${FM_PULL_STORE:-}')" >&2
    return 3
  fi
  "$FM_PULL_STORE" "$@"
}

# fm_pull_valid_id <id>: safe to embed in a filename, branch, and brief.
fm_pull_valid_id() {
  case "${1:-}" in
    '' | *[!A-Za-z0-9._-]* | .*) return 1 ;;
    *) return 0 ;;
  esac
}

# fm_pull_kv <key> <text>: the value of the first key=value line of <text>.
fm_pull_kv() {
  printf '%s\n' "$2" | sed -n "s/^$1=//p" | head -n 1
}

# fm_pull_show_meta <show-output>: the store-owned lines, before the "--" line.
fm_pull_show_meta() {
  printf '%s\n' "$1" | sed '/^--$/,$d'
}

# fm_pull_show_doc <show-output>: the task document, after the first "--" line.
fm_pull_show_doc() {
  printf '%s\n' "$1" | sed '1,/^--$/d'
}

# fm_pull_doc_header <doc>: the header lines (up to the first blank line).
fm_pull_doc_header() {
  printf '%s\n' "$1" | sed '/^$/,$d'
}

# fm_pull_doc_body <doc>: everything after the first blank line.
fm_pull_doc_body() {
  printf '%s\n' "$1" | sed '1,/^$/d'
}

# fm_pull_doc_compose <task> <repo> <base> <branch> <title> <brief-file>:
# print a task document. Validation is the caller's next step, so a refusal
# names the offending content rather than hiding behind a builder.
fm_pull_doc_compose() {
  printf 'schema=%s\ntask=%s\nkind=ship\nrepo=%s\nbase=%s\nbranch=%s\ndelivery=pr\ntitle=%s\n\n' \
    "$FM_PULL_DOC_SCHEMA" "$1" "$2" "$3" "$4" "$5"
  cat "$6"
}

# Patterns a portable document must never contain (grep -E, one per line).
# Absolute or home paths: a path-ish token that starts at a word boundary, so
# repo-relative paths such as bin/home/x or src/usr/lib stay legal.
FM_PULL_PATH_RE='(^|[^A-Za-z0-9._~/-])(/(Users|home|private|tmp|var|opt|etc|usr|nix|root|mnt|Volumes|srv|run|Library)(/|$)|~/|[A-Za-z]:[\\])'
# URL credentials and ssh-style remotes name an account.
FM_PULL_ACCOUNT_RE='://[^/[:space:]]*@|(^|[[:space:]])[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._/-]'
# Token-shaped strings.
FM_PULL_TOKEN_RE='gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|[Bb]earer [A-Za-z0-9._~+/=-]{20,}'

# fm_pull_doc_valid <doc>: 0 when the document is a portable pull task; else
# one "refused: ..." line per problem on stderr and 1.
fm_pull_doc_valid() {
  local doc=$1 header line key val bad=0 k
  header=$(fm_pull_doc_header "$doc")
  [ "$(printf '%s\n' "$header" | head -n 1)" = "schema=$FM_PULL_DOC_SCHEMA" ] \
    || { echo "refused: first line must be schema=$FM_PULL_DOC_SCHEMA" >&2; return 1; }
  while IFS= read -r line; do
    case "$line" in
      *=*) key=${line%%=*}; val=${line#*=} ;;
      *) echo "refused: header line without key=value" >&2; bad=1; continue ;;
    esac
    case " $FM_PULL_DOC_KEYS " in
      *" $key "*) ;;
      *) echo "refused: header key '$key' is not part of the portable schema (no account, token, model, host or path fields)" >&2; bad=1; continue ;;
    esac
    [ -n "$val" ] || { echo "refused: header key '$key' is empty" >&2; bad=1; }
  done <<< "$header"
  for k in task kind repo base branch delivery title; do
    [ -n "$(fm_pull_kv "$k" "$header")" ] || { echo "refused: header key '$k' is missing" >&2; bad=1; }
  done
  fm_pull_valid_id "$(fm_pull_kv task "$header")" || { echo "refused: task is not a valid id" >&2; bad=1; }
  case "$(fm_pull_kv repo "$header")" in
    '' | *[!A-Za-z0-9._-]* | .*) echo "refused: repo must be a logical name (letters, digits, dot, dash, underscore), not a URL or path" >&2; bad=1 ;;
  esac
  [ "$(fm_pull_kv kind "$header")" = ship ] || { echo "refused: kind must be ship" >&2; bad=1; }
  [ "$(fm_pull_kv delivery "$header")" = pr ] || { echo "refused: delivery must be pr" >&2; bad=1; }
  for k in base branch; do
    case "$(fm_pull_kv "$k" "$header")" in
      /* | *..* | *[!A-Za-z0-9._/-]*) echo "refused: $k is not a plain branch name" >&2; bad=1 ;;
    esac
  done
  [ -n "$(fm_pull_doc_body "$doc" | tr -d '[:space:]')" ] || { echo "refused: the brief body is empty" >&2; bad=1; }
  if printf '%s\n' "$doc" | grep -Eq "$FM_PULL_PATH_RE"; then
    echo "refused: the document contains an absolute or home path; use repo-relative paths only" >&2; bad=1
  fi
  if printf '%s\n' "$doc" | grep -Eq "$FM_PULL_ACCOUNT_RE"; then
    echo "refused: the document contains a URL credential or ssh-style remote (an account)" >&2; bad=1
  fi
  if printf '%s\n' "$doc" | grep -Eq "$FM_PULL_TOKEN_RE"; then
    echo "refused: the document contains a token-shaped string" >&2; bad=1
  fi
  return "$bad"
}
