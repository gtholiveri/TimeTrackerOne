"""The blocking API: deciders ask the phone to block and unblock apps.

The relay is a mailbox here, not the authority. A decider (a bedtime rule, a
drift judge, Hermes) sends a signed command; the relay checks who it is, what
it may do and the limits, stores the command, and hands it to the phone,
which checks the signature and its own limits again before it touches Screen
Time. What the phone did comes back as ordinary local-first lines
(kind=block, blockauth, blocksets, blockdecider), and /tt/block/v1/state is
built from them. The plan: https://claude.ai/artifact/NFHwdGo4oA4RH6AvEZg1r3

Deciders (TT_BLOCK_DECIDERS, comma separated):

    name:TOKEN:scope+scope:PUBLIC_KEY_HEX

TOKEN is the decider's bearer token (at least 24 characters, never the one
TT key: that key can't block). The public key is the decider's Ed25519 key;
ttblock.py makes both. Scopes: read, create, extend, lift. Only deciders that
work from activity data get lift, never a chat agent he can talk to.

Every write carries TT-Timestamp (unix seconds), TT-Nonce and TT-Signature
(base64 Ed25519) over signing_message(). The phone verifies the same bytes.

    POST /tt/block/v1/blocks            create   {"id", "sets", "duration_min" | "end",
                                                  "start"?, "strength"?, "reason", "extra_domains"?,
                                                  "lifter"?, "dry_run"?}
    POST /tt/block/v1/blocks/ID/extend  extend   {"id", "add_min"?, "add_sets"?, "strength"?}
    POST /tt/block/v1/blocks/ID/lift    lift     {"id", "basis": {"state_at", ...}, "reason"}
    GET  /tt/block/v1/state             read     active, scheduled and recent blocks, auth, sets
    GET  /tt/block/v1/blocks/ID         read     one block and its history
    GET  /tt/block/v1/events?after=N    read     the audit log
    GET  /tt/block/v1/sets              read     block set names the phone reported
    GET  /tt/block/v1/inbox?after=N     the phone (TT key): signed commands + the decider list
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import re
import sqlite3
import threading
import time
from datetime import datetime, timedelta, timezone

from . import ed25519
from .lines import parse_line, parse_ts
from .store import iso_utc

PREFIX = "/tt/block/v1"
SCOPES = {"read", "create", "extend", "lift"}
STRENGTHS = ["soft", "firm", "hard"]

# Limits. The phone enforces the same ones (TTBlockLimits in the app).
MIN_MINUTES = 15            # Screen Time schedules can't be shorter
MAX_MINUTES = 240           # one API block
DAY_BUDGET_MINUTES = 480    # API block minutes created per rolling 24 h, all deciders
CREATES_PER_HOUR = 6        # all deciders
LIFTS_PER_HOUR = 6          # all deciders
MIN_ACTIVE_BEFORE_LIFT = 5 * 60
SKEW = 300                  # seconds a signed timestamp may be off
BASIS_MAX_AGE = 15 * 60     # a lift's evidence must be this fresh
MAX_START_AHEAD = timedelta(days=7)
REASON_MAX = 140
ID_RE = re.compile(r"^[A-Za-z0-9_.:-]{8,64}$")
SET_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
DOMAIN_RE = re.compile(r"^(?=.{1,253}$)([a-z0-9-]{1,63}\.)+[a-z]{2,63}$")

SCHEMA = """
CREATE TABLE IF NOT EXISTS block_commands (
    seq INTEGER PRIMARY KEY,
    decider TEXT NOT NULL,
    op TEXT NOT NULL,            -- create | extend | lift
    block TEXT NOT NULL,         -- the block the command is about
    cmd TEXT NOT NULL,           -- the command's own id (idempotency)
    path TEXT NOT NULL,
    body TEXT NOT NULL,          -- exactly the bytes that were signed
    ts INTEGER NOT NULL,
    nonce TEXT NOT NULL,
    sig TEXT NOT NULL,
    minutes INTEGER NOT NULL DEFAULT 0,
    dry_run INTEGER NOT NULL DEFAULT 0,
    received REAL NOT NULL,
    UNIQUE (decider, nonce),
    UNIQUE (decider, cmd)
);
"""


class Refused(Exception):
    def __init__(self, status: int, code: str, detail: str, **extra):
        super().__init__(detail)
        self.status, self.code, self.detail, self.extra = status, code, detail, extra

    def body(self) -> dict:
        return {"error": self.code, "detail": self.detail, **self.extra}


def signing_message(decider: str, ts: str, nonce: str, method: str, path: str, body: bytes) -> bytes:
    """What a decider signs: these lines, joined by \\n, as UTF-8."""
    return "\n".join(["ttblock/1", decider, ts, nonce, method.upper(), path,
                      hashlib.sha256(body).hexdigest()]).encode()


class Decider:
    def __init__(self, name: str, token: str, scopes: set[str], public: bytes):
        self.name, self.token, self.scopes, self.public = name, token, scopes, public

    def public_info(self) -> dict:
        return {"name": self.name, "scopes": sorted(self.scopes),
                "public_key": base64.b64encode(self.public).decode()}


def parse_deciders(value: str, forbidden: list[str] = ()) -> dict[str, Decider]:
    out: dict[str, Decider] = {}
    for item in filter(None, (x.strip() for x in value.split(","))):
        parts = item.split(":")
        if len(parts) != 4:
            raise ValueError("TT_BLOCK_DECIDERS entries are name:token:scope+scope:public_key_hex")
        name, token, scopes, pub = (s.strip() for s in parts)
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", name) or name in out:
            raise ValueError(f"TT_BLOCK_DECIDERS: bad or repeated name {name!r}")
        if len(token) < 24 or any(f and hmac.compare_digest(token.encode(), f.encode()) for f in forbidden):
            raise ValueError(f"TT_BLOCK_DECIDERS: {name}'s token must be its own, at least 24 characters")
        scope_set = set(filter(None, scopes.split("+")))
        if not scope_set or not scope_set <= SCOPES:
            raise ValueError(f"TT_BLOCK_DECIDERS: {name}'s scopes must be from {sorted(SCOPES)}")
        try:
            public = bytes.fromhex(pub)
        except ValueError:
            public = b""
        if len(public) != 32:
            raise ValueError(f"TT_BLOCK_DECIDERS: {name}'s public key must be 64 hex characters")
        out[name] = Decider(name, token, scope_set, public)
    return out


def _now() -> float:
    return time.time()


class Blocking:
    def __init__(self, db_path: str, store, deciders: dict[str, Decider], clock=_now):
        self.db = sqlite3.connect(db_path, check_same_thread=False)
        self.db.executescript(SCHEMA)
        self.lock = threading.Lock()
        self.store = store
        self.deciders = deciders
        self.clock = clock

    # ------------------------------------------------------------ auth

    def decider_for(self, bearer: str | None) -> Decider | None:
        if not bearer:
            return None
        for d in self.deciders.values():
            if hmac.compare_digest(bearer.encode(), d.token.encode()):
                return d
        return None

    def check_signature(self, d: Decider, headers, method: str, path: str, body: bytes) -> tuple[int, str, str]:
        ts, nonce, sig = (headers.get(h) or "" for h in ("TT-Timestamp", "TT-Nonce", "TT-Signature"))
        if not ts or not nonce or not sig:
            raise Refused(401, "unsigned", "TT-Timestamp, TT-Nonce and TT-Signature are required")
        try:
            ts_i = int(ts)
            raw_sig = base64.b64decode(sig, validate=True)
        except ValueError:
            raise Refused(401, "bad_signature", "TT-Timestamp must be unix seconds and TT-Signature base64")
        if abs(self.clock() - ts_i) > SKEW:
            raise Refused(401, "stale", f"TT-Timestamp is more than {SKEW} s from the relay's clock")
        if not re.fullmatch(r"[A-Za-z0-9_-]{16,64}", nonce):
            raise Refused(401, "bad_nonce", "TT-Nonce must be 16-64 letters, digits, - or _")
        if not ed25519.verify(d.public, signing_message(d.name, ts, nonce, method, path, body), raw_sig):
            raise Refused(401, "bad_signature", "the signature doesn't match this decider's key")
        return ts_i, nonce, sig

    @staticmethod
    def need(d: Decider, scope: str) -> None:
        if scope not in d.scopes:
            raise Refused(403, "scope", f"{d.name} doesn't have the {scope} scope")

    # ------------------------------------------------------------ writes

    def command(self, d: Decider, headers, path: str, body: bytes) -> tuple[int, dict]:
        """A signed POST from a decider. Returns (status, answer) or raises Refused."""
        m = re.fullmatch(re.escape(PREFIX) + r"/blocks(?:/([^/]+)/(extend|lift))?", path)
        if not m:
            raise Refused(404, "not_found", "no such route")
        op = m.group(2) or "create"
        self.need(d, op)
        ts, nonce, sig = self.check_signature(d, headers, "POST", path, body)
        try:
            data = json.loads(body or b"{}")
        except ValueError:
            raise Refused(400, "invalid", "the body must be JSON")
        if not isinstance(data, dict):
            raise Refused(400, "invalid", "the body must be a JSON object")
        cmd = str(data.get("id") or "")
        if not ID_RE.match(cmd):
            raise Refused(400, "invalid", "id (the command's idempotency key) must be 8-64 letters, digits or -_.:")
        text = body.decode("utf-8")
        with self.lock:
            dup = self.db.execute("SELECT seq, op, block, body FROM block_commands WHERE decider = ? AND cmd = ?",
                                  (d.name, cmd)).fetchone()
            if dup:
                if dup[3] != text or dup[1] != op:
                    raise Refused(409, "conflict", "this id was already used with a different command")
                return 202, {"block": dup[2], "seq": dup[0], "status": "queued", "repeat": True}
        if op == "create":
            block, minutes, dry = cmd, self.validate_create(data), bool(data.get("dry_run"))
        else:
            block = m.group(1)
            minutes, dry = self.validate_change(d, op, block, data), False
        with self.lock, self.db:
            try:
                cur = self.db.execute(
                    "INSERT INTO block_commands (decider, op, block, cmd, path, body, ts, nonce, sig, minutes, "
                    "dry_run, received) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    (d.name, op, block, cmd, path, text, ts, nonce, sig, minutes, int(dry), self.clock()))
            except sqlite3.IntegrityError:
                raise Refused(401, "replay", "this nonce was already used")
        return 202, {"block": block, "seq": cur.lastrowid, "status": "dry_run" if dry else "queued"}

    def _count(self, op: str, since: float, dry: bool = False) -> int:
        with self.lock:
            return self.db.execute("SELECT COUNT(*) FROM block_commands WHERE op = ? AND received >= ? "
                                   "AND dry_run = ?", (op, since, int(dry))).fetchone()[0]

    def _minutes(self, since: float) -> int:
        with self.lock:
            return self.db.execute("SELECT COALESCE(SUM(minutes), 0) FROM block_commands WHERE received >= ? "
                                   "AND dry_run = 0", (since,)).fetchone()[0]

    def validate_create(self, data: dict) -> int:
        sets = data.get("sets")
        if not isinstance(sets, list) or not sets or not all(isinstance(s, str) and SET_RE.match(s) for s in sets):
            raise Refused(400, "invalid", "sets must be a non-empty list of block set names")
        known = set(self.sets().get("names", {}))
        unknown = [s for s in sets if known and s not in known]
        if unknown:
            raise Refused(400, "unknown_set", f"the phone has no set named {', '.join(unknown)}", known=sorted(known))
        domains = data.get("extra_domains") or []
        if not isinstance(domains, list) or not all(isinstance(x, str) and DOMAIN_RE.match(x) for x in domains) \
                or len(domains) > 50:
            raise Refused(400, "invalid", "extra_domains must be up to 50 plain domain names")
        reason = data.get("reason")
        if not isinstance(reason, str) or not reason.strip() or len(reason) > REASON_MAX or \
                re.search(r"https?://|www\.", reason):
            raise Refused(400, "invalid", f"reason must be plain text, 1-{REASON_MAX} characters, no links")
        if data.get("strength", "firm") not in STRENGTHS[:2]:
            raise Refused(400, "invalid", "strength must be soft or firm (hard is for policies set on the phone)")
        if data.get("lifter") is not None and data["lifter"] not in self.deciders:
            raise Refused(400, "invalid", "lifter must name a decider")
        now = datetime.fromtimestamp(self.clock(), timezone.utc)
        start = now if data.get("start", "now") == "now" else parse_ts(data.get("start"))
        if start is None:
            raise Refused(400, "invalid", "start must be \"now\" or an ISO time with an offset")
        if start - now > MAX_START_AHEAD:
            raise Refused(422, "limit_exceeded", "start is more than 7 days ahead", limit="max_start_ahead")
        if "duration_min" in data:
            try:
                minutes = int(data["duration_min"])
            except (TypeError, ValueError):
                raise Refused(400, "invalid", "duration_min must be a whole number")
        elif parse_ts(data.get("end")):
            minutes = int((parse_ts(data["end"]) - max(start, now)).total_seconds() // 60)
        else:
            raise Refused(400, "invalid", "give duration_min or end")
        if minutes < MIN_MINUTES:
            raise Refused(422, "limit_exceeded", f"blocks last at least {MIN_MINUTES} minutes (Screen Time's "
                          "shortest schedule); lift it early instead", limit="min_duration")
        if minutes > MAX_MINUTES:
            raise Refused(422, "limit_exceeded", f"one API block lasts at most {MAX_MINUTES} minutes",
                          limit="max_duration")
        if data.get("dry_run"):
            return minutes
        t = self.clock()
        if self._count("create", t - 3600) >= CREATES_PER_HOUR:
            raise Refused(429, "budget", f"at most {CREATES_PER_HOUR} new blocks an hour", retry_after=600)
        if self._minutes(t - 86400) + minutes > DAY_BUDGET_MINUTES:
            raise Refused(429, "budget", f"API blocks are capped at {DAY_BUDGET_MINUTES} minutes per 24 hours",
                          retry_after=3600)
        return minutes

    def issued(self, block: str) -> tuple[str, dict] | None:
        with self.lock:
            row = self.db.execute("SELECT decider, body FROM block_commands WHERE op = 'create' AND block = ? "
                                  "AND dry_run = 0", (block,)).fetchone()
        return (row[0], json.loads(row[1])) if row else None

    def validate_change(self, d: Decider, op: str, block: str, data: dict) -> int:
        made = self.issued(block)
        if made is None:
            raise Refused(404, "not_found", "no block with that id")
        issuer, original = made
        if d.name not in (issuer, original.get("lifter")):
            raise Refused(403, "not_yours", "only the decider that made a block (or its named lifter) can change it")
        state = self.block(block)
        if state and state["status"] in ("ended", "rejected", "missed"):
            raise Refused(409, "ended", f"that block already {state['status']}")
        if op == "extend":
            add = data.get("add_min", 0)
            sets = data.get("add_sets") or []
            if not isinstance(add, int) or add < 0 or not isinstance(sets, list) or \
                    not all(isinstance(s, str) and SET_RE.match(s) for s in sets):
                raise Refused(400, "invalid", "add_min must be a whole number >= 0 and add_sets a list of set names")
            if data.get("strength") is not None and data["strength"] not in STRENGTHS[:2]:
                raise Refused(400, "invalid", "strength must be soft or firm")
            if not add and not sets and data.get("strength") is None:
                raise Refused(400, "invalid", "nothing to extend")
            total = int(original.get("duration_min") or 0) + self._extended(block) + add
            if total > MAX_MINUTES:
                raise Refused(422, "limit_exceeded", f"one API block lasts at most {MAX_MINUTES} minutes in all",
                              limit="max_duration")
            if add and self._minutes(self.clock() - 86400) + add > DAY_BUDGET_MINUTES:
                raise Refused(429, "budget", f"API blocks are capped at {DAY_BUDGET_MINUTES} minutes per 24 hours",
                              retry_after=3600)
            return add
        # lift
        basis = data.get("basis")
        reason = data.get("reason")
        if not isinstance(basis, dict) or not basis.get("state_at"):
            raise Refused(400, "invalid", "a lift needs basis.state_at: the time of the activity evidence")
        if not isinstance(reason, str) or not reason.strip() or len(reason) > REASON_MAX:
            raise Refused(400, "invalid", f"reason must be 1-{REASON_MAX} characters")
        at = parse_ts(basis["state_at"])
        now = datetime.fromtimestamp(self.clock(), timezone.utc)
        if at is None or at > now + timedelta(seconds=SKEW) or (now - at).total_seconds() > BASIS_MAX_AGE:
            raise Refused(422, "stale_basis", f"basis.state_at must be within the last {BASIS_MAX_AGE // 60} minutes")
        # The evidence must be real: the phone (or laptop, via Safari) recorded something around then.
        recent = [r for r in self.store.rows("ios", at - timedelta(minutes=10)) if r[1] <= iso_utc(at + timedelta(minutes=1))]
        if not recent:
            raise Refused(422, "no_evidence", "TimeTracker recorded nothing in the 10 minutes before basis.state_at")
        if state and state.get("active_since"):
            since = parse_ts(state["active_since"])
            if since and (now - since).total_seconds() < MIN_ACTIVE_BEFORE_LIFT:
                raise Refused(422, "limit_exceeded", "a block must be up 5 minutes before it can be lifted",
                              limit="min_active_before_lift")
        if self._count("lift", self.clock() - 3600) >= LIFTS_PER_HOUR:
            raise Refused(429, "budget", f"at most {LIFTS_PER_HOUR} lifts an hour", retry_after=600)
        return 0

    def _extended(self, block: str) -> int:
        with self.lock:
            return self.db.execute("SELECT COALESCE(SUM(minutes), 0) FROM block_commands WHERE op = 'extend' "
                                   "AND block = ?", (block,)).fetchone()[0]

    # ------------------------------------------------------------ the phone's side

    def inbox(self, after: int) -> dict:
        with self.lock:
            rows = self.db.execute("SELECT seq, decider, op, block, cmd, path, body, ts, nonce, sig FROM "
                                   "block_commands WHERE seq > ? AND dry_run = 0 ORDER BY seq LIMIT 200",
                                   (after,)).fetchall()
        return {"commands": [{"seq": r[0], "decider": r[1], "op": r[2], "block": r[3], "id": r[4], "method": "POST",
                              "path": r[5], "body": r[6], "ts": str(r[7]), "nonce": r[8], "sig": r[9]}
                             for r in rows],
                "deciders": [d.public_info() for d in self.deciders.values()]}

    # ------------------------------------------------------------ reads

    def _lines(self, kinds: set[str], hours: float = 72) -> list[dict]:
        since = datetime.fromtimestamp(self.clock(), timezone.utc) - timedelta(hours=hours)
        out = []
        for _, _, raw, received in self.store.rows("ios", since):
            if "|kind=block" not in raw:
                continue
            d = parse_line(raw)
            if d and d.get("kind") in kinds:
                d["received"] = received
                out.append(d)
        return out

    def sets(self) -> dict:
        lines = self._lines({"blocksets"}, hours=24 * 30)
        if not lines:
            return {"names": {}, "reported": None}
        last = lines[-1]
        names = {}
        for item in filter(None, (last.get("names") or "").split(",")):
            name, _, count = item.partition(":")
            names[name] = int(count) if count.isdigit() else None
        return {"names": names, "reported": last.get("ts")}

    def blocks(self) -> dict[str, dict]:
        out: dict[str, dict] = {}
        with self.lock:
            rows = self.db.execute("SELECT seq, decider, op, block, body, received, dry_run FROM block_commands "
                                   "WHERE received >= ? ORDER BY seq", (self.clock() - 72 * 3600,)).fetchall()
        for seq, decider, op, block, body, received, dry in rows:
            data = json.loads(body)
            if op == "create":
                out[block] = {"id": block, "decider": decider, "sets": data.get("sets"),
                              "reason": data.get("reason"), "strength": data.get("strength", "firm"),
                              "status": "dry_run" if dry else "queued", "history": []}
            b = out.get(block)
            if b is not None:
                b["history"].append({"ev": op if op != "create" else "requested", "by": decider,
                                     "at": datetime.fromtimestamp(received, timezone.utc).isoformat(), "seq": seq,
                                     **({"reason": data.get("reason")} if op == "lift" else {})})
        for d in self._lines({"block"}):
            b = out.setdefault(d.get("id", "?"), {"id": d.get("id"), "decider": d.get("decider"),
                                                   "status": "queued", "history": []})
            ev = d.get("ev", "")
            b["history"].append({"ev": ev, "at": d.get("ts"), **{k: d[k] for k in ("why", "reason", "end", "start")
                                                                     if d.get(k)}})
            if d.get("end"):
                b["end"] = d["end"]
            if d.get("start"):
                b["start"] = d["start"]
            if ev == "active":
                b["active_since"] = d.get("ts")
            b["status"] = {"received": "delivered", "scheduled": "scheduled", "active": "active",
                           "extended": b["status"], "rejected": "rejected", "missed": "missed",
                           "lifted": "ended", "overridden": "ended", "expired": "ended",
                           "superseded": "ended"}.get(ev, b["status"])
            if ev in ("lifted", "overridden", "expired", "superseded"):
                b["ended"] = ev
        return out

    def block(self, block: str) -> dict | None:
        return self.blocks().get(block)

    def state(self) -> dict:
        blocks = self.blocks()
        auth = self._lines({"blockauth"}, hours=24 * 30)
        enrolled = {}
        for d in self._lines({"blockdecider"}, hours=24 * 365):
            enrolled[d.get("name")] = d.get("ev")
        last = self.store.last_received("ios")
        return {
            "now": datetime.fromtimestamp(self.clock(), timezone.utc).isoformat(),
            "phone_last_heard": datetime.fromtimestamp(last, timezone.utc).isoformat() if last else None,
            "authorization": auth[-1].get("status") if auth else "unknown",
            "authorization_reported": auth[-1].get("ts") if auth else None,
            "sets": self.sets()["names"],
            "deciders": {name: {"scopes": sorted(d.scopes), "on_phone": enrolled.get(name, "not enrolled")}
                         for name, d in self.deciders.items()},
            "active": [b for b in blocks.values() if b["status"] == "active"],
            "pending": [b for b in blocks.values() if b["status"] in ("queued", "delivered", "scheduled")],
            "recent": [b for b in blocks.values() if b["status"] in ("ended", "rejected", "missed", "dry_run")][-20:],
            "budget": {"minutes_left_24h": DAY_BUDGET_MINUTES - self._minutes(self.clock() - 86400),
                       "creates_left_hour": CREATES_PER_HOUR - self._count("create", self.clock() - 3600),
                       "lifts_left_hour": LIFTS_PER_HOUR - self._count("lift", self.clock() - 3600)},
        }

    def events(self, after: float = 0, limit: int = 500) -> dict:
        """Everything, oldest first: commands as received and what the phone reported.
        `after` is a received time (unix seconds) from a previous answer's `next`."""
        out = []
        with self.lock:
            rows = self.db.execute("SELECT decider, op, block, body, received, dry_run FROM block_commands "
                                   "WHERE received > ? ORDER BY received", (after,)).fetchall()
        for decider, op, block, body, received, dry in rows:
            data = json.loads(body)
            out.append({"at": datetime.fromtimestamp(received, timezone.utc).isoformat(), "received": received,
                        "source": "relay", "ev": ("dry_run" if dry else op), "block": block, "decider": decider,
                        **{k: data[k] for k in ("sets", "reason", "duration_min", "add_min", "basis") if k in data}})
        for d in self._lines({"block", "blockauth", "blockdecider", "blocksets"}, hours=24 * 30):
            if d["received"] <= after:
                continue
            out.append({"at": d.get("ts"), "received": d["received"], "source": "phone", "kind": d.get("kind"),
                        **{k: v for k, v in d.items() if k not in ("tt", "src", "dev", "ts", "kind", "received")}})
        out.sort(key=lambda e: e["received"])
        out = out[:limit]
        return {"events": out, "next": out[-1]["received"] if out else after}
