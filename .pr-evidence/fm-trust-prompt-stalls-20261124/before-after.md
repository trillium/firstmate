```mermaid
flowchart LR
  subgraph Before
    A1[narrow pane wraps 'posing security / risks.'] --> B1[complete-dialog predicate fails]
    B1 --> C1[marker present: never answered, never ready]
    C1 --> D1[readiness poll times out, worker stalled at trust dialog]
  end
  subgraph After
    A2[narrow pane wraps dialog] --> B2[whitespace folded before matching]
    B2 --> C2[complete dialog recognized, y sent]
    C2 --> D2[dialog clears, worker ready]
  end
```
