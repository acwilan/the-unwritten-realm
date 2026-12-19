"""Provider abstraction shared by player agents and the critic."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from typing import Any


@dataclass(frozen=True)
class Message:
    """A single chat message. ``role`` is ``system``, ``user``, or ``assistant``."""

    role: str
    content: str


class ProviderError(Exception):
    """Base class for provider failures."""


class ProviderTimeout(ProviderError):
    """The provider did not answer within its configured timeout."""


@dataclass
class ProviderConfig:
    """Configuration for a single provider instance."""

    kind: str = "scripted"
    model: str | None = None
    base_url: str | None = None
    timeout: float = 120.0
    max_retries: int = 3
    context_limit: int = 12_000
    extra: dict[str, Any] | None = None

    def with_overrides(self, **kwargs: Any) -> "ProviderConfig":
        values = {k: getattr(self, k) for k in self.__dataclass_fields__}
        values.update(kwargs)
        return ProviderConfig(**values)


class Provider(ABC):
    """A provider completes a list of chat messages into a text response.

    Implementations must not perform side effects beyond inference. In
    particular, no provider is given access to the host administration
    interface, host credentials, or files outside its own configuration.
    """

    name: str = "provider"

    @abstractmethod
    async def complete(
        self,
        messages: list[Message],
        *,
        timeout: float | None = None,
        max_tokens: int | None = None,
    ) -> str:
        """Return a text completion for ``messages``."""


def build_provider(config: ProviderConfig) -> Provider:
    """Construct a provider from configuration."""
    if config.kind == "scripted":
        from .scripted import ScriptedProvider

        return ScriptedProvider(config)
    if config.kind == "ollama":
        from .ollama import OllamaProvider

        return OllamaProvider(config)
    if config.kind == "laya":
        from .laya import LayaProvider

        return LayaProvider(config)
    raise ValueError(f"Unknown provider kind: {config.kind!r}")