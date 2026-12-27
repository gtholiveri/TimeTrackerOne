"""The day as events: what happened, in order, grouped into things a person
would name ("Lifted", "Went to CVS", "Researched flight prices", "Played
MTGO"), for the app's timeline. The LLM chain gets the same compacted inputs
as the day story (daystory.gather: attention stretches with titles, Claude
sittings with their labels, places with the phone's names for them, movement,
WHOOP) and answers with JSON, which is stored per day.

GET /tt/events?day=YYYY-MM-DD gives the newest stored set (or none);
&refresh=1 (full key only) makes a new one for the day so far, or the whole
day once it's over.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import time
from datetime import datetime, timedelta, timezone

from . import activity, daystory, labels

SCHEMA = """
CREATE TABLE IF NOT EXISTS day_events (
    day TEXT NOT NULL,           -- tracking day, YYYY-MM-DD
    created REAL NOT NULL,
    model TEXT,
    events TEXT NOT NULL,        -- JSON list
    inputs TEXT,                 -- hash of what the model was given
    covers_start TEXT,           -- UTC ISO
    covers_end TEXT
);
CREATE INDEX IF NOT EXISTS day_events_by_day ON day_events (day, created);
"""

MODEL = os.environ.get("TT_EVENTS_MODEL", daystory.STORY_MODEL)
KINDS = ["sleep", "workout", "place", "travel", "claude", "work", "study", "browse", "game", "media", "social",
         "chores", "other"]

SYSTEM = (
    "You turn one day of someone's time-tracker data into the list of events they'd write in a diary: what "
    "they did, in order. The data: screen time stretches on laptop and phone (category, the main apps or "
    "sites, the window or page title that had the most time), what they did in Claude (labeled sittings), "
    "places they stayed (with a name when the phone found one), movement (walks, drives, rides), and WHOOP "
    "sleep and workouts.\n\n"
    "Group the day into events a person would name. Merge neighbouring stretches that were one activity "
    "(an hour of one project across Chrome, Claude and the terminal is one event). Keep separate things "
    "separate (a game between two work stretches is its own event). Leave out blips under 10 minutes unless "
    "they're a place, a trip or a workout. 6 to 30 events for a full day, in time order, not overlapping "
    "except where a place contains what happened there.\n\n"
    "Each title: what happened, verb first, at most 6 words, specific, from the data: \"Lifted\" or "
    "\"Weightlifting\" for a WHOOP workout, \"Went to CVS Pharmacy\", \"Walked to campus\", \"Researched "
    "used road bikes\", \"Played MTGO\", \"Built the TimeTracker app with Claude\", \"Watched YouTube\", "
    "\"Texted\". Use page and window titles to say what was researched or worked on. Use a place's name "
    "when it has one; a place without a name is \"At place B\" (never guess a name). Don't claim outcomes "
    "the data doesn't show.\n\n"
    "Detail: at most 18 words, the evidence: main apps, sites or titles, or the Claude summary.\n\n"
    "Kinds: " + ", ".join(KINDS) + ".\n\n"
    "Answer with JSON only, no prose: {\"events\": [{\"from\": \"HH:MM\", \"to\": \"HH:MM\", \"kind\": "
    "\"...\", \"title\": \"...\", \"detail\": \"...\"}]} using the 24-hour local times from the data."
)


def ensure(store) -> None:
    with store.lock:
        store.db.executescript(SCHEMA)


def latest(store, day: str) -> dict | None:
    ensure(store)
    with store.lock:
        row = store.db.execute("SELECT created, model, events, covers_start, covers_end FROM day_events "
                               "WHERE day = ? ORDER BY created DESC LIMIT 1", (day,)).fetchone()
    if not row:
        return None
    c, m, ev, a, b = row
    return {"created": datetime.fromtimestamp(c, timezone.utc).isoformat(timespec="seconds"), "model": m,
            "events": json.loads(ev), "covers_start": a, "covers_end": b}


_HM = re.compile(r"^(\d{1,2}):(\d{2})")


def parse(text: str, start: datetime, end: datetime, tz) -> list[dict]:
    """The model's JSON as events with ISO times. HH:MM is read as the first such time at or after the
    previous event's start (a day runs past midnight), within [start, end]."""
    a, b = text.find("{"), text.rfind("}")
    if a < 0 or b <= a:
        raise ValueError("no JSON object in the answer")
    raw = json.loads(text[a:b + 1]).get("events") or []
    local0 = start.astimezone(tz)
    cursor = start

    def at(hm: str, after: datetime) -> datetime | None:
        m = _HM.match(str(hm or "").strip())
        if not m:
            return None
        t = local0.replace(hour=int(m.group(1)) % 24, minute=int(m.group(2)), second=0, microsecond=0)
        while t < after - timedelta(hours=2):
            t += timedelta(days=1)
        return t

    out = []
    for e in raw:
        if not isinstance(e, dict):
            continue
        s = at(e.get("from"), cursor)
        if s is None:
            continue
        f = at(e.get("to"), s) or s
        if f < s:
            f = s
        s, f = max(s, start), min(f, end)
        if f < s:
            continue
        cursor = s
        kind = str(e.get("kind") or "other").lower()
        out.append({"start": s.isoformat(timespec="seconds"), "end": f.isoformat(timespec="seconds"),
                    "kind": kind if kind in KINDS else "other",
                    "title": str(e.get("title") or "").strip()[:80] or "Something",
                    "detail": str(e.get("detail") or "").strip()[:200]})
    out.sort(key=lambda e: e["start"])
    return out


def make(relay, whoop, labeler, day: str, now: datetime | None = None) -> dict:
    """Makes and stores the day's events so far. Raises labels.ProviderError when every provider failed."""
    now = now or datetime.now(timezone.utc)
    tz = activity.zone(daystory.TZ)
    b = daystory.bounds(relay, day, now, whoop=whoop)
    end = b["ended"] if b["ended"] and b["ended"] > b["start"] else min(now, b["start"] + daystory.LOOK)
    inputs = daystory.gather(relay, whoop, labeler, day, b["start"], end, now=now)
    inputs.pop("totals", None)  # events come from the stretches, not the day's sums
    user = json.dumps(inputs, ensure_ascii=False)
    last: Exception | None = None
    for prov in labeler.chain:
        if labeler.cooldown.get(prov.name, 0) > time.time():
            continue
        p = prov._replace(model=MODEL) if prov.name == "anthropic" else prov
        try:
            text, used = labeler.complete(p, SYSTEM, user)
            events = parse(text or "", b["start"], end, tz)
        except (labels.ProviderError, ValueError) as e:
            last = e
            labeler.log("day events:", p.name, "failed:", e)
            continue
        ensure(relay.store)
        row = (day, time.time(), f"{used.name}/{used.model}", json.dumps(events, ensure_ascii=False),
               hashlib.sha256(user.encode()).hexdigest()[:16],
               b["start"].astimezone(timezone.utc).isoformat(), end.astimezone(timezone.utc).isoformat())
        with relay.store.lock, relay.store.db:
            relay.store.db.execute("INSERT INTO day_events (day, created, model, events, inputs, covers_start, "
                                   "covers_end) VALUES (?, ?, ?, ?, ?, ?, ?)", row)
        return latest(relay.store, day)
    raise last if isinstance(last, labels.ProviderError) else labels.ProviderError(str(last or "no LLM provider configured"))
