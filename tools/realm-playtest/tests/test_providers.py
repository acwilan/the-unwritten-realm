"""Tests for the provider implementations."""

import json
import unittest
from unittest import mock

from realm_playtest.agent import PlayerContext, Persona, build_decision_messages, summarize
from realm_playtest.providers import ProviderConfig, build_provider
from realm_playtest.providers.base import Message
from realm_playtest.providers.ollama import OllamaProvider
from realm_playtest.providers.scripted import ScriptedProvider


def make_context():
    ctx = PlayerContext(
        player_id="p1",
        player_name="explorer",
        persona_id="explorer",
        character_id="c1",
        character_name="Wayfarer",
        language="en",
        projection={
            "revision": 1,
            "location": {"id": "inn", "name": "Inn", "landmarks": ["the hearth"], "paths": []},
            "characters": [{"id": "c1", "health": 12, "max_health": 12, "inventory": []}],
            "actors": [],
        },
        narration=[],
        dice=[],
        actions=[],
        goals=[],
        summary="",
    )
    ctx.summary = summarize(ctx)
    return ctx


class TestScriptedProvider(unittest.IsolatedAsyncioTestCase):
    async def test_is_deterministic(self):
        provider = ScriptedProvider()
        persona = Persona(id="explorer", name="Explorer", description="", play_style="")
        messages = build_decision_messages(make_context(), persona)
        first = await provider.complete(messages)
        second = await provider.complete(messages)
        self.assertEqual(first, second)
        self.assertIn('"action"', first)

    async def test_build_provider_constructs_scripted(self):
        provider = build_provider(ProviderConfig(kind="scripted"))
        self.assertIsInstance(provider, ScriptedProvider)


class _FakeResponse:
    def __init__(self, payload):
        self._payload = payload

    def read(self):
        return json.dumps(self._payload).encode("utf-8")

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class TestOllamaProvider(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.config = ProviderConfig(
            kind="ollama", model="gemma3:4b", base_url="http://127.0.0.1:11434",
            timeout=5.0, max_retries=0,
        )
        self.provider = OllamaProvider(self.config)

    async def test_posts_chat_and_returns_content(self):
        with mock.patch("realm_playtest.providers.ollama.urllib.request.urlopen") as urlopen:
            urlopen.return_value = _FakeResponse({"message": {"role": "assistant", "content": "ok"}})
            result = await self.provider.complete([Message(role="user", content="hi")])
            self.assertEqual(result, "ok")
            request = urlopen.call_args[0][0]
            body = json.loads(request.data.decode("utf-8"))
            self.assertEqual(body["model"], "gemma3:4b")
            self.assertEqual(body["messages"], [{"role": "user", "content": "hi"}])

    async def test_retries_then_raises_on_timeout(self):
        self.provider.max_retries = 1
        with mock.patch.object(self.provider, "_post", side_effect=TimeoutError("slow")):
            with self.assertRaises(Exception):
                await self.provider.complete([Message(role="user", content="hi")])

    async def test_raises_on_empty_response(self):
        with mock.patch("realm_playtest.providers.ollama.urllib.request.urlopen") as urlopen:
            urlopen.return_value = _FakeResponse({"message": {"content": "   "}})
            with self.assertRaises(Exception):
                await self.provider.complete([Message(role="user", content="hi")])

    def test_requires_model(self):
        with self.assertRaises(ValueError):
            OllamaProvider(ProviderConfig(kind="ollama", model=None))


if __name__ == "__main__":
    unittest.main()