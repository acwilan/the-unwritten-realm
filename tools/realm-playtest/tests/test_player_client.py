"""Subprocess-based tests for PlayerClient using a fake realm-player."""

import os
import unittest
from pathlib import Path

from realm_playtest.player_client import (
    ActionRejected,
    OutcomeUnknown,
    PlayerClient,
    PlayerConfig,
    PlayerDisconnected,
)

FAKE_PLAYER = Path(__file__).resolve().parent / "fakes" / "fake_player.py"


def make_client(scenario="normal", noise=False):
    records = []
    session = []
    # The fake player reads these from the environment it inherits.
    os.environ["FAKE_SCENARIO"] = scenario
    os.environ["FAKE_NOISE"] = "1" if noise else "0"
    client = PlayerClient(
        PlayerConfig(executable=str(FAKE_PLAYER), host="Test", name="explorer",
                     profile=f"test-{scenario}", timeout=10.0),
        player_record=lambda t, f: records.append((t, f)),
        session_record=lambda t, f: session.append((t, f)),
    )
    return client, records, session


async def wait_until(predicate, timeout=5.0):
    import asyncio

    loop = asyncio.get_running_loop()
    deadline = loop.time() + timeout
    while loop.time() < deadline:
        if predicate():
            return True
        await asyncio.sleep(0.02)
    return predicate()


class TestPlayerClientProcess(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        os.environ.pop("FAKE_SCENARIO", None)
        os.environ.pop("FAKE_NOISE", None)

    async def test_start_select_and_act(self):
        client, _, session = make_client("normal")
        await client.start()
        try:
            projection = await client.wait_for_projection(timeout=5)
            self.assertEqual(projection["location"]["id"], "inn")
            self.assertEqual(client.available_characters()[0]["name"], "Wayfarer")

            selected = await client.select_character(
                client.available_characters()[0]["id"], timeout=5
            )
            self.assertEqual(selected["sequence"], 1)

            request_id, outcome = await client.submit_action("inspect the bell", timeout=5)
            self.assertEqual(outcome["turn_id"], request_id)
            self.assertTrue(await wait_until(lambda: len(client.narration) == 1))
            self.assertEqual(len(session), 1)  # one narration in the shared log
        finally:
            await client.stop()

    async def test_rejected_action(self):
        client, _, _ = make_client("reject")
        await client.start()
        try:
            await client.wait_for_projection(timeout=5)
            await client.select_character(client.available_characters()[0]["id"], timeout=5)
            with self.assertRaises(ActionRejected):
                await client.submit_action("do something", timeout=5)
        finally:
            await client.stop()

    async def test_outcome_unknown_then_reconnect(self):
        client, _, _ = make_client("unknown")
        await client.start()
        try:
            await client.wait_for_projection(timeout=5)
            with self.assertRaises(OutcomeUnknown):
                await client.submit_action("do something", timeout=5)
            # After an unknown outcome the player needs a reconnect before acting.
            reconnected = await client.reconnect(timeout=5)
            self.assertEqual(reconnected["phase"], "reconnected")
            await client.status(timeout=5)
            await client.submit_action("try again", timeout=5)
        finally:
            await client.stop()

    async def test_disconnect_then_reconnect(self):
        client, _, _ = make_client("disconnect")
        await client.start()
        try:
            await client.wait_for_projection(timeout=5)
            with self.assertRaises(OutcomeUnknown):
                await client.submit_action("do something", timeout=5)
            reconnected = await client.reconnect(timeout=5)
            self.assertEqual(reconnected["phase"], "reconnected")
        finally:
            await client.stop()

    async def test_noise_on_stdout_and_stderr_tolerated(self):
        client, records, _ = make_client("normal", noise=True)
        await client.start()
        try:
            await client.wait_for_projection(timeout=5)
            self.assertTrue(any(t == "stdout_non_json" for t, _ in records))
            self.assertTrue(await wait_until(
                lambda: any(t == "stderr" for t, _ in records)
            ))
        finally:
            await client.stop()

    async def test_stop_terminates_process(self):
        client, _, _ = make_client("normal")
        await client.start()
        await client.wait_for_projection(timeout=5)
        process = client._proc
        await client.stop()
        self.assertIsNotNone(process.returncode)
        self.assertTrue(client.exited)


if __name__ == "__main__":
    unittest.main()