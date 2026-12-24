"""Beat-to-beat heart rate from the phone (WHOOP's Bluetooth broadcast or any
heart rate strap), as the app sends it: one kind=hr line per minute,

    tt|src=ios|kind=hr|ts=<first sample>|n=58|bpm=72,73,...|t=0,10,...|rr=812/799,805,,...

t is each sample's offset from ts in tenths of a second, rr each sample's RR
intervals in ms joined by "/". This expands those lines back into samples,
or averages them into buckets, and lists the sensor's link changes (hrlink).
"""

from __future__ import annotations

from datetime import datetime, timedelta, timezone

from .lines import parse_ts


def samples(d: dict) -> list[dict]:
    """One kind=hr line as [{ts, bpm, rr}], oldest first."""
    start = parse_ts(d.get("ts"))
    if start is None:
        return []
    bpms = (d.get("bpm") or "").split(",")
    offsets = (d.get("t") or "").split(",")
    rrs = (d.get("rr") or "").split(",") if d.get("rr") else []
    out = []
    for i, b in enumerate(bpms):
        try:
            bpm = int(b)
        except ValueError:
            continue
        try:
            dt = int(offsets[i]) / 10
        except (IndexError, ValueError):
            dt = float(i)
        rr = [int(x) for x in (rrs[i] if i < len(rrs) else "").split("/") if x.isdigit()]
        out.append({"ts": start + timedelta(seconds=dt), "bpm": bpm, "rr": rr})
    return out


def heart_rate(store, since: datetime, every: float = 60, tz=None) -> dict:
    """Samples since `since`. every=0 keeps every sample (with RR intervals);
    otherwise buckets of `every` seconds with mean/min/max bpm and the RR count.
    Times keep the phone's own UTC offset unless tz is given."""
    pts, links = [], []
    for dev, d in store.lines("ios", since):
        kind = d.get("kind")
        if kind == "hr":
            pts.extend(s for s in samples(d) if s["ts"] >= since)
        elif kind == "hrlink":
            links.append({k: v for k, v in d.items() if k != "src"})
    pts.sort(key=lambda s: s["ts"])
    fmt = (lambda t: t.astimezone(tz).isoformat(timespec="seconds")) if tz else (lambda t: t.isoformat(timespec="seconds"))
    if not every:
        rows = [{"ts": fmt(s["ts"]), "bpm": s["bpm"], **({"rr": s["rr"]} if s["rr"] else {})} for s in pts]
    else:
        buckets: dict[int, list[dict]] = {}
        for s in pts:
            buckets.setdefault(int(s["ts"].timestamp() // every), []).append(s)
        rows = []
        for key in sorted(buckets):
            b = buckets[key]
            vals = [s["bpm"] for s in b]
            start = datetime.fromtimestamp(key * every, timezone.utc).astimezone(b[0]["ts"].tzinfo)
            rows.append({"ts": fmt(start), "n": len(b),
                         "bpm": round(sum(vals) / len(vals), 1), "min": min(vals), "max": max(vals),
                         "rr_count": sum(len(s["rr"]) for s in b)})
    return {"samples": len(pts), "every_seconds": every, "rows": rows, "links": links}
