import importlib.util
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "apply_signals", Path(__file__).resolve().parents[1] / "scripts" / "apply_signals.py"
)
signals = importlib.util.module_from_spec(spec)
spec.loader.exec_module(signals)

NOW = datetime(2026, 12, 3, 22, 0, tzinfo=timezone.utc)


def _iso(delta: timedelta) -> str:
    return (NOW - delta).strftime("%Y-%m-%dT%H:%M:%SZ")


class IncidentRetentionTest(unittest.TestCase):
    def test_an_open_incident_always_stays(self):
        incidents = [{"id": "open", "started_at": _iso(timedelta(days=400)), "resolved_at": None}]
        self.assertEqual(signals._prune_incidents(incidents, NOW), incidents)

    def test_a_resolved_incident_ages_out(self):
        recent = {"id": "recent", "resolved_at": _iso(timedelta(days=29))}
        old = {"id": "old", "resolved_at": _iso(timedelta(days=31))}
        self.assertEqual(signals._prune_incidents([old, recent], NOW), [recent])

    def test_resolved_incidents_are_capped_newest_first_in_their_order(self):
        incidents = [
            {"id": f"r{i}", "resolved_at": _iso(timedelta(days=i + 1))} for i in range(12)
        ]
        incidents.insert(5, {"id": "open", "resolved_at": None})
        kept = signals._prune_incidents(incidents, NOW)
        self.assertEqual(
            [i["id"] for i in kept],
            ["r0", "r1", "r2", "r3", "r4", "open", "r5", "r6", "r7", "r8", "r9"],
        )

    def test_an_unreadable_resolved_time_is_kept(self):
        incidents = [{"id": "odd", "resolved_at": "last tuesday"}]
        self.assertEqual(signals._prune_incidents(incidents, NOW), incidents)

    def test_an_offset_time_is_read_as_utc(self):
        incidents = [{"id": "x", "resolved_at": "2026-11-02T10:00:00-07:00"}]
        self.assertEqual(signals._prune_incidents(incidents, NOW), [])


if __name__ == "__main__":
    unittest.main()
