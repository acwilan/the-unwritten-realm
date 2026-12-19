"""Tests for metrics computation and report rendering."""

import unittest
from pathlib import Path

from realm_playtest.report import RunData, compute_metrics, render_report


def run_with(session_events, player_events=None, manifest=None):
    return RunData(
        run_dir=Path("/tmp/run"),
        manifest=manifest or {},
        session_events=session_events,
        player_events=player_events or {},
    )


class TestMetrics(unittest.TestCase):
    def test_committed_turns_counts_distinct_turn_ids(self):
        run = run_with([
            {"type": "turn_resolved", "turn_id": "t1", "latency": 1.0},
            {"type": "turn_resolved", "turn_id": "t1", "latency": 2.0},
            {"type": "turn_resolved", "turn_id": "t2", "latency": 3.0},
        ])
        metrics = compute_metrics(run)
        self.assertEqual(metrics["committed_turns"], 2)

    def test_locations_from_player_projections(self):
        run = run_with(
            [],
            player_events={
                "explorer": [
                    {"type": "projection", "location": {"id": "inn", "name": "Inn"}},
                    {"type": "projection", "location": {"id": "cellar", "name": "Cellar"}},
                ]
            },
        )
        metrics = compute_metrics(run)
        self.assertEqual(metrics["locations_visited"], ["inn", "cellar"])

    def test_unique_and_repeated_actions(self):
        run = run_with([
            {"type": "action_submitted", "text": "inspect the bell"},
            {"type": "action_submitted", "text": "inspect the bell"},
            {"type": "action_submitted", "text": "open the door"},
        ])
        metrics = compute_metrics(run)
        self.assertEqual(metrics["unique_actions"], 2)
        self.assertEqual(metrics["repeated_actions"], 1)

    def test_average_latency(self):
        run = run_with([
            {"type": "turn_resolved", "turn_id": "t1", "latency": 1.0},
            {"type": "turn_resolved", "turn_id": "t2", "latency": 3.0},
        ])
        metrics = compute_metrics(run)
        self.assertEqual(metrics["average_turn_latency"], 2.0)


class TestRenderReport(unittest.TestCase):
    def test_renders_findings_and_metrics(self):
        manifest = {"run_id": "r1", "campaign": "bell-beneath-the-inn", "players": ["explorer"],
                    "dm_provider": "deterministic", "session_id": "s1"}
        metrics = {"committed_turns": 5, "findings_by_severity": {"medium": 1},
                   "termination_reason": "max_turns", "locations_visited": ["inn"]}
        findings = [{
            "title": "Repetitive narration", "category": "repetitive_narration",
            "severity": "medium", "confidence": 0.8, "kind": "suspected_defect",
            "turn_ids": ["t1"], "evidence": ["hello"], "expected": "varied",
            "observed": "repeated", "suggestion": "vary",
        }]
        markdown = render_report(manifest, metrics, findings)
        self.assertIn("Repetitive narration", markdown)
        self.assertIn("bell-beneath-the-inn", markdown)


if __name__ == "__main__":
    unittest.main()