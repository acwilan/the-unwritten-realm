"""Session orchestration for an autonomous playtest run.

The orchestrator owns the full lifecycle: host management, player admission,
character selection, sequential decision-making, stop conditions, checkpointing,
and shutdown. It records everything to the transcript and never deletes saves
or interrupts an unrelated human campaign.
"""

from __future__ import annotations

import asyncio
import signal
import subprocess
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .agent import (
    Decision,
    MalformedDecision,
    Persona,
    PlayerContext,
    ProviderAgent,
    scripted_decision,
    summarize,
)
from .critic import Finding, LLMCritic, RuleBasedCritic
from .host_client import EmbeddedHost, HostClient, HostConfig, load_token
from .personas import load_persona
from .player_client import (
    ActionRejected,
    OutcomeUnknown,
    PlayerClient,
    PlayerConfig,
    PlayerDisconnected,
    PlayerProtocolError,
    PlayerTimeout,
)
from .providers.base import ProviderConfig, ProviderError, build_provider
from .report import compute_metrics, load_run, render_report
from .transcript import Transcript


@dataclass
class RunConfig:
    """All knobs for a single playtest run."""

    run_id: str
    campaign: str = "bell-beneath-the-inn"
    dm_provider: str = "deterministic"
    dm_fallback: str | None = None
    player_provider: str = "scripted"
    model: str | None = None
    critic_provider: str = "rule-based"
    critic_model: str | None = None
    ollama_url: str | None = None
    players: list[str] = field(default_factory=lambda: ["explorer", "roleplayer"])
    language: str = "en"
    difficulty: str = "easy"
    max_turns: int = 40
    max_duration: float | None = None
    output: str = "./reports/"
    host_executable: str = "realm-host"
    player_executable: str = "realm-player"
    host_url: str | None = None
    token_file: str | None = None
    data_dir: str | None = None
    persona_dir: str | None = None
    include_host_diagnostics: bool = False
    log_content: bool = False
    host_verbosity: str = "normal"
    player_timeout: float = 60.0
    provider_timeout: float = 120.0
    provider_retries: int = 3
    context_limit: int = 12_000
    no_progress_turns: int = 12
    max_consecutive_failures: int = 5
    max_reject_retries: int = 2
    checkpoint_every: int = 10


@dataclass
class PlayerState:
    name: str
    persona: Persona
    client: PlayerClient
    agent: ProviderAgent
    character_id: str | None = None
    goals: list[str] = field(default_factory=list)
    actions: list[dict[str, Any]] = field(default_factory=list)


