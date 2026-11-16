#!/usr/bin/env bash
# tests/pull-fake-store.sh - a directory-backed fake of the pull-queue store
# interface (bin/fm-pull-store-lib.sh owns the contract). Not a test itself:
# FM_PULL_STORE points at it. State lives under FM_PULL_FAKE_DIR, one directory
# per task (meta + doc), serialised by a mkdir lock. FM_PULL_FAKE_NOW overrides
# the clock so a test can expire a lease without sleeping.
set -u

DIR=${FM_PULL_FAKE_DIR:-}
[ -n "$DIR" ] || { echo "pull-fake-store: FM_PULL_FAKE_DIR is not set" >&2; exit 3; }
mkdir -p "$DIR" || exit 3

now() { printf '%s\n' "${FM_PULL_FAKE_NOW:-$(date +%s)}"; }
refuse() { echo "pull-fake-store: $*" >&2; exit 1; }
usage() { echo "pull-fake-store: $*" >&2; exit 2; }

LOCK="$DIR/.lock"
lock() {
  local tries=0
  until mkdir "$LOCK" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -lt 200 ] || { echo "pull-fake-store: lock busy" >&2; exit 3; }
    sleep 0.05
  done
  trap 'rmdir "$LOCK" 2>/dev/null' EXIT
}

# ids: every task id, oldest first (the ids are q1..q<seq>).
ids() {
  local n=1 max
  max=$(cat "$DIR/.seq" 2>/dev/null || echo 0)
  while [ "$n" -le "$max" ]; do
    [ ! -f "$DIR/q$n/meta" ] || printf 'q%s\n' "$n"
    n=$((n + 1))
  done
}

m_get() { sed -n "s/^$2=//p" "$DIR/$1/meta" | head -n 1; }
m_set() {  # <id> <key> <value>
  local f="$DIR/$1/meta" tmp
  tmp=$(mktemp "$DIR/.meta.XXXXXX")
  { grep -v "^$2=" "$f" || true; printf '%s=%s\n' "$2" "$3"; } > "$tmp"
  mv -f "$tmp" "$f"
}
exists() { [ -f "$DIR/$1/meta" ] || refuse "no such task: $1"; }

op=${1:-}
[ $# -ge 1 ] || usage "missing operation"
shift
case "$op" in
  create)
    lock
    n=$(cat "$DIR/.seq" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "$DIR/.seq"
    id="q$n"
    mkdir -p "$DIR/$id"
    cat > "$DIR/$id/doc"
    {
      printf 'id=%s\nstatus=open\nholder=\nlease_expires=\nheartbeat_at=\nattempts=0\nresult=\n' "$id"
    } > "$DIR/$id/meta"
    printf '%s\n' "$id"
    ;;
  ready)
    limit=${1:-0}
    c=0
    for f in $(ids); do
      [ "$(m_get "$f" status)" = open ] || continue
      printf '%s\n' "$f"
      c=$((c + 1))
      [ "$limit" -eq 0 ] || [ "$c" -lt "$limit" ] || break
    done
    ;;
  show)
    [ $# -eq 1 ] || usage "show <id>"
    exists "$1"
    cat "$DIR/$1/meta"
    echo '--'
    cat "$DIR/$1/doc"
    ;;
  claim)
    [ $# -eq 3 ] || usage "claim <id> <holder> <ttl>"
    lock; exists "$1"
    [ "$(m_get "$1" status)" = open ] || refuse "task $1 is $(m_get "$1" status), held by '$(m_get "$1" holder)'"
    exp=$(( $(now) + $3 ))
    m_set "$1" status claimed; m_set "$1" holder "$2"
    m_set "$1" lease_expires "$exp"; m_set "$1" heartbeat_at "$(now)"
    m_set "$1" attempts $(( $(m_get "$1" attempts) + 1 ))
    printf 'lease_expires=%s\n' "$exp"
    ;;
  heartbeat)
    [ $# -eq 3 ] || usage "heartbeat <id> <holder> <ttl>"
    lock; exists "$1"
    { [ "$(m_get "$1" status)" = claimed ] && [ "$(m_get "$1" holder)" = "$2" ]; } \
      || refuse "lease on $1 is not held by '$2'"
    exp=$(( $(now) + $3 ))
    m_set "$1" lease_expires "$exp"; m_set "$1" heartbeat_at "$(now)"
    printf 'lease_expires=%s\n' "$exp"
    ;;
  release)
    [ $# -ge 2 ] || usage "release <id> <holder> [reason]"
    lock; exists "$1"
    { [ "$(m_get "$1" status)" = claimed ] && [ "$(m_get "$1" holder)" = "$2" ]; } \
      || refuse "lease on $1 is not held by '$2'"
    m_set "$1" status open; m_set "$1" holder ''; m_set "$1" lease_expires ''; m_set "$1" heartbeat_at ''
    m_set "$1" result "${3:-}"
    ;;
  finish)
    [ $# -eq 4 ] || usage "finish <id> <holder> <done|failed> <result>"
    case "$3" in done | failed) ;; *) usage "finish outcome must be done or failed" ;; esac
    lock; exists "$1"
    { [ "$(m_get "$1" status)" = claimed ] && [ "$(m_get "$1" holder)" = "$2" ]; } \
      || refuse "lease on $1 is not held by '$2'"
    m_set "$1" status "$3"; m_set "$1" holder ''; m_set "$1" lease_expires ''; m_set "$1" heartbeat_at ''
    m_set "$1" result "$4"
    ;;
  cancel)
    [ $# -eq 2 ] || usage "cancel <id> <reason>"
    lock; exists "$1"
    case "$(m_get "$1" status)" in done | failed | cancelled) refuse "task $1 is already final" ;; esac
    m_set "$1" status cancelled; m_set "$1" holder ''; m_set "$1" lease_expires ''; m_set "$1" heartbeat_at ''
    m_set "$1" result "$2"
    ;;
  reclaim)
    [ $# -eq 1 ] || usage "reclaim <grace>"
    lock
    for f in $(ids); do
      [ "$(m_get "$f" status)" = claimed ] || continue
      exp=$(m_get "$f" lease_expires)
      [ -n "$exp" ] && [ $(( exp + $1 )) -le "$(now)" ] || continue
      m_set "$f" status open; m_set "$f" holder ''; m_set "$f" lease_expires ''; m_set "$f" heartbeat_at ''
      m_set "$f" result "lease expired; reclaimed"
      printf '%s\n' "$f"
    done
    ;;
  *) usage "unknown operation: $op" ;;
esac
