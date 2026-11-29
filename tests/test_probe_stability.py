import importlib.util
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch
from urllib.error import URLError

spec = importlib.util.spec_from_file_location(
    "apply_signals", Path(__file__).resolve().parents[1] / "scripts" / "apply_signals.py"
)
signals = importlib.util.module_from_spec(spec)
spec.loader.exec_module(signals)


class ProbeStabilityTest(unittest.TestCase):
    def setUp(self):
        self.addCleanup(patch.stopall)
        patch.object(signals.time, "sleep").start()

    def test_a_transient_error_does_not_become_an_outage(self):
        healthy = MagicMock()
        healthy.__enter__.return_value.status = 200
        healthy.__enter__.return_value.read.return_value = b"{}"
        with patch.object(signals.urllib.request, "urlopen", side_effect=[URLError("temporary"), healthy]) as get:
            self.assertIsNone(signals._probe_livez("https://example.test/livez"))
        self.assertEqual(get.call_count, 2)

    def test_a_persistent_error_still_becomes_an_outage(self):
        with patch.object(signals.urllib.request, "urlopen", side_effect=URLError("unreachable")) as get:
            signal = signals._probe_livez("https://example.test/livez")
        self.assertEqual(signal["severity"], "major_outage")
        self.assertEqual(get.call_count, 3)

    def test_one_outage_keeps_its_start_and_recovery_resets_it(self):
        alarm = {"id": "livez-probe", "state": "ALARM", "since": "first"}
        later = {**alarm, "since": "later"}
        current, _ = signals._merge_signals([alarm], [later], {}, "later")
        self.assertEqual(current[0]["since"], "first")
        recovered, _ = signals._merge_signals(current, [{**alarm, "state": "OK"}], {}, "recovered")
        current, _ = signals._merge_signals(recovered, [later], {}, "later")
        self.assertEqual(current[0]["since"], "later")
