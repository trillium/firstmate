# Workhorse mate identity: before and after

```mermaid
flowchart LR
  subgraph Before
    E1[mate id: FM_WORKHORSE_MATE or the hard default, read separately in ring and claim] --> C1[claim sets the assignee]
    C1 --> X1[close runs as whatever actor the shell holds]
    X1 -->|actor is not the assignee| F1[store refuses the close after the evidence comment already landed, exit 1, bead stuck in_progress]
    H1[second workhorse must export FM_WORKHORSE_MATE and BD_ACTOR by hand on every command] -.-> E1
  end
  subgraph After
    R2[fm-workhorse-lib.sh resolves one id: --as, then FM_WORKHORSE_MATE, then the home's config/workhorse-mate, then workhorse-mate] --> G2[ring sends to that mate]
    R2 --> C2[claim sets the assignee and writes as that actor]
    R2 --> X2[close checks the assignee is this mate before writing anything]
    X2 -->|same mate| D2[comment and close written as that actor, exit 0]
    X2 -->|another mate's bead| N2[refused with both ids named, exit 2, nothing written]
  end
```

The default is unchanged: a home with no `config/workhorse-mate` and no `FM_WORKHORSE_MATE` still rings, claims as, and closes as `workhorse-mate`.
A home's `.fm-secondmate-home` marker never names the mate.

## Real store run

Real `bd` 1.3.4 in a throwaway store.
No `BD_ACTOR`, `BEADS_ACTOR`, or `FM_WORKHORSE_MATE` is exported anywhere below unless the command line shows it.
Each JSON line is the bead read back from the store after the command above it.

### After: a second workhorse, its id written once to config/workhorse-mate

```
$ cat <filer-home>/config/workhorse-mate <mate-home>/config/workhorse-mate
workhorse-m2mini0
workhorse-m2mini0
$ FM_HOME=<filer-home> fm-workhorse-file.sh --title ... --answer-to porter
fm-workhorse-ring: rang workhorse-m2mini0 for lab-1lg (delivery recorded in its inbox)
lab-1lg
$ FM_HOME=<mate-home> fm-workhorse-claim.sh claim lab-1lg
claimed lab-1lg as workhorse-m2mini0
brief: <mate-home>/data/wh-lab-1lg/brief.md
$ FM_HOME=<mate-home> fm-workhorse-close.sh lab-1lg --command-output @out.txt; echo exit=$?
closed lab-1lg with evidence
answer-to: porter
exit=0
{"id":"lab-1lg","status":"closed","assignee":"workhorse-m2mini0","close_reason":"Evidence supplied: command output recorded in a comment","comment_count":1}
```

### After: the default mate tries to close a bead the second workhorse claimed

```
$ fm-workhorse-close.sh lab-0vw --command-output @out.txt; echo exit=$?
fm-workhorse-close: bead lab-0vw is claimed by 'workhorse-m2mini0', not by this mate 'workhorse-mate'; close it as the mate that claimed it (name it with --as, FM_WORKHORSE_MATE, or config/workhorse-mate in the FM_HOME home); nothing was written or closed
exit=2
{"id":"lab-0vw","status":"in_progress","assignee":"workhorse-m2mini0","close_reason":null,"comment_count":0}
```

### After: the default mate with no config file anywhere

```
$ FM_HOME=<plain-filer> fm-workhorse-file.sh --title ... --answer-to porter
fm-workhorse-ring: rang workhorse-mate for lab-5ww (delivery recorded in its inbox)
$ FM_HOME=<plain-home> fm-workhorse-claim.sh claim lab-5ww
claimed lab-5ww as workhorse-mate
$ FM_HOME=<plain-home> fm-workhorse-close.sh lab-5ww --command-output @out.txt; echo exit=$?
closed lab-5ww with evidence
answer-to: porter
exit=0
{"id":"lab-5ww","status":"closed","assignee":"workhorse-mate","close_reason":"Evidence supplied: command output recorded in a comment","comment_count":1}
```

