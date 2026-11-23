# Model-wall failover: before -> after

```mermaid
flowchart LR
  subgraph before[Before]
    A1[worker hits usage wall] --> A2[task stalls]
    A2 --> A3[manual relaunch: fresh session, brief + note only]
  end
  subgraph after[After]
    B1[worker hits usage wall] --> B2["fm-wall-failover.sh detect<br/>endpoint error string and/or quota snapshot"]
    B2 --> B3["apply: next candidate from the dispatch array<br/>(optional quota-eligibility filter)"]
    B3 --> B4["fm-control.sh relaunch --resume-session continue"]
    B4 --> B5["opencode --continue --model NEW<br/>same conversation, session_resume= in task record"]
    B3 -. other harness pair .-> B6[ordinary relaunch, fresh session + note]
  end
```
