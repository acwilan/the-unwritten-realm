"""JSONL v1 client for a single persistent ``realm-player`` subprocess.

One ``PlayerClient`` controls one autonomous player. It launches
``realm-player join --jsonl``, drains stdout and stderr continuously, maintains
the latest authorized projection, and correlates gameplay requests with their
terminal results using request UUIDs.

Gameplay mutations are serialized through an internal lock, and ``submit_action``
never replays a command whose outcome is unknown. See ``docs/campaign-player.md``
for the protocol.
"""

from __future__ import annotations

import asyncio
import json
import uuid
from dataclasses import dataclass
from typing import Any, Awaitable, Callable

RecordFn = Callable[[str, dict[str, Any]], None]


class PlayerProtocolError(Exception):
    """Base class for player-client failures."""

    def __init__(self, code: str, message: str, request_id: str | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.request_id = request_id


class PlayerTimeout(PlayerProtocolError):
    """No terminal result arrived within the client deadline."""


class ActionRejected(PlayerProtocolError):
    """The host rejected a gameplay request (for example a stale revision)."""


class OutcomeUnknown(PlayerProtocolError):
    """The command's outcome is unknown; it may or may not have committed."""


class PlayerDisconnected(PlayerProtocolError):
    """The connection ended before a terminal result arrived."""


class ReconnectRequired(PlayerProtocolError):
    """The player requires a reconnect before another action."""


@dataclass
class PlayerConfig:
    """Configuration for a single player subprocess."""

    executable: str = "realm-player"
    host: str = ""
    name: str = ""
    profile: str = ""
    timeout: float = 60.0


class PlayerClient:
    """Asynchronous controller for one ``realm-player --jsonl`` process."""

    def __init__(
        self,
        config: PlayerConfig,
        *,
        player_record: RecordFn,
        session_record: RecordFn,
    ) -> None:
        self.config = config
        self._player_record = player_record
        self._session_record = session_record
        self._proc: asyncio.subprocess.Process | None = None
        self._stdout_task: asyncio.Task | None = None
        self._stderr_task: asyncio.Task | None = None
        self._pending: dict[str, asyncio.Future] = {}
        self._mutation_lock = asyncio.Lock()
        self._seen_event_ids: set[str] = set()
        self._revision: int | None = None

        # State exposed to the orchestrator.
        self.projection: dict[str, Any] | None = None
        self.characters: list[dict[str, Any]] = []
        self.narration: list[dict[str, Any]] = []
        self.dice: list[dict[str, Any]] = []
        self.admission: dict[str, Any] | None = None
        self.connection_phase: str | None = None
        self.exited = False

    # -- lifecycle -----------------------------------------------------------

    async def start(self) -> None:
        args = [
            self.config.executable,
            "join",
            "--host",
            self.config.host,
            "--name",
            self.config.name,
            "--profile",
            self.config.profile,
            "--timeout",
            str(self.config.timeout),
            "--jsonl",
        ]
        self._proc = await asyncio.create_subprocess_exec(
            *args,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        self._stdout_task = asyncio.create_task(self._drain_stdout())
        self._stderr_task = asyncio.create_task(self._drain_stderr())

    async def wait_for_projection(self, timeout: float) -> dict[str, Any]:
        deadline = asyncio.get_running_loop().time() + timeout
        while self.projection is None:
            if self._proc is None or self._proc.returncode is not None:
                raise PlayerDisconnected("player_exited", "player process exited before admission")
            if asyncio.get_running_loop().time() >= deadline:
                raise PlayerTimeout("admission_timeout", "timed out waiting for admission")
            await asyncio.sleep(0.05)
        return self.projection

    async def stop(self) -> None:
        process = self._proc
        if process is None:
            return
        if process.returncode is None:
            # Best-effort quit, then terminate on a deadline.
            try:
                await self.request("quit", timeout=5.0)
            except PlayerProtocolError:
                pass
            except (asyncio.TimeoutError, OSError):
                pass
            if process.returncode is None:
                try:
                    process.stdin.close()
                except OSError:
                    pass
                try:
                    await asyncio.wait_for(process.wait(), timeout=5.0)
                except asyncio.TimeoutError:
                    process.terminate()
                    try:
                        await asyncio.wait_for(process.wait(), timeout=5.0)
                    except asyncio.TimeoutError:
                        process.kill()
                        await process.wait()
        self.exited = True
        if self._stdout_task is not None:
            self._stdout_task.cancel()
        if self._stderr_task is not None:
            self._stderr_task.cancel()

    # -- requests ------------------------------------------------------------

    async def send(self, kind: str, **payload: Any) -> tuple[str, asyncio.Future]:
        if self._proc is None or self._proc.stdin is None:
            raise PlayerDisconnected("not_started", "player has not been started")
        request_id = str(uuid.uuid4())
        loop = asyncio.get_running_loop()
        future: asyncio.Future = loop.create_future()
        self._pending[request_id] = future
        line = json.dumps(
            {"version": 1, "type": kind, "request_id": request_id, "payload": payload},
            ensure_ascii=False,
        )
        self._proc.stdin.write((line + "\n").encode("utf-8"))
        await self._proc.stdin.drain()
        return request_id, future

    async def request(self, kind: str, timeout: float | None = None, **payload: Any) -> dict[str, Any]:
        deadline = timeout if timeout is not None else self.config.timeout + 10.0
        async with self._mutation_lock:
            request_id, future = await self.send(kind, **payload)
            try:
                return await asyncio.wait_for(future, timeout=deadline)
            except asyncio.TimeoutError:
                self._pending.pop(request_id, None)
                raise PlayerTimeout(kind, f"no terminal result for {kind}", request_id) from None

    async def select_character(self, character_id: str, timeout: float | None = None) -> dict[str, Any]:
        return await self.request("select_character", timeout=timeout, character_id=character_id)

    async def submit_action(self, text: str, timeout: float | None = None) -> tuple[str, dict[str, Any]]:
        """Submit an action and return ``(request_id, turn_resolved_payload)``.

        The request UUID is the authoritative turn ID for the caller's own
        action, so callers can correlate the resolved turn with their action.
        """
        deadline = timeout if timeout is not None else self.config.timeout + 10.0
        async with self._mutation_lock:
            request_id, future = await self.send("submit_action", text=text)
            try:
                payload = await asyncio.wait_for(future, timeout=deadline)
            except asyncio.TimeoutError:
                self._pending.pop(request_id, None)
                raise PlayerTimeout(
                    "submit_action", f"no terminal result for submit_action", request_id
                ) from None
            return request_id, payload

    async def status(self, timeout: float | None = None) -> dict[str, Any]:
        return await self.request("status", timeout=timeout)

    async def reconnect(self, timeout: float | None = None) -> dict[str, Any]:
        return await self.request("reconnect", timeout=timeout)

    # -- helpers -------------------------------------------------------------

    def _projection_characters(self) -> list[dict[str, Any]]:
        projection = self.projection or {}
        characters = projection.get("characters")
        if isinstance(characters, list):
            return [dict(c) for c in characters]
        return self.characters

    def available_characters(self) -> list[dict[str, Any]]:
        return [c for c in self._projection_characters() if c.get("owner_id") is None]

    def owned_character(self) -> dict[str, Any] | None:
        character_id = (self.projection or {}).get("character_id")
        if not character_id:
            return None
        for character in self._projection_characters():
            if character.get("id") == character_id:
                return character
        return None

    def character_health(self) -> tuple[int, int] | None:
        character = self.owned_character()
        if character is None:
            return None
        return int(character.get("health", 0)), int(character.get("max_health", 0))

    # -- internals -----------------------------------------------------------

    async def _drain_stdout(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        while True:
            line = await self._proc.stdout.readline()
            if not line:
                break
            text = line.decode("utf-8", "replace").strip()
            if not text:
                continue
            try:
                event = json.loads(text)
            except json.JSONDecodeError:
                self._player_record("stdout_non_json", {"line": text})
                continue
            self._handle_event(event)
        self._on_stdout_closed()

    async def _drain_stderr(self) -> None:
        assert self._proc is not None and self._proc.stderr is not None
        while True:
            line = await self._proc.stderr.readline()
            if not line:
                break
            self._player_record("stderr", {"text": line.decode("utf-8", "replace").rstrip("\n")})

    def _on_stdout_closed(self) -> None:
        for request_id, future in list(self._pending.items()):
            self._pending.pop(request_id)
            if not future.done():
                future.set_exception(PlayerDisconnected("stdout_closed", "player stdout closed"))
        self.exited = True

    def _handle_event(self, event: dict[str, Any]) -> None:
        etype = str(event.get("type") or "")
        request_id = (event.get("request_id") or "").lower()
        payload = event.get("payload") if isinstance(event.get("payload"), dict) else {}

        if etype == "connection":
            phase = str(payload.get("phase") or "")
            self.connection_phase = phase
            self._player_record("connection", payload)
            if phase == "reconnected":
                self._resolve(request_id, payload)
            elif phase == "disconnected":
                self._handle_disconnect(payload, request_id)
            return

        if etype == "admission":
            self.admission = payload
            self._player_record("admission", payload)
            return

        if etype == "characters":
            self.characters = [dict(c) for c in (payload or [])] if isinstance(payload, list) else self.characters
            self._player_record("characters", {"characters": self.characters})
            return

        if etype == "projection":
            self._update_projection(payload)
            if request_id:
                self._resolve(request_id, payload)
            return

        if etype in ("character_selected", "turn_resolved"):
            self._player_record(etype, payload)
            self._resolve(request_id, payload)
            return

        if etype in ("narration", "dice_outcome"):
            self._record_story(etype, payload)
            return

        if etype == "error":
            self._handle_error(request_id, payload)
            return

        if etype == "disconnected":
            self._handle_disconnect(payload, request_id)
            return

        if etype == "campaign_completed":
            self._session_record("campaign_completed", payload)
            return

        # Unknown event type: keep it for the transcript without failing.
        self._player_record("event", {"type": etype, "payload": payload})

    def _update_projection(self, payload: dict[str, Any]) -> None:
        self.projection = payload
        revision = payload.get("revision")
        if revision != self._revision:
            self._revision = revision
            self._player_record("projection", payload)

    def _record_story(self, etype: str, payload: dict[str, Any]) -> None:
        event_id = str(payload.get("event_id") or "")
        if event_id and event_id in self._seen_event_ids:
            return
        if event_id:
            self._seen_event_ids.add(event_id)
        if etype == "narration":
            self.narration.append(payload)
        else:
            self.dice.append(payload)
        self._player_record(etype, payload)
        self._session_record(etype, payload)

    def _handle_error(self, request_id: str, payload: dict[str, Any]) -> None:
        code = str(payload.get("code") or "error")
        message = str(payload.get("message") or "")
        self._player_record("error", {"code": code, "message": message, "request_id": request_id})
        future = self._pending.pop(request_id, None) if request_id else None
        if future is None:
            self._session_record("player_error", {"code": code, "message": message})
            return
        exc = _error_for_code(code, message, request_id)
        if not future.done():
            future.set_exception(exc)

    def _handle_disconnect(self, payload: dict[str, Any], request_id: str = "") -> None:
        reason = str(payload.get("reason") or "unknown")
        self.connection_phase = "disconnected"
        self._player_record("disconnected", {"reason": reason})
        if request_id and request_id in self._pending:
            future = self._pending.pop(request_id)
            if not future.done():
                future.set_result(payload)
        for pending_id, future in list(self._pending.items()):
            self._pending.pop(pending_id)
            if not future.done():
                future.set_exception(PlayerDisconnected("disconnected", reason, pending_id))

    def _resolve(self, request_id: str, payload: dict[str, Any]) -> None:
        if not request_id:
            return
        future = self._pending.pop(request_id, None)
        if future is not None and not future.done():
            future.set_result(payload)


def _error_for_code(code: str, message: str, request_id: str) -> PlayerProtocolError:
    if code == "host_rejected":
        return ActionRejected(code, message, request_id)
    if code == "outcome_unknown":
        return OutcomeUnknown(code, message, request_id)
    if code == "reconnect_required":
        return ReconnectRequired(code, message, request_id)
    return PlayerProtocolError(code, message, request_id)