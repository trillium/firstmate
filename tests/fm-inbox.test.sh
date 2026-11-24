#!/usr/bin/env bash
# tests/fm-inbox.test.sh - captain inbox capture, receipts, replies, readiness.
#
# Covers the durable order contract: request-id idempotency, the crash window
# between save and announce, saved-but-unannounced repair, the unknown
# announced state of notes that predate the marker, bounded receipts JSON with
# omission disclosure, the reply cursor's strict order, and the readiness
# projection's model-aware verdict and unknown path. Human note/list/drain
# behaviour stays unchanged when the new flags are omitted. The opt-in shared
# captain inbox is proven against a local bare repository: byte-identical
# behaviour when off, mirroring, claim, double-claim refusal under a real race,
# handled as a commit, and retry after the repository was unreachable.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox)
# The shared captain inbox is opt-in; an operator's own setting must not leak in.
unset FM_INBOX_SHARED_REPO FM_INBOX_SHARED_PEER FM_INBOX_SHARED_TIMEOUT_SECS
INBOX_BIN="$ROOT/bin/fm-inbox.sh"
LOCK_BIN="$ROOT/bin/fm-lock.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_inbox() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" "$@"
}

run_lock() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$LOCK_BIN" "$@"
}

json_get() {
  python3 -c 'import json,sys
v=json.load(sys.stdin)
for k in sys.argv[1:]:
    if isinstance(v, list) and k.lstrip("-").isdigit():
        v=v[int(k)]
    else:
        v=v[k]
print(v)' "$@"
}

count_notes() {
  find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '
}

count_wakes() {
  if [ -f "$1/state/.wake-queue" ]; then
    grep -c 'inbox:' "$1/state/.wake-queue" || true
  else
    printf '0\n'
  fi
}

# --- human note path is unchanged without the new flags ---------------------

home=$(make_home human)
out=$(run_inbox "$home" note "hello from the terminal") \
  || fail "plain note should succeed"
assert_contains "$out" "queued " "plain note should print queued <id>"
assert_contains "$out" "firstmate will pick this up at its next check." \
  "plain note should keep its human announcement line"
assert_equals "1" "$(count_notes "$home")" "plain note should write one record"
assert_equals "1" "$(count_wakes "$home")" "plain note should append one wake"
list_out=$(run_inbox "$home" list) || fail "list should succeed"
assert_contains "$list_out" "hello from the terminal" "list should show the body"
pass "plain note, list, and wake stay on the historical human path"

# A saved note whose wake fails still exits 1 for callers that omit the new flags.
isolated="$TMP_ROOT/isolated"
mkdir -p "$isolated/bin"
cp "$INBOX_BIN" "$isolated/bin/fm-inbox.sh"
chmod +x "$isolated/bin/fm-inbox.sh"
home=$(make_home human-wake-fail)
set +e
fail_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note "saved but not announced" 2>&1)
fail_code=$?
set -e
expect_code 1 "$fail_code" "plain note still exits 1 when announcement fails"
assert_equals "1" "$(count_notes "$home")" \
  "plain note is saved even when announcement fails"
assert_contains "$fail_out" "queued " "plain note still prints queued before the failure"
assert_contains "$fail_out" "NOT woken" "plain note still reports the wake failure"
pass "plain note keeps exit 1 for a saved-but-unannounced failure"

# --- duplicate request id returns the original identity ---------------------

home=$(make_home idempotent)
body=$'line one\nline two\n'
first=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "first request-id note should succeed"
first_id=$(printf '%s' "$first" | json_get id)
assert_equals "created" "$(printf '%s' "$first" | json_get outcome)" \
  "first submission is created"
assert_equals "True" "$(printf '%s' "$first" | json_get saved)" \
  "first submission is saved"
assert_equals "True" "$(printf '%s' "$first" | json_get announced)" \
  "first submission is announced"
assert_equals "req-1" "$(printf '%s' "$first" | json_get request_id)" \
  "receipt carries the request id"

second=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "replay of the same request id should succeed"
assert_equals "replay" "$(printf '%s' "$second" | json_get outcome)" \
  "repeat request id is a replay, not a second create"
assert_equals "$first_id" "$(printf '%s' "$second" | json_get id)" \
  "replay returns the original note id"
assert_equals "1" "$(count_notes "$home")" \
  "the same request id must not create a second note"
assert_equals "1" "$(count_wakes "$home")" \
  "replay of an already-announced note must not append a second wake"
replay_human=$(run_inbox "$home" note --request-id req-1 "line one") \
  || fail "human replay should succeed"
assert_contains "$replay_human" "replay $first_id" \
  "human replay is distinguishable from queued"
assert_equals "1" "$(count_notes "$home")" "human replay still does not duplicate"
pass "the same request id returns the original note as a distinguishable replay"

# --- crash window: reservation exists, note not yet published ---------------

home=$(make_home crash-reserve)
mkdir -p "$home/state/inbox/.requests"
crash_id="1700000000-crashwin"
printf '%s\n' "$crash_id" > "$home/state/inbox/.requests/crash-rid"
assert_absent "$home/state/inbox/$crash_id.note" \
  "fixture starts with a reservation and no published note"
crash_out=$(run_inbox "$home" note --request-id crash-rid --json "recover me") \
  || fail "retry after a reservation-only crash should complete the original note"
assert_equals "replay" "$(printf '%s' "$crash_out" | json_get outcome)" \
  "completing a reserved request id is a replay of that request"
assert_equals "$crash_id" "$(printf '%s' "$crash_out" | json_get id)" \
  "the reserved note id is reused"
assert_present "$home/state/inbox/$crash_id.note" \
  "the retry publishes the reserved note rather than minting a new id"
assert_equals "1" "$(count_notes "$home")" \
  "crash-window retry leaves exactly one note"
assert_grep "recover me" "$home/state/inbox/$crash_id.note" \
  "the completed note carries the caller's body"
pass "a crash between recording the request id and publishing the note reuses the original id"

# --- saved-but-unannounced, then repair without a second note ---------------

