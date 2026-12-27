"""The relay: receives the phone's lines, fuses them, and keeps ActivityWatch
up to date. Also serves the ActivityWatch web UI behind the same key.

Endpoints (KEY is TT_KEY; pass it as ?key=, a bearer token, or the password
of HTTP basic auth). TT_INGEST_KEY, if set, is the same as TT_KEY: one key
for everything, the one on the phone and everywhere else. Read keys
(TT_READ_KEYS="muse:KEY1,hermes:KEY2", one per agent) read and change
nothing: the GET endpoints below and ActivityWatch's read API (GET /api/0/...,
POST /api/0/query/). Each is logged by its name; dropping one from the list
revokes it alone:

    POST /tt/ingest?key=KEY&file=NAME&lines=N&mode=tail|full&dev=DEVICE
        Body: raw tt|... lines from one of the phone's log files. With
        mode=tail the body is the last few lines of a file that has N lines;
        the answer is "full" if the server is missing lines before those,
        and TT Sync then sends the whole file with mode=full. Otherwise "ok".
    POST /tt/safari?key=KEY
        Body: the Safari extension's records, a JSON array or one per line.
    GET  /tt/state?key=KEY[&hours=6]
        The fused timeline per device, newest last, with the live state.
    GET  /tt/lines?key=KEY&source=ios|safari[&hours=24|&start=..[&end=..]][&kinds=loc,visit]
        The raw lines received, oldest first: the last `hours`, or from start
        to end (ISO times with an offset), optionally only some kinds.
    POST /tt/claude?key=KEY
        Body: a JSON array of Claude messages {ts, surface, session, title, who
        (you|claude), text}, from the laptop's claude-sync job (claudelog.py).
    GET  /tt/claude?key=KEY[&hours=24|&start=..&end=..][&who=you]
        Those messages, oldest first.
    GET  /tt/claude/blocks?key=KEY[&days=1|&start=..&end=..][&tz=..]
        Every stretch spent in Claude with the sessions, what was typed, and a
        label, summary and kind of what was actually going on.
    GET  /tt/events?day=..[&refresh=1]   the day as named events (refresh: full key)
    GET  /tt/story?key=KEY[&day=YYYY-MM-DD][&refresh=1]
        The story of the day (today by default), written from all of its
        data at midday and once you're verifiably asleep, newest first. refresh=1 (not with a read
        key) writes one now (daystory.py).
    GET  /tt/coverage?key=KEY[&days=7][&tz=..]
        What arrived per local day (counts per kind, devices) and every TT
        Watch run with its first and last line (coverage.py).
    GET  /tt/activity?key=KEY[&days=1|&start=..&end=..][&view=attention|devices][&format=csv][&tz=..]
        Categorized activity segments, the dashboard's pipeline (activity.py).
    GET  /tt/summary?key=KEY[&days=7|&start=..&end=..][&tz=..]
        Per-day totals of the same: categories, ratings, apps, sites, unlocks.
    POST /tt/labels?key=KEY
        Body: {"blocks": [{"id", "items": [{"subject", "app", "title", "seconds",
        "category"}]}]}. Answers {"labels": {id: label}, "model": ...}, labels
        written by a free LLM API and cached (labels.py).
    GET  /tt/whoop/connect   (no key needed)
        Sends you to WHOOP to sign in; WHOOP comes back to /tt/whoop/callback
        and the relay starts pulling everything (whoop.py).
    GET  /tt/whoop?key=KEY[&kind=cycle|recovery|sleep|workout|profile|body][&days=N]
        The WHOOP records, whole, oldest first. /tt/whoop/status: counts and
        the last sync.
    POST /mcp  (key as bearer or ?key=)   or   POST /mcp/KEY
        MCP server (streamable HTTP, stateless) with read-only tools for all of
        it: live state, summary, activity, location, motion, WHOOP, raw lines.
    POST /tt/block/v1/blocks[/ID/extend|/ID/lift]   (a decider's own token, signed)
    GET  /tt/block/v1/state|sets|events|blocks/ID      (decider token with read, or the key)
    GET  /tt/block/v1/inbox?after=N                    (the phone, with the key)
        The blocking API (blocking.py). The TT key can never block.
    GET  /tt/health
    GET  /app/
        The dashboard (server/dashboard, built into dashboard/dist).
    Anything else: proxied to ActivityWatch (the web UI and its API).
"""

from __future__ import annotations

import base64
import hmac
import http.client
import json
import mimetypes
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import activity, awsync, blocking as blockmod, claudelog, coverage, daystory, events, mcp
from .whoop import Whoop
from .fusion import fuse
from .labels import Labeler
from .lines import parse_line, parse_ts, to_record
from .store import GENERIC_DEVICES, Store, iso_utc
from .web import web_segments

