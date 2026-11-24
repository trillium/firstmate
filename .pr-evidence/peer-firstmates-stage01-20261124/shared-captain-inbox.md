# Shared captain inbox (peer firstmates, stage 1)

## Before -> after

```mermaid
flowchart LR
  subgraph before["Before: each home consumes its own copy"]
    B1[brain inbox entry] --> HA1[home A: fm-inbox.sh note]
    B1 --> HB1[home B: fm-inbox.sh note]
    HA1 --> AA1[home A acts]
    HB1 --> AB1[home B acts too - double consumption]
  end
  subgraph after["After: opt-in shared inbox, one claim wins"]
    B2[brain inbox entry] --> HA2["home A: note --request-id brain:id"]
    B2 --> HB2["home B: note --request-id brain:id"]
    HA2 -- mirror, CAS create --> R[("shared repo<br/>refs/inbox/brain=id")]
    HB2 -- same item, already mirrored --> R
    HA2 -- "claim: push --force-with-lease=tip" --> R
    HB2 -- "claim: push --force-with-lease=tip" --> R
    R -- "accepted: claimed" --> WIN[one home acts, then drain --ack = handled commit]
    R -- "refused: claimed-elsewhere by peer" --> LOSE[other home only acks its copy]
  end
```

With `config/inbox-shared-repo` absent (or `FM_INBOX_SHARED_REPO=` empty) nothing on the right runs: the output of every subcommand is byte-for-byte what it was before and no git command runs.

## One item's history in the shared repo

```mermaid
gitGraph
  commit id: "mirror brain:race-1 from peer-a"
  commit id: "claim brain:race-1 by peer-a"
  commit id: "handled brain:race-1 by peer-a"
```

## End-to-end proof against a local bare repo

Two homes, ten races for one note each, with a pre-receive pause so both claimers build on the same advertised tip:

```text
OFF: identical output (25 lines) - main vs branch
race  1: a=0 b=4 claims=1 loser=peer-b server said: remote: error: cannot lock ref 'refs/inbox/brain=race-1': is at <winner-claim> but expected <shared-tip>
race  2: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-2': is at <winner-claim> but expected <shared-tip>
race  3: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-3': is at <winner-claim> but expected <shared-tip>
race  4: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-4': is at <winner-claim> but expected <shared-tip>
race  5: a=0 b=4 claims=1 loser=peer-b server said: remote: error: cannot lock ref 'refs/inbox/brain=race-5': is at <winner-claim> but expected <shared-tip>
race  6: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-6': is at <winner-claim> but expected <shared-tip>
race  7: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-7': is at <winner-claim> but expected <shared-tip>
race  8: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-8': is at <winner-claim> but expected <shared-tip>
race  9: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-9': is at <winner-claim> but expected <shared-tip>
race 10: a=4 b=0 claims=1 loser=peer-a server said: remote: error: cannot lock ref 'refs/inbox/brain=race-10': is at <winner-claim> but expected <shared-tip>
RACES: 10 trials, peer-a won 2, peer-b won 8, exactly one claim each; loser refused by the server-side CAS in 10
acked <note>
shared-held-elsewhere <note> by peer-a
acked <note>
shared-handled <note>
--- shared list
brain:race-1 handled peer-a
brain:race-10 claimed peer-b
brain:race-2 claimed peer-b
brain:race-3 claimed peer-b
brain:race-4 claimed peer-b
brain:race-5 claimed peer-a
brain:race-6 claimed peer-b
brain:race-7 claimed peer-b
brain:race-8 claimed peer-b
brain:race-9 claimed peer-b
--- history of brain:race-1
handled brain:race-1 by peer-a
claim brain:race-1 by peer-a
mirror brain:race-1 from peer-a
```

Exit codes: `0` claimed, `4` claimed elsewhere, `5` shared repo unreachable and nothing claimed.