home=$(make_home announce-fail)
set +e
saved_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
saved_code=$?
set -e
expect_code 3 "$saved_code" "request-id note exits 3 when saved but not announced"
assert_equals "created" "$(printf '%s' "$saved_out" | json_get outcome)" \
  "first isolated submit is created"
assert_equals "True" "$(printf '%s' "$saved_out" | json_get saved)" \
  "isolated submit saved the note"
assert_equals "False" "$(printf '%s' "$saved_out" | json_get announced)" \
  "isolated submit could not announce"
saved_id=$(printf '%s' "$saved_out" | json_get id)
assert_equals "1" "$(count_notes "$home")" "isolated submit wrote one note"
assert_equals "0" "$(count_wakes "$home")" "isolated submit wrote no wake"

set +e
replay_fail=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
replay_fail_code=$?
set -e
expect_code 3 "$replay_fail_code" "replay while still unannounced also exits 3"
assert_equals "replay" "$(printf '%s' "$replay_fail" | json_get outcome)" \
  "retry with the same request id is a replay"
assert_equals "$saved_id" "$(printf '%s' "$replay_fail" | json_get id)" \
  "unannounced retry keeps the original id"
assert_equals "1" "$(count_notes "$home")" \
  "unannounced retry must not create a second note"

repair=$(run_inbox "$home" note --request-id repair-1 --json "please announce") \
  || fail "replay with a working announcer should repair the wake"
assert_equals "replay" "$(printf '%s' "$repair" | json_get outcome)" \
  "repair is still a replay"
assert_equals "True" "$(printf '%s' "$repair" | json_get announced)" \
  "repair announces the existing note"
assert_equals "$saved_id" "$(printf '%s' "$repair" | json_get id)" \
  "repair keeps the original id"
assert_equals "1" "$(count_notes "$home")" "repair does not create a second note"
assert_equals "1" "$(count_wakes "$home")" "repair appends exactly one wake"

already=$(run_inbox "$home" announce --json "$saved_id") \
  || fail "announce of an already-announced note should succeed"
assert_equals "replay" "$(printf '%s' "$already" | json_get outcome)" \
  "second announce is already-announced"
assert_equals "1" "$(count_wakes "$home")" \
  "already-announced must not append another wake"
home=$(make_home announce-repair)
set +e
unannounced=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-2 --json "announce me" 2>/dev/null)
set -e
unannounced_id=$(printf '%s' "$unannounced" | json_get id)
assert_equals "0" "$(count_wakes "$home")" "the isolated submit wrote no wake"
repaired=$(run_inbox "$home" announce "$unannounced_id") \
  || fail "announce should repair a note this version saved but could not announce"
assert_contains "$repaired" "announced $unannounced_id" "the repair reports the announcement"
assert_equals "1" "$(count_wakes "$home")" "repairing appends exactly one wake"
pass "saved-but-unannounced notes are repairable without creating a second note"

# A note firstmate already acknowledged needs no wake, so neither the repair
# path nor a request-id replay appends one.
home=$(make_home announce-acked)
set +e
acked=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id acked-1 --json "drained before repair" 2>/dev/null)
set -e
acked_id=$(printf '%s' "$acked" | json_get id)
run_inbox "$home" drain --ack "$acked_id" >/dev/null || fail "drain --ack failed"
acked_repair=$(run_inbox "$home" announce --json "$acked_id") \
  || fail "announce of an acknowledged note should succeed without waking"
assert_equals "True" "$(printf '%s' "$acked_repair" | json_get acknowledged)" \
  "announce reports the note as already acknowledged"
assert_equals "False" "$(printf '%s' "$acked_repair" | json_get announced)" \
  "announce does not claim a wake it never appended"
acked_human=$(run_inbox "$home" announce "$acked_id") \
  || fail "human announce of an acknowledged note should succeed"
assert_contains "$acked_human" "already-acknowledged $acked_id" \
  "human announce names the acknowledgement"
acked_replay=$(run_inbox "$home" note --request-id acked-1 --json "drained before repair") \
  || fail "replay of an acknowledged note should exit 0"
assert_equals "replay" "$(printf '%s' "$acked_replay" | json_get outcome)" \
  "retry of an acknowledged note is a replay"
assert_equals "True" "$(printf '%s' "$acked_replay" | json_get acknowledged)" \
  "replay reports the note as already acknowledged"
assert_equals "0" "$(count_wakes "$home")" \
  "an acknowledged note never gets a repair wake"
pass "repair and replay do not wake firstmate for an already-acknowledged note"

# --- bounded receipts JSON, omission disclosure, reply cursor ---------------

json_len() {  # <key>
  python3 -c 'import json,sys; print(len(json.load(sys.stdin)[sys.argv[1]]))' "$1"
}

home=$(make_home receipts)
ids=""
i=0
while [ "$i" -lt 21 ]; do
  ids="$ids $(run_inbox "$home" note --request-id "bulk-$i" "bulk body $i" \
    | sed -n 's/^queued //p')"
  i=$((i + 1))
done

receipts=$(run_inbox "$home" receipts) || fail "receipts should succeed"
assert_equals "fm-inbox-receipts.v1" "$(printf '%s' "$receipts" | json_get schema)" \
  "receipts use the receipts schema"
assert_equals "20" "$(printf '%s' "$receipts" | json_len pending)" \
  "pending list is bounded without a reveal flag"
assert_contains "$receipts" "pending notes omitted by bound: 1" \
  "receipts disclose how many pending notes they omitted"
assert_contains "$receipts" "pass --all-pending" \
  "omission names the flag that reveals pending notes"
assert_contains "$receipts" '"acknowledged":false' "pending notes are not acknowledged"

all_receipts=$(run_inbox "$home" receipts --all-pending) \
  || fail "unbounded receipts should succeed"
assert_equals "21" "$(printf '%s' "$all_receipts" | json_len pending)" \
  "--all-pending reveals every pending note"
assert_equals "[]" "$(printf '%s' "$all_receipts" | python3 -c 'import json,sys; print(json.load(sys.stdin)["omitted"])')" \
  "revealing every row leaves omitted empty"

