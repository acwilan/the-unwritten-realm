"""Tests for the Laya decision provider (no model download required)."""

import unittest
from unittest import mock

from realm_playtest.agent import Persona, PlayerContext, build_decision_messages, summarize
from realm_playtest.providers import ProviderConfig, build_provider
from realm_playtest.providers.base import ProviderError
from realm_playtest.providers.laya import (
    LayaProvider,
    build_questions,
    candidate_actions,
    laya_state,
    map_laya_decision,
)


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
                "description": "Rain ticks against the shutters.",
                "landmarks": ["the hearth", "the innkeeper's desk"],
                "paths": [{"id": "cellar", "name": "The Cellar"}],
            },
            "actors": [{"id": "a1", "name": "Innkeeper", "kind": "npc", "zone": "nearby"}],
            "facts": [],
        },
        "narration": [],
        "dice": [],
        "actions": [],
        "goals": ["Explore the inn."],
        "summary": "",
    }
    base.update(overrides)
    ctx = PlayerContext(**base)
    ctx.summary = summarize(ctx)
    return ctx


class TestCandidateActions(unittest.TestCase):
    def test_returns_fallback_last(self):
        ctx = make_context()
        options = candidate_actions(ctx)
        self.assertEqual(options[-1][0], "search")
        self.assertEqual(options[-1][1], "I look around carefully for anything I might have missed.")

    def test_includes_landmarks_npc_and_paths(self):
        ctx = make_context()
        keys = [key for key, _, _ in candidate_actions(ctx)]
        self.assertIn("inspect:the hearth", keys)
        self.assertIn("inspect:the innkeeper's desk", keys)
        self.assertIn("talk:Innkeeper", keys)
        self.assertIn("move:The Cellar", keys)

    def test_skips_actions_already_taken(self):
        ctx = make_context(actions=[{"text": "I inspect the hearth."}])
        keys = [key for key, _, _ in candidate_actions(ctx)]
        self.assertNotIn("inspect:the hearth", keys)
        self.assertIn("inspect:the innkeeper's desk", keys)

    def test_offers_heal_when_low_and_potion_held(self):
        projection = make_context().projection
        projection["characters"] = [{"id": "c1", "health": 2, "max_health": 12,
                                     "inventory": ["healing_potion"]}]
        ctx = make_context(projection=projection)
        keys = [key for key, _, _ in candidate_actions(ctx)]
        self.assertIn("heal", keys)

    def test_offers_attack_when_hostile_engaged(self):
        projection = make_context().projection
        projection["actors"] = [{"id": "h1", "name": "Bell Wraith", "kind": "hostile", "zone": "engaged"}]
        ctx = make_context(projection=projection)
        keys = [key for key, _, _ in candidate_actions(ctx)]
        self.assertIn("attack:Bell Wraith", keys)
        self.assertIn("defend", keys)


class TestLayaStateAndQuestions(unittest.TestCase):
    def test_state_describes_scene(self):
        state = laya_state(make_context())
        self.assertIn("The Lantern & Lark", state)
        self.assertIn("the hearth", state)
        self.assertIn("Innkeeper", state)
        self.assertIn("Wayfarer", state)

    def test_questions_shape(self):
        candidates = candidate_actions(make_context())
        questions = build_questions(candidates)
        self.assertEqual(questions["action"]["type"], "choice")
        self.assertEqual(set(questions["action"]["criteria"]), {key for key, _, _ in candidates})


class TestMapDecision(unittest.TestCase):
    def test_maps_choice_to_decision(self):
        candidates = candidate_actions(make_context())
        decision = map_laya_decision(
            make_context(), candidates,
            {"action": {"choice": "inspect:the hearth", "answer_confidence": 0.9}},
        )
        self.assertEqual(decision.action, "I inspect the hearth.")
        self.assertEqual(decision.goal, "Examine the hearth for clues.")

    def test_abstain_sets_confusion(self):
        candidates = [("search", "I look around.", "Keep searching.")]
        decision = map_laya_decision(make_context(), candidates, {"action": {"abstain": True}})
        self.assertIsNotNone(decision.confusion)

    def test_review_route_sets_confusion(self):
        candidates = [("search", "I look around.", "Keep searching.")]
        decision = map_laya_decision(make_context(), candidates,
                                     {"action": {"choice": "search", "route": "review"}})
        self.assertIsNotNone(decision.confusion)

    def test_low_confidence_sets_confusion(self):
        candidates = [("search", "I look around.", "Keep searching.")]
        decision = map_laya_decision(make_context(), candidates,
                                     {"action": {"choice": "search", "answer_confidence": 0.3}})
        self.assertIsNotNone(decision.confusion)

    def test_unknown_choice_falls_back_to_first(self):
        candidates = [("search", "I look around.", "Keep searching.")]
        decision = map_laya_decision(make_context(), candidates, {"action": {"choice": "nope"}})
        self.assertEqual(decision.action, "I look around.")


class _FakeLayaProvider(LayaProvider):
    def _load_agent(self):
        return object()

    async def _predict(self, agent, state, questions):
        return {"answers": {"action": {"choice": "inspect:the hearth", "answer_confidence": 0.9}}}


class TestLayaProvider(unittest.IsolatedAsyncioTestCase):
    async def test_complete_returns_decision_json(self):
        provider = _FakeLayaProvider(ProviderConfig(kind="laya"))
        persona = Persona(id="explorer", name="Explorer", description="", play_style="")
        messages = build_decision_messages(make_context(), persona)
        raw = await provider.complete(messages)
        self.assertIn('"I inspect the hearth."', raw)

    def test_load_agent_raises_when_laya_missing(self):
        provider = LayaProvider(ProviderConfig(kind="laya"))
        with mock.patch("realm_playtest.providers.laya._import_laya", side_effect=ImportError("nope")):
            with self.assertRaises(ProviderError):
                provider._load_agent()

    def test_build_provider_constructs_laya(self):
        provider = build_provider(ProviderConfig(kind="laya"))
        self.assertIsInstance(provider, LayaProvider)


if __name__ == "__main__":
    unittest.main()