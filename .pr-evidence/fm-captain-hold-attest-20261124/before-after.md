```mermaid
flowchart LR
  subgraph Before
    S1[scout origin in home A] -->|complete origin ids| A1[resolve ids in home A backlog]
    A1 -->|items live in home B| X1[refused: no such task]
    S1 -->|FM_HOME=B| X2[refused: origin not owned]
  end
  subgraph After
    S2[scout origin in home A] -->|complete origin --items-home B ids| A2[resolve ids in B data dir]
    A2 --> M[meta in A: decision_data=B/data]
    M --> V[verify re-checks B backlog]
  end
```