class Orchestrator:
    """Runs one autonomous playtest campaign to completion (or a stop reason)."""

    def __init__(self, config: RunConfig) -> None:
        self.config = config
        self.run_dir = Path(config.output) / config.run_id
        self.transcript: Transcript | None = None
        self.players: list[PlayerState] = []
        self.session_id: str | None = None
        self.campaign_id: str | None = None
        self.committed_turns = 0
        self.consecutive_failures = 0
        self.campaign_completed = False
        self._interrupted = False
        self._story_event_count = 0
        self._seen_story_ids: set[str] = set()
        self._locations_seen: set[str] = set()
        self._progress_marker = (0, 0)
        self._last_progress_turn = 0
        self._last_checkpoint = 0
        self._error: str | None = None

    # -- public entry --------------------------------------------------------

    async def run(self) -> dict[str, Any]:
        transcript = Transcript(self.run_dir)
        self.transcript = transcript
        transcript.record("run_start", **self._run_start_fields())
        transcript.write_manifest(self._manifest())

        self._install_signal_handlers()

        host: EmbeddedHost | None = None
        host_client: HostClient | None = None
        termination = "error"
        try:
            host, host_client = await self._setup_host()
            session = await self._start_session(host_client)
            self.session_id = str(session["id"])
            self.campaign_id = str(session["campaignID"])
            self.campaign_completed = False
            transcript.record("session_start", **self._session_fields(session))
            transcript.write_manifest(self._manifest())

            await self._launch_players(session["name"])
            await self._admit_players(host_client, self.session_id)
            await self._select_characters()

            termination = await self._main_loop(host_client, self.session_id)
        except Exception as exc:  # noqa: BLE001 - record and report, then surface
            self._error = f"{type(exc).__name__}: {exc}"
            transcript.record("run_error", message=self._error)
            termination = "error"
        finally:
            termination = termination or "error"
            try:
                await self._teardown(host, host_client)
            finally:
                transcript.record(
                    "termination",
                    reason=termination,
                    committed_turns=self.committed_turns,
                )
                transcript.close()

        await self._evaluate_and_report(termination)
        return {
            "run_id": self.config.run_id,
            "run_dir": str(self.run_dir),
            "termination": termination,
            "committed_turns": self.committed_turns,
            "ok": termination not in ("error",),
        }

    # -- setup ---------------------------------------------------------------

    def _install_signal_handlers(self) -> None:
        loop = asyncio.get_running_loop()

        def _handler() -> None:
            self._interrupted = True

        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, _handler)
            except (NotImplementedError, RuntimeError):
                pass

    async def _setup_host(self) -> tuple[EmbeddedHost | None, HostClient]:
        config = self.config
        assert self.transcript is not None
        if config.host_url:
            token = load_token(config.token_file)
            if not token:
                raise ValueError("--token-file is required when --host-url is set")
            client = HostClient(config.host_url, token)
            await client.status()
            return None, client

        host = EmbeddedHost(
            HostConfig(
                executable=config.host_executable,
                data_dir=config.data_dir,
                verbosity=config.host_verbosity,
                jsonl=str(self.run_dir / "host.jsonl") if config.include_host_diagnostics else None,
            ),
            diagnostics=self.run_dir / "host.log",
            transcript=self.transcript,
        )
        client = await host.start()
        return host, client

    async def _start_session(self, host_client: HostClient) -> dict[str, Any]:
        config = self.config
        name = f"realm-playtest-{config.run_id[:8]}"
        status = await host_client.start_session(
            definition_id=config.campaign,
            name=name,
            language=config.language,
            difficulty=config.difficulty,
            max_players=len(config.players),
            provider=config.dm_provider,
            fallback=config.dm_fallback,
        )
        session = status.get("session")
        if not isinstance(session, dict) or not session.get("id"):
            raise RuntimeError(f"host did not return a session: {status}")
        return session

    async def _launch_players(self, session_name: str) -> None:
        config = self.config
        assert self.transcript is not None
        for persona_id in config.players:
            persona = load_persona(persona_id, config.persona_dir)
            provider = build_provider(
                ProviderConfig(
                    kind=config.player_provider,
                    model=config.model,
                    base_url=config.ollama_url,
                    timeout=config.provider_timeout,
                    max_retries=config.provider_retries,
                    context_limit=config.context_limit,
                )
            )
            agent = ProviderAgent(
                provider,
                persona,
                language=config.language,
                timeout=config.provider_timeout,
                max_retries=config.provider_retries,
            )
            client = PlayerClient(
                PlayerConfig(
                    executable=config.player_executable,
                    host=session_name,
                    name=persona_id,
                    profile=f"realm-playtest-{config.run_id[:8]}-{persona_id}",
                    timeout=config.player_timeout,
                ),
                player_record=self._make_player_record(persona_id),
                session_record=self._session_record,
            )
            self.players.append(PlayerState(name=persona_id, persona=persona, client=client, agent=agent))
        await asyncio.gather(*(player.client.start() for player in self.players))

    async def _admit_players(self, host_client: HostClient, session_id: str) -> None:
        assert self.transcript is not None
        names = {player.name for player in self.players}
        for _ in range(300):
            roster = await host_client.players(session_id)
            pending = roster.get("pending") or []
            for entry in pending:
                if entry.get("name") in names:
                    await host_client.player_action(session_id, str(entry["id"]), "approve")
                    self.transcript.record(
                        "player_approved", player=entry.get("name"), player_id=str(entry["id"])
                    )
            admitted = {e.get("name") for e in (roster.get("admitted") or [])}
            if names <= admitted:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError("players were not all admitted")

    async def _select_characters(self) -> None:
        for player in self.players:
            await player.client.wait_for_projection(timeout=self.config.player_timeout)
            if player.client.projection and player.client.projection.get("character_id"):
                player.character_id = str(player.client.projection["character_id"])
                continue
            await player.client.status(timeout=self.config.player_timeout)
            available = player.client.available_characters()
            if not available:
                raise RuntimeError(f"no available characters for {player.name}")
            character = available[0]
            await player.client.select_character(str(character["id"]))
            player.character_id = str(character["id"])
            player.goals = [f"Play my role as {character.get('name')} and pursue the adventure."]
            self._record(
                player,
                "character_selected",
                character_id=player.character_id,
                character_name=character.get("name"),
            )

    # -- main loop -----------------------------------------------------------

    async def _main_loop(self, host_client: HostClient, session_id: str) -> str:
        start = asyncio.get_running_loop().time()
        while True:
            reason = self._stop_reason(start)
            if reason:
                return reason
            for player in self.players:
                if self._interrupted:
                    return "interrupted"
                await self._play_one(player)
                reason = self._stop_reason(start)
                if reason:
                    return reason
                if self.committed_turns - self._last_checkpoint >= self.config.checkpoint_every:
                    await self._checkpoint(host_client, session_id)
                    self._last_checkpoint = self.committed_turns

    async def _play_one(self, player: PlayerState) -> None:
        config = self.config
        for attempt in range(config.max_reject_retries + 1):
            ctx = self._build_context(player)
            decision = await self._decide(player, ctx)
            status = await self._submit(player, decision)
            if status == "rejected" and attempt < config.max_reject_retries:
                try:
                    await player.client.status(timeout=config.player_timeout)
                except PlayerProtocolError:
                    pass
                continue
            return
        return

    async def _decide(self, player: PlayerState, ctx: PlayerContext) -> Decision:
        assert self.transcript is not None
        try:
            return await player.agent.decide(ctx)
        except (ProviderError, MalformedDecision) as exc:
            self._record(player, "provider_failure", message=str(exc))
            return scripted_decision(ctx)

    async def _submit(self, player: PlayerState, decision: Decision) -> str:
        assert self.transcript is not None
        turn_index = self.committed_turns + 1
        self._record(
            player,
            "action_submitted",
            text=decision.action,
            goal=decision.goal,
            turn_index=turn_index,
        )
        started = asyncio.get_running_loop().time()
        try:
            request_id, outcome = await player.client.submit_action(decision.action)
            latency = asyncio.get_running_loop().time() - started
            self._record(
                player,
                "turn_resolved",
                request_id=request_id,
                turn_id=outcome.get("turn_id"),
                text=decision.action,
                first_sequence=outcome.get("first_sequence"),
                last_sequence=outcome.get("last_sequence"),
                revision=outcome.get("revision"),
                duplicate=outcome.get("duplicate"),
                latency=round(latency, 3),
            )
            player.actions.append({"text": decision.action, "turn_id": request_id, "result": "resolved"})
            if decision.goal:
                player.goals.append(decision.goal)
                player.goals = player.goals[-5:]
            self.committed_turns += 1
            self.consecutive_failures = 0
            self._refresh_progress()
            return "committed"
        except ActionRejected as exc:
            self._record(player, "action_rejected", request_id=exc.request_id, code=exc.code,
                         message=exc.message)
            return "rejected"
        except OutcomeUnknown as exc:
            committed = await self._reconcile(player, exc.request_id)
            self._record(player, "outcome_unknown", request_id=exc.request_id, committed=committed)
            if committed:
                player.actions.append(
                    {"text": decision.action, "turn_id": exc.request_id, "result": "unknown_committed"}
                )
                self.committed_turns += 1
                self.consecutive_failures = 0
                self._refresh_progress()
                return "committed"
            self.consecutive_failures += 1
            return "unknown"
        except PlayerDisconnected as exc:
            self._record(player, "connection_failure", reason=exc.message)
            await self._reconnect(player)
            self.consecutive_failures += 1
            return "connection"
        except (PlayerTimeout, PlayerProtocolError) as exc:
            self._record(player, "player_error", code=exc.code, message=exc.message)
            self.consecutive_failures += 1
            return "error"

    async def _reconcile(self, player: PlayerState, request_id: str | None) -> bool:
        try:
            await player.client.reconnect(timeout=self.config.player_timeout)
        except PlayerProtocolError:
            pass
        try:
            await player.client.status(timeout=self.config.player_timeout)
        except PlayerProtocolError:
            pass
        if not request_id:
            return False
        for event in player.client.narration + player.client.dice:
            if str(event.get("turn_id")) == str(request_id):
                return True
        return False

    async def _reconnect(self, player: PlayerState) -> None:
        try:
            await player.client.reconnect(timeout=self.config.player_timeout)
            await player.client.status(timeout=self.config.player_timeout)
        except PlayerProtocolError as exc:
            assert self.transcript is not None
            self.transcript.record("connection_failure", player=player.name, reason=str(exc))

    def _build_context(self, player: PlayerState) -> PlayerContext:
        projection = player.client.projection or {}
        character = player.client.owned_character()
        ctx = PlayerContext(
            player_id=str(projection.get("player_id") or ""),
            player_name=player.name,
            persona_id=player.persona.id,
            character_id=player.character_id,
            character_name=(character or {}).get("name"),
            language=projection.get("campaign_language"),
            projection=projection,
            narration=list(player.client.narration[-20:]),
            dice=list(player.client.dice[-20:]),
            actions=list(player.actions[-20:]),
            goals=list(player.goals[-5:]),
            summary="",
        )
        ctx.summary = summarize(ctx)
        return ctx

    def _refresh_progress(self) -> None:
        for player in self.players:
            projection = player.client.projection or {}
            location = projection.get("location") or {}
            if location.get("id"):
                self._locations_seen.add(str(location["id"]))
        marker = (self._story_event_count, len(self._locations_seen))
        if marker != self._progress_marker:
            self._progress_marker = marker
            self._last_progress_turn = self.committed_turns

    def _stop_reason(self, start_time: float) -> str | None:
        if self._interrupted:
            return "interrupted"
        if self.committed_turns >= self.config.max_turns:
            return "max_turns"
        if self.config.max_duration and asyncio.get_running_loop().time() - start_time >= self.config.max_duration:
            return "max_duration"
        if self.consecutive_failures >= self.config.max_consecutive_failures:
            return "repeated_failures"
        if self.campaign_completed:
            return "campaign_completed"
        if self._party_defeated():
            return "party_defeat"
        if self._no_progress():
            return "no_progress"
        return None

    def _party_defeated(self) -> bool:
        healths = [p.client.character_health() for p in self.players]
        healths = [h for h in healths if h is not None]
        if not healths:
            return False
        return all(h[0] <= 0 for h in healths)

    def _no_progress(self) -> bool:
        if self.config.no_progress_turns <= 0:
            return False
        return (self.committed_turns - self._last_progress_turn) >= self.config.no_progress_turns

    async def _checkpoint(self, host_client: HostClient, session_id: str) -> None:
        assert self.transcript is not None
        try:
            await host_client.checkpoint(session_id)
            self.transcript.record("checkpoint", session_id=session_id)
        except Exception as exc:  # noqa: BLE001
            self.transcript.record("checkpoint_failed", message=str(exc))

    # -- teardown and reporting ---------------------------------------------

    async def _teardown(self, host: EmbeddedHost | None, host_client: HostClient | None) -> None:
        for player in self.players:
            try:
                await player.client.stop()
            except Exception:  # noqa: BLE001
                pass
        if host_client is not None and self.session_id is not None:
            try:
                await host_client.checkpoint(self.session_id)
            except Exception:  # noqa: BLE001
                pass
            try:
                await host_client.stop_session(self.session_id)
            except Exception:  # noqa: BLE001
                pass
        if host is not None:
            try:
                await host.stop()
            except Exception:  # noqa: BLE001
                pass

    async def _evaluate_and_report(self, termination: str) -> None:
        run = load_run(self.run_dir)
        findings = await self._evaluate(run)
        findings_dicts = [f.to_dict() for f in findings]
        metrics = compute_metrics(run, findings_dicts)
        metrics["termination_reason"] = termination

        (self.run_dir / "findings.json").write_text(
            _json_dump(findings_dicts), encoding="utf-8"
        )
        manifest = self._manifest()
        manifest.update({"termination_reason": termination, "metrics": metrics})
        (self.run_dir / "manifest.json").write_text(_json_dump(manifest), encoding="utf-8")
        (self.run_dir / "report.md").write_text(
            render_report(manifest, metrics, findings_dicts), encoding="utf-8"
        )

    async def _evaluate(self, run: Any) -> list[Finding]:
        config = self.config
        if config.critic_provider == "ollama":
            provider = build_provider(
                ProviderConfig(
                    kind="ollama",
                    model=config.critic_model,
                    base_url=config.ollama_url,
                    timeout=config.provider_timeout,
                    max_retries=config.provider_retries,
                    context_limit=config.context_limit,
                )
            )
            critic = LLMCritic(provider, context_limit=config.context_limit)
        else:
            critic = RuleBasedCritic()
        try:
            return await critic.evaluate(run)
        except Exception as exc:  # noqa: BLE001 - critic must never fail the run
            return [
                Finding(
                    title="Critic evaluation failed",
                    category="technical_reliability",
                    severity="info",
                    confidence=1.0,
                    kind="agent_limitation",
                    turn_ids=[],
                    evidence=[str(exc)],
                    expected="The critic should evaluate the transcript.",
                    observed=f"The critic raised {type(exc).__name__}: {exc}",
                    suggestion="Review the transcript manually or fix the critic provider.",
                )
            ]

    # -- helpers -------------------------------------------------------------

    def _make_player_record(self, name: str):
        def record(event_type: str, fields: dict[str, Any]) -> None:
            assert self.transcript is not None
            self.transcript.player_record(name, event_type, **fields)

        return record

    def _session_record(self, event_type: str, fields: dict[str, Any]) -> None:
        assert self.transcript is not None
        if event_type in ("narration", "dice_outcome"):
            event_id = fields.get("event_id")
            if event_id and event_id in self._seen_story_ids:
                return
            if event_id:
                self._seen_story_ids.add(event_id)
            self._story_event_count += 1
        self.transcript.record(event_type, **fields)

    def _record(self, player: PlayerState, event_type: str, **fields: Any) -> None:
        """Record a player-scoped event to both the session and player logs."""
        assert self.transcript is not None
        fields.setdefault("player", player.name)
        self.transcript.record(event_type, **fields)
        self.transcript.player_record(player.name, event_type, **fields)

    def _run_start_fields(self) -> dict[str, Any]:
        commit = _git_commit()
        return {
            "run_id": self.config.run_id,
            "campaign": self.config.campaign,
            "dm_provider": self.config.dm_provider,
            "dm_fallback": self.config.dm_fallback,
            "player_provider": self.config.player_provider,
            "model": self.config.model,
            "critic_provider": self.config.critic_provider,
            "players": list(self.config.players),
            "language": self.config.language,
            "difficulty": self.config.difficulty,
            "max_turns": self.config.max_turns,
            "host_executable": self.config.host_executable,
            "player_executable": self.config.player_executable,
            "git_commit": commit,
        }

    def _session_fields(self, session: dict[str, Any]) -> dict[str, Any]:
        return {
            "session_id": session.get("id"),
            "campaign_id": session.get("campaignID"),
            "name": session.get("name"),
            "definition_id": session.get("definitionID"),
            "language": session.get("language"),
            "provider": session.get("provider"),
            "revision": session.get("revision"),
        }

    def _manifest(self) -> dict[str, Any]:
        manifest: dict[str, Any] = {
            "run_id": self.config.run_id,
            "campaign": self.config.campaign,
            "dm_provider": self.config.dm_provider,
            "dm_fallback": self.config.dm_fallback,
            "player_provider": self.config.player_provider,
            "model": self.config.model,
            "critic_provider": self.config.critic_provider,
            "players": list(self.config.players),
            "language": self.config.language,
            "difficulty": self.config.difficulty,
            "max_turns": self.config.max_turns,
            "git_commit": _git_commit(),
            "quest_objectives_available": False,
            "campaign_completion_available": False,
            "include_host_diagnostics": self.config.include_host_diagnostics,
            "host_executable": self.config.host_executable,
            "player_executable": self.config.player_executable,
        }
        if self.session_id:
            manifest["session_id"] = self.session_id
        if self.campaign_id:
            manifest["campaign_id"] = self.campaign_id
        return manifest


