"""Orchestrator tests using in-memory fakes (no real host or player binaries)."""

import tempfile
import unittest
import uuid
from pathlib import Path

from realm_playtest.agent import Decision, Persona, ProviderAgent
from realm_playtest.orchestrator import Orchestrator, PlayerState, RunConfig
from realm_playtest.providers.base import ProviderError
from realm_playtest.transcript import Transcript


class FakeHostClient:
    def __init__(self):
        self.session = {
            "id": str(uuid.uuid4()),
            "campaignID": str(uuid.uuid4()),
            "name": "realm-playtest-test",
            "revision": 0,
            "definitionID": None,
            "language": "en",
            "provider": "deterministic",
        }
        self.pending = []
        self.admitted = []
        self.approved = []
        self.checkpoints = 0
        self.stopped = False

    async def status(self):
        return {"state": "running", "session": self.session}

    async def start_session(self, **kwargs):
        return {"state": "running", "session": self.session}

    async def players(self, session_id):
        return {"pending": list(self.pending), "admitted": list(self.admitted)}

    async def player_action(self, session_id, player_id, action):
        self.approved.append((player_id, action))
        if action == "approve":
            entry = next((p for p in self.pending if p["id"] == player_id), None)
            if entry:
                self.pending.remove(entry)
                self.admitted.append({"id": entry["id"], "name": entry["name"], "connected": True})

    async def checkpoint(self, session_id):
        self.checkpoints += 1

    async def stop_session(self, session_id):
        self.stopped = True


class FakePlayerClient:
    def __init__(self, name):
        self.name = name
        self.projection = {
            "revision": 1,
            "player_id": "p1",
            "campaign_language": "en",
            "character_id": None,
            "characters": [
                {"id": "c1", "name": "Wayfarer", "owner_id": None, "health": 12,
                 "max_health": 12, "inventory": []},
            ],
            "location": {"id": "inn", "name": "Inn", "landmarks": [], "paths": []},
            "facts": [],
            "actors": [],
        }
        self.narration = []
        self.dice = []
        self.character_id = None
        self.stopped = False

    async def wait_for_projection(self, timeout):
        return self.projection

    async def status(self, timeout=None):
        return self.projection

    async def select_character(self, character_id, timeout=None):
        self.character_id = character_id
        self.projection["character_id"] = character_id
        return {"character_id": character_id, "sequence": 1}

    async def submit_action(self, text, timeout=None):
        rid = str(uuid.uuid4())
        return rid, {"turn_id": rid, "revision": 1, "first_sequence": 1,
                     "last_sequence": 1, "duplicate": False}

    async def reconnect(self, timeout=None):
        return {"phase": "reconnected"}

    async def stop(self):
        self.stopped = True

    def owned_character(self):
        return self.projection["characters"][0]

    def character_health(self):
        return 12, 12

    def available_characters(self):
        return [c for c in self.projection["characters"] if c.get("owner_id") is None]


class FixedAgent:
    name = "fixed"

    def __init__(self, decision=None):
        self.decision = decision or Decision(action="I inspect the room.", goal="Explore")

    async def decide(self, ctx):
        return self.decision


class RaisingAgent:
    name = "raising"

    async def decide(self, ctx):
        raise ProviderError("model exploded")


def make_persona(persona_id):
    return Persona(id=persona_id, name=persona_id.title(), description="", play_style="")


class _FakeOrchestrator(Orchestrator):
    def __init__(self, config, host_client):
        super().__init__(config)
        self._host_client = host_client
        self._host_client.pending = [{"id": f"pu-{pid}", "name": pid} for pid in config.players]

    async def _setup_host(self):
        return None, self._host_client

    async def _launch_players(self, session_name):
        self.players = []
        for persona_id in self.config.players:
            self.players.append(PlayerState(
                name=persona_id,
                persona=make_persona(persona_id),
                client=FakePlayerClient(persona_id),
                agent=FixedAgent(),
            ))


class TestAdmitPlayers(unittest.IsolatedAsyncioTestCase):
    async def test_approves_only_our_players(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = RunConfig(run_id="x", output=tmp, players=["explorer"])
            orch = Orchestrator(config)
            orch.transcript = Transcript(orch.run_dir)
            self.addCleanup(orch.transcript.close)
            orch.players = [PlayerState(name="explorer", persona=make_persona("explorer"),
                                        client=FakePlayerClient("explorer"), agent=FixedAgent())]
            host = FakeHostClient()
            host.pending = [
                {"id": "pu1", "name": "explorer"},
                {"id": "pu2", "name": "stranger"},
            ]
            await orch._admit_players(host, "s1")
            self.assertEqual([a for a, _ in host.approved], ["pu1"])


class TestOrchestratorHelpers(unittest.IsolatedAsyncioTestCase):
    async def test_decide_falls_back_on_provider_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = RunConfig(run_id="x", output=tmp, players=["explorer"])
            orch = Orchestrator(config)
            orch.transcript = Transcript(orch.run_dir)
            self.addCleanup(orch.transcript.close)
            player = PlayerState(name="explorer", persona=make_persona("explorer"),
                                 client=FakePlayerClient("explorer"), agent=RaisingAgent())
            ctx = orch._build_context(player)
            decision = await orch._decide(player, ctx)
            self.assertIsInstance(decision, Decision)
            events = [e for e in _read(orch.run_dir / "session.jsonl")]
            self.assertTrue(any(e["type"] == "provider_failure" for e in events))

    def test_party_defeated(self):
        orch = Orchestrator(RunConfig(run_id="x"))
        player = PlayerState(name="explorer", persona=make_persona("explorer"),
                             client=FakePlayerClient("explorer"), agent=FixedAgent())
        player.client.character_health = lambda: (0, 12)
        orch.players = [player]
        self.assertTrue(orch._party_defeated())


class TestFullRun(unittest.IsolatedAsyncioTestCase):
    async def test_reaches_max_turns_and_writes_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = RunConfig(
                run_id="test-run", output=tmp, players=["explorer", "roleplayer"],
                max_turns=4, checkpoint_every=2,
            )
            orch = _FakeOrchestrator(config, FakeHostClient())
            result = await orch.run()
            self.assertEqual(result["termination"], "max_turns")
            self.assertEqual(result["committed_turns"], 4)
            run_dir = Path(result["run_dir"])
            self.assertTrue((run_dir / "session.jsonl").is_file())
            self.assertTrue((run_dir / "players" / "explorer.jsonl").is_file())
            self.assertTrue((run_dir / "players" / "roleplayer.jsonl").is_file())
            self.assertTrue((run_dir / "findings.json").is_file())
            self.assertTrue((run_dir / "report.md").is_file())
            self.assertTrue((run_dir / "manifest.json").is_file())


def _read(path):
    return [__import__("json").loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


if __name__ == "__main__":
    unittest.main()