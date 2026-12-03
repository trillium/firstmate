#!/usr/bin/env bash
# Drives the real bin/fm-contributions.sh CLI against disposable FM homes and a fake forge (gh shim).
set -u
cd "$1"
. tests/fm-contributions-reraise.test.sh
run() { local now=$1; shift; echo "--- [$now] $*" | sed "s#$ROOT/##"; with_home "$H" env FM_CONTRIBUTIONS_NOW="$now" "$@"; echo "(exit $?)"; }
comment() { jq -n '[{id:101,user:{login:"maintainer"},author_association:"OWNER",body:"Please update the tests",html_url:"https://github.com/o/r/pull/8#issuecomment-101",created_at:"2026-09-16T08:00:00Z",updated_at:"2026-09-16T08:00:00Z"}]' > "$H/forge/comments.json"; }
ackall() { with_home "$H" env FM_CONTRIBUTIONS_NOW="$1" "$P" pending | jq -r '.[].token' | while read -r t; do with_home "$H" env FM_CONTRIBUTIONS_NOW="$1" "$P" ack delivery https://github.com/o/r/pull/8 "$t"; done; echo "acked all pending at $1"; }
P=$ROOT/bin/fm-contributions.sh

echo "=== Scenario A: REPLY_AGE set but no PR-level interval -> no PR-level reminder (legacy fallback removed)"
H=$(new_home live-a); mv "$H/config/contribution-reraise-interval" "$H/config/disabled-interval.bak"; comment
run 2026-09-16T08:01:00Z env -u FM_CONTRIBUTIONS_RERAISE_INTERVAL FM_CONTRIBUTIONS_REPLY_AGE=3600 "$P" poll
ackall 2026-09-16T08:01:00Z
run 2026-09-16T20:00:00Z env -u FM_CONTRIBUTIONS_RERAISE_INTERVAL FM_CONTRIBUTIONS_REPLY_AGE=3600 "$P" poll
echo "pending:"; with_home "$H" "$P" pending

echo; echo "=== Scenario B: interval 4h configured -> re-raise, ack snoozes from ack time, re-raise again"
H=$(new_home live-b); comment
run 2026-09-16T08:01:00Z "$P" poll
ackall 2026-09-16T08:01:00Z
run 2026-09-16T11:00:00Z "$P" poll
run 2026-09-16T12:05:00Z "$P" poll
echo "pending:"; with_home "$H" "$P" pending | jq -c '.[] | {type,source,author,age}'
ackall 2026-09-16T13:00:00Z
run 2026-09-16T16:30:00Z "$P" poll
run 2026-09-16T17:05:00Z "$P" poll

echo; echo "=== Scenario C: our reply after the comment clears it"
H=$(new_home live-c); jq -n '[{id:101,user:{login:"maintainer"},author_association:"OWNER",body:"Q",html_url:"https://github.com/o/r/pull/8#issuecomment-101",created_at:"2026-09-16T08:00:00Z",updated_at:"2026-09-16T08:00:00Z"},{id:102,user:{login:"author"},author_association:"CONTRIBUTOR",body:"A",html_url:"https://github.com/o/r/pull/8#issuecomment-102",created_at:"2026-09-16T08:30:00Z",updated_at:"2026-09-16T08:30:00Z"}]' > "$H/forge/comments.json"
run 2026-09-16T08:31:00Z "$P" poll
ackall 2026-09-16T08:31:00Z
run 2026-09-16T20:00:00Z "$P" poll
echo "pending:"; with_home "$H" "$P" pending

echo; echo "=== Scenario D: push changing PR head after the comment clears it"
H=$(new_home live-d); comment
run 2026-09-16T08:01:00Z "$P" poll
ackall 2026-09-16T08:01:00Z
printf '%s\n' "$HEAD_B" > "$H/forge/head"; printf '2026-09-16T09:00:00Z\n' > "$H/forge/committed_at"
run 2026-09-16T09:05:00Z "$P" poll
run 2026-09-16T20:00:00Z "$P" poll
echo "pending:"; with_home "$H" "$P" pending | jq -c '[.[] | select(.type=="unanswered")]'
