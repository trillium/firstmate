# Limit banner beside an empty composer

```mermaid
flowchart LR
  S["screen: empty composer box + 'You've hit your limit · resets 3pm'"]
  S -->|before| U["classify: unknown"] --> R["exit/relaunch refuse: composer not proven empty"]
  S -->|after: limit notice rows blanked| E["classify: empty"] --> OK["exit/relaunch proceed"]
  T["screen: box with typed text + limit notice"] -->|after| P["pending (still protected)"]
```
