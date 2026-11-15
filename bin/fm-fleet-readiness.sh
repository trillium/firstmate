#!/usr/bin/env bash
# fm-fleet-readiness.sh - report, per dev machine, which supported harnesses are
# installed and credentialed, and which machines are enrolled as GitHub
# self-hosted runners in the CI runner group. Presence checks only.
#
# Usage:
#   fm-fleet-readiness.sh [--org <org>] [--repo <owner/name>] [--runner-group <name>]
#                         [--local-only] [--no-runners] [--help]
#
# Flags:
#   --org <org>            GitHub organization whose runner group is queried.
#                          Default: the owner of this checkout's origin remote
#                          when it points at github.com, else a reported gap.
#   --repo <owner/name>    Only supplies the organization (its owner) when --org
#                          is absent.
#   --runner-group <name>  The runner group to inspect. Default: the group a
#                          workflow under .github/workflows names in a runs-on
#                          block (group: <name>). When neither yields a group the
#                          command reports `runner-group=gap` and every runner
#                          fact is unknown; it never guesses a group.
#   --local-only           Skip remote machines; report only this machine.
#   --no-runners           Skip the runner-enrollment half.
#   --help                 Print this header.
#
# Machines: this machine plus every distinct SSH alias in the remote records of
# data/secondmates.md (the same inventory bin/fm-on.sh and
# bin/fm-account-fingerprint.sh --fleet read; no second host list). A remote is
# probed by piping one read-only probe to `bash -s` over ssh ($FM_SSH_BIN,
# BatchMode, bounded by FM_SSH_CONNECT_TIMEOUT seconds, default 5); nothing is
# installed or copied there.
#
# The probe never launches a harness and never runs a login or auth
# subcommand. It does a PATH lookup (PATH plus ~/.local/bin, /opt/homebrew/bin,
# /usr/local/bin) and tests whether a credential file exists or an environment
# variable is non-empty in the probe's own environment. It never reads or prints
# a secret value. Credential sources per harness (file or variable; any one):
#   claude    ${CLAUDE_CONFIG_DIR:-~/.claude}/.credentials.json, CLAUDE_CODE_OAUTH_TOKEN, ANTHROPIC_API_KEY
#   codex     ~/.codex/auth.json, OPENAI_API_KEY
#   opencode  ${XDG_DATA_HOME:-~/.local/share}/opencode/auth.json
#   pi        ${PI_CODING_AGENT_DIR:-~/.pi/agent}/auth.json   (pi-signed is the same)
#   grok      ~/.grok/auth.json, XAI_API_KEY
#   kimi      ~/.kimi/credentials, KIMI_API_KEY
#   omp       ~/.omp/agent/auth.json, ~/.omp/agent/agent.db
# A credential held only in an OS keychain, or in an environment an
# interactive login adds, is invisible to this probe and reads as `no`.
#
# Runner enrollment: `gh api` (override with FM_GH_BIN) lists the org's runner
# groups, then that group's runners. Runners match machines by name,
# case-insensitively, against the machine's alias or its own `hostname -s`.
#
# Line protocol, one fact per line:
#   machine <name> reachable=yes|unknown [reason=<why>]
#   harness <machine> <harness> installed=<path>|no|unknown credential=<source>|no|unknown
#   runner-group=<name>|gap [reason=<why>]
#   runner <name> status=online|offline|unknown busy=yes|no labels=<a,b> machine=<name>|none
#   machine-no-runner <name> runner=none|unknown
#   runners=unknown reason=<why>
# An unreachable machine or failed API call is `unknown`, never `no`/`none`.
# The exit status is 0 whenever a report was produced, 2 on a usage error.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/secondmates.md"

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

ORG=
REPO=
GROUP=
LOCAL_ONLY=0
NO_RUNNERS=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --org) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; ORG=$2; shift 2 ;;
    --repo) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; REPO=$2; shift 2 ;;
    --runner-group) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; GROUP=$2; shift 2 ;;
    --local-only) LOCAL_ONLY=1; shift ;;
    --no-runners) NO_RUNNERS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'error: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-readiness.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# The probe runs on each machine. It is deliberately self-contained: it is piped