RECONCILE_RECENT = timedelta(hours=6)   # always re-derive at least this much
CONTEXT = timedelta(hours=24)           # records loaded before the reconcile range
ACTIVE_DEVICE = timedelta(days=7)       # devices quiet for longer are left alone
AWAY_REFRESH = 300                      # seconds a fetched laptop/sleep "away" list is reused
REDERIVE_CHUNK = timedelta(days=3)      # a full re-derive goes through history in pieces this long
# Bump when fusion changes what it derives from the same lines: on start-up the relay
# then re-derives every phone's whole history once (after a backup of its buckets).
FUSION_VERSION = "2026-12-26-lockstate"
INTERVAL = 20                           # seconds between fusion passes
MAX_BODY = 8 * 1024 * 1024
HOP_HEADERS = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
               "trailers", "transfer-encoding", "upgrade", "host", "authorization", "content-length"}
DASHBOARD = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dashboard", "dist")
# Explicit, because Windows' registry can map .js to text/plain.
CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css",
                 ".svg": "image/svg+xml", ".json": "application/json", ".png": "image/png",
                 ".ico": "image/x-icon", ".woff2": "font/woff2", ".webmanifest": "application/manifest+json"}


def log(*args):
    print(datetime.now().strftime("%Y-%m-%d %H:%M:%S"), *args, flush=True)


