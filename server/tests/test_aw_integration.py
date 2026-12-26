"""End to end against a real aw-server-rust: phone lines in over HTTP, events
out in ActivityWatch, and the web UI proxied behind the key.

Needs the aw-server binary: set AW_SERVER=/path/to/aw-server (skipped otherwise).
"""

import base64
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ttserver import awsync  # noqa: E402
from ttserver.app import Relay, make_handler  # noqa: E402
from ttserver.store import Store  # noqa: E402

AW_SERVER = os.environ.get("AW_SERVER") or shutil.which("aw-server")
KEY = "test-key-0123456789abcdef"
INGEST_KEY = "ingest-only-0123456789abcdef"
DEV = "Test iPhone"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def line(ts, kind, **kv):
    fields = {"src": "ios", "kind": kind, "dev": DEV,
              "ts": ts.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3] + "+00:00", **kv}
    return "tt|" + "|".join(f"{k}={v}" for k, v in fields.items())


@unittest.skipUnless(AW_SERVER and os.path.exists(AW_SERVER), "set AW_SERVER to an aw-server-rust binary")
class EndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cls.aw_port = free_port()
        cls.aw = subprocess.Popen([AW_SERVER, "--host", "127.0.0.1", "--port", str(cls.aw_port),
                                   "--dbpath", os.path.join(cls.tmp, "aw.db"), "--no-legacy-import"],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        aw_url = f"http://127.0.0.1:{cls.aw_port}"
        cls.client = awsync.AW(aw_url)
        for _ in range(100):
            try:
                cls.client.info()
                break
            except Exception:
                time.sleep(0.1)
        # A second server, standing in for the ActivityWatch on a laptop.
        cls.desk_port = free_port()
        cls.desk_proc = subprocess.Popen([AW_SERVER, "--host", "127.0.0.1", "--port", str(cls.desk_port),
                                          "--dbpath", os.path.join(cls.tmp, "desk.db"), "--no-legacy-import"],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.desk = awsync.AW(f"http://127.0.0.1:{cls.desk_port}")
        for _ in range(100):
            try:
                cls.desk.info()
                break
            except Exception:
                time.sleep(0.1)
        cls.relay = Relay(Store(os.path.join(cls.tmp, "tt.db")), cls.client)
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(cls.relay, KEY, aw_url, None, INGEST_KEY))
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        for proc in (cls.aw, cls.desk_proc):
            proc.terminate()
            proc.wait()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def http(self, method, path, body=None, headers=None):
        req = urllib.request.Request(self.base + path, data=body, method=method, headers=headers or {})
        try:
            with urllib.request.urlopen(req, timeout=10) as res:
                return res.status, res.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    def test_phone_lines_become_aw_events(self):
        now = datetime.now(timezone.utc).replace(microsecond=0)
        t = lambda s: now - timedelta(seconds=600) + timedelta(seconds=s)  # noqa: E731
        events = [line(t(0), "open", input="Safari", cur="Safari"),
                  line(t(100), "close", input="Safari", cur="Safari"),
                  line(t(100.2), "open", input="Mail", cur="Mail"),
                  line(t(200), "close", input="Mail", cur="Mail")]
        watch = [line(t(1), "change", run="1", tick=1, locked="No", cur="Safari"),
                 line(t(101), "change", run="1", tick=44, locked="No", cur="Mail"),
                 line(t(201), "change", run="1", tick=88, locked="Yes", cur="Mail"),
                 line(t(500), "change", run="1", tick=200, locked="No", cur="Mail")]
        q = "/tt/ingest?key={}&file={}&lines={}&mode=tail&dev=Test%20iPhone"
        self.assertEqual(self.http("POST", q.format("nope", "tt-events.txt", 4), "\n".join(events).encode())[0], 401)
        status, body = self.http("POST", q.format(KEY, "tt-events.txt", 4), "\n".join(events).encode())
        self.assertEqual((status, body), (200, b"ok\n"))
        status, body = self.http("POST", q.format(KEY, "tt-watch.txt", 10), "\n".join(watch).encode())
        self.assertEqual(body, b"full\n")  # 6 earlier lines missing
        self.http("POST", q.format(KEY, "tt-watch.txt", 4).replace("tail", "full"), "\n".join(watch).encode())

        self.relay.sync_once()
        host = awsync.hostname(DEV)
        win = self.client.events(f"aw-watcher-window_{host}", now - timedelta(hours=1), now + timedelta(hours=1))
        apps = sorted((e["timestamp"], e["data"]["app"], round(e["duration"], 1)) for e in win)
        self.assertEqual([a[1:] for a in apps[:2]], [("Safari", 100.2), ("Mail", 99.8)])
        self.assertEqual(apps[2][1], "Mail")  # the live tail, from the unlock to now
        self.assertAlmostEqual(apps[2][2], 100, delta=5)
        afk = self.client.events(f"aw-watcher-afk_{host}", now - timedelta(hours=1), now + timedelta(hours=1))
        spans = sorted((e["timestamp"], e["data"]["status"], round(e["duration"], 1)) for e in afk)
        self.assertEqual([x[1:] for x in spans[:2]], [("not-afk", 200.0), ("afk", 300.0)])
        self.assertEqual(spans[2][1], "not-afk")

        # A second pass only replaces the live tail, which grew to the new now.
        changes = self.relay.sync_once()
        self.assertTrue(all(ins <= 1 and dels <= 1 for ins, dels in changes[DEV].values()), changes)

        # The state endpoint shows the live tail.
        status, body = self.http("GET", f"/tt/state?key={KEY}")
        state = json.loads(body)["devices"][DEV]
        self.assertEqual((state["current"]["app"], state["current"]["confidence"]), ("Mail", "provisional"))

    def test_safari_pages_reach_the_web_bucket(self):
        now = datetime.now(timezone.utc).replace(microsecond=0)
        t = lambda s: now - timedelta(seconds=300) + timedelta(seconds=s)  # noqa: E731
        phone = [line(t(0), "open", input="Safari", cur="Safari"), line(t(1), "change", locked="No", cur="Safari"),
                 line(t(60), "close", input="Safari", cur="Safari"), line(t(61), "change", locked="Yes", cur="Safari")]
        self.http("POST", f"/tt/ingest?key={KEY}", "\n".join(phone).encode())
        pages = [{"src": "safari", "kind": k, "page": "p1", "seq": i, "url": "https://news.example/a",
                  "title": "A story", "vis": "visible", "ts": t(s).isoformat()}
                 for i, (k, s) in enumerate([("show", 10), ("beat", 25), ("beat", 40), ("beat", 55)])]
        status, body = self.http("POST", f"/tt/safari?key={KEY}&dev=Test%20iPhone", json.dumps(pages).encode(),
                                 {"Content-Type": "text/plain"})
        self.assertEqual(json.loads(body)["new"], 4)
        self.relay.sync_once()
        host = awsync.hostname(DEV)
        web = self.client.events(f"aw-watcher-web-safari_{host}", t(0), t(300))
        self.assertEqual([(e["data"]["url"], round(e["duration"])) for e in web], [("https://news.example/a", 50)])
        win = self.client.events(f"aw-watcher-window_{host}", t(0), t(70))
        titles = sorted((e["timestamp"], e["data"]["title"]) for e in win if e["data"]["app"] == "Safari")
        self.assertIn("A story", [x[1] for x in titles])
        status, body = self.http("GET", f"/tt/lines?key={KEY}&source=safari")
        self.assertEqual(len(body.decode().splitlines()), 4)

    def test_event_reaching_into_the_range_is_updated(self):
        from ttserver.fusion import Interval
        now = datetime.now(timezone.utc).replace(microsecond=0)
        since = now - timedelta(minutes=90)
        long_use = Interval(now - timedelta(hours=2), now - timedelta(hours=1), "app", "Kindle", "tick")
        awsync.sync_device(self.client, "Long Phone", [long_use], [], since, now)
        longer = Interval(long_use.start, now - timedelta(minutes=30), "app", "Kindle", "provisional")
        awsync.sync_device(self.client, "Long Phone", [longer], [], since, now)
        win = self.client.events("aw-watcher-window_Long-Phone", now - timedelta(hours=3), now)
        self.assertEqual([round(e["duration"]) for e in win], [5400])

    def test_rederive_rebuilds_old_history_once_after_a_backup(self):
        # Ten days ago: Messages, then a lock only the app's lockstate line saw, for 3 hours.
        dev = "Rederive iPhone"
        host = awsync.hostname(dev)
        t0 = datetime.now(timezone.utc).replace(microsecond=0) - timedelta(days=10)
        t = lambda s: t0 + timedelta(seconds=s)  # noqa: E731
        lines = [line(t(0), "open", input="", cur="Messages", lk=0).replace(DEV, dev),
                 line(t(60), "lockstate", lk=1).replace(DEV, dev),
                 line(t(3 * 3600), "lockstate", lk=0).replace(DEV, dev),
                 line(t(3 * 3600 + 2), "close", input="", cur="Gmail", lk=0).replace(DEV, dev),
                 line(t(3 * 3600 + 2), "open", input="", cur="Gmail", lk=0).replace(DEV, dev),
                 line(t(3 * 3600 + 120), "close", input="", cur="", lk=0).replace(DEV, dev)]
        self.relay.store.add_lines(lines, "ios", dev)
        # What an older fusion left in ActivityWatch: Messages for the whole 3 hours.
        bucket = f"aw-watcher-window_{host}"
        self.client.ensure_bucket(bucket, "currentwindow", host)
        self.client.insert(bucket, [awsync.event(t(0), t(3 * 3600 + 2), {"app": "Messages", "title": ""})])
        raw_before = self.relay.store.raw("ios", t(-60))
        backups = os.path.join(self.tmp, "backups")

        self.relay.rederive_all(backups, now=t(4 * 3600))
        win = self.client.events(bucket, t(-60), t(4 * 3600))
        apps = sorted((e["timestamp"], e["data"]["app"], round(e["duration"])) for e in win)
        self.assertEqual([a[1:] for a in apps], [("Messages", 60), ("Gmail", 118)])
        afk = self.client.events(f"aw-watcher-afk_{host}", t(-60), t(4 * 3600))
        self.assertIn(("afk", 3 * 3600 - 60), [(e["data"]["status"], round(e["duration"])) for e in afk])
        # The raw lines are untouched, and the old events are in the backup.
        self.assertEqual(self.relay.store.raw("ios", t(-60)), raw_before)
        saved = [f for f in os.listdir(backups) if f.endswith(f"{bucket}.json")]
        self.assertEqual(len(saved), 1)
        with open(os.path.join(backups, saved[0]), encoding="utf-8") as f:
            dump = json.load(f)
        old = dump["buckets"][bucket]["events"]
        self.assertTrue(any(round(e["duration"]) == 3 * 3600 + 2 for e in old))
        # Once per fusion version.
        self.client.insert(bucket, [awsync.event(t(5000), t(5001), {"app": "Stray", "title": ""})])
        self.relay.rederive_all(backups, now=t(4 * 3600))
        self.assertIn("Stray", [e["data"]["app"] for e in self.client.events(bucket, t(-60), t(4 * 3600))])

    def test_ingest_key_opens_everything(self):
        body = line(datetime.now(timezone.utc), "open", input="Notes", cur="Notes").replace(
            f"dev={DEV}", "dev=Key Phone").encode()
        self.assertEqual(self.http("POST", f"/tt/ingest?key={INGEST_KEY}", body)[0], 200)
        self.assertEqual(self.http("POST", f"/tt/safari?key={INGEST_KEY}", b"[]")[0], 200)
        self.assertEqual(self.http("GET", f"/tt/state?key={INGEST_KEY}")[0], 200)
        self.assertEqual(self.http("GET", f"/tt/lines?key={INGEST_KEY}")[0], 200)
        auth = "Basic " + base64.b64encode(f"me:{INGEST_KEY}".encode()).decode()
        self.assertEqual(self.http("GET", "/api/0/info", headers={"Authorization": auth})[0], 200)

    def test_mirror_copies_desktop_buckets_through_the_relay(self):
        from ttserver.mirror import mirror_once
        now = datetime.now(timezone.utc).replace(microsecond=0)
        bucket = "aw-watcher-window_DESKTOP-TEST"
        self.desk.ensure_bucket(bucket, "currentwindow", "DESKTOP-TEST", client="aw-watcher-window")
        self.desk.insert(bucket, [awsync.event(now - timedelta(minutes=m + 1), now - timedelta(minutes=m),
                                               {"app": "Code.exe", "title": f"file{m}.py"}) for m in range(5)])
        remote = awsync.AW(self.base, api_key=KEY)  # through the relay, with the key
        state = {}
        mirror_once(self.desk, remote, state, timedelta(days=1))
        copied = self.client.events(bucket, now - timedelta(hours=1), now)
        self.assertEqual(sorted(e["data"]["title"] for e in copied), [f"file{m}.py" for m in range(5)])
        self.assertEqual(self.client.buckets()[bucket]["hostname"], "DESKTOP-TEST")

        # The watcher keeps extending its newest event; the copy follows without duplicates.
        newest = max(self.desk.events(bucket, now - timedelta(hours=1), now), key=lambda e: e["timestamp"])
        self.desk.insert(bucket, [{**newest, "duration": newest["duration"] + 30}])
        result = mirror_once(self.desk, remote, state, timedelta(days=1), now + timedelta(seconds=40))
        self.assertEqual(result[bucket], (1, 1))
        copied = self.client.events(bucket, now - timedelta(hours=1), now + timedelta(hours=1))
        self.assertEqual(len(copied), 5)
        self.assertEqual(max(round(e["duration"]) for e in copied), 90)
        self.assertEqual(mirror_once(self.desk, remote, state, timedelta(days=1))[bucket], (0, 0))

    def test_events_come_back_whole(self):
        # aw-server-rust cuts listed events to the query range; AW.events must not.
        now = datetime.now(timezone.utc).replace(microsecond=0)
        bucket = "aw-watcher-afk_DESKTOP-WHOLE"
        self.desk.ensure_bucket(bucket, "afkstatus", "DESKTOP-WHOLE", client="aw-watcher-afk")
        self.desk.insert(bucket, [awsync.event(now - timedelta(hours=4), now, {"status": "not-afk"})])
        got = self.desk.events(bucket, now - timedelta(hours=2), now - timedelta(hours=1))
        self.assertEqual([(awsync.parse_aw_ts(e["timestamp"]), e["duration"]) for e in got],
                         [(now - timedelta(hours=4), 4 * 3600.0)])

    def test_proxy_needs_the_key(self):
        self.assertEqual(self.http("GET", "/api/0/info")[0], 401)
        auth = "Basic " + base64.b64encode(f"me:{KEY}".encode()).decode()
        status, body = self.http("GET", "/api/0/info", headers={"Authorization": auth})
        self.assertEqual(status, 200)
        self.assertIn("hostname", json.loads(body))

    def test_proxy_lets_the_relays_own_pages_post(self):
        # ActivityWatch rejects any browser Origin but its own address; the
        # web UI's queries and settings come from the relay's address instead.
        auth = "Basic " + base64.b64encode(f"me:{KEY}".encode()).decode()
        query = json.dumps({"timeperiods": ["2026-10-21T00:00:00Z/2026-10-22T00:00:00Z"],
                            "query": ["RETURN = 1;"]}).encode()
        headers = {"Authorization": auth, "Content-Type": "application/json"}
        status, body = self.http("POST", "/api/0/query/", query, {**headers, "Origin": self.base})
        self.assertEqual(status, 200, body)
        status, _ = self.http("POST", "/api/0/query/", query, {**headers, "Origin": "https://elsewhere.example"})
        self.assertEqual(status, 403)


if __name__ == "__main__":
    unittest.main()
