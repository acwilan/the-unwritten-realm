"""Deterministic scripted provider for automated tests and offline playtests.

This provider performs no model inference. It reads the machine-readable
``<realm_context>`` block that the player agent embeds in the system prompt and
derives a deterministic decision from the authorized projection and history.
The same input always produces the same output, which makes it suitable for
unit tests and the deterministic end-to-end milestone.
"""

from __future__ import annotations

import json

from ..agent import PlayerContext, extract_context, scripted_decision
from .base import Message, Provider, ProviderConfig

_FALLBACK = '{"action": "I look around the room.", "goal": "Get my bearings."}'


class ScriptedProvider(Provider):
    """A provider that returns deterministic, context-derived decisions."""

    name = "scripted"

    def __init__(self, config: ProviderConfig | None = None) -> None:
        self.config = config or ProviderConfig(kind="scripted")

    async def complete(
        self,
        messages: list[Message],
        *,
        timeout: float | None = None,
        max_tokens: int | None = None,
    ) -> str:
        payload = extract_context(messages)
        if payload is None:
            return _FALLBACK
        ctx_data = payload.get("context")
        if not isinstance(ctx_data, dict):
            return _FALLBACK
        try:
            ctx = PlayerContext(**ctx_data)
        except TypeError:
            return _FALLBACK
        return json.dumps(scripted_decision(ctx).to_dict(), ensure_ascii=False)