class Relay:
    """Runs fusion and the ActivityWatch sync, after each ingest and every INTERVAL s."""

    def __init__(self, store: Store, aw: awsync.AW | None):
        self.store = store
        self.aw = aw
        self.dirty: dict[str, datetime] = {}
        self.lock = threading.Lock()
        self.wake = threading.Event()
        self.last_error: str | None = None
        self.last_sync: float | None = None
        self.prune_generic = True  # checked at start-up and after each rename
        self.blocking = None       # blocking.Blocking, when TT_BLOCK_DECIDERS is set
        self.whoop = None          # whoop.Whoop, for sleeps (away evidence)
        self.backup_dir: str | None = None  # where rederive_all backs up the phone buckets
        self._away: tuple[float, datetime, datetime, list] | None = None

    def away(self, since: datetime, now: datetime) -> list[tuple[datetime, datetime]]:
        """When Gabe was provably not on the phone: a laptop's not-afk spans and WHOOP
        sleeps. fusion.quiet_cuts uses it to end app stretches the phone went silent in."""
        cached = self._away
        if (cached and time.time() - cached[0] < AWAY_REFRESH and cached[1] <= since
                and cached[2] >= now - timedelta(seconds=AWAY_REFRESH)):
            return cached[3]
        spans: list[tuple[datetime, datetime]] = []
        if self.aw is not None:
            try:
                for d in activity.discover(self.aw.buckets()):
                    if d.kind != "desktop" or not d.afk:
                        continue
                    for e in self.aw.events(d.afk, since, now):
                        if e["data"].get("status") == "not-afk":
                            a = awsync.parse_aw_ts(e["timestamp"])
                            spans.append((a, a + timedelta(seconds=float(e["duration"]))))
            except Exception as e:  # no laptop evidence is fine; fusion just keeps more
                log("away: laptop activity unavailable:", f"{type(e).__name__}: {e}")
        if self.whoop is not None:
            for r in self.whoop.records("sleep", since - timedelta(hours=16)):
                a, b = parse_ts(r.get("start")), parse_ts(r.get("end"))
                if a and b and not r.get("nap"):
                    spans.append((a, b))
        spans.sort()
        self._away = (time.time(), since, now, spans)
        return spans

    def mark(self, dev: str, earliest: datetime | None) -> None:
        if earliest is None:
            return
        with self.lock:
            if dev not in self.dirty or earliest < self.dirty[dev]:
                self.dirty[dev] = earliest
        self.wake.set()

    def devices(self, now: datetime) -> list[str]:
        cutoff = iso_utc(now - ACTIVE_DEVICE)
        return [d for d, newest in self.store.devices("ios") if newest >= cutoff]

    def timeline(self, dev: str, since: datetime, now: datetime, primary: bool, until: datetime | None = None):
        """Fused intervals and Safari pages for one device, from records since `since`
        (up to `until`, for a piece of history)."""
        records = [r for _, d in self.store.lines("ios", since, dev, until) if (r := to_record(d))]
        intervals = fuse(records, now, self.away(since, now))
        safari = [d for owner, d in self.store.lines("safari", since, None, until)
                  if owner == dev or (owner is None and primary)]
        return intervals, web_segments(safari, now)

    def sync_once(self, now: datetime | None = None) -> dict:
        now = now or datetime.now(timezone.utc)
        results = {}
        with self.lock:
            dirty, self.dirty = self.dirty, {}
        try:
            for i, dev in enumerate(self.devices(now)):
                start = min(dirty.get(dev, now), now - RECONCILE_RECENT)
                intervals, pages = self.timeline(dev, start - CONTEXT, now, primary=i == 0)
                if intervals:
                    # The newest interval is still changing (the provisional tail),
                    # so its start is always inside the reconciled range.
                    start = min(start, intervals[-1].start)
                if self.aw is not None:
                    results[dev] = awsync.sync_device(self.aw, dev, intervals, pages, start, now + timedelta(days=1))
            if self.prune_generic and self.aw is not None:
                self.drop_generic_buckets()
        except Exception:
            for dev, ts in dirty.items():  # redo the same ranges next time
                self.mark(dev, ts)
            raise
        self.last_sync = time.time()
        return results

    def rederive_all(self, backup_dir: str, now: datetime | None = None) -> None:
        """Re-derive every phone's whole history in ActivityWatch, once per FUSION_VERSION.

        Only derived data changes: the raw lines in the store are read, never written.
        Each phone bucket is exported to backup_dir first, so the old events can be
        put back (POST /api/0/import)."""
        if self.aw is None or self.store.meta("fusion_version") == FUSION_VERSION:
            return
        now = now or datetime.now(timezone.utc)
        os.makedirs(backup_dir, exist_ok=True)
        stamp = now.strftime("%Y%m%dT%H%M%SZ")
        for b, info in self.aw.buckets().items():
            if info.get("client") == awsync.CLIENT:
                path = os.path.join(backup_dir, f"{stamp}-{b}.json")
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(self.aw.export_bucket(b), f)
        log("re-derive: backed up phone buckets to", backup_dir)
        for i, (dev, _) in enumerate(self.store.devices("ios")):
            first = self.store.first_ts("ios", dev)
            if first is None or dev in GENERIC_DEVICES:
                continue
            start = first
            while start < now:
                end = min(start + REDERIVE_CHUNK, now)
                # Context before the chunk, so a state that began earlier is known.
                intervals, pages = self.timeline(dev, start - CONTEXT, end, primary=i == 0, until=end)
                pages = [p for p in pages if p.end > start]
                intervals = [iv for iv in intervals if iv.end > start]
                awsync.sync_device(self.aw, dev, intervals, pages, start, end)
                start = end
            log("re-derive:", dev, "from", first.isoformat())
        self._away = None
        self.store.set_meta("fusion_version", FUSION_VERSION)

    def drop_generic_buckets(self) -> list[str]:
        """Once the phone's real name is known its lines are renamed (adopt_generic) and
        synced under it, so the buckets made earlier under "iPhone" only duplicate them
        and show up as a second phone. Drop the ones this relay made."""
        if self.store.real_device() is None:
            return []
        generic = {awsync.hostname(d) for d in GENERIC_DEVICES}
        dropped = [b for b, info in self.aw.buckets().items()
                   if info.get("client") == awsync.CLIENT and info.get("hostname") in generic]
        for b in dropped:
            self.aw.delete_bucket(b)
        if dropped:
            log("aw sync", f"dropped {', '.join(dropped)}: the phone's lines now sync under its real name")
        self.prune_generic = False
        return dropped

    def try_rederive(self) -> bool:
        """One attempt at rederive_all; True once nothing is left to do. At start-up
        aw-server may not be listening yet, so a failure is retried next cycle."""
        if not self.backup_dir:
            return True
        try:
            self.rederive_all(self.backup_dir)
            return True
        except Exception as e:  # keep relaying; try again next cycle
            log("re-derive failed (retrying next cycle):", f"{type(e).__name__}: {e}")
            return False

    def run_forever(self) -> None:
        rederived = self.try_rederive()
        while True:
            self.wake.wait(INTERVAL)
            self.wake.clear()
            if not rederived:
                rederived = self.try_rederive()
            try:
                changes = self.sync_once()
                if any(n for r in changes.values() for pair in r.values() for n in pair):
                    log("aw sync", json.dumps(changes))
                self.last_error = None
            except Exception as e:  # keep relaying; report on /tt/health
                self.last_error = f"{type(e).__name__}: {e}"
                log("aw sync failed:", self.last_error)
                time.sleep(5)


def laptop_last(relay: Relay) -> dict[str, str]:
    """Each laptop's newest ActivityWatch window event, as its bucket's last_updated (UTC ISO)."""
    if relay.aw is None:
        return {}
    try:
        buckets = relay.aw.buckets()
    except Exception:
        return {}
    out = {}
    for d in activity.discover(buckets):
        if d.kind == "desktop" and d.window:
            last = buckets.get(d.window, {}).get("last_updated")
            if last:
                out[d.host] = last
    return out


