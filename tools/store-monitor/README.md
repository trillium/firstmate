# Store Monitor

Read-only live view and change feed across every federated bead store.

- Dashboard: `http://m1studio1:4390/` (tailnet short name)
- API: `/api/state` (JSON), `/healthz` (503 when polls go stale)

## How it reads the stores

One connection to the shared Dolt sql-server (host/port/user from
`~/.config/brain/store-host.env`, password from `~/.config/beads/credentials`),
database `brain_unified`, which holds every store. Only single `SELECT`
statements are ever sent (enforced in `sql()`); nothing is written.

- Store list: `brain_stores where registered = 1` (never hardcoded).
- Bead id prefix -> store: `brain_store_prefixes`, so renamed stores
  (robots owns `agent-*`, projects owns `project-*`) resolve correctly.
- Per-store counts: one grouped query over `issues`.
- Change feed: `dolt_log`. Each commit message names its bead
  (`bd: update task-abc`); the prefix maps it to a store. History is
  backfilled from the log on start, so a restart loses nothing.
- Health: server reachable, poll latency, failures, and per-store state
  (live = written in last 24h, quiet, empty).

## Run / restart

    launchctl kickstart -k gui/$(id -u)/com.m1studio1.store-monitor

Deployed copy lives in `~/store-monitor/`; install with `./install.sh`.
Config via env: `MONITOR_PORT` (4390), `MONITOR_BIND`, `MONITOR_POLL_SECONDS` (15).
Logs: `~/store-monitor/monitor.log`.
