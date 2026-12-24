#!/usr/bin/env python3
"""ttblock: a decider's client for the relay's blocking API (stdlib only).

Make a decider (prints the TT_BLOCK_DECIDERS entry for the relay and saves
the private key):

    python3 ttblock.py keygen NAME --scopes read+create+extend [--out ~/.ttblock/NAME.json]

Then, with TTBLOCK_CREDS pointing at that file (or --creds) and TT_RELAY
(default https://tt-relay-gabe.fly.dev):

    python3 ttblock.py create --sets video --minutes 30 --reason "Drifted from the problem set" [--strength firm] [--start ISO] [--dry-run]
    python3 ttblock.py extend BLOCK --add-min 15 [--add-sets social]
    python3 ttblock.py lift BLOCK --state-at 2026-12-24T20:41:00Z --signal "app:Notion 12 min" --reason "Back on homework"
    python3 ttblock.py state | sets | events [--after T] | get BLOCK

Every write is signed (Ed25519) so the phone can check it came from this
decider. In Python: `from ttblock import Client; Client.from_file(path).create(...)`.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ttserver import ed25519  # noqa: E402
from ttserver.blocking import PREFIX, signing_message  # noqa: E402

DEFAULT_RELAY = "https://tt-relay-gabe.fly.dev"


class Error(Exception):
    def __init__(self, status: int, body):
        super().__init__(f"HTTP {status}: {body}")
        self.status, self.body = status, body


class Client:
    def __init__(self, name: str, token: str, private_key: bytes, relay: str = DEFAULT_RELAY):
        self.name, self.token, self.key, self.relay = name, token, private_key, relay.rstrip("/")

    @classmethod
    def from_file(cls, path: str, relay: str | None = None) -> "Client":
        c = json.loads(Path(path).expanduser().read_text())
        return cls(c["name"], c["token"], bytes.fromhex(c["private_key"]),
                   relay or os.environ.get("TT_RELAY") or c.get("relay") or DEFAULT_RELAY)

    def _request(self, method: str, path: str, body: dict | None = None):
        data = json.dumps(body, separators=(",", ":")).encode() if body is not None else b""
        headers = {"Authorization": f"Bearer {self.token}", "User-Agent": "ttblock/1"}
        if method == "POST":
            ts, nonce = str(int(time.time())), secrets.token_urlsafe(18)
            sig = ed25519.sign(self.key, signing_message(self.name, ts, nonce, method, path, data))
            headers.update({"Content-Type": "application/json", "TT-Timestamp": ts, "TT-Nonce": nonce,
                            "TT-Signature": base64.b64encode(sig).decode()})
        req = urllib.request.Request(self.relay + path, data=data if method == "POST" else None,
                                     headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                raise Error(e.code, json.loads(raw)) from None
            except ValueError:
                raise Error(e.code, raw.decode("utf-8", "replace")) from None

    def create(self, sets: list[str], minutes: int, reason: str, strength: str = "firm", start: str = "now",
               extra_domains: list[str] | None = None, lifter: str | None = None, dry_run: bool = False,
               id: str | None = None) -> dict:
        body = {"id": id or str(uuid.uuid4()), "sets": sets, "duration_min": minutes, "start": start,
                "strength": strength, "reason": reason}
        if extra_domains:
            body["extra_domains"] = extra_domains
        if lifter:
            body["lifter"] = lifter
        if dry_run:
            body["dry_run"] = True
        return self._request("POST", f"{PREFIX}/blocks", body)

    def extend(self, block: str, add_min: int = 0, add_sets: list[str] | None = None,
               strength: str | None = None, id: str | None = None) -> dict:
        body = {"id": id or str(uuid.uuid4()), "add_min": add_min}
        if add_sets:
            body["add_sets"] = add_sets
        if strength:
            body["strength"] = strength
        return self._request("POST", f"{PREFIX}/blocks/{block}/extend", body)

    def lift(self, block: str, state_at: str, reason: str, signals: list[str] | None = None,
             rule: str | None = None, id: str | None = None) -> dict:
        basis = {"state_at": state_at, "signals": signals or []}
        if rule:
            basis["rule"] = rule
        return self._request("POST", f"{PREFIX}/blocks/{block}/lift",
                             {"id": id or str(uuid.uuid4()), "basis": basis, "reason": reason})

    def state(self) -> dict:
        return self._request("GET", f"{PREFIX}/state")

    def sets(self) -> dict:
        return self._request("GET", f"{PREFIX}/sets")

    def events(self, after: float = 0) -> dict:
        return self._request("GET", f"{PREFIX}/events?after={after}")

    def get(self, block: str) -> dict:
        return self._request("GET", f"{PREFIX}/blocks/{block}")


def keygen(name: str, scopes: str, out: str | None) -> None:
    key = ed25519.generate()
    token = secrets.token_urlsafe(32)
    path = Path(out or f"~/.ttblock/{name}.json").expanduser()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"name": name, "token": token, "private_key": key.hex(), "scopes": scopes}, indent=2))
    os.chmod(path, 0o600)
    print(f"saved {path}", file=sys.stderr)
    print(f"{name}:{token}:{scopes}:{ed25519.public_key(key).hex()}")


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--creds", default=os.environ.get("TTBLOCK_CREDS"))
    ap.add_argument("--relay")
    sub = ap.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("keygen")
    k.add_argument("name")
    k.add_argument("--scopes", default="read+create+extend")
    k.add_argument("--out")
    c = sub.add_parser("create")
    c.add_argument("--sets", required=True, help="comma separated")
    c.add_argument("--minutes", type=int, required=True)
    c.add_argument("--reason", required=True)
    c.add_argument("--strength", default="firm", choices=["soft", "firm"])
    c.add_argument("--start", default="now")
    c.add_argument("--domains", default="")
    c.add_argument("--lifter")
    c.add_argument("--dry-run", action="store_true")
    e = sub.add_parser("extend")
    e.add_argument("block")
    e.add_argument("--add-min", type=int, default=0)
    e.add_argument("--add-sets", default="")
    e.add_argument("--strength", choices=["soft", "firm"])
    li = sub.add_parser("lift")
    li.add_argument("block")
    li.add_argument("--state-at", required=True)
    li.add_argument("--reason", required=True)
    li.add_argument("--signal", action="append", default=[])
    li.add_argument("--rule")
    for name in ("state", "sets"):
        sub.add_parser(name)
    ev = sub.add_parser("events")
    ev.add_argument("--after", type=float, default=0)
    g = sub.add_parser("get")
    g.add_argument("block")
    a = ap.parse_args(argv)
    if a.cmd == "keygen":
        return keygen(a.name, a.scopes, a.out)
    if not a.creds:
        ap.error("--creds or TTBLOCK_CREDS is required")
    cl = Client.from_file(a.creds, a.relay)
    split = lambda s: [x.strip() for x in s.split(",") if x.strip()]  # noqa: E731
    try:
        if a.cmd == "create":
            out = cl.create(split(a.sets), a.minutes, a.reason, a.strength, a.start, split(a.domains), a.lifter,
                            a.dry_run)
        elif a.cmd == "extend":
            out = cl.extend(a.block, a.add_min, split(a.add_sets), a.strength)
        elif a.cmd == "lift":
            out = cl.lift(a.block, a.state_at, a.reason, a.signal, a.rule)
        elif a.cmd == "events":
            out = cl.events(a.after)
        elif a.cmd == "get":
            out = cl.get(a.block)
        else:
            out = getattr(cl, a.cmd)()
    except Error as err:
        print(json.dumps({"status": err.status, **(err.body if isinstance(err.body, dict) else {"body": err.body})},
                         indent=2))
        sys.exit(1)
    print(json.dumps(out, indent=2))


if __name__ == "__main__":
    main()