# shellcheck disable=SC2086 # deliberate word splitting: one id per --ack arg.
run_inbox "$home" drain --ack $ids >/dev/null || fail "drain --ack of the bulk notes failed"
handled_receipts=$(run_inbox "$home" receipts) || fail "receipts after drain should succeed"
assert_equals "20" "$(printf '%s' "$handled_receipts" | json_len handled)" \
  "handled list is bounded without a reveal flag"
assert_contains "$handled_receipts" "handled notes omitted by bound: 1" \
  "receipts disclose how many handled notes they omitted"
assert_contains "$handled_receipts" "pass --all-handled" \
  "omission names the flag that reveals handled notes"
assert_equals "21" "$(run_inbox "$home" receipts --all-handled | json_len handled)" \
  "--all-handled reveals every handled note"
assert_contains "$handled_receipts" '"acknowledged":true' "handled notes are acknowledged"
pass "receipts JSON is bounded by fixed bounds and discloses what it omitted"

# A note written before this home tracked announcement markers already appended
# its own wake, and nothing proves that, so receipts say unknown rather than
# false and the repair path refuses it instead of appending a second wake.
home=$(make_home preexisting)
run_inbox "$home" note "establish the inbox" >/dev/null || fail "seed note failed"
legacy="1700000000-legacy"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\n--\nfrom before the marker\n' \
  "$legacy" > "$home/state/inbox/$legacy.note"
legacy_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
rows={r["id"]: r["announced"] for r in json.load(sys.stdin)["pending"]}
print(json.dumps(rows[sys.argv[1]]))' "$legacy")
assert_equals "null" "$legacy_announced" \
  "a note that predates the marker reports announced as unknown, not false"
fresh_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.dumps([r["announced"] for r in json.load(sys.stdin)["pending"] if r["id"] != sys.argv[1]]))' "$legacy")
assert_equals "[true]" "$fresh_announced" \
  "a note this version wrote still reports a definite announced state"
before_wakes=$(count_wakes "$home")
set +e
legacy_out=$(run_inbox "$home" announce "$legacy" 2>&1)
legacy_code=$?
set -e
expect_code 1 "$legacy_code" "announcing a note with an unknown announced state is refused"
assert_contains "$legacy_out" "UNKNOWN" "the refusal says the announced state is unknown"
assert_equals "$before_wakes" "$(count_wakes "$home")" \
  "the refused repair must not append a second wake"
pass "notes that predate the announcement marker are unknown, not re-announced"

# Reply cursor: replies recorded within the same second are both readable, in
# recording order, even when the later note id sorts below the earlier one.
home=$(make_home cursor)
mkdir -p "$home/state/inbox"
later="1700000000-aaaaaa"
earlier="1700000000-zzzzzz"
for nid in "$earlier" "$later"; do
  printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder %s\n' \
    "$nid" "$nid" > "$home/state/inbox/$nid.note"
done
run_inbox "$home" reply "$earlier" "answer one" >/dev/null || fail "first reply failed"
run_inbox "$home" reply "$later" "answer two" >/dev/null || fail "second reply failed"
replies=$(run_inbox "$home" receipts --all-replies) || fail "receipts with replies should succeed"
assert_equals "2" "$(printf '%s' "$replies" | json_len replies)" \
  "both replies appear without a cursor"
order=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(" ".join(r["id"] for r in json.load(sys.stdin)["replies"]))')
assert_equals "$earlier $later" "$order" "replies are ordered by when they were recorded"
first_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["replies"][0]["cursor"])')
after=$(run_inbox "$home" receipts --all-replies --after "$first_cursor") \
  || fail "receipts --after should succeed"
assert_equals "1" "$(printf '%s' "$after" | json_len replies)" \
  "--after returns only replies recorded later"
after_id=$(printf '%s' "$after" | python3 -c 'import json,sys; print(json.load(sys.stdin)["replies"][0]["id"])')
assert_equals "$later" "$after_id" \
  "a same-second reply recorded after the cursor is still delivered"

set +e
conflict=$(run_inbox "$home" reply "$earlier" "answer one" 2>&1)
conflict_code=$?
set -e
expect_code 1 "$conflict_code" "a second reply for the same note is refused"
assert_contains "$conflict" "already recorded" "the refusal names the existing record"
pass "the reply channel is durable and its cursor is a strict order"

# A lost sequence counter must not move the cursor backwards: the next reply
# still sorts after every reply a client has already read.
lost_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["reply_cursor"])')
rm -f "$home/state/inbox/.replies/.seq"
third="1700000000-mmmmmm"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder three\n' \
  "$third" > "$home/state/inbox/$third.note"
run_inbox "$home" reply "$third" "answer three" >/dev/null || fail "third reply failed"
after_lost=$(run_inbox "$home" receipts --after "$lost_cursor") \
  || fail "receipts after a lost counter should succeed"
assert_equals "$third" "$(printf '%s' "$after_lost" | json_get replies 0 id)" \
  "a reply recorded after the counter was lost is still after the client cursor"
pass "the reply cursor never goes backwards when the sequence counter is lost"

# A reply without a valid sequence is malformed: it gets no invented position
# and receipts say so instead of silently ordering it.
home=$(make_home malformed-reply)
mkdir -p "$home/state/inbox/.replies"
bad="1700000000-badseq"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder\n' \
  "$bad" > "$home/state/inbox/$bad.note"
printf 'id=%s\nat=2026-01-01T00:00:00Z\n--\nno sequence here\n' \
  "$bad" >"$home/state/inbox/.replies/$bad"
malformed=$(run_inbox "$home" receipts) || fail "receipts with a malformed reply should succeed"
assert_equals "0" "$(printf '%s' "$malformed" | json_len replies)" \
  "a reply without a sequence is not placed in the reply stream"
assert_contains "$malformed" "malformed replies without a valid sequence: 1 ($bad)" \
  "receipts name the malformed reply"
pass "a reply without a valid sequence is reported as malformed"

