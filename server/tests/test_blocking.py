"""The blocking API: who may block and lift, signatures, limits, and the phone's inbox."""

import base64
import http.client
import json
import sys
import tempfile
import threading
import time
import unittest
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ttblock import Client  # noqa: E402
from ttserver import ed25519  # noqa: E402
from ttserver.app import Relay, ingest, make_handler  # noqa: E402
from ttserver.blocking import Blocking, parse_deciders, signing_message  # noqa: E402
from ttserver.store import Store  # noqa: E402

KEY = "k" * 24
RULES_KEY, HERMES_KEY = ed25519.generate(), ed25519.generate()
RULES_TOKEN, HERMES_TOKEN = "rules-" + "t" * 24, "hermes-" + "h" * 24


def now_line(kind, **fields):
    ts = datetime.now(timezone.utc).astimezone().isoformat(sep=" ", timespec="milliseconds")
    return "|".join([f"tt|src=ios|kind={kind}|dev=Phone|ts={ts}"] + [f"{k}={v}" for k, v in fields.items()])


class Blocks(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.relay = Relay(Store(f"{self.dir.name}/tt.db"), None)
        deciders = parse_deciders(
            f"rules:{RULES_TOKEN}:read+create+extend+lift:{ed25519.public_key(RULES_KEY).hex()},"
            f"hermes:{HERMES_TOKEN}:read+create+extend:{ed25519.public_key(HERMES_KEY).hex()}", [KEY])
        self.blocking = Blocking(f"{self.dir.name}/b.db", self.relay.store, deciders)
        ingest(self.relay, {}, now_line("blocksets", names="video:4,social:6,essentials:9"))
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(
            self.relay, KEY, "http://127.0.0.1:1", None, blocking=self.blocking))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{self.srv.server_port}"
        self.rules = Client("rules", RULES_TOKEN, RULES_KEY, url)
        self.hermes = Client("hermes", HERMES_TOKEN, HERMES_KEY, url)

    def tearDown(self):
        self.srv.shutdown()
        self.dir.cleanup()

    def raw(self, method, path, body=b"", headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_port)
        c.request(method, path, body, headers or {})
        r = c.getresponse()
        return r.status, json.loads(r.read() or b"{}")

    def refused(self, fn, status, code):
        with self.assertRaises(Exception) as cm:
            fn()
        self.assertEqual((cm.exception.status, cm.exception.body["error"]), (status, code), cm.exception.body)

    def test_create_reaches_inbox_signed(self):
        out = self.hermes.create(["video"], 30, "Math video turned into cooking videos")
        self.assertEqual(out["status"], "queued")
        st, inbox = self.raw("GET", "/tt/block/v1/inbox?after=0", headers={"Authorization": f"Bearer {KEY}"})
        self.assertEqual(st, 200)
        cmd = inbox["commands"][0]
        msg = signing_message(cmd["decider"], cmd["ts"], cmd["nonce"], cmd["method"], cmd["path"], cmd["body"].encode())
        self.assertTrue(ed25519.verify(ed25519.public_key(HERMES_KEY), msg, base64.b64decode(cmd["sig"])))
        self.assertEqual({d["name"] for d in inbox["deciders"]}, {"rules", "hermes"})
        self.assertEqual(self.hermes.state()["pending"][0]["id"], out["block"])

    def test_tt_key_cannot_block(self):
        st, body = self.raw("POST", "/tt/block/v1/blocks", b"{}", {"Authorization": f"Bearer {KEY}"})
        self.assertEqual((st, body["error"]), (403, "scope"))
        st, body = self.raw("GET", "/tt/block/v1/inbox", headers={"Authorization": f"Bearer {HERMES_TOKEN}"})
        self.assertEqual(st, 401)

    def test_bad_signature_and_replay(self):
        body = json.dumps({"id": "abcdefgh1", "sets": ["video"], "duration_min": 20, "reason": "x"}).encode()
        ts, nonce = str(int(time.time())), "n" * 20
        good = base64.b64encode(ed25519.sign(HERMES_KEY, signing_message("hermes", ts, nonce, "POST",
                                                                         "/tt/block/v1/blocks", body))).decode()
        wrong = base64.b64encode(ed25519.sign(RULES_KEY, signing_message("hermes", ts, nonce, "POST",
                                                                         "/tt/block/v1/blocks", body))).decode()
        h = {"Authorization": f"Bearer {HERMES_TOKEN}", "TT-Timestamp": ts, "TT-Nonce": nonce}
        self.assertEqual(self.raw("POST", "/tt/block/v1/blocks", body, {**h, "TT-Signature": wrong})[0], 401)
        self.assertEqual(self.raw("POST", "/tt/block/v1/blocks", body, {**h, "TT-Signature": good})[0], 202)
        # Same id + same body: idempotent. Same nonce, new id: replay.
        self.assertEqual(self.raw("POST", "/tt/block/v1/blocks", body, {**h, "TT-Signature": good})[0], 202)
        body2 = body.replace(b"abcdefgh1", b"abcdefgh2")
        sig2 = base64.b64encode(ed25519.sign(HERMES_KEY, signing_message("hermes", ts, nonce, "POST",
                                                                         "/tt/block/v1/blocks", body2))).decode()
        st, b = self.raw("POST", "/tt/block/v1/blocks", body2, {**h, "TT-Signature": sig2})
        self.assertEqual((st, b["error"]), (401, "replay"))
        old = str(int(time.time()) - 3600)
        sig3 = base64.b64encode(ed25519.sign(HERMES_KEY, signing_message("hermes", old, "m" * 20, "POST",
                                                                         "/tt/block/v1/blocks", body2))).decode()
        st, b = self.raw("POST", "/tt/block/v1/blocks", body2, {**h, "TT-Timestamp": old, "TT-Nonce": "m" * 20,
                                                                "TT-Signature": sig3})
        self.assertEqual(b["error"], "stale")

    def test_limits(self):
        self.refused(lambda: self.hermes.create(["video"], 5, "short"), 422, "limit_exceeded")
        self.refused(lambda: self.hermes.create(["video"], 300, "long"), 422, "limit_exceeded")
        self.refused(lambda: self.hermes.create(["nope"], 30, "x"), 400, "unknown_set")
        self.refused(lambda: self.hermes.create(["video"], 30, "see https://evil.example"), 400, "invalid")
        self.refused(lambda: self.hermes.create(["video"], 30, "x", strength="hard"), 400, "invalid")
        for _ in range(2):
            self.hermes.create(["video"], 240, "big")
        self.refused(lambda: self.hermes.create(["video"], 15, "over budget"), 429, "budget")
        self.assertEqual(self.hermes.create(["video"], 15, "dry", dry_run=True)["status"], "dry_run")

    def test_lift_needs_scope_issuer_and_evidence(self):
        b = self.hermes.create(["video"], 30, "drift")["block"]
        at = datetime.now(timezone.utc).isoformat()
        self.refused(lambda: self.hermes.lift(b, at, "back on task"), 403, "scope")
        self.refused(lambda: self.rules.lift(b, at, "back on task"), 403, "not_yours")
        mine = self.rules.create(["social"], 30, "departure in 10 min", lifter=None)["block"]
        self.refused(lambda: self.rules.lift(mine, "2020-01-01T00:00:00Z", "old"), 422, "stale_basis")
        self.relay.store.db.execute("DELETE FROM lines")  # no evidence at all
        self.refused(lambda: self.rules.lift(mine, at, "nothing recorded"), 422, "no_evidence")
        ingest(self.relay, {}, now_line("open", cur="Notion"))
        self.assertEqual(self.rules.lift(mine, at, "event cancelled", signals=["app:Notion"])["status"], "queued")

    def test_phone_lines_drive_state(self):
        b = self.hermes.create(["video"], 30, "drift")["block"]
        ingest(self.relay, {}, "\n".join([now_line("block", ev="received", id=b, decider="hermes"),
                                          now_line("block", ev="active", id=b, decider="hermes", end="2099-01-01T00:00:00Z"),
                                          now_line("blockauth", status="approved")]))
        s = self.hermes.state()
        self.assertEqual([x["id"] for x in s["active"]], [b])
        self.assertEqual(s["authorization"], "approved")
        ingest(self.relay, {}, now_line("block", ev="overridden", id=b, reason="needed the lecture"))
        self.assertEqual(self.hermes.get(b)["status"], "ended")
        self.refused(lambda: self.hermes.extend(b, add_min=15), 409, "ended")
        kinds = [e.get("ev") for e in self.hermes.events()["events"]]
        self.assertIn("overridden", kinds)


if __name__ == "__main__":
    unittest.main()
