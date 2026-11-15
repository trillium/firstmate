# Fleet readiness command

```mermaid
flowchart LR
  subgraph Before
    A[No single view of harness and runner readiness per machine]
  end
  subgraph After
    R[data/secondmates.md remote hosts + this machine] --> P[read-only probe over ssh: PATH lookup + credential file/env existence]
    P --> T[per-machine harness rows: installed / credential / unknown if unreachable]
    W[.github/workflows runs-on group or --runner-group] --> G[gh api org runner group runners]
    G --> M[match runner name to machine]
    T --> O[report]
    M --> O
    O --> X[machine-no-runner, runner machine=none, gap or unknown reported]
  end
```

Sample (local machine, no runner group derivable):

```
harness m2mini0 claude installed=/Users/m2mini0/.local/bin/claude credential=no
runner-group=gap reason=no workflow names a runner group; pass --runner-group <name>
machine-no-runner m2mini0 runner=unknown
```
