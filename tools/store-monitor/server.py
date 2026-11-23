#!/usr/bin/env python3
"""Federated bead store monitor: a read-only live view and change feed.

Reads the one shared Dolt sql-server that hosts every federated store
(database brain_unified) and serves a dashboard plus a JSON API.

Read path (all SELECT-only, enforced in `sql()`):
  * store registry   brain_stores (registered=1) + brain_store_prefixes
                     (bead-id prefix -> store, so renamed stores map right)
  * per-store state  one grouped query over `issues` by id prefix
  * change feed      dolt_log; each commit message names its bead
                     ("bd: update task-abc"), mapped to a store by prefix

Stdlib only; talks SQL by shelling out to the `dolt` client. Never writes.
"""
import json
import os
import re
import subprocess
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
HOST = os.environ.get("MONITOR_BIND", "0.0.0.0")
PORT = int(os.environ.get("MONITOR_PORT", "4390"))
POLL_SECONDS = int(os.environ.get("MONITOR_POLL_SECONDS", "15"))
FEED_BACKFILL = int(os.environ.get("MONITOR_FEED_BACKFILL", "300"))
FEED_KEEP = 1000
DB = os.environ.get("MONITOR_DB", "brain_unified")
CREDS = os.path.expanduser(os.environ.get("BEADS_CREDENTIALS", "~/.config/beads/credentials"))
STORE_HOST_ENV = os.path.expanduser("~/.config/brain/store-host.env")
# A store with no write in this long is shown as quiet rather than live.
QUIET_AFTER = 24 * 3600


def load_conn():
    """Host/port/user from the federation's one source; password from the
    beads credentials file, keyed by host:port. Nothing is hardcoded."""
    conf = {}
    with open(STORE_HOST_ENV) as fh:
        for line in fh:
            m = re.match(r"\s*(?:export\s+)?(BEADS_DOLT_SERVER_\w+)=(\S+)", line)
            if m:
                conf[m.group(1)] = m.group(2).strip("'\"")
    host = os.environ.get("BEADS_DOLT_SERVER_HOST") or conf["BEADS_DOLT_SERVER_HOST"]
    port = os.environ.get("BEADS_DOLT_SERVER_PORT") or conf["BEADS_DOLT_SERVER_PORT"]
    user = os.environ.get("BEADS_DOLT_SERVER_USER") or conf.get("BEADS_DOLT_SERVER_USER", "root")
    password = os.environ.get("BEADS_DOLT_PASSWORD", "")
    if not password and os.path.exists(CREDS):
        section = None
        with open(CREDS) as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("["):
                    section = line.strip("[]")
                elif section == f"{host}:{port}" and line.startswith("password="):
                    password = line.split("=", 1)[1]
    return host, port, user, password


CONN = load_conn()
DOLT = os.environ.get("DOLT_BIN", "dolt")


class SqlError(Exception):
    pass


def sql(query):
    """Run one read-only statement, return its rows as dicts."""
    if not re.match(r"\s*select\b", query, re.I) or ";" in query.rstrip().rstrip(";"):
        raise SqlError("read-only monitor: only a single SELECT is allowed")
    host, port, user, password = CONN
    env = dict(os.environ, DOLT_CLI_PASSWORD=password)
    cmd = [DOLT, "--host", host, "--port", str(port), "--user", user, "--no-tls",
           "--use-db", DB, "sql", "-r", "json", "-q", query]
    try:
        out = subprocess.run(cmd, env=env, cwd="/tmp", capture_output=True, text=True, timeout=45)
    except subprocess.TimeoutExpired:
        raise SqlError("query timed out")
    if out.returncode != 0:
        raise SqlError((out.stderr or out.stdout).strip().splitlines()[-1][:300])
    text = out.stdout.strip()
    return json.loads(text).get("rows", []) if text else []


def parse_ts(value):
    """Dolt datetimes are stored in UTC."""
    if not value:
        return None
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(value, fmt).replace(tzinfo=timezone.utc).timestamp()
        except ValueError:
            pass
    return None


# Known prefixes carry at most one hyphen (e.g. nightshift-tasks), so a bead id
# resolves from its first one or two dash-separated segments; longest wins.
SEG1 = "substring_index(id, '-', 1)"
SEG2 = "substring_index(id, '-', 2)"


