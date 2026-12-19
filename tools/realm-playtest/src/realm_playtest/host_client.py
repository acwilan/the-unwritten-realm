"""Client for the realm-host HTTP management API.

Supports two modes:

* **Embedded** — launch an isolated ``realm-host serve`` process with a fresh
  data directory, port, and management token, then administer it over HTTP.
* **External** — connect to an already running management API at a configured
  base URL using a configured token file.

Management tokens are read from mode-0600 files and kept in memory only. They
are never placed on command lines, written to transcripts or reports, or
exposed to player agents.
"""

from __future__ import annotations

import asyncio
import json
import secrets
import socket
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_JSON_HEADERS = {"Content-Type": "application/json"}


class HostAPIError(Exception):
    """An error returned by the host management API."""

    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(f"host API {status} {code}: {message}")
        self.status = status
        self.code = code
        self.message = message


@dataclass
class HostConfig:
    """Configuration for host management."""

    executable: str = "realm-host"
    base_url: str | None = None
    token_file: str | None = None
    data_dir: str | None = None
    port: int | None = None
    verbosity: str = "normal"
    jsonl: str | None = None
    dm_provider: str = "deterministic"
    dm_fallback: str | None = None
    language: str = "en"
    difficulty: str = "easy"


class HostClient:
    """Thin asynchronous wrapper around the realm-host management API."""

    def __init__(self, base_url: str, token: str) -> None:
        self.base_url = base_url.rstrip("/")
        self._token = token

    async def request(self, method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any] | None:
        return await asyncio.to_thread(self._request_sync, method, path, body)

    def _request_sync(self, method: str, path: str, body: dict[str, Any] | None) -> dict[str, Any] | None:
        url = self.base_url + path
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {"Authorization": "Bearer " + self._token}
        if data is not None:
            headers.update(_JSON_HEADERS)
        request = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=30.0) as response:
                raw = response.read()
        except urllib.error.HTTPError as exc:
            self._raise_http_error(exc)
        if not raw:
            return None
        return json.loads(raw.decode("utf-8"))

    def _raise_http_error(self, exc: urllib.error.HTTPError) -> None:
        try:
            payload = json.loads(exc.read().decode("utf-8"))
        except (ValueError, OSError):
            payload = {}
        code = str(payload.get("code") or "unknown")
        message = str(payload.get("message") or exc.reason or "host API error")
        raise HostAPIError(exc.code, code, message)

    # -- convenience methods -------------------------------------------------

    async def status(self) -> dict[str, Any]:
        value = await self.request("GET", "/v1/status")
        assert isinstance(value, dict)
        return value

    async def campaigns(self) -> dict[str, Any]:
        value = await self.request("GET", "/v1/campaigns")
        assert isinstance(value, dict)
        return value

    async def start_session(
        self,
        *,
        definition_id: str | None = None,
        name: str | None = None,
        language: str | None = None,
        difficulty: str | None = None,
        max_players: int | None = None,
        provider: str | None = None,
        fallback: str | None = None,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {}
        if definition_id is not None:
            body["definitionID"] = definition_id
        if name is not None:
            body["name"] = name
        if language is not None:
            body["language"] = language
        if difficulty is not None:
            body["difficulty"] = difficulty
        if max_players is not None:
            body["maxPlayers"] = max_players
        if provider is not None:
            body["provider"] = provider
        if fallback is not None:
            body["fallback"] = fallback
        value = await self.request("POST", "/v1/sessions", body)
        assert isinstance(value, dict)
        return value

    async def players(self, session_id: str) -> dict[str, Any]:
        value = await self.request("GET", f"/v1/sessions/{session_id}/players")
        assert isinstance(value, dict)
        return value

    async def player_action(self, session_id: str, player_id: str, action: str) -> None:
        await self.request("POST", f"/v1/sessions/{session_id}/players/{player_id}/{action}")

    async def checkpoint(self, session_id: str) -> None:
        await self.request("POST", f"/v1/sessions/{session_id}/save")

    async def stop_session(self, session_id: str) -> None:
        await self.request("DELETE", f"/v1/sessions/{session_id}")


def load_token(token_file: str | None) -> str | None:
    """Read a management token from a file without echoing its contents."""
    if token_file is None:
        return None
    path = Path(token_file).expanduser()
    token = path.read_text(encoding="utf-8").strip()
    if not token:
        raise ValueError(f"Token file {path} is empty")
    return token


def _write_token(token: str, path: Path) -> None:
    path.write_text(token + "\n", encoding="utf-8")
    path.chmod(0o600)


class EmbeddedHost:
    """Launches an isolated ``realm-host serve`` subprocess and manages it."""

    def __init__(
        self,
        config: HostConfig,
        *,
        diagnostics: Path,
        transcript=None,
    ) -> None:
        self.config = config
        self.diagnostics = diagnostics
        self._transcript = transcript
        self._process: asyncio.subprocess.Process | None = None
        self._token: str | None = None
        self._data_dir: Path | None = None
        self._client: HostClient | None = None
        self._log_handle = None

    async def __aenter__(self) -> HostClient:
        return await self.start()

    async def __aexit__(self, exc_type, exc, tb) -> None:
        await self.stop()

    async def start(self) -> HostClient:
        data_dir = Path(self.config.data_dir) if self.config.data_dir else None
        if data_dir is None:
            import tempfile

            data_dir = Path(tempfile.mkdtemp(prefix="realm-playtest-host-"))
        data_dir.mkdir(parents=True, exist_ok=True)

        port = self.config.port or _free_port()
        token = secrets.token_hex(32)
        token_file = data_dir / ".management-token"
        _write_token(token, token_file)

        self._data_dir = data_dir
        self._token = token
        base_url = f"http://127.0.0.1:{port}"
        self._client = HostClient(base_url, token)

        args = [
            self.config.executable,
            "serve",
            "--token-file",
            str(token_file),
            "--port",
            str(port),
            "--data-dir",
            str(data_dir),
            "--verbosity",
            self.config.verbosity,
        ]
        if self.config.jsonl:
            args += ["--jsonl", self.config.jsonl]

        self.diagnostics.parent.mkdir(parents=True, exist_ok=True)
        handle = self.diagnostics.open("ab", buffering=0)
        self._log_handle = handle
        self._process = await asyncio.create_subprocess_exec(
            *args,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=handle,
            stderr=asyncio.subprocess.STDOUT,
        )

        if self._transcript is not None:
            self._transcript.record(
                "host_process",
                executable=self.config.executable,
                pid=self._process.pid,
                data_dir=str(data_dir),
                port=port,
            )

        await self._wait_ready()
        return self._client

    async def _wait_ready(self, attempts: int = 200) -> None:
        assert self._client is not None
        last_error: Exception | None = None
        for _ in range(attempts):
            process = self._process
            if process is not None and process.returncode is not None:
                raise RuntimeError(
                    f"realm-host exited with code {process.returncode}; see {self.diagnostics}"
                )
            try:
                await self._client.status()
                return
            except (HostAPIError, OSError) as exc:
                last_error = exc
                await asyncio.sleep(0.05)
        raise RuntimeError(f"realm-host did not become ready: {last_error}")

    async def stop(self) -> None:
        process = self._process
        self._process = None
        if process is not None and process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), timeout=15.0)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
        self._client = None
        self._token = None
        if self._log_handle is not None:
            try:
                self._log_handle.close()
            except OSError:
                pass
            self._log_handle = None


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]