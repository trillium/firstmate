# Workhorse queue, round 2: before and after

## One shared queue, several workhorse mates

```mermaid
flowchart LR
  subgraph Before
    F1[filer rings one mate] --> B1[bead: open, no addressee]
    B1 --> L1[every workhorse mate's claim list shows it, on every host]
    L1 --> W1[whichever mate wins the guarded claim builds it, even without the bead's project]
  end
  subgraph After
    F2[filer in a home that names its mate: --to, FM_WORKHORSE_MATE, or config/workhorse-mate] --> B2[bead: open, assignee = that mate]
    B2 --> L2[only that mate's claim list shows it, marked to=mate]
    B2 --> O2[another mate, or a claimer that predates addressing: not listed, claim refused, nothing written]
    L2 --> W2[guarded claim holds the bead to its addressee, then in_progress as before]
    F3[filer in a home that names no mate] --> B3[bead: open, no addressee, default mate rung]
    B3 --> L3[any mate lists and claims it, unchanged]
  end
```

## Failures that were silent or misreported

```mermaid
flowchart LR
  subgraph Before
    S1[store unreachable] --> S1o[reported as bead not found, exit 2]
    P1[FM_WORKHORSE_BEADS_DIR set, generated task wrapper overrides BEADS_DIR] --> P1o[reads and writes the wrapper's store silently]
    M1[no home, bad FM_WORKHORSE_MATE, or empty config/workhorse-mate] --> M1o[bead filed first, then exit 4 with nobody rung]
    R1[ring: absent or unlabelled bead] --> R1o[exit 1, while claim and close exit 2]
    I1[workhorse seeded under its own id] --> I1o[config/workhorse-mate written by hand in two homes]
  end
  subgraph After
    S2[store unreachable] --> S2o[store failure with the store's own error, exit 1; an absent bead stays exit 2]
    P2[task where says which store a call reaches] --> P2o[a mismatch is refused before anything is read or written, exit 1]
    M2[mate resolved before filing] --> M2o[refused with nothing filed, exit 2]
    R2[ring: absent or unlabelled bead] --> R2o[exit 2 in ring, claim, and close]
    I2[fm-home-seed.sh on a workhorse charter] --> I2o[id recorded in both homes inside the seed's transaction]
  end
```

## Real store run: addressing, with a claimer from before this change

Real `bd` 1.3.4 in a throwaway store, reached through a `task` that honors `BEADS_DIR`.
`OLD claimer` is `bin/fm-workhorse-claim.sh` exactly as it is on `origin/main` (`2025db11`), which is what a workhorse on a host that has not taken this change runs.
No mate id or store actor is exported; each home's `config/workhorse-mate` is the only thing naming its mate.

```
$ FM_HOME=home-filer (config/workhorse-mate: workhorse-east) fm-workhorse-file.sh ...   # new filer
fm-workhorse-ring: rang workhorse-east for tt-8aq (delivery recorded in its inbox)
tt-8aq  exit=0

$ FM_HOME=<home naming no mate> fm-workhorse-file.sh ...   # unaddressed, as before
fm-workhorse-ring: rang workhorse-mate for tt-jgr (delivery recorded in its inbox)
tt-jgr  exit=0

$ task show: status and assignee in the real store
{"id":"tt-8aq","status":"open","assignee":"workhorse-east","labels":["fleet:firstmate","workhorse"]}
{"id":"tt-jgr","status":"open","assignee":null,"labels":["fleet:firstmate","workhorse"]}

$ doorbells sent
fm-send FM_HOME=home-filer workhorse-east workhorse bead tt-8aq filed: run bin/fm-workhorse-claim.sh list, claim it, and build it
fm-send FM_HOME=home-plain workhorse-mate workhorse bead tt-jgr filed: run bin/fm-workhorse-claim.sh list, claim it, and build it

$ OLD claimer (origin/main 2025db11, the other host): fm-workhorse-claim.sh list
unclaimed tt-jgr brief=ok Unaddressed bead for any workhorse
exit=0

$ OLD claimer: fm-workhorse-claim.sh claim tt-8aq --as workhorse-west
fm-workhorse-claim: bead tt-8aq is not unclaimed (status open, assignee 'workhorse-east')
exit=2

$ NEW west mate (config: workhorse-west): fm-workhorse-claim.sh list
unclaimed tt-jgr brief=ok Unaddressed bead for any workhorse
exit=0

$ NEW west mate: fm-workhorse-claim.sh claim tt-8aq
fm-workhorse-claim: bead tt-8aq is addressed to 'workhorse-east', not to this mate 'workhorse-west'; only the mate it is addressed to claims it (name this mate with --as, FM_WORKHORSE_MATE, or config/workhorse-mate in the FM_HOME home); nothing changed
exit=2

$ NEW east mate (config: workhorse-east): fm-workhorse-claim.sh list
unclaimed tt-8aq brief=ok to=workhorse-east Addressed bead for the east workhorse
unclaimed tt-jgr brief=ok Unaddressed bead for any workhorse
exit=0

$ NEW east mate: fm-workhorse-claim.sh claim tt-8aq
claimed tt-8aq as workhorse-east
brief: home-east/data/wh-tt-8aq/brief.md
task-id: wh-tt-8aq
project: demo-project
mode: local-only
yolo: off
answer-to: porter
exit=0

$ NEW east mate: fm-workhorse-close.sh tt-8aq --command-output ...
closed tt-8aq with evidence
answer-to: porter
exit=0

$ FM_HOME=home-filer fm-workhorse-ring.sh tt-nope   # an absent bead on a store that is up
error: bead tt-nope was not found in the pinned task store <scratch>/store/.beads
exit=2
```

## This host's generated task wrapper

Read-only, against the real `~/.local/bin/task` ("Auto-generated by brain stores sync"), which sets `BEADS_DIR` itself.

```
$ FM_WORKHORSE_BEADS_DIR=<another real store> bin/fm-workhorse-claim.sh list   # the generated wrapper on this host
error: the 'task' on PATH reaches ~/data/tasks/.beads, not the pinned task store <throwaway>/.beads (it does not honor the caller's BEADS_DIR); nothing was read or written. Unset FM_WORKHORSE_BEADS_DIR or point it at the store 'task' reaches
exit=1

$ bin/fm-workhorse-claim.sh list | wc -l   # default pin, same wrapper
17
exit=0
```

## Suites

`tests/fm-workhorse-file.test.sh` 13, `-ring` 9, `-claim` 15, `-close` 14, `-seed` 5, and `tests/fm-brief.test.sh` 47, all passing.
