"""Tests for player-agent decision parsing, validation, and scripted decisions."""

import unittest

from realm_playtest.agent import (
    Decision,
    PlayerContext,
    build_decision_messages,
    extract_context,
    parse_decision,
    render_context_block,
    scripted_decision,
    summarize,
    validate_decision,
)
from realm_playtest.personas import load_persona


def make_context(**overrides):
    base = {
        "player_id": "p1",
        "player_name": "explorer",
        "persona_id": "explorer",
        "character_id": "c1",
        "character_name": "Wayfarer",
        "language": "en",
        "projection": {
            "revision": 1,
            "character_id": "c1",
            "characters": [{"id": "c1", "health": 12, "max_health": 12, "inventory": []}],
            "location": {
                "id": "inn",
                "name": "The Lantern & Lark",
                "landmarks": ["the hearth", "the innkeeper's desk"],
                "paths": [{"id": "cellar", "name": "The Cellar"}],
            },
            "actors": [
                {"id": "a1", "name": "Innkeeper", "kind": "npc", "zone": "nearby"},
            ],
            "facts": [],
        },
        "narration": [],
        "dice": [],
        "actions": [],
        "goals": ["Explore the inn."],
        "summary": "",
    }
    base.update(overrides)
    return PlayerContext(**base)


class TestParseDecision(unittest.TestCase):
    def test_parses_clean_json(self):
        decision = parse_decision('{"action": "I inspect the bell.", "goal": "Find the bell."}')
        self.assertEqual(decision.action, "I inspect the bell.")
        self.assertEqual(decision.goal, "Find the bell.")

    def test_parses_json_with_fences_and_prose(self):
        text = 'Sure! ```json\n{"action": "I look around.", "goal": "Survey the room"}\n```'
        decision = parse_decision(text)
        self.assertEqual(decision.action, "I look around.")

    def test_rejects_missing_action(self):
        with self.assertRaises(ValueError):
            parse_decision('{"goal": "nothing"}')

    def test_rejects_action_too_long(self):
        with self.assertRaises(ValueError):
            validate_decision({"action": "x" * 2001, "goal": "g"})

    def test_rejects_non_object(self):
        with self.assertRaises(ValueError):
            parse_decision('["not", "an", "object"]')

    def test_rejects_no_json(self):
        with self.assertRaises(ValueError):
            parse_decision("just some prose with no braces")


class TestDecisionMessages(unittest.TestCase):
    def test_context_round_trip(self):
        persona = load_persona("explorer")
        ctx = make_context()
        ctx.summary = summarize(ctx)
        messages = build_decision_messages(ctx, persona)
        self.assertEqual(messages[0].role, "system")
        payload = extract_context(messages)
        self.assertIsNotNone(payload)
        self.assertEqual(payload["context"]["player_name"], "explorer")
        self.assertEqual(payload["persona"]["id"], "explorer")


class TestScriptedDecision(unittest.TestCase):
    def test_inspects_unvisited_landmark_first(self):
        ctx = make_context()
        decision = scripted_decision(ctx)
        self.assertEqual(decision.action, "I inspect the hearth.")
        self.assertTrue(decision.goal)

    def test_avoids_already_seen_landmark(self):
        ctx = make_context(actions=[{"text": "I inspect the hearth.", "result": "resolved"}])
        decision = scripted_decision(ctx)
        self.assertEqual(decision.action, "I inspect the innkeeper's desk.")

    def test_talks_to_npc_after_landmarks(self):
        ctx = make_context(actions=[{"text": "I inspect the hearth."}, {"text": "I inspect the innkeeper's desk."}])
        decision = scripted_decision(ctx)
        self.assertIn("Innkeeper", decision.action)

    def test_moves_along_path_after_exhausting_scene(self):
        ctx = make_context(
            actions=[
                {"text": "I inspect the hearth."},
                {"text": "I inspect the innkeeper's desk."},
                {"text": "I approach Innkeeper and ask what is happening here."},
            ]
        )
        decision = scripted_decision(ctx)
        self.assertEqual(decision.action, "I head toward The Cellar.")

    def test_attacks_engaged_hostile(self):
        projection = make_context().projection
        projection["actors"] = [{"id": "h1", "name": "Bell Wraith", "kind": "hostile", "zone": "engaged"}]
        ctx = make_context(projection=projection)
        decision = scripted_decision(ctx)
        self.assertIn("Bell Wraith", decision.action)

    def test_drinks_potion_when_low(self):
        projection = make_context().projection
        projection["characters"] = [
            {"id": "c1", "health": 2, "max_health": 12, "inventory": ["healing_potion"]}
        ]
        ctx = make_context(projection=projection)
        decision = scripted_decision(ctx)
        self.assertIn("healing potion", decision.action)


if __name__ == "__main__":
    unittest.main()