# to `bash -s`, locally and over ssh, so no Firstmate checkout is needed there.
# Output: `host <hostname -s>` then `harness <name> <path|no> <source|no>`.
write_probe() {
  cat > "$1" <<'PROBE'
PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
printf 'host %s\n' "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
cred() { # <env-var-or-file>...: print the first present source name, else no
  local s
  for s in "$@"; do
    case "$s" in
      /*) [ -e "$s" ] && { printf '%s' "$s"; return; } ;;
      *) eval "[ -n \"\${$s:-}\" ]" && { printf 'env:%s' "$s"; return; } ;;
    esac
  done
  printf 'no'
}
probe() { # <harness> <credential-source>...
  local h=$1 p
  shift
  p=$(command -v "$h" 2>/dev/null || true)
  printf 'harness %s %s %s\n' "$h" "${p:-no}" "$(cred "$@")"
}
probe claude "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY
probe codex "$HOME/.codex/auth.json" OPENAI_API_KEY
probe opencode "${XDG_DATA_HOME:-$HOME/.local/share}/opencode/auth.json"
probe pi "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/auth.json"
probe pi-signed "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/auth.json"
probe grok "$HOME/.grok/auth.json" XAI_API_KEY
probe kimi "$HOME/.kimi/credentials" KIMI_API_KEY
probe omp "$HOME/.omp/agent/auth.json" "$HOME/.omp/agent/agent.db"
PROBE
}

PROBE_FILE=$TMP/probe.sh
write_probe "$PROBE_FILE"
HARNESSES="claude codex opencode pi pi-signed grok kimi omp"

# machine_names: one `alias` per line. Local first, then distinct remote aliases.
LOCAL_NAME="${FM_SNAPSHOT_HOST:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo local)}"
MACHINES=("$LOCAL_NAME")
if [ "$LOCAL_ONLY" -eq 0 ] && [ -f "$REG" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || continue
    host=$SECONDMATE_REGISTRY_HOST
    case "$host" in ''|-*|*[!A-Za-z0-9._-]*) continue ;; esac
    seen=0
    for m in "${MACHINES[@]}"; do [ "$m" = "$host" ] && seen=1; done
    [ "$seen" -eq 1 ] || MACHINES+=("$host")
  done < "$REG"
fi

SSH_BIN=${FM_SSH_BIN:-ssh}
CONNECT_TIMEOUT=${FM_SSH_CONNECT_TIMEOUT:-5}

probe_machine() { # <index> <name>: writes $TMP/m<index>.out and .rc
  local i=$1 name=$2 rc=0
  if [ "$i" -eq 0 ]; then
    bash -s < "$PROBE_FILE" > "$TMP/m$i.out" 2> "$TMP/m$i.err" || rc=$?
  else
    fm_run_timed "$CONNECT_TIMEOUT" "$SSH_BIN" \
      -o BatchMode=yes -o "ConnectTimeout=$CONNECT_TIMEOUT" \
      -o ForwardAgent=no -o ClearAllForwardings=yes -o 'SendEnv=-*' \
      -- "$name" 'bash -s' < "$PROBE_FILE" > "$TMP/m$i.out" 2> "$TMP/m$i.err" || rc=$?
  fi
  printf '%s\n' "$rc" > "$TMP/m$i.rc"
}

pids=()
for i in "${!MACHINES[@]}"; do
  probe_machine "$i" "${MACHINES[$i]}" &
  pids+=("$!")
done
for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done

# Names each machine answers to, for runner matching (lowercased, space-joined).
declare -a MACHINE_KEYS=()
for i in "${!MACHINES[@]}"; do
  name=${MACHINES[$i]}
  rc=$(cat "$TMP/m$i.rc" 2>/dev/null || echo 1)
  host_name=
  if [ "$rc" -eq 0 ] && grep -q '^host ' "$TMP/m$i.out" 2>/dev/null; then
    host_name=$(sed -n 's/^host //p' "$TMP/m$i.out" | head -n 1)
    printf 'machine %s reachable=yes\n' "$name"
    for h in $HARNESSES; do
      line=$(awk -v h="$h" '$1=="harness" && $2==h {print; exit}' "$TMP/m$i.out")
      if [ -z "$line" ]; then
        printf 'harness %s %s installed=unknown credential=unknown\n' "$name" "$h"
        continue
      fi
      read -r _ _ h_path h_cred <<< "$line"
      printf 'harness %s %s installed=%s credential=%s\n' "$name" "$h" "$h_path" "$h_cred"
    done
  else
    reason=$(head -n 1 "$TMP/m$i.err" 2>/dev/null | tr -d '\r\n')
    [ -n "$reason" ] || reason="probe exited with code $rc"
    printf 'machine %s reachable=unknown reason=%s\n' "$name" "$reason"
    for h in $HARNESSES; do
      printf 'harness %s %s installed=unknown credential=unknown\n' "$name" "$h"
    done
  fi
  MACHINE_KEYS+=("$(printf '%s %s' "$name" "$host_name" | tr '[:upper:]' '[:lower:]')")
done

[ "$NO_RUNNERS" -eq 0 ] || exit 0

# --- Runner enrollment -------------------------------------------------------

runners_unknown() { # <reason>: every machine's enrollment is unknown
  printf 'runners=unknown reason=%s\n' "$1"
  for m in "${MACHINES[@]}"; do printf 'machine-no-runner %s runner=unknown\n' "$m"; done
  exit 0
}

# The group a workflow's runs-on block names. A concurrency group: elsewhere in
# a workflow is not a runner group, so only lines inside runs-on count.
derive_group() {
  local wf
  for wf in "$FM_ROOT"/.github/workflows/*.yml "$FM_ROOT"/.github/workflows/*.yaml; do
    [ -f "$wf" ] || continue
    awk '
      function indent(s) { match(s, /^ */); return RLENGTH }
      /^[[:space:]]*runs-on:/ {
        base = indent($0)
        if (match($0, /group:[[:space:]]*[^,} ]+/)) {
          v = substr($0, RSTART, RLENGTH); sub(/^group:[[:space:]]*/, "", v); gsub(/["\047]/, "", v); print v; exit
        }
        inro = 1; next
      }
      inro && /^[[:space:]]*$/ { next }
      inro && indent($0) <= base { inro = 0 }
      inro && /^[[:space:]]*group:/ {
        v = $0; sub(/^[[:space:]]*group:[[:space:]]*/, "", v); gsub(/["\047]/, "", v); print v; exit
      }
    ' "$wf"
  done | head -n 1
}

[ -n "$GROUP" ] || GROUP=$(derive_group)
if [ -z "$GROUP" ]; then
  printf 'runner-group=gap reason=no workflow names a runner group; pass --runner-group <name>\n'
  runners_unknown "runner group not derivable"
fi

if [ -z "$ORG" ] && [ -n "$REPO" ]; then
  case "$REPO" in */*) ORG=${REPO%%/*} ;; esac
fi
if [ -z "$ORG" ]; then
  url=$(git -C "$FM_ROOT" remote get-url origin 2>/dev/null || true)
  case "$url" in
    *github.com[:/]*) ORG=${url#*github.com[:/]}; ORG=${ORG%%/*} ;;
  esac
fi
if [ -z "$ORG" ]; then
  printf 'runner-group=%s reason=organization not derivable; pass --org <org>\n' "$GROUP"
  runners_unknown "organization not derivable"
fi

GH_BIN=${FM_GH_BIN:-gh}
if ! "$GH_BIN" api --paginate "orgs/$ORG/actions/runner-groups" > "$TMP/groups.json" 2> "$TMP/groups.err"; then
  printf 'runner-group=%s reason=runner group lookup failed\n' "$GROUP"
  runners_unknown "gh api runner-groups failed: $(head -n 1 "$TMP/groups.err" | tr -d '\r\n')"
fi
GROUP_ID=$(jq -r --arg g "$GROUP" '.runner_groups[]? | select(.name == $g) | .id' "$TMP/groups.json" 2>/dev/null | head -n 1)
if [ -z "$GROUP_ID" ]; then
  printf 'runner-group=%s reason=group not found in organization %s\n' "$GROUP" "$ORG"
  runners_unknown "runner group not found"
fi
printf 'runner-group=%s\n' "$GROUP"
if ! "$GH_BIN" api --paginate "orgs/$ORG/actions/runner-groups/$GROUP_ID/runners" > "$TMP/runners.json" 2> "$TMP/runners.err"; then
  runners_unknown "gh api runners failed: $(head -n 1 "$TMP/runners.err" | tr -d '\r\n')"
fi

matched=" "
while IFS=$'\t' read -r rname rstatus rbusy rlabels; do
  [ -n "$rname" ] || continue
  lname=$(printf '%s' "$rname" | tr '[:upper:]' '[:lower:]')
  owner=none
  for i in "${!MACHINES[@]}"; do
    for key in ${MACHINE_KEYS[$i]}; do
      if [ "$key" = "$lname" ]; then owner=${MACHINES[$i]}; matched="$matched$i "; break 2; fi
    done
  done
  case "$rstatus" in online|offline) ;; *) rstatus=unknown ;; esac
  printf 'runner %s status=%s busy=%s labels=%s machine=%s\n' "$rname" "$rstatus" "$rbusy" "$rlabels" "$owner"
done < <(jq -r '.runners[]? | [.name, .status, (if .busy then "yes" else "no" end), ([.labels[]?.name] | join(","))] | @tsv' "$TMP/runners.json")

for i in "${!MACHINES[@]}"; do
  case "$matched" in *" $i "*) continue ;; esac
  # An unreachable machine still has a known runner list to compare against, but
  # its probed hostname is unknown, so only the alias could have matched.
  if [ "$(cat "$TMP/m$i.rc" 2>/dev/null || echo 1)" -eq 0 ]; then
    printf 'machine-no-runner %s runner=none\n' "${MACHINES[$i]}"
  else
    printf 'machine-no-runner %s runner=unknown\n' "${MACHINES[$i]}"
  fi
done
