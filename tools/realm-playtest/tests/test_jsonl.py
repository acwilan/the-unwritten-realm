"""Unit tests for JSONL event parsing and request correlation.

These tests drive ``PlayerClient`` without a real subprocess by injecting
events directly into ``_handle_event`` and a fake stdin for ``send``.
"""

import asyncio
import unittest

from realm_playtest.player_client import (
    ActionRejected,
    OutcomeUnknown,
    PlayerClient,
    PlayerConfig,
    PlayerDisconnected,
)


class FakeStdin:
    def __init__(self):
        self.lines = []

    def write(self, data):
        self.lines.append(data)

    async def drain(self):
        return None


class FakeProc:
    def __init__(self):
        self.stdin = FakeStdin()
        self.returncode = None


def make_client():
    records = []
    session = []
    client = PlayerClient(
        PlayerConfig(),
        player_record=lambda t, f: records.append((t, f)),
        session_record=lambda t, f: session.append((t, f)),
    )
    client._proc = FakeProc()
    return client, records, session


class TestRequestCorrelation(unittest.IsolatedAsyncioTestCase):
    async def test_turn_resolved_correlates_case_insensitively(self):
        client, _, _ = make_client()
        request_id, future = await client.send("submit_action", text="inspect")
        client._handle_event(
            {"type": "turn_resolved", "request_id": request_id.upper(),
             "payload": {"turn_id": request_id}}
        )
        payload = await asyncio.wait_for(future, 1)
        self.assertEqual(payload["turn_id"], request_id)

    async def test_submit_action_returns_request_and_payload(self):
        client, _, _ = make_client()
        task = asyncio.create_task(client.submit_action("inspect the bell"))
        await asyncio.sleep(0)
        request_id = next(iter(client._pending))
        client._handle_event(
            {"type": "turn_resolved", "request_id": request_id,
             "payload": {"turn_id": request_id, "revision": 3}}
        )
        rid, payload = await task
        self.assertEqual(rid, request_id)
        self.assertEqual(payload["revision"], 3)

    async def test_status_resolves_with_projection(self):
        client, _, _ = make_client()
        request_id, future = await client.send("status")
        client._handle_event({"type": "projection", "request_id": request_id, "payload": {"revision": 9}})
        payload = await asyncio.wait_for(future, 1)
        self.assertEqual(payload["revision"], 9)

    async def test_character_selected_resolves(self):
        client, _, _ = make_client()
        request_id, future = await client.send("select_character", character_id="c1")
        client._handle_event(
            {"type": "character_selected", "request_id": request_id,
             "payload": {"character_id": "c1", "sequence": 1}}
        )
        payload = await asyncio.wait_for(future, 1)
        self.assertEqual(payload["character_id"], "c1")


class TestUnsolicitedEvents(unittest.IsolatedAsyncioTestCase):
    async def test_unsolicited_projection_does_not_resolve(self):
        client, _, _ = make_client()
        _, future = await client.send("submit_action", text="x")
        client._handle_event({"type": "projection", "payload": {"revision": 1}})
        self.assertFalse(future.done())
        self.assertEqual(client.projection["revision"], 1)

    async def test_unsolicited_narration_recorded_and_deduped(self):
        client, records, session = make_client()
        payload = {"event_id": "e1", "sequence": 2, "turn_id": "t1", "text": "hello"}
        client._handle_event({"type": "narration", "payload": payload})
        client._handle_event({"type": "narration", "payload": payload})
        self.assertEqual(len(client.narration), 1)
        self.assertEqual(len(session), 1)
        self.assertEqual(len(records), 1)


class TestErrorMapping(unittest.IsolatedAsyncioTestCase):
    async def test_host_rejected(self):
        client, _, _ = make_client()
        request_id, future = await client.send("submit_action", text="x")
        client._handle_event(
            {"type": "error", "request_id": request_id,
             "payload": {"code": "host_rejected", "message": "stale revision"}}
        )
        with self.assertRaises(ActionRejected):
            await future

    async def test_outcome_unknown(self):
        client, _, _ = make_client()
        request_id, future = await client.send("submit_action", text="x")
        client._handle_event(
            {"type": "error", "request_id": request_id,
             "payload": {"code": "outcome_unknown", "message": "unknown"}}
        )
        with self.assertRaises(OutcomeUnknown):
            await future

    async def test_disconnected_fails_pending(self):
        client, _, _ = make_client()
        _, future = await client.send("submit_action", text="x")
        client._handle_event({"type": "disconnected", "payload": {"reason": "connection_lost"}})
        with self.assertRaises(PlayerDisconnected):
            await future

    async def test_quit_disconnected_resolves_quit_request(self):
        client, _, _ = make_client()
        request_id, future = await client.send("quit")
        client._handle_event({"type": "disconnected", "request_id": request_id, "payload": {"reason": "quit"}})
        payload = await asyncio.wait_for(future, 1)
        self.assertEqual(payload["reason"], "quit")


class TestProjectionTracking(unittest.TestCase):
    def test_stale_projection_recorded_only_on_revision_change(self):
        client, records, _ = make_client()
        client._handle_event({"type": "projection", "payload": {"revision": 1}})
        client._handle_event({"type": "projection", "payload": {"revision": 1}})
        self.assertEqual(len([r for r in records if r[0] == "projection"]), 1)
        client._handle_event({"type": "projection", "payload": {"revision": 2}})
        self.assertEqual(len([r for r in records if r[0] == "projection"]), 2)

    def test_available_characters_from_projection(self):
        client, _, _ = make_client()
        client._handle_event(
            {"type": "projection", "payload": {
                "revision": 1,
                "characters": [
                    {"id": "c1", "name": "A", "owner_id": None},
                    {"id": "c2", "name": "B", "owner_id": "other"},
                ],
            }}
        )
        available = client.available_characters()
        self.assertEqual([c["id"] for c in available], ["c1"])


if __name__ == "__main__":
    unittest.main()