### Before: the same second workhorse on the earlier scripts, FM_WORKHORSE_MATE exported but no BD_ACTOR

```
$ FM_WORKHORSE_MATE=workhorse-m2mini0 FM_HOME=<mate-home> fm-workhorse-claim.sh claim lab-j60
claimed lab-j60 as workhorse-m2mini0
$ FM_WORKHORSE_MATE=workhorse-m2mini0 fm-workhorse-close.sh lab-j60 --command-output @out.txt; echo exit=$?
cannot close lab-j60: assignee is "workhorse-m2mini0", actor is "labuser"; reclaim or use --force to override
fm-workhorse-close: the evidence is recorded on lab-j60 but closing it failed; re-run this command
exit=1
{"id":"lab-j60","status":"in_progress","assignee":"workhorse-m2mini0","close_reason":null,"comment_count":1}
```

## Test output

The fake store in `tests/workhorse-helpers.sh` now keeps the real store's rule that only the assignee's actor may close a bead.
With that rule in place the earlier scripts fail the suites at the first claim or close, which is what pins the fix:

```
[ring]  not ok - the home's config names the mate to ring (missing: 'FM_HOME=<tmp>/w/filing-home|workhorse-m2 ')
[claim] not ok - the claim is written to the store as the claimer (expected 'bench-mate', got 'ambient-user')
[close] not ok - closing with the named evidence should succeed: cannot close task-b1: assignee is "workhorse-mate", actor is "ambient-user"; reclaim or use --force to override
```

On this branch:

```
[ring] 1..6
[ring] ok - the ring is one routed line through fm-send to the mate with FM_HOME explicit
[ring] ok - FM_WORKHORSE_HOME and FM_WORKHORSE_MATE select the home and mate
[ring] ok - the chosen home's config names the mate to ring, under FM_WORKHORSE_MATE, and a filer's own marker never does
[ring] ok - an unconfirmed send exits 3 and says so
[ring] ok - refused rings send nothing: no home, bad id, absent bead, unlabelled bead, absent store
[ring] ok - the ring's bead lookup is pinned to the task store regardless of cwd
[ring] FM_TEST_COMPLETE
[claim] 1..10
[claim] ok - list reports an empty queue plainly
[claim] ok - list shows unclaimed workhorse beads, flags incomplete briefs, and skips claimed or unlabelled ones
[claim] ok - claim refusals (incomplete, unlabelled, absent, bad flags, no home, no store) leave beads untouched
[claim] ok - claim takes the oldest unclaimed full brief, claims it, and seeds the worker brief from it
[claim] ok - a claimed bead cannot be claimed again
[claim] ok - a lost claim race exits 5 and a store failure exits 1, both leaving no brief
[claim] ok - a failed scaffold gives the bead back
[claim] ok - the claiming mate is --as, then FM_WORKHORSE_MATE, then home config, then the unchanged default
[claim] ok - an invalid or empty mate id is refused and claims nothing
[claim] ok - every store call ran from the pinned store's parent with its BEADS_DIR
[claim] FM_TEST_COMPLETE
[close] 1..12
[close] ok - close refuses until every evidence kind the bead names is supplied
[close] ok - close refuses malformed PR links, token or missing output, and missing or empty reports
[close] ok - close refuses unclaimed, unlabelled, evidence-less, absent, and badly addressed beads
[close] ok - close with the named evidence comments it, closes with a reason, and names the answer-to mate
[close] ok - close acts as the mate even when BEADS_ACTOR and BD_ACTOR name someone else
[close] ok - a mate whose id is not the default closes via --as, FM_WORKHORSE_MATE, or home config, and the default is unchanged otherwise
[close] ok - a second workhorse claims and closes from its configured home with no identity or actor exported
[close] ok - close refuses a bead another mate claimed, and an invalid or empty mate id, writing nothing
[close] ok - a bead naming a report closes on that report
[close] ok - an already closed bead is refused
[close] ok - a failed close after the evidence comment is reported with the retry
[close] ok - close reaches only the pinned task store
[close] FM_TEST_COMPLETE
```
