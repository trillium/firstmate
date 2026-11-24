```mermaid
flowchart LR
  A[fm-send ok] -->|before| B["exit 0, stdout empty"]
  A -->|after| C["exit 0, stdout: sent: t1 recorded seq=001"]
```
