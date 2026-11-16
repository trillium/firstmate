# Pull-queue Stage 1: before and after

Before, firstmate pushed work to a machine over SSH.
After, firstmate queues one portable task and each machine pulls it.

```mermaid
flowchart LR
  subgraph before["Before: push"]
    FM1[firstmate home] -- "SSH push: brief with absolute paths" --> M1[machine]
  end
  subgraph after["After: pull"]
    FM2[firstmate home] -- "fm-pull.sh enqueue: portable task document" --> Q[(queue store)]
    Q -- "ready, then atomic claim with lease" --> W1[worker on machine A]
    Q -- "ready, then atomic claim with lease" --> W2[worker on machine B]
    W1 -- "heartbeat, finish done: pr=url" --> Q
    SW[fm-pull-sweep.sh beside the store] -- "reclaim expired leases, bound attempts" --> Q
    SW -- "fm-reap.sh scan --act" --> FM2
  end
```

## One task on a machine

```mermaid
sequenceDiagram
  participant F as firstmate (fm-pull.sh)
  participant S as queue store
  participant W as worker (fm-pull-worker.sh)
  participant G as local clone and fork
  F->>S: create (portable document, no account, token, model pin, or path)
  F->>F: state/id.meta backend=pull, backlog item In flight
  W->>S: ready, show (repo mapped here?), claim id worker ttl
  S-->>W: lease_expires (a second claim is refused)
  W->>G: clone mapped url, branch fm/id from origin/base
  loop while the agent runs
    W->>S: heartbeat (owner only; failure kills the agent, pushes nothing)
  end
  W->>G: push branch to the fork, open the PR
  W->>S: finish done "pr=url branch=name head=sha"
  F->>S: check (wakes once with the PR url), land, teardown after merge
```

## Lease lifecycle

```mermaid
stateDiagram-v2
  [*] --> open: create
  open --> claimed: claim (atomic, attempts + 1)
  claimed --> claimed: heartbeat (owner only)
  claimed --> open: release (retryable failure) or reclaim (lease expired past grace)
  claimed --> done: finish done
  claimed --> failed: finish failed
  open --> cancelled: cancel (attempts exhausted, or forced teardown)
  done --> [*]
  failed --> [*]
  cancelled --> [*]
```
