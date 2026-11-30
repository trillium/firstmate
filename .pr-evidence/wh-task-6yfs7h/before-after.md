```mermaid
flowchart LR
  subgraph Before
    A1[proven-isolated: 26 tests] --> P1[parallel lanes: 2]
    A2[serial remainder] --> S1[serial shards: 15]
  end
  subgraph After
    B1[proven-isolated: 108 tests] --> P2[parallel lanes: 4]
    B2[serial remainder: 253 tests] --> S2[serial shards: 12]
  end
  Before --> After
```

Coverage guard after the change (no budget raised, guard unrelaxed):

`FM_TEST_COVERAGE ok total=377 parallel=108 parallel_max_ms=2457132 parallel_imbalance_ms=69 parallel_unhinted=0 serial=253 serial_shards=12 serial_unhinted=4 serial_max_ms=1098288 serial_budget_ms=1200000 herdr=16`