# One undecodable note must not fail the whole receipts view.
home=$(make_home non-utf8)
run_inbox "$home" note "readable note" >/dev/null || fail "seed note failed"
printf 'id=1700000000-binary\nat=2026-01-01T00:00:00Z\nsource=text\n--\n\377\376 bytes\n' \
  > "$home/state/inbox/1700000000-binary.note"
binary=$(run_inbox "$home" receipts) || fail "receipts must survive a non-UTF-8 note"
assert_equals "2" "$(printf '%s' "$binary" | json_len pending)" \
  "the undecodable note and the readable note are both listed"
pass "a non-UTF-8 note does not break the receipts view"

# --- readiness projection, including unknown -------------------------------

home=$(make_home ready-free)
ready=$(run_inbox "$home" ready) || fail "ready should succeed with no lock"
assert_equals "fm-primary-ready.v1" "$(printf '%s' "$ready" | json_get schema)" \
  "ready uses the readiness schema"
assert_equals "free" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "no lock file is free, not live"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a free lock cannot receive work"
assert_equals "present" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["posture"]["state"])')" \
  "no away flag is present posture"

# A live non-harness pid in the lock file must not be treated as a live primary.
home=$(make_home ready-unknown)
printf '%s\n' "$$" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for an unclassified pid"
lock_state=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')
assert_equals "unknown" "$lock_state" \
  "a live process that is not a verified harness is unknown, not held"
live=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["live_harness"])')
assert_equals "False" "$live" "a bash test pid is not a live harness"
can=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')
[ "$can" = "False" ] || [ "$can" = "unknown" ] \
  || fail "unknown lock must not claim can_receive true (got $can)"

human_lock=$(run_lock "$home" status) || fail "lock status should succeed"
assert_contains "$human_lock" "stale (pid $$ dead or not a harness)" \
  "human lock status keeps its historical stale wording"

# Dead pid is stale, not held.
home=$(make_home ready-stale)
printf '%s\n' "999999" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a dead pid"
assert_equals "stale" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a dead recorded pid is stale"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a stale lock cannot receive work"

# Existence of a pane-like leftover must not become liveness: unreadable lock.
home=$(make_home ready-unreadable)
mkdir -p "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a directory lock"
assert_equals "unreadable" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a non-file lock is unreadable rather than held"
# A Claude primary mid-turn runs no watcher process - its watcher is armed at
# turn end - so the model-aware supervision verdict, not the pid-strict watcher
# check, owns whether the wake will be drained.
home=$(make_home ready-midturn)
touch "$home/state/.last-watcher-beat"
midturn=$(FM_SUPERVISION_MODEL=autoarm run_inbox "$home" ready) \
  || fail "ready should succeed for a mid-turn autoarm primary"
assert_equals "healthy" "$(printf '%s' "$midturn" | json_get wake_consumer state)" \
  "a mid-turn autoarm primary with a fresh beacon has a healthy wake consumer"

# A home that never ran a watcher has no observation, so it reports no age
# rather than the missing-path sentinel. With no lock holder the model is
# unknown for this home, which is the honest caller path.
home=$(make_home ready-no-beacon)
nobeat=$(run_inbox "$home" ready) || fail "ready should succeed with no beacon"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$nobeat" | json_get wake_consumer reason)" \
  "no lock holder means the home's supervision model is unknown"
assert_equals "None" "$(printf '%s' "$nobeat" | json_get wake_consumer beacon_age_seconds)" \
  "a beacon that does not exist has no age"

# The intended caller (HTTP backend, ssh host fm-inbox.sh ready) does not set
# FM_SUPERVISION_MODEL. A live non-harness lock pid must not invent a model
# from the caller's own process tree.
home=$(make_home ready-no-override)
printf '%s\n' "$$" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
no_override=$(run_inbox "$home" ready) || fail "ready should succeed with no model override"
assert_equals "unknown" "$(printf '%s' "$no_override" | json_get wake_consumer state)" \
  "without a lock-holder harness, wake-consumer is unknown"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$no_override" | json_get wake_consumer reason)" \
  "the unknown reason names that the model could not be determined for this home"
can=$(printf '%s' "$no_override" | json_get can_receive)
assert_equals "unknown" "$can" "unknown lock plus unknown consumer is not can_receive true"

# A live lock holder whose ancestry names a known harness, plus a fresh
# beacon, is the yes path: the inspected home can receive work.
home=$(make_home ready-holder)
# A process whose ps comm is the harness name, so lock inspect and
# fm-harness.sh ancestry both classify it without PATH tricks.
perl -e '$0="claude"; sleep 60' &
holder_pid=$!
# Give ps a moment to report the renamed comm.
sleep 0.2
kill_holder() {
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
}
trap 'kill_holder; fm_test_cleanup' EXIT
printf '%s\n' "$holder_pid" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
held=$(run_inbox "$home" ready) || fail "ready should succeed for a lock-holder harness"
assert_equals "held" "$(printf '%s' "$held" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a live claude-named holder is a held lock"
assert_equals "healthy" "$(printf '%s' "$held" | json_get wake_consumer state)" \
  "lock-holder ancestry plus a fresh beacon is a healthy wake consumer"
assert_equals "True" "$(printf '%s' "$held" | json_get can_receive)" \
  "a held lock with a healthy wake consumer can receive work"
kill_holder
trap fm_test_cleanup EXIT
pass "readiness says unknown (or not-receivable) instead of inferring liveness from a lock"

# --- invalid input ----------------------------------------------------------

home=$(make_home invalid)
set +e
empty_out=$(run_inbox "$home" note --request-id x --json "   " 2>&1)
empty_code=$?
bad_out=$(run_inbox "$home" note --request-id '../etc/passwd' --json "nope" 2>&1)
bad_code=$?
# An empty request id must be refused, never treated as "no request id given":
# falling through to the non-idempotent path would make a retry a second note.
blank_out=$(run_inbox "$home" note --request-id '' --json "silently duplicated" 2>&1)
blank_code=$?
set -e
expect_code 1 "$empty_code" "empty body is still refused"
expect_code 1 "$bad_code" "path-like request ids are refused"
expect_code 1 "$blank_code" "an empty request id is refused, not ignored"
assert_contains "$empty_out" "empty" "empty-body refusal says the note was empty"
assert_contains "$bad_out" "invalid request id" "unsafe request ids are rejected by name"
assert_contains "$blank_out" "invalid request id" "an empty request id is rejected by name"
assert_equals "0" "$(count_notes "$home")" "refusals must not write a note"
pass "empty bodies and unsafe request ids are refused"