def state_json(relay: Relay, hours: float) -> dict:
    now = datetime.now(timezone.utc)
    out = {"now": now.isoformat(), "devices": {}}
    for i, dev in enumerate(relay.devices(now)):
        intervals, pages = relay.timeline(dev, now - timedelta(hours=hours) - CONTEXT, now, primary=i == 0)
        shown = [iv for iv in intervals if iv.end >= now - timedelta(hours=hours)]
        last_page = pages[-1] if pages else None
        out["devices"][dev] = {
            "host": awsync.hostname(dev),
            "current": _iv(shown[-1]) if shown else None,
            "safari_page": {"url": last_page.url, "title": last_page.title, "end": last_page.end.isoformat()}
            if last_page else None,
            "last_received": relay.store.last_received("ios", dev),
            "intervals": [_iv(iv) for iv in shown],
        }
    return out


def _iv(iv) -> dict:
    return {"start": iv.start.isoformat(), "end": iv.end.isoformat(), "seconds": round(iv.seconds, 1),
            "state": iv.state, "app": iv.app, "confidence": iv.confidence}


def make_handler(relay: Relay, key: str, aw_url: str, aw_api_key: str | None, ingest_key: str | None = None,
                 dashboard: str = DASHBOARD, labeler: Labeler | None = None,
                 read_keys: dict[str, str] | None = None, whoop: Whoop | None = None,
                 public_url: str | None = None, blocking: blockmod.Blocking | None = None):
    aw = urllib.parse.urlsplit(aw_url)
    dashboard_root = os.path.realpath(dashboard)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "tt-relay"

        def log_message(self, fmt, *args):
            if not getattr(self, "path", "").startswith("/tt/health"):
                headers = getattr(self, "headers", None) or {}
                who = headers.get("Fly-Client-IP") or headers.get("X-Forwarded-For") or self.address_string()
                if getattr(self, "agent", None):
                    who += f" [{self.agent}]"
                log(who, re.sub(r"/mcp/[^\s?\"]+", "/mcp/…", re.sub(r"key=[^&\s\"]*", "key=…", fmt % args)))

        # ------------------------------------------------------------ helpers

        def query(self) -> dict[str, str]:
            return {k: v[-1] for k, v in urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).items()}

        def authorized(self, ingest: bool = False, read: bool = False) -> bool:
            """TT_KEY and TT_INGEST_KEY open everything; a read key only what
            reads and changes nothing."""
            supplied = self.query().get("key")
            path = urllib.parse.urlsplit(self.path).path
            if path.startswith("/mcp/"):
                supplied = urllib.parse.unquote(path[len("/mcp/"):]).strip("/")  # /mcp/<KEY> for URL-only clients
            auth = self.headers.get("Authorization", "")
            if auth.startswith("Bearer "):
                supplied = auth[7:].strip()
            elif auth.startswith("Basic "):
                try:
                    supplied = base64.b64decode(auth[6:]).decode().partition(":")[2]
                except Exception:
                    pass
            self.agent = None
            if not supplied:
                return False
            # One key for everything (Gabe, 2026-11-23): the phone's key opens
            # all of it, like TT_KEY. Read keys stay for agents that have one.
            keys = [key] + ([ingest_key] if ingest_key else [])
            if any(hmac.compare_digest(supplied.encode(), k.encode()) for k in keys):
                return True
            for name, k in (read_keys or {}).items():
                if hmac.compare_digest(supplied.encode(), k.encode()):
                    self.agent = name  # shown in the log, even when refused
                    return read
            return False

        def body(self) -> bytes:
            n = int(self.headers.get("Content-Length") or 0)
            if n > MAX_BODY:
                raise ValueError("body too large")
            return self.rfile.read(n) if n else b""

        def send(self, code: int, payload, content_type="text/plain; charset=utf-8", extra=None):
            data = payload if isinstance(payload, bytes) else (
                payload.encode() if isinstance(payload, str) else json.dumps(payload).encode())
            if not isinstance(payload, (bytes, str)):
                content_type = "application/json"
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Access-Control-Allow-Origin", "*")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)

        def challenge(self):
            # The browser answers this with the password already saved for the realm,
            # so the web UI and the dashboard share one sign-in.
            return self.send(401, "TimeTracker: sign in with any user name and the key as password.\n",
                             extra={"WWW-Authenticate": 'Basic realm="TimeTracker"'})

        def static(self, rel: str):
            """A file of the built dashboard. Hashed assets are cached for good, the page never."""
            file = os.path.realpath(os.path.join(dashboard_root, rel or "index.html"))
            if not file.startswith(dashboard_root + os.sep) or not os.path.isfile(file):
                missing = "" if os.path.isdir(dashboard_root) else " (not built: npm run build in server/dashboard)"
                return self.send(404, f"not found{missing}\n")
            with open(file, "rb") as f:
                data = f.read()
            ext = os.path.splitext(file)[1].lower()
            ctype = CONTENT_TYPES.get(ext) or mimetypes.guess_type(file)[0] or "application/octet-stream"
            cache = "public, max-age=31536000, immutable" if rel.startswith("assets/") else "no-cache"
            return self.send(200, data, ctype, extra={"Cache-Control": cache})

        def mcp_route(self, path: str):
            if not self.authorized(read=True):
                self.close_connection = True
                if path.startswith("/mcp/"):
                    return self.send(404, "not found\n")  # no 401: clients would start OAuth discovery
                return self.send(401, "bad key\n", extra={"WWW-Authenticate": "Bearer"})
            try:
                message = json.loads(self.body() or b"{}")
            except ValueError:
                return self.send(400, {"jsonrpc": "2.0", "id": None,
                                       "error": {"code": -32700, "message": "parse error"}})
            batch = message if isinstance(message, list) else [message]
            replies = [r for m in batch if isinstance(m, dict)
                       if (r := mcp.handle(m, relay, whoop, state_json, activity, labeler)) is not None]
            if not replies:
                return self.send(202, b"")
            return self.send(200, replies if isinstance(message, list) else replies[0])

        def whoop_route(self, path: str):
            if whoop is None:
                return self.send(404, "WHOOP is not set up: set TT_WHOOP_CLIENT_ID and TT_WHOOP_CLIENT_SECRET\n")
            q = self.query()
            redirect = (public_url or f"https://{self.headers.get('Host')}").rstrip("/") + "/tt/whoop/callback"
            if path == "/tt/whoop/callback":
                # WHOOP sends the browser here; the signed state stands in for the key.
                if not whoop.state_ok(q.get("state", "")):
                    return self.send(403, "bad state\n")
                if q.get("error"):
                    return self.send(400, f"WHOOP said: {q.get('error')} {q.get('error_description', '')}\n")
                try:
                    whoop.connect(q.get("code", ""), redirect)
                except Exception as e:
                    return self.send(502, f"WHOOP token exchange failed: {e}\n")
                return self.send(200, "WHOOP connected. The relay is pulling your data now; "
                                      "/tt/whoop/status shows how far it got.\n")
            if path == "/tt/whoop/connect":
                # No key: it only starts WHOOP's own sign-in (Gabe, 2026-11-23: no key juggling).
                return self.send(302, "", extra={"Location": whoop.auth_url(redirect)})
            if not self.authorized(read=True):
                return self.challenge()
            if path == "/tt/whoop/status":
                return self.send(200, whoop.status())
            if path == "/tt/whoop":
                since = None
                if q.get("days"):
                    since = datetime.now(timezone.utc) - timedelta(days=float(q["days"]))
                return self.send(200, whoop.records(q.get("kind"), since))
            return self.send(404, "not found\n")

        def block_route(self, path: str):
            """/tt/block/v1: deciders write with their own signed token; the TT key
            reads (the phone's inbox, the owner's state) but can never block."""
            if blocking is None:
                return self.send(404, {"error": "not_set_up", "detail": "set TT_BLOCK_DECIDERS"})
            auth = self.headers.get("Authorization", "")
            bearer = auth[7:].strip() if auth.startswith("Bearer ") else None
            decider = blocking.decider_for(bearer)
            if decider is not None:
                self.agent = f"decider:{decider.name}"
            q = self.query()
            try:
                if self.command == "POST":
                    try:
                        body = self.body()
                    except ValueError as e:
                        return self.send(413, {"error": "invalid", "detail": str(e)})
                    if decider is None:
                        self.close_connection = True
                        if self.authorized(read=True):
                            return self.send(403, {"error": "scope", "detail": "the TimeTracker key can't block; "
                                                   "use a decider token"})
                        return self.send(401, {"error": "unauthenticated", "detail": "decider token required"})
                    status, answer = blocking.command(decider, self.headers, path, body)
                    return self.send(status, answer)
                if path == blockmod.PREFIX + "/inbox":
                    if decider is not None or not self.authorized():
                        return self.send(401, {"error": "unauthenticated", "detail": "the phone's key only"})
                    return self.send(200, blocking.inbox(int(q.get("after") or 0)))
                if decider is not None:
                    blocking.need(decider, "read")
                elif not self.authorized(read=True):
                    return self.send(401, {"error": "unauthenticated", "detail": "decider token or TimeTracker key"})
                if path == blockmod.PREFIX + "/state":
                    return self.send(200, blocking.state())
                if path == blockmod.PREFIX + "/sets":
                    return self.send(200, blocking.sets())
                if path == blockmod.PREFIX + "/events":
                    return self.send(200, blocking.events(float(q.get("after") or 0), min(int(q.get("limit") or 500), 2000)))
                m = re.fullmatch(re.escape(blockmod.PREFIX) + r"/blocks/([^/]+)", path)
                if m:
                    b = blocking.block(m.group(1))
                    return self.send(200, b) if b else self.send(404, {"error": "not_found", "detail": "no such block"})
                return self.send(404, {"error": "not_found", "detail": "no such route"})
            except blockmod.Refused as e:
                return self.send(e.status, e.body())
            except ValueError as e:
                return self.send(400, {"error": "invalid", "detail": str(e)})

        # ------------------------------------------------------------ routes

        def do_OPTIONS(self):
            if self.path.startswith("/tt/"):
                self.send(204, b"", extra={"Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                                           "Access-Control-Allow-Headers": "Authorization, Content-Type, TT-Timestamp, TT-Nonce, TT-Signature",
                                           "Access-Control-Max-Age": "86400"})
            else:
                self.proxy()

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            if path.startswith(blockmod.PREFIX + "/"):
                return self.block_route(path)
            if path == "/tt/health":
                return self.send(200, {"ok": relay.last_error is None, "error": relay.last_error,
                                       "last_sync": relay.last_sync})
            if path == "/tt/state":
                if not self.authorized(read=True):
                    return self.challenge()
                return self.send(200, state_json(relay, float(self.query().get("hours", 6))))
            if path in ("/tt/activity", "/tt/summary"):
                if not self.authorized(read=True):
                    return self.challenge()
                if relay.aw is None:
                    return self.send(503, "no ActivityWatch\n")
                try:
                    if path == "/tt/activity":
                        ctype, body = activity.activity(relay.aw, self.query())
                        return self.send(200, body, ctype)
                    return self.send(200, activity.summary(relay.aw, self.query()))
                except ValueError as e:
                    return self.send(400, f"{e}\n")
                except Exception as e:
                    return self.send(502, f"{type(e).__name__}: {e}\n")
            if path.startswith("/tt/whoop"):
                return self.whoop_route(path)
            if path == "/mcp" or path.startswith("/mcp/"):
                return self.send(405, "POST only (stateless MCP, no SSE stream)\n", extra={"Allow": "POST"})
            if path in ("/tt/claude", "/tt/claude/blocks"):
                if not self.authorized(read=True):
                    return self.challenge()
                q = self.query()
                try:
                    if path == "/tt/claude":
                        end = parse_ts(q.get("end")) or datetime.now(timezone.utc)
                        start = parse_ts(q.get("start")) or end - timedelta(hours=float(q.get("hours", 24)))
                        return self.send(200, claudelog.events(relay.store, start, end, q.get("who")))
                    if relay.aw is None:
                        return self.send(503, "no ActivityWatch\n")
                    return self.send(200, claudelog.blocks(relay.aw, relay.store, labeler, q))
                except ValueError as e:
                    return self.send(400, f"{e}\n")
            if path == "/tt/story":
                if not self.authorized(read=True):
                    return self.challenge()
                q = self.query()
                day = q.get("day") or daystory.today(datetime.now(timezone.utc))
                if q.get("refresh") == "1":
                    if self.agent is not None:
                        return self.send(403, "a read key can't write stories\n")
                    if relay.aw is None or labeler is None:
                        return self.send(503, "no ActivityWatch or no LLM provider\n")
                    try:
                        daystory.write_now(relay, whoop, labeler, day)
                    except Exception as e:
                        return self.send(502, f"{type(e).__name__}: {e}\n")
                return self.send(200, {"day": day, "stories": daystory.stories(relay.store, day)})
            if path == "/tt/coverage":
                if not self.authorized(read=True):
                    return self.challenge()
                q = self.query()
                try:
                    out = coverage.coverage(relay.store, min(float(q.get("days", 7)), 90),
                                            q.get("tz") or "America/Los_Angeles")
                except ValueError as e:
                    return self.send(400, f"{e}\n")
                out["laptops"] = laptop_last(relay)
                return self.send(200, out)
            if path == "/tt/events":
                if not self.authorized(read=True):
                    return self.challenge()
                q = self.query()
                day = q.get("day") or daystory.today(datetime.now(timezone.utc))
                if q.get("refresh") == "1":
                    if self.agent is not None:
                        return self.send(403, "a read key can't make events\n")
                    if relay.aw is None or labeler is None:
                        return self.send(503, "no ActivityWatch or no LLM provider\n")
                    try:
                        events.make(relay, whoop, labeler, day)
                    except Exception as e:
                        return self.send(502, f"{type(e).__name__}: {e}\n")
                return self.send(200, {"day": day, **(events.latest(relay.store, day) or {"events": []})})
            if path == "/tt/lines":
                if not self.authorized(read=True):
                    return self.challenge()
                q = self.query()
                since = parse_ts(q.get("start")) or datetime.now(timezone.utc) - timedelta(hours=float(q.get("hours", 24)))
                until = iso_utc(parse_ts(q["end"])) if parse_ts(q.get("end")) else None
                kinds = {k for k in q.get("kinds", "").split(",") if k}
                out = []
                for _, ts, raw, _ in relay.store.rows(q.get("source", "ios"), since):
                    if until and ts >= until:
                        break
                    if kinds and (parse_line(raw) or {}).get("kind") not in kinds:
                        continue
                    out.append(raw + "\n")
                return self.send(200, "".join(out))
            if path == "/app":
                return self.send(301, "", extra={"Location": "/app/"})
            if path.startswith("/app/"):
                if not self.authorized():
                    return self.challenge()
                return self.static(urllib.parse.unquote(path[len("/app/"):]))
            self.proxy()

        def do_POST(self):
            path = urllib.parse.urlsplit(self.path).path
            if path.startswith(blockmod.PREFIX + "/"):
                return self.block_route(path)
            if path in ("/tt/ingest", "/tt/safari"):
                if not self.authorized(ingest=True):
                    return self.send(401, "bad key\n")
                try:
                    body = self.body().decode("utf-8", "replace")
                except ValueError as e:
                    return self.send(413, f"{e}\n")
                if path == "/tt/ingest":
                    return self.send(200, ingest(relay, self.query(), body) + "\n")
                return self.send(200, ingest_safari(relay, self.query(), body))
            if path == "/mcp" or path.startswith("/mcp/"):
                return self.mcp_route(path)
            if path == "/tt/claude":
                if not self.authorized():
                    return self.send(401, "bad key\n")
                try:
                    return self.send(200, claudelog.ingest(relay.store, self.body().decode("utf-8", "replace")))
                except ValueError as e:
                    return self.send(400, f"{e}\n")
            if path == "/tt/labels":
                if not self.authorized():
                    self.close_connection = True  # the unread body would be taken for the next request
                    return self.challenge()
                try:
                    blocks = json.loads(self.body() or b"{}").get("blocks")
                except (ValueError, AttributeError):
                    return self.send(400, "expected {\"blocks\": [...]}\n")
                if labeler is None:
                    return self.send(200, {"labels": {}, "model": None})
                return self.send(200, labeler.label(blocks))
            self.proxy()

        def do_DELETE(self):
            self.proxy()

        def do_PUT(self):
            self.proxy()

        def proxy(self):
            path = urllib.parse.urlsplit(self.path).path
            reading = path.startswith("/api/0/") and (self.command in ("GET", "HEAD") or (
                self.command == "POST" and path.rstrip("/") == "/api/0/query"))
            if not self.authorized(read=reading):
                return self.challenge()
            # ActivityWatch refuses any browser Origin but its own address, so the
            # web UI's queries and settings fail through here. The relay checks it
            # instead: its own pages may write, other sites may not (they could
            # ride the browser's saved sign-in), and ActivityWatch never sees it.
            origin = self.headers.get("Origin")
            if origin and urllib.parse.urlsplit(origin).netloc != self.headers.get("Host"):
                return self.send(403, "cross-site request\n")
            try:
                body = self.body()
                conn = http.client.HTTPConnection(aw.hostname, aw.port or 80, timeout=60)
                headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_HEADERS | {"origin"}}
                headers["Host"] = "localhost:5600"
                if aw_api_key:
                    headers["Authorization"] = f"Bearer {aw_api_key}"
                conn.request(self.command, self.path, body=body or None, headers=headers)
                res = conn.getresponse()
                data = res.read()
                conn.close()
            except Exception as e:
                return self.send(502, f"ActivityWatch unreachable: {e}\n")
            self.send_response(res.status)
            for k, v in res.getheaders():
                if k.lower() not in HOP_HEADERS:
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

    return Handler


