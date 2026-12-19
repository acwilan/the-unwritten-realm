"""Ollama provider for local or configured remote inference.

Uses the standard library HTTP client so the harness has no runtime
dependencies. Requests run in a worker thread via ``asyncio.to_thread``.
"""

from __future__ import annotations

import asyncio
import json
import urllib.error
import urllib.request

from .base import Message, Provider, ProviderConfig, ProviderError, ProviderTimeout


class OllamaProvider(Provider):
    """A provider backed by an Ollama ``/api/chat`` endpoint."""

    name = "ollama"

    def __init__(self, config: ProviderConfig) -> None:
        if not config.model:
            raise ValueError("Ollama provider requires a model name")
        self.model = config.model
        self.base_url = (config.base_url or "http://127.0.0.1:11434").rstrip("/")
        self.timeout = config.timeout
        self.max_retries = max(0, config.max_retries)
        self.max_tokens: int | None = None

    async def complete(
        self,
        messages: list[Message],
        *,
        timeout: float | None = None,
        max_tokens: int | None = None,
    ) -> str:
        effective_timeout = timeout if timeout is not None else self.timeout
        body = {
            "model": self.model,
            "messages": [{"role": m.role, "content": m.content} for m in messages],
            "stream": False,
        }
        options: dict[str, int] = {}
        if max_tokens is not None:
            options["num_predict"] = max_tokens
        if options:
            body["options"] = options

        last_error: Exception | None = None
        for attempt in range(self.max_retries + 1):
            try:
                return await asyncio.wait_for(
                    asyncio.to_thread(self._post, body, effective_timeout),
                    timeout=effective_timeout + 5.0,
                )
            except ProviderError as exc:
                last_error = exc
            except asyncio.TimeoutError as exc:
                last_error = ProviderTimeout(
                    f"Ollama inference timed out after {effective_timeout:.0f}s"
                )
            except (TimeoutError, OSError, urllib.error.URLError) as exc:
                last_error = ProviderError(f"Ollama request failed: {exc}")
            if attempt < self.max_retries:
                await asyncio.sleep(min(2.0 * (attempt + 1), 8.0))
        assert last_error is not None
        raise last_error

    def _post(self, body: dict, timeout: float) -> str:
        data = json.dumps(body).encode("utf-8")
        request = urllib.request.Request(
            self.base_url + "/api/chat",
            data=data,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:500]
            raise ProviderError(f"Ollama returned HTTP {exc.code}: {detail}") from exc
        except (TimeoutError, OSError) as exc:
            raise ProviderTimeout(f"Ollama request timed out: {exc}") from exc
        message = payload.get("message") or {}
        content = message.get("content")
        if not isinstance(content, str) or not content.strip():
            raise ProviderError("Ollama returned an empty response")
        return content