def _git_commit() -> str | None:
    try:
        result = subprocess.run(
            ["git", "rev-parse", "HEAD"], capture_output=True, text=True, timeout=5
        )
        return result.stdout.strip() or None
    except (OSError, subprocess.SubprocessError):
        return None


def _json_dump(value: Any) -> str:
    import json

    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


async def review(run_dir: str | Path, *, critic: str = "rule-based", critic_model: str | None = None,
                 ollama_url: str | None = None, timeout: float = 120.0, retries: int = 3,
                 context_limit: int = 12_000) -> dict[str, Any]:
    """Evaluate an existing transcript without replaying the campaign."""
    run_dir = Path(run_dir)
    run = load_run(run_dir)
    if critic == "ollama":
        provider = build_provider(
            ProviderConfig(
                kind="ollama", model=critic_model, base_url=ollama_url,
                timeout=timeout, max_retries=retries, context_limit=context_limit,
            )
        )
        evaluator = LLMCritic(provider, context_limit=context_limit)
    else:
        evaluator = RuleBasedCritic()
    try:
        findings = [f.to_dict() for f in await evaluator.evaluate(run)]
    except Exception as exc:  # noqa: BLE001 - review must not crash on critic failures
        findings = [{
            "title": "Critic evaluation failed",
            "category": "technical_reliability",
            "severity": "info",
            "confidence": 1.0,
            "kind": "agent_limitation",
            "turn_ids": [],
            "evidence": [str(exc)],
            "expected": "The critic should evaluate the transcript.",
            "observed": f"The critic raised {type(exc).__name__}: {exc}",
            "suggestion": "Review the transcript manually or fix the critic provider.",
        }]
    metrics = compute_metrics(run, findings)
    manifest = run.manifest
    manifest["metrics"] = metrics
    (run_dir / "findings.json").write_text(_json_dump(findings), encoding="utf-8")
    (run_dir / "manifest.json").write_text(_json_dump(manifest), encoding="utf-8")
    (run_dir / "report.md").write_text(
        render_report(manifest, metrics, findings), encoding="utf-8"
    )
    return {"run_dir": str(run_dir), "metrics": metrics, "findings": len(findings)}