"""Tests for the critic: findings validation and rule-based heuristics."""

import unittest
from pathlib import Path

from realm_playtest.critic import (
    Finding,
    RuleBasedCritic,
    parse_findings,
    validate_finding,
)
from realm_playtest.report import RunData


def run_with(session_events, manifest=None):
    return RunData(
        run_dir=Path("/tmp/run"),
        manifest=manifest or {},
        session_events=session_events,
        player_events={},
    )


class TestFindingValidation(unittest.TestCase):
    def test_valid_finding_round_trips(self):
        finding = validate_finding({
            "title": "Repetitive narration",
            "category": "repetitive_narration",
            "severity": "medium",
            "confidence": 0.8,
            "kind": "suspected_defect",
            "turn_ids": ["t1"],
            "evidence": ["the bell"],
            "expected": "varied",
            "observed": "repeated",
            "suggestion": "vary",
        }, known_turn_ids={"t1"})
        self.assertEqual(finding.title, "Repetitive narration")

    def test_filters_unknown_turn_ids(self):
        finding = validate_finding({
            "title": "x", "category": "technical_reliability", "severity": "low",
            "turn_ids": ["t1", "missing"],
        }, known_turn_ids={"t1"})
        self.assertEqual(finding.turn_ids, ["t1"])

    def test_rejects_unknown_category(self):
        with self.assertRaises(ValueError):
            validate_finding({"title": "x", "category": "bogus", "severity": "low"})

    def test_parse_findings_accepts_wrapper_object(self):
        findings = parse_findings(
            '{"findings": [{"title": "x", "category": "technical_reliability", "severity": "low"}]}',
            known_turn_ids=set(),
        )
        self.assertEqual(len(findings), 1)

    def test_parse_findings_skips_invalid_items(self):
        findings = parse_findings(
            '[{"title": "ok", "category": "technical_reliability", "severity": "low"},'
            ' {"title": "bad", "category": "bogus", "severity": "low"}]',
            known_turn_ids=set(),
        )
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].title, "ok")


class TestRuleBasedCritic(unittest.IsolatedAsyncioTestCase):
    async def test_detects_provider_failures(self):
        run = run_with([{"type": "provider_failure", "player": "explorer", "message": "boom"}])
        findings = await RuleBasedCritic().evaluate(run)
        titles = [f.title for f in findings]
        self.assertIn("Provider inference failures during play", titles)

    async def test_detects_repetitive_narration(self):
        run = run_with([
            {"type": "narration", "text": "It rings.", "turn_id": "t1"},
            {"type": "narration", "text": "It rings.", "turn_id": "t2"},
            {"type": "narration", "text": "It rings.", "turn_id": "t3"},
        ])
        findings = await RuleBasedCritic().evaluate(run)
        self.assertTrue(any(f.category == "repetitive_narration" for f in findings))

    async def test_reports_agent_limitation_for_missing_objectives(self):
        run = run_with([], manifest={"quest_objectives_available": False})
        findings = await RuleBasedCritic().evaluate(run)
        self.assertTrue(any(f.kind == "agent_limitation" for f in findings))

    async def test_all_findings_have_evidence_shape(self):
        run = run_with([
            {"type": "provider_failure", "player": "explorer", "message": "boom"},
            {"type": "narration", "text": "x", "turn_id": "t1"},
            {"type": "narration", "text": "x", "turn_id": "t2"},
            {"type": "narration", "text": "x", "turn_id": "t3"},
        ], manifest={"quest_objectives_available": False})
        for finding in await RuleBasedCritic().evaluate(run):
            self.assertTrue(finding.title)
            self.assertIn(finding.kind, ("confirmed_defect", "suspected_defect",
                                         "subjective_feedback", "agent_limitation"))


if __name__ == "__main__":
    unittest.main()