def ingest(relay: Relay, q: dict[str, str], body: str) -> str:
    """Store a batch of phone lines; answer "full" if TT Sync should send the whole file."""
    raw = body.split("\n") if body else []
    devs = sorted({d["dev"] for d in map(parse_line, raw) if d and d.get("dev")})
    new, earliest = relay.store.add_lines(raw, "ios", q.get("dev"))
    adopted = relay.store.adopt_generic()
    if adopted:
        relay.mark(*adopted)
        relay.prune_generic = True
    devs = [relay.store.real_device() or d if d in GENERIC_DEVICES else d for d in devs]
    for dev in devs or ([q["dev"]] if q.get("dev") else []):
        relay.mark(dev, earliest)
    name, mode = q.get("file"), q.get("mode", "full")
    if not name:
        return "ok"
    dev = q.get("dev") or (devs[0] if devs else "unknown")
    try:
        total = int(float(q["lines"])) if q.get("lines") else None
    except ValueError:
        total = None
    if mode == "tail" and total is not None:
        if relay.store.known(dev, name) < total - len(raw):
            return "full"  # lines before this tail never arrived
    relay.store.set_known(dev, name, total if total is not None else len(raw))
    return "ok"


def ingest_safari(relay: Relay, q: dict[str, str], body: str) -> dict:
    body = body.strip()
    records: list = []
    if body.startswith("["):
        try:
            records = json.loads(body)
        except json.JSONDecodeError:
            records = []
    else:
        for line in body.splitlines():
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    records = [r for r in records if isinstance(r, dict)]
    lines = [json.dumps(r, sort_keys=True, ensure_ascii=False) for r in records]
    new, earliest = relay.store.add_lines(lines, "safari", q.get("dev"))
    if earliest is not None:
        devices = relay.devices(datetime.now(timezone.utc))
        if devices:
            relay.mark(devices[0], earliest)
    return {"ok": True, "received": len(records), "new": new}


