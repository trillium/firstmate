# fm-lock-badge argument order

```mermaid
flowchart LR
  A["before: herdr pane report-metadata --source S --token ... PANE"] -->|"herdr: unknown option (swallowed)"| B["badge never set"]
  C["after: herdr pane report-metadata PANE --source S --token ..."] -->|ok| D["badge set"]
```

Note: the originally reported help-dump / presentation-cleanup refusal did not reproduce on herdr 0.9.5.
