```mermaid
flowchart LR
  subgraph Before
    A1[new head] --> B1{rules}
    B1 -->|conflicting| I1[incident per head]
    B1 -->|workflows, even if PR body declares them| I1
    B1 -->|same rule on every later head| I1
  end
  subgraph After
    A2[new head] --> B2{rules}
    B2 -->|conflicting| S[status only, no incident]
    B2 -->|workflows named in PR body| S2[silent]
    B2 -->|rule already filed for this PR| S3[no repeat incident]
    B2 -->|new undeclared rule| I2[one incident per PR and rule]
  end
```
