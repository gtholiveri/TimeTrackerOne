"""events.py: reading the model's answer, and place names reaching the inputs."""

import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ttserver import daystory, events  # noqa: E402
from ttserver.activity import zone  # noqa: E402

TZ = zone("America/Los_Angeles")
START = datetime(2030, 3, 4, 4, 0, tzinfo=TZ)
END = datetime(2030, 3, 5, 2, 0, tzinfo=TZ)


class Parse(unittest.TestCase):
    def test_times_run_past_midnight_and_kinds_are_checked(self):
        text = 'Sure: {"events": [' \
               '{"from": "09:10", "to": "10:05", "kind": "workout", "title": "Lifted", "detail": "WHOOP"},' \
               '{"from": "23:30", "to": "00:45", "kind": "game", "title": "Played MTGO", "detail": ""},' \
               '{"from": "01:00", "to": "03:00", "kind": "bogus", "title": "Late", "detail": ""}]}'
        out = events.parse(text, START, END, TZ)
        self.assertEqual([e["title"] for e in out], ["Lifted", "Played MTGO", "Late"])
        self.assertEqual(out[0]["start"], "2030-03-04T09:10:00-08:00")
        self.assertEqual(out[1]["end"], "2030-03-05T00:45:00-08:00")
        self.assertEqual(out[2]["start"], "2030-03-05T01:00:00-08:00")
        self.assertEqual(out[2]["end"], "2030-03-05T02:00:00-08:00")  # clipped to the day's end
        self.assertEqual(out[2]["kind"], "other")

    def test_no_json_is_an_error(self):
        with self.assertRaises(ValueError):
            events.parse("I can't do that", START, END, TZ)


class PlaceNames(unittest.TestCase):
    def test_visit_gets_the_nearest_name(self):
        lines = [
            {"kind": "placename", "lat": "34.02050", "lon": "-118.28530", "name": "CVS Pharmacy"},
            {"kind": "visit", "lat": "34.02060", "lon": "-118.28520", "arrive": "2030-03-04 10:00:00.000-08:00",
             "depart": "2030-03-04 10:20:00.000-08:00"},
            {"kind": "visit", "lat": "34.10000", "lon": "-118.20000", "arrive": "2030-03-04 12:00:00.000-08:00",
             "depart": "-"},
        ]
        out = daystory._places(lines, TZ)
        self.assertEqual(out[0]["name"], "CVS Pharmacy")
        self.assertEqual(out[0]["arrive"], "10:00")
        self.assertNotIn("name", out[1])
        self.assertEqual(out[1]["place"], "B")


if __name__ == "__main__":
    unittest.main()
