"""Tests for incremental transcript recording and run data loading."""

import json
import tempfile
import unittest
from pathlib import Path

from realm_playtest.report import load_events, load_run, RunData
from realm_playtest.transcript import Transcript


class TestTranscript(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.run_dir = Path(self.tmp.name) / "run-1"

    def tearDown(self):
        self.tmp.cleanup()

    def test_writes_incrementally_and_separates_players(self):
        transcript = Transcript(self.run_dir)
        transcript.record("run_start", run_id="run-1")
        transcript.record("narration", event_id="e1", text="hello")
        transcript.player_record("explorer", "projection", revision=1)
        transcript.player_record("roleplayer", "projection", revision=1)
        transcript.close()

        session = load_events(self.run_dir / "session.jsonl")
        self.assertEqual([e["type"] for e in session], ["run_start", "narration"])

        explorer = load_events(self.run_dir / "players" / "explorer.jsonl")
        self.assertEqual([e["type"] for e in explorer], ["projection"])

        roleplayer = load_events(self.run_dir / "players" / "roleplayer.jsonl")
        self.assertEqual(len(roleplayer), 1)

    def test_manifest_round_trips(self):
        transcript = Transcript(self.run_dir)
        transcript.write_manifest({"run_id": "run-1", "players": ["explorer"]})
        transcript.close()
        run = load_run(self.run_dir)
        self.assertEqual(run.manifest["run_id"], "run-1")
        self.assertEqual(run.manifest["players"], ["explorer"])

    def test_unparseable_lines_survive(self):
        session_path = self.run_dir / "session.jsonl"
        self.run_dir.mkdir(parents=True, exist_ok=True)
        (self.run_dir / "players").mkdir(exist_ok=True)
        session_path.write_text('{"type": "ok"}\nthis is not json\n', encoding="utf-8")
        events = load_events(session_path)
        self.assertEqual(events[0]["type"], "ok")
        self.assertEqual(events[1]["type"], "unparseable")


if __name__ == "__main__":
    unittest.main()