# The voice handover passes a raw transcript as the first argument, so a body
# that opens with a double dash is text, not an option.
home=$(make_home dash-body)
transcript="--- handover: ship the console backend --now"
dash_out=$(run_inbox "$home" note "$transcript") \
  || fail "a note body opening with dashes should be queued"
assert_contains "$dash_out" "queued " "a dash-leading body is queued like any other"
assert_equals "1" "$(count_notes "$home")" "a dash-leading body writes one note"
dash_body=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.load(sys.stdin)["pending"][0]["body"])')
assert_equals "$transcript" "$dash_body" "the transcript is stored verbatim"
escaped=$(run_inbox "$home" note -- "--request-id is body text here") \
  || fail "-- should end option parsing"
assert_contains "$escaped" "queued " "-- escapes a body that looks like a flag"
pass "a note body that opens with a double dash is queued as text"

# --- drain still acks by moving the note ------------------------------------

home=$(make_home drain)
queued=$(run_inbox "$home" note "ack me") || fail "note for drain failed"
did=${queued#queued }
did=${did%%$'\n'*}
run_inbox "$home" drain --ack "$did" >/dev/null || fail "drain --ack failed"
assert_absent "$home/state/inbox/$did.note" "acked note leaves pending"
assert_present "$home/state/inbox/handled/$did.note" "acked note is in handled"
pass "drain --ack still moves the note to handled"

# --- a long UTF-8 body files quickly; whitespace-only is still refused ------
# The emptiness check must not strip the whole body: on bash 3.2 in a UTF-8
# locale that substitution is quadratic and a ~20 KB note took over a minute.

home=$(make_home longbody)
long_body=$(python3 -c 'print(("café note line with text. " * 2000)[:50000])')
start=$SECONDS
LC_ALL=en_US.UTF-8 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
  FM_CONFIG_OVERRIDE="$home/config" /bin/bash "$INBOX_BIN" note "$long_body" >/dev/null \
  || fail "a 50 KB UTF-8 note should be queued"
elapsed=$((SECONDS - start))
[ "$elapsed" -le 10 ] || fail "50 KB note took ${elapsed}s, expected well under 10s"
assert_equals "1" "$(count_notes "$home")" "the long note is queued"
set +e
ws_out=$(LC_ALL=en_US.UTF-8 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
  FM_CONFIG_OVERRIDE="$home/config" /bin/bash "$INBOX_BIN" note $' \t\n ' 2>&1)
ws_code=$?
set -e
expect_code 1 "$ws_code" "a whitespace-only note is refused"
assert_contains "$ws_out" "empty note" "the whitespace-only refusal keeps its message"
pass "a long UTF-8 note files quickly and whitespace-only is refused"

# --- a wedged wake-queue lock holder cannot hang the note writer ------------
# A live process keeps the wake-queue lock for far longer than the bound. The
# note must still be saved, the writer must return within the bound with the
# saved-but-unannounced exit code, and `announce` must repair it once the
# holder lets go.

home=$(make_home lock-wedged)
holder_ready="$home/holder.ready"
(
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 1
    : > "$2"
    sleep 60
  ' _ "$ROOT" "$holder_ready"
) >/dev/null 2>&1 &
holder_pid=$!
i=0
while [ ! -e "$holder_ready" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
[ -e "$holder_ready" ] || { kill "$holder_pid" 2>/dev/null || true; fail "the lock holder never took the wake-queue lock"; }
start=$SECONDS
set +e
wedged_out=$(FM_INBOX_LOCK_WAIT_SECS=2 run_inbox "$home" note --request-id wedge-1 --json "held lock" 2>/dev/null </dev/null)
wedged_code=$?
set -e
elapsed=$((SECONDS - start))
kill "$holder_pid" 2>/dev/null || true
pkill -P "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
expect_code 3 "$wedged_code" "a note behind a wedged queue lock exits saved-but-unannounced"
[ "$elapsed" -le 15 ] || fail "the note writer waited ${elapsed}s behind a wedged lock, expected the 2s bound"
assert_equals "1" "$(count_notes "$home")" "the note is saved even though the lock was wedged"
assert_equals "False" "$(printf '%s' "$wedged_out" | json_get announced)" "nothing claims a wake that was never appended"
wedged_id=$(printf '%s' "$wedged_out" | json_get id)
repaired=$(run_inbox "$home" announce --json "$wedged_id") \
  || fail "announce should repair the note once the lock is free"
assert_equals "True" "$(printf '%s' "$repaired" | json_get announced)" "announce repairs the held-lock note"
pass "a wedged wake-queue lock holder cannot hang the note writer"

# --- a foreign watcher-down marker lock cannot hang a note, even with TERM ignored
# A live process holds .watcher-down.lock while the note runs with SIGTERM
# ignored (nohup-style launchers). The hold bound's TERM is then a no-op, so
# only the KILL escalation and the bounded marker wait keep the writer from
# spinning for minutes inside the wake-queue lock.

home=$(make_home marker-wedged)
holder_ready="$home/holder.ready"
(
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$STATE/.watcher-down.lock" || exit 1
    : > "$2"
    sleep 60
  ' _ "$ROOT" "$holder_ready"
) >/dev/null 2>&1 &
holder_pid=$!
i=0
while [ ! -e "$holder_ready" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
[ -e "$holder_ready" ] || { kill "$holder_pid" 2>/dev/null || true; fail "the holder never took the watcher-down lock"; }
start=$SECONDS
set +e
marker_out=$(FM_BIN="$INBOX_BIN" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
  FM_CONFIG_OVERRIDE="$home/config" FM_INBOX_LOCK_HOLD_SECS=2 FM_INBOX_LOCK_WAIT_SECS=2 \
  python3 -c '
import signal, os
signal.signal(signal.SIGTERM, signal.SIG_IGN)
os.execv(os.environ["FM_BIN"], [os.environ["FM_BIN"], "note", "--request-id", "marker-1", "--json", "x"])' \
  2>/dev/null </dev/null)
marker_code=$?
set -e
elapsed=$((SECONDS - start))
kill "$holder_pid" 2>/dev/null || true
pkill -P "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
expect_code 3 "$marker_code" "a note behind a held watcher-down lock exits saved-but-unannounced"
[ "$elapsed" -le 15 ] || fail "the note writer ran ${elapsed}s behind a held watcher-down lock, expected the 2s bound"
assert_equals "1" "$(count_notes "$home")" "the note is saved even though the marker lock was held"
assert_equals "False" "$(printf '%s' "$marker_out" | json_get announced)" "nothing claims a wake that was never appended"
pass "a held watcher-down lock cannot hang the note writer, even with TERM ignored"

# --- a slow announcer cannot hold the wake-queue lock past its bound ---------
# Under heavy host load every command the announce runs inside the queue lock
# is slow, so the holder is live but takes minutes. Slow shims for the commands
# the append runs stand in for that load. A waiter with a short bound (the
# watcher's startup lock wait) must get the lock once the announcer's hold bound
# passes, and the note must stay saved and repairable by `announce`.

home=$(make_home lock-slow-holder)
shims="$TMP_ROOT/slow-shims"
mkdir -p "$shims"
for tool in date cat awk; do
  real=$(command -v "$tool")
  # Slow only once the queue lock is published, so the acquire is not slowed; the release is, as under real load.
  printf '#!/bin/sh\n[ ! -s "%s/state/.wake-queue.lock/pid" ] || sleep 1.5\nexec %s "$@"\n' "$home" "$real" >"$shims/$tool"
  chmod +x "$shims/$tool"
done
slow_out="$TMP_ROOT/slow-note.out"
(
  PATH="$shims:$PATH" FM_INBOX_LOCK_HOLD_SECS=2 \
    run_inbox "$home" note --request-id slow-1 --json "slow holder" >"$slow_out" 2>/dev/null </dev/null
) &
slow_pid=$!
i=0
while [ ! -d "$home/state/.wake-queue.lock" ] && [ ! -L "$home/state/.wake-queue.lock" ] && [ "$i" -lt 100 ]; do
  sleep 0.1
  i=$((i + 1))
done
set +e
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 8 || exit 1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
' _ "$ROOT" >/dev/null 2>&1
waiter_code=$?
set -e
wait "$slow_pid" 2>/dev/null || true
assert_equals "0" "$waiter_code" "a waiter with an 8s bound gets the queue lock from a slow announcer"
assert_equals "1" "$(count_notes "$home")" "the note is saved when its announce overran the hold bound"
slow_id=$(json_get id <"$slow_out")
repaired=$(run_inbox "$home" announce --json "$slow_id") \
  || fail "announce should repair a note whose announce overran the hold bound"
assert_equals "True" "$(printf '%s' "$repaired" | json_get announced)" "announce repairs the overrun note"
assert_equals "1" "$(count_wakes "$home")" "exactly one wake row exists after the repair"
pass "a slow announcer cannot hold the wake-queue lock past its bound"

# --- shared captain inbox --------------------------------------------------------

run_peer() {  # <home> <peer> <args>...
  local home=$1 peer=$2
  shift 2
  FM_INBOX_SHARED_PEER="$peer" run_inbox "$home" "$@"
}

ref_tip() {  # <bare-repo> <ref>
  git --git-dir="$1" rev-parse --verify -q "$2" || true
}

shared_file() {  # <bare-repo> <ref> <path>
  git --git-dir="$1" cat-file blob "$2:$3" 2>/dev/null || true
}

wake_reason() {  # <home> <note-id>
  awk -F '\t' -v k="inbox:$2" '$4 == k { print $5 }' "$1/state/.wake-queue"
}

# Off: with the setting absent, or explicitly emptied over a configured repo,
# every subcommand prints exactly what it did before and no git command runs.
git_spy="$TMP_ROOT/git-spy"
mkdir -p "$git_spy"
cat >"$git_spy/git" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$FM_TEST_GIT_SPY_LOG"
exit 97
SH
chmod +x "$git_spy/git"
for variant in absent emptied; do
  home=$(make_home "shared-off-$variant")
  spy_log="$TMP_ROOT/git-spy-$variant.log"
  : >"$spy_log"
  if [ "$variant" = emptied ]; then
    printf '%s\n' "$TMP_ROOT/never-touched.git" >"$home/config/inbox-shared-repo"
  fi
  off() {
    if [ "$variant" = emptied ]; then
      PATH="$git_spy:$PATH" FM_TEST_GIT_SPY_LOG="$spy_log" FM_INBOX_SHARED_REPO='' run_inbox "$home" "$@"
    else
      PATH="$git_spy:$PATH" FM_TEST_GIT_SPY_LOG="$spy_log" run_inbox "$home" "$@"
    fi
  }
  out=$(off note "hello off") || fail "$variant: note should succeed"
  off_id=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
  assert_equals "queued $off_id
  hello off
  firstmate will pick this up at its next check." "$out" "$variant: note output is unchanged"
  assert_equals "check: captain inbox note $off_id - hello off" "$(wake_reason "$home" "$off_id")" \
    "$variant: the wake text is unchanged"
  out=$(off note --request-id off-1 "second") || fail "$variant: request-id note should succeed"
  off_id2=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
  assert_equals "queued $off_id2
  second
  firstmate will pick this up at its next check." "$out" "$variant: request-id note output is unchanged"
  expected_list=""
  for listed_id in $(off list --ids); do
    if [ "$listed_id" = "$off_id" ]; then listed_body="hello off"; else listed_body=second; fi
    expected_list="$expected_list$listed_id
    $listed_body
"
  done
  expected_list=${expected_list%$'\n'}
  out=$(off list) || fail "$variant: list should succeed"
  assert_equals "$expected_list" "$out" "$variant: list output is unchanged"
  out=$(off drain) || fail "$variant: drain should succeed"
  assert_equals "$expected_list

Ack with: fm-inbox.sh drain --ack <id>..." "$out" "$variant: drain output is unchanged"
  out=$(off drain --ack "$off_id" "$off_id") || fail "$variant: drain --ack should succeed"
  assert_equals "acked $off_id
already-acked $off_id" "$out" "$variant: drain --ack output is unchanged"
  out=$(off claim "$off_id2") || fail "$variant: claim is a no-op success without a shared inbox"
  assert_equals "claimed $off_id2 (no shared inbox configured)" "$out" "$variant: claim says the inbox is local"
  assert_absent "$home/state/inbox/.shared" "$variant: no shared state is created"
  assert_equals "" "$(cat "$spy_log")" "$variant: no git command runs"
done
pass "with the shared inbox off, output is byte-for-byte unchanged and no git command runs"

# On: two homes share one bare repository.
fleet="$TMP_ROOT/fleet.git"
git init -q --bare "$fleet"
home_a=$(make_home shared-a)
home_b=$(make_home shared-b)
printf '# shared captain inbox\n%s\n' "$fleet" >"$home_a/config/inbox-shared-repo"
printf '%s\n' "$fleet" >"$home_b/config/inbox-shared-repo"

out=$(run_peer "$home_a" peer-a note --request-id brain:inbox-42 "look at the thing") \
  || fail "shared note should succeed"
id_a=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
assert_equals "queued $id_a
  look at the thing
  firstmate will pick this up at its next check." "$out" "a mirrored note prints the usual lines"
ref=refs/inbox/brain=inbox-42
tip=$(ref_tip "$fleet" "$ref")
[ -n "$tip" ] || fail "the note is mirrored to $ref"
assert_equals "$(cat "$home_a/state/inbox/$id_a.note")" \
  "$(shared_file "$fleet" "$ref" captain/inbox/brain=inbox-42/note)" \
  "the mirrored record is the local note file"
assert_contains "$(wake_reason "$home_a" "$id_a")" "fm-inbox.sh claim $id_a before acting" \
  "the wake tells firstmate to claim before acting"
assert_contains "$(run_peer "$home_a" peer-a list)" "run fm-inbox.sh claim <id> before acting" \
  "the list view tells firstmate to claim before acting"
assert_not_contains "$(run_peer "$home_a" peer-a list --ids)" "claim" "list --ids stays ids only"

out=$(run_peer "$home_b" peer-b note --request-id brain:inbox-42 "look at the thing") \
  || fail "the second home's note should succeed"
id_b=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
assert_equals "$tip" "$(ref_tip "$fleet" "$ref")" "the same request id converges on one shared item"
pass "a note is mirrored into the shared inbox and two homes converge on one item"

out=$(run_peer "$home_b" peer-b claim "$id_b") || fail "the first claim should win"
assert_equals "claimed $id_b" "$out" "the first claim wins"
set +e
out=$(run_peer "$home_a" peer-a claim "$id_a")
code=$?
set -e
expect_code 4 "$code" "a second home's claim is refused" "$out"
assert_equals "claimed-elsewhere $id_a by peer-b" "$out" "the refusal names the holder"
out=$(run_peer "$home_b" peer-b claim "$id_b") || fail "re-claiming one's own item is idempotent"
assert_equals "claimed $id_b" "$out" "re-claiming one's own item still says claimed"
assert_equals "peer-b" "$(shared_file "$fleet" "$ref" captain/inbox/brain=inbox-42/claim | sed -n 's/^peer=//p')" \
  "the shared claim names the winner"
pass "a claim is a compare-and-swap: the holder keeps it and another home is refused"

out=$(run_peer "$home_b" peer-b drain --ack "$id_b") || fail "the holder's ack should succeed"
assert_equals "acked $id_b
shared-handled $id_b" "$out" "the holder's ack records handled"
assert_equals "handled brain:inbox-42 by peer-b
claim brain:inbox-42 by peer-b
mirror brain:inbox-42 from peer-a" "$(git --git-dir="$fleet" log --format=%s "$ref")" \
  "handled is a commit on the item after its claim and mirror"
handled_tip=$(ref_tip "$fleet" "$ref")
out=$(run_peer "$home_a" peer-a drain --ack "$id_a") || fail "the other home's ack should succeed"
assert_equals "acked $id_a
shared-held-elsewhere $id_a by peer-b" "$out" "the other home drops its copy without claiming"
assert_equals "$handled_tip" "$(ref_tip "$fleet" "$ref")" "the other home's ack leaves the item unchanged"
assert_present "$home_a/state/inbox/handled/$id_a.note" "the other home's local ack still happens"
pass "handled is a commit by the holder, and another home's ack only drops its local copy"

# A real race: both homes claim the same new item at the same moment; exactly
# one wins every time and the shared record names that one. A pre-receive pause
# holds each push after the repository advertised its tip, so both claimers
# build on the same tip and the loser is refused by the server-side
# compare-and-swap rather than merely arriving second.
cat >"$fleet/hooks/pre-receive" <<'SH'
#!/bin/sh
sleep 0.5
SH
chmod +x "$fleet/hooks/pre-receive"
for trial in 1 2 3 4 5; do
  rid="race-$trial"
  ra=$(run_peer "$home_a" peer-a note --request-id "$rid" "race $trial" | awk 'NR == 1 { print $2 }')
  rb=$(run_peer "$home_b" peer-b note --request-id "$rid" "race $trial" | awk 'NR == 1 { print $2 }')
  go="$TMP_ROOT/go-$trial"
  for side in a b; do
    (
      while [ ! -e "$go" ]; do sleep 0.01; done
      code=0
      if [ "$side" = a ]; then
        run_peer "$home_a" peer-a claim "$ra" >"$TMP_ROOT/race-$trial-$side.out" 2>&1 || code=$?
      else
        run_peer "$home_b" peer-b claim "$rb" >"$TMP_ROOT/race-$trial-$side.out" 2>&1 || code=$?
      fi
      printf '%s\n' "$code" >"$TMP_ROOT/race-$trial-$side.code"
    ) &
  done
  : >"$go"
  wait
  codes="$(cat "$TMP_ROOT/race-$trial-a.code") $(cat "$TMP_ROOT/race-$trial-b.code")"
  case "$codes" in
    "0 4") winner="peer-a" ;;
    "4 0") winner="peer-b" ;;
    *) fail "race $trial: expected exactly one winner, got exit codes $codes ($(cat "$TMP_ROOT/race-$trial-a.out" "$TMP_ROOT/race-$trial-b.out"))" ;;
  esac
  assert_equals "$winner" \
    "$(shared_file "$fleet" "refs/inbox/$rid" "captain/inbox/$rid/claim" | sed -n 's/^peer=//p')" \
    "race $trial: the shared claim names the one winner"
  assert_equals "1" "$(git --git-dir="$fleet" log --format=%s "refs/inbox/$rid" | grep -c '^claim ')" \
    "race $trial: exactly one claim commit exists"
done
rm -f "$fleet/hooks/pre-receive"
pass "two homes racing for one note: exactly one claim wins every time"

# Item keys: a note without a request id is its own item, and a request id git
# rejects as a ref name is hex-encoded yet listed under its own name.
out=$(run_peer "$home_a" peer-a note "no request id") || fail "plain shared note should succeed"
plain_id=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
[ -n "$(ref_tip "$fleet" "refs/inbox/peer-a.$plain_id")" ] \
  || fail "a note without a request id is mirrored as <peer>.<note-id>"
run_peer "$home_a" peer-a note --request-id 'odd..name' "odd" >/dev/null || fail "odd request id note should succeed"
[ -n "$(ref_tip "$fleet" "refs/inbox/+6f64642e2e6e616d65")" ] || fail "an invalid ref name is hex-encoded"
listing=$(run_peer "$home_a" peer-a shared list) || fail "shared list should succeed"
assert_contains "$listing" "brain:inbox-42 handled peer-b" "shared list shows a handled item"
assert_contains "$listing" "odd..name open" "shared list decodes a hex-encoded item"
assert_contains "$listing" "peer-a.$plain_id open" "shared list shows an unclaimed item"
pass "item keys map one to one onto ref names and back"

# Unreachable: the local note and ack still succeed, the shared step is kept
# pending, claim refuses to grant anything, and sync finishes the work later.
home_c=$(make_home shared-c)
printf '%s\n' "$TMP_ROOT/missing.git" >"$home_c/config/inbox-shared-repo"
set +e
out=$(run_peer "$home_c" peer-c note --request-id late-1 "while offline" 2>"$TMP_ROOT/c.err")
code=$?
set -e
expect_code 0 "$code" "a note still succeeds when the shared inbox is unreachable" "$out"
id_c=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
assert_equals "queued $id_c
  while offline
  firstmate will pick this up at its next check." "$out" "an unmirrored note prints the usual lines"
assert_contains "$(cat "$TMP_ROOT/c.err")" "NOT mirrored" "stderr says the mirror is pending"
assert_present "$home_c/state/inbox/.shared/pending-mirror/$id_c" "the mirror is kept pending"
set +e
out=$(run_peer "$home_c" peer-c claim "$id_c" 2>&1)
code=$?
set -e
expect_code 5 "$code" "claim refuses while the shared inbox is unreachable" "$out"
assert_contains "$out" "NOT claimed" "the refusal says nothing was claimed"
out=$(run_peer "$home_c" peer-c drain --ack "$id_c" 2>/dev/null) || fail "a local ack succeeds while unreachable"
assert_equals "acked $id_c" "$out" "the local ack still happens"
assert_present "$home_c/state/inbox/.shared/pending-handled/$id_c" "handled is kept pending"
printf '%s\n' "$fleet" >"$home_c/config/inbox-shared-repo"
out=$(run_peer "$home_c" peer-c shared sync) || fail "sync should finish the pending steps"
assert_equals "synced 2, pending 0" "$out" "sync reports both pending steps done"
assert_equals "handled late-1 by peer-c
claim late-1 by peer-c
mirror late-1 from peer-c" "$(git --git-dir="$fleet" log --format=%s refs/inbox/late-1)" \
  "the late item is mirrored, claimed, and handled in order"
assert_absent "$home_c/state/inbox/.shared/pending-handled/$id_c" "no pending step remains"
pass "an unreachable shared inbox never blocks local work, and sync completes it later"

# A shared repository that hangs is cut off at FM_INBOX_SHARED_TIMEOUT_SECS, and
# the note is still saved, announced, and kept pending for sync.
home_d=$(make_home shared-hang)
hang_ssh="$TMP_ROOT/hang-ssh"
cat >"$hang_ssh" <<'SH'
#!/bin/sh
exec sleep 30
SH
chmod +x "$hang_ssh"
printf '%s\n' "ssh://fleet.invalid/fleet.git" >"$home_d/config/inbox-shared-repo"
started=$(date +%s)
out=$(GIT_SSH_COMMAND="$hang_ssh" FM_INBOX_SHARED_TIMEOUT_SECS=2 \
  run_peer "$home_d" peer-d note "hung remote" 2>/dev/null) || fail "a note succeeds when the shared repo hangs"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 15 ] || fail "a hung shared repo held the note for ${elapsed}s"
id_d=$(printf '%s\n' "$out" | awk 'NR == 1 { print $2 }')
assert_contains "$out" "queued $id_d" "the note is queued"
assert_equals "1" "$(count_wakes "$home_d")" "the note is announced"
assert_present "$home_d/state/inbox/.shared/pending-mirror/$id_d" "the mirror is kept pending"
pass "a hung shared repository is cut off at its timeout without blocking the note"
