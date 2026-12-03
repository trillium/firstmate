# Inbox bead handling, before and after

```mermaid
flowchart TD
  subgraph Before
    A1[inbox note arrives] --> B1[first mate acks the note]
    B1 --> C1[bead never started]
  end
  subgraph After
    A2[inbox note arrives] --> D2{bead has project and kind labels?}
    D2 -- yes --> E2[fm-inbox-launch.sh: add, brief, spawn]
    E2 --> F2[comment: launched task-X]
    D2 -- no --> G2[HANDOFF to first mate]
    F2 --> H2[ack allowed]
    G2 --> I2[first mate dispatches or comments]
    I2 --> H2
    A2 --> J2[ack with no task and no comment]
    J2 --> K2[REFUSED, note stays pending]
  end
```