def resolve_prefix(p2s, bead_id):
    """Longest known prefix of a bead id, or None."""
    parts = bead_id.split("-")
    for n in (2, 1):
        cand = "-".join(parts[:n])
        if len(parts) > n - 1 and cand in p2s:
            return cand
    return None


COMMIT_RE = re.compile(r"^bd:\s+(\w+)\s+(\S+)")
DEP_RE = re.compile(r"^dependency:\s+(\w+)\s+\w+\s+(\S+)")


class Monitor:
    def __init__(self):
        self.lock = threading.Lock()
        self.stores = []
        self.fleet = {}
        self.feed = []          # newest first
        self.seen = set()       # commit hashes already in the feed
        self.last_commit_ts = None
        self.health = {"reachable": False, "error": "not polled yet", "last_ok": None,
                       "last_poll": None, "poll_ms": None, "polls": 0, "failures": 0}
        self.prefix_to_store = {}
        self.titles = {}

    # -- polling -----------------------------------------------------------
    def poll(self):
        started = time.time()
        try:
            self._poll()
            ok, err = True, None
        except Exception as exc:  # unreachable server must not kill the loop
            ok, err = False, str(exc)
        with self.lock:
            h = self.health
            h["polls"] += 1
            h["last_poll"] = started
            h["poll_ms"] = int((time.time() - started) * 1000)
            h["reachable"] = ok
            h["error"] = err
            if ok:
                h["last_ok"] = time.time()
            else:
                h["failures"] += 1

    def _poll(self):
        registry = sql("select store, imported_at from brain_stores where registered = 1")
        prefixes = sql("select prefix, store from brain_store_prefixes")
        p2s = {r["prefix"]: r["store"] for r in prefixes}
        rows = sql(
            f"select {SEG1} as seg1, {SEG2} as seg2, count(*) as total, "
            "sum(status = 'open') as open_n, sum(status = 'in_progress') as in_progress, "
            "sum(status = 'blocked') as blocked, sum(status in ('closed','done','resolved')) as closed, "
            "sum(status = 'open' and is_blocked = 0) as ready, "
            "sum(updated_at > utc_timestamp() - interval 1 day) as updated_24h, "
            "sum(updated_at > utc_timestamp() - interval 1 hour) as updated_1h, "
            "sum(created_at > utc_timestamp() - interval 1 day) as created_24h, "
            "max(updated_at) as last_write from issues group by seg1, seg2")
        by_store = {}
        unmapped = {}
        for r in rows:
            r["prefix"] = resolve_prefix(p2s, r["seg2"]) or r["seg1"]
            store = p2s.get(r["prefix"])
            bucket = by_store.setdefault(store, []) if store else unmapped.setdefault(r["prefix"], [])
            bucket.append(r)
        new_stores = []
        names = [r["store"] for r in registry]
        for name in names:
            new_stores.append(self._roll(name, by_store.get(name, []), registered=True))
        for name in sorted(set(by_store) - set(names)):
            new_stores.append(self._roll(name, by_store[name], registered=False))
        for prefix, rs in sorted(unmapped.items()):
            if sum(int(x["total"]) for x in rs) > 0:
                new_stores.append(self._roll(f"(unmapped) {prefix}", rs, registered=False))
        self._poll_feed(p2s)
        last_by_store = {}
        for e in self.feed:
            last_by_store.setdefault(e["store"], e["ts"])
        now = time.time()
        for s in new_stores:
            s["last_commit"] = last_by_store.get(s["store"])
            t = s["last_write_ts"]
            if s["total"] == 0:
                s["state"] = "empty"
            elif t and now - t < QUIET_AFTER:
                s["state"] = "live"
            else:
                s["state"] = "quiet"
        fleet = {k: sum(s[k] for s in new_stores) for k in
                 ("total", "open", "in_progress", "blocked", "closed", "ready",
                  "updated_24h", "updated_1h", "created_24h")}
        fleet["stores"] = len(new_stores)
        fleet["live"] = sum(1 for s in new_stores if s["state"] == "live")
        fleet["quiet"] = sum(1 for s in new_stores if s["state"] == "quiet")
        fleet["empty"] = sum(1 for s in new_stores if s["state"] == "empty")
        with self.lock:
            self.stores = new_stores
            self.fleet = fleet
            self.prefix_to_store = p2s

    @staticmethod
    def _roll(name, rows, registered):
        def tot(k):
            return sum(int(r[k] or 0) for r in rows)
        last = max((r["last_write"] for r in rows if r["last_write"]), default=None)
        return {"store": name, "registered": registered,
                "prefixes": sorted({r["prefix"] for r in rows}),
                "total": tot("total"), "open": tot("open_n"), "in_progress": tot("in_progress"),
                "blocked": tot("blocked"), "closed": tot("closed"), "ready": tot("ready"),
                "updated_24h": tot("updated_24h"), "updated_1h": tot("updated_1h"),
                "created_24h": tot("created_24h"),
                "last_write": last, "last_write_ts": parse_ts(last)}

    def _poll_feed(self, p2s):
        if self.last_commit_ts is None:
            q = f"select commit_hash, date, message from dolt_log limit {FEED_BACKFILL}"
        else:
            q = ("select commit_hash, date, message from dolt_log "
                 f"where date >= '{self.last_commit_ts}' order by date desc limit 500")
        entries = []
        for r in sql(q):
            if r["commit_hash"] in self.seen:
                continue
            ev = self._parse_commit(r, p2s)
            if ev:
                entries.append(ev)
            self.seen.add(r["commit_hash"])
            if self.last_commit_ts is None or r["date"] > self.last_commit_ts:
                self.last_commit_ts = r["date"]
        if entries:
            ids = sorted({e["id"] for e in entries if e["id"] and e["id"] not in self.titles})
            for i in range(0, len(ids), 100):
                chunk = ids[i:i + 100]
                lst = ",".join("'" + x.replace("'", "") + "'" for x in chunk)
                for r in sql(f"select id, title from issues where id in ({lst})"):
                    self.titles[r["id"]] = r["title"]
            for e in entries:
                e["title"] = self.titles.get(e["id"], "")
            with self.lock:
                self.feed = sorted(entries + self.feed, key=lambda e: e["ts"], reverse=True)[:FEED_KEEP]
            if len(self.seen) > 20000:
                self.seen = {e["hash"] for e in self.feed}
            if len(self.titles) > 20000:
                self.titles.clear()

    @staticmethod
    def _parse_commit(row, p2s):
        msg = row["message"] or ""
        m = COMMIT_RE.match(msg) or DEP_RE.match(msg)
        verb, bead = (m.group(1), m.group(2)) if m else (None, None)
        if bead is not None and "-" not in bead:
            bead = ""  # server-internal commit such as "bd: create issue"
        if bead is None:
            m2 = re.match(r"^(\w+):\s+(.*)", msg)
            verb = m2.group(1) if m2 else "commit"
            bead = ""
        prefix = resolve_prefix(p2s, bead) or bead.split("-")[0]
        store = p2s.get(prefix) or (f"(unmapped) {prefix}" if prefix else "(system)")
        return {"hash": row["commit_hash"], "ts": parse_ts(row["date"]) or 0, "verb": verb,
                "id": bead,"store": store, "message": msg[:200]}

    # -- views -------------------------------------------------------------
    def snapshot(self, since=None):
        with self.lock:
            feed = self.feed if since is None else [e for e in self.feed if e["ts"] > since]
            return {"now": time.time(), "health": dict(self.health), "fleet": self.fleet,
                    "stores": self.stores, "feed": feed[:200]}


MON = Monitor()


def poll_loop():
    while True:
        MON.poll()
        time.sleep(POLL_SECONDS)


class Handler(BaseHTTPRequestHandler):
    server_version = "store-monitor"

    def _send(self, code, body, ctype):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in ("/", "/index.html"):
            with open(os.path.join(HERE, "index.html"), "rb") as fh:
                self._send(200, fh.read(), "text/html; charset=utf-8")
        elif path == "/api/state":
            self._send(200, json.dumps(MON.snapshot()), "application/json")
        elif path == "/healthz":
            h = MON.snapshot()["health"]
            fresh = h["last_ok"] and time.time() - h["last_ok"] < POLL_SECONDS * 4
            self._send(200 if fresh else 503, json.dumps(h), "application/json")
        else:
            self._send(404, "not found", "text/plain")

    def do_POST(self):
        self._send(405, "read-only", "text/plain")

    def log_message(self, fmt, *args):
        pass


def main():
    threading.Thread(target=poll_loop, daemon=True).start()
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"store-monitor listening on {HOST}:{PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