def parse_read_keys(value: str) -> dict[str, str]:
    """TT_READ_KEYS: "name:key,name:key", one read-only key per agent."""
    out: dict[str, str] = {}
    for item in filter(None, (x.strip() for x in value.split(","))):
        name, sep, k = item.partition(":")
        name, k = name.strip(), k.strip()
        if not sep or not re.fullmatch(r"[A-Za-z0-9_.-]+", name) or len(k) < 16:
            raise ValueError("TT_READ_KEYS is name:key pairs separated by commas; names are letters, digits, "
                             "-_. and keys at least 16 characters.")
        if name in out:
            raise ValueError(f"TT_READ_KEYS names {name!r} twice.")
        out[name] = k
    return out


def supervise(command: str) -> None:
    """Run ActivityWatch's server and restart it if it exits."""
    delay = 1
    while True:
        started = time.time()
        log("starting:", command)
        code = subprocess.call(command, shell=True)
        log(f"ActivityWatch server exited with {code}")
        delay = 1 if time.time() - started > 60 else min(delay * 2, 60)
        time.sleep(delay)


def main(argv=None) -> None:
    key = os.environ.get("TT_KEY")
    if not key or len(key) < 16:
        sys.exit("Set TT_KEY to a random string of at least 16 characters (e.g. `openssl rand -hex 24`).")
    data = os.environ.get("TT_DATA", "data")
    os.makedirs(data, exist_ok=True)
    aw_url = os.environ.get("TT_AW_URL", "http://127.0.0.1:5600")
    aw_api_key = os.environ.get("TT_AW_API_KEY") or None
    if os.environ.get("TT_AW_COMMAND"):
        threading.Thread(target=supervise, args=(os.environ["TT_AW_COMMAND"],), daemon=True).start()

    relay = Relay(Store(os.path.join(data, "tt.db")), awsync.AW(aw_url, aw_api_key))
    relay.backup_dir = os.path.join(data, "backups")

    host, port = os.environ.get("TT_HOST", "0.0.0.0"), int(os.environ.get("PORT", os.environ.get("TT_PORT", 8080)))
    ingest_key = os.environ.get("TT_INGEST_KEY") or None
    if ingest_key and len(ingest_key) < 16:
        sys.exit("TT_INGEST_KEY must be at least 16 characters.")
    try:
        read_keys = parse_read_keys(os.environ.get("TT_READ_KEYS", ""))
    except ValueError as e:
        sys.exit(str(e))
    dashboard = os.environ.get("TT_DASHBOARD") or DASHBOARD
    labeler = Labeler(os.path.join(data, "labels.db"), log=log)
    whoop = None
    if os.environ.get("TT_WHOOP_CLIENT_ID") and os.environ.get("TT_WHOOP_CLIENT_SECRET"):
        whoop = Whoop(os.path.join(data, "whoop.db"), os.environ["TT_WHOOP_CLIENT_ID"],
                      os.environ["TT_WHOOP_CLIENT_SECRET"], key, log=log)
        threading.Thread(target=whoop.run_forever, daemon=True).start()
    relay.whoop = whoop
    threading.Thread(target=relay.run_forever, daemon=True).start()
    relay.wake.set()
    daystory.start(relay, whoop, labeler, log=log)
    blocking = None
    if os.environ.get("TT_BLOCK_DECIDERS"):
        try:
            deciders = blockmod.parse_deciders(os.environ["TT_BLOCK_DECIDERS"],
                                               [key, ingest_key or ""] + list(read_keys.values()))
        except ValueError as e:
            sys.exit(str(e))
        blocking = blockmod.Blocking(os.path.join(data, "blocking.db"), relay.store, deciders)
        relay.blocking = blocking  # for the read-only MCP tools
        log("blocking API: deciders", ", ".join(f"{d.name} ({'+'.join(sorted(d.scopes))})" for d in deciders.values()))
    server = ThreadingHTTPServer((host, port), make_handler(relay, key, aw_url, aw_api_key, ingest_key, dashboard,
                                                            labeler, read_keys, whoop,
                                                            os.environ.get("TT_PUBLIC_URL"), blocking))
    log(f"tt-relay listening on {host}:{port}, ActivityWatch at {aw_url}, data in {data}")
    log("block labels from:", ", ".join(f"{p.name}/{p.model}" for p in labeler.chain) or "nobody (none configured)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
