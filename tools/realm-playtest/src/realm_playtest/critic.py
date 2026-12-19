"""Post-session gameplay critic.

The critic evaluates a recorded transcript and produces evidence-based
findings. It must never invent evidence or claim to have inspected source code
it has not received. Findings distinguish confirmed technical defects,
suspected defects, subjective gameplay feedback, and limitations of the
playtesting agent.
"""

from __future__ import annotations

import json
import re
from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Any

from .providers.base import Message, Provider
from .report import RunData

SEVERITIES = ("critical", "high", "medium", "low", "info")
KINDS = ("confirmed_defect", "suspected_defect", "subjective_feedback", "agent_limitation")
CATEGORIES = (
    "narrative_consistency",
    "npc_behavior",
    "player_agency",
    "intent_interpretation",
    "rules_consistency",
    "progression_pacing",
    "repetitive_narration",
    "meaningful_choices",
    "discoverability_objectives",
    "localization_quality",
    "multiplayer_synchronization",
    "technical_reliability",
)


@dataclass
class Finding:
    title: str
    category: str
    severity: str
    confidence: float
    turn_ids: list[str]
    evidence: list[str]
    expected: str
    observed: str
    suggestion: str
    repro: str | None = None
    kind: str = "suspected_defect"

    def to_dict(self) -> dict[str, Any]:
        return {
            "title": self.title,
            "category": self.category,
            "severity": self.severity,
            "confidence": self.confidence,
            "kind": self.kind,
            "turn_ids": self.turn_ids,
            "evidence": self.evidence,
            "expected": self.expected,
            "observed": self.observed,
            "suggestion": self.suggestion,
            "reproduction": self.repro,
        }


def validate_finding(data: dict[str, Any], *, known_turn_ids: set[str] | None = None) -> Finding:
    """Validate a structured finding, optionally checking turn-id references."""
    title = str(data.get("title") or "").strip()
    category = str(data.get("category") or "").strip()
    severity = str(data.get("severity") or "").strip()
    kind = str(data.get("kind") or "suspected_defect").strip()
    if not title:
        raise ValueError("finding is missing a title")
    if category not in CATEGORIES:
        raise ValueError(f"finding has unknown category {category!r}")
    if severity not in SEVERITIES:
        raise ValueError(f"finding has unknown severity {severity!r}")
    if kind not in KINDS:
        raise ValueError(f"finding has unknown kind {kind!r}")
    try:
        confidence = float(data.get("confidence", 0.5))
    except (TypeError, ValueError):
        confidence = 0.5
    confidence = min(1.0, max(0.0, confidence))

    turn_ids = [str(t) for t in (data.get("turn_ids") or [])]
    if known_turn_ids is not None:
        # Validate references against the transcript: silently drop any turn id
        # the model invented rather than failing the whole review.
        turn_ids = [t for t in turn_ids if t in known_turn_ids]
    evidence = [str(e) for e in (data.get("evidence") or []) if str(e).strip()]
    return Finding(
        title=title,
        category=category,
        severity=severity,
        confidence=confidence,
        kind=kind,
        turn_ids=turn_ids,
        evidence=evidence,
        expected=str(data.get("expected") or ""),
        observed=str(data.get("observed") or ""),
        suggestion=str(data.get("suggestion") or ""),
        repro=(str(data["reproduction"]) if data.get("reproduction") else None),
    )


def parse_findings(text: str, *, known_turn_ids: set[str] | None = None) -> list[Finding]:
    """Parse a provider response into a validated list of findings."""
    candidate = _extract_json_value(text)
    if candidate is None:
        raise ValueError("critic response contained no JSON")
    try:
        data = json.loads(candidate)
    except json.JSONDecodeError as exc:
        raise ValueError(f"critic response JSON was malformed: {exc}") from exc
    if isinstance(data, dict) and isinstance(data.get("findings"), list):
        data = data["findings"]
    if not isinstance(data, list):
        raise ValueError("critic response was not a list of findings")
    findings: list[Finding] = []
    for item in data:
        if not isinstance(item, dict):
            continue
        try:
            findings.append(validate_finding(item, known_turn_ids=known_turn_ids))
        except ValueError:
            # Skip a malformed finding instead of discarding the whole batch.
            continue
    return findings


def _extract_json_value(text: str) -> str | None:
    """Return the first balanced JSON object or array found in ``text``."""
    stripped = text.strip()
    if stripped.startswith("```"):
        stripped = re.sub(r"^```[a-zA-Z]*\s*", "", stripped)
        stripped = re.sub(r"\s*```$", "", stripped)
    start_obj = stripped.find("{")
    start_arr = stripped.find("[")
    if start_obj == -1 and start_arr == -1:
        return None
    if start_arr != -1 and (start_obj == -1 or start_arr < start_obj):
        start, open_ch, close_ch = start_arr, "[", "]"
    else:
        start, open_ch, close_ch = start_obj, "{", "}"
    depth = 0
    in_string = False
    escaped = False
    for index in range(start, len(stripped)):
        char = stripped[index]
        if in_string:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                in_string = False
        elif char == '"':
            in_string = True
        elif char == open_ch:
            depth += 1
        elif char == close_ch:
            depth -= 1
            if depth == 0:
                return stripped[start : index + 1]
    return None


class Critic(ABC):
    """A post-session evaluator."""

    name: str = "critic"

    @abstractmethod
    async def evaluate(self, run: "RunData") -> list[Finding]:
        """Return evidence-based findings for a completed run."""


class RuleBasedCritic(Critic):
    """A deterministic critic that derives findings from objective heuristics."""

    name = "rule-based"

    async def evaluate(self, run: "RunData") -> list[Finding]:
        findings: list[Finding] = []
        findings.extend(_technical_findings(run))
        findings.extend(_repetition_findings(run))
        findings.extend(_progression_findings(run))
        findings.extend(_protocol_limitations(run))
        return findings


class LLMCritic(Critic):
    """A critic that delegates narrative assessment to a provider."""

    name = "llm"

    def __init__(self, provider: Provider, *, context_limit: int = 12_000) -> None:
        self._provider = provider
        self.context_limit = context_limit

    async def evaluate(self, run: "RunData") -> list[Finding]:
        known_turn_ids = run.turn_ids()
        messages = self._build_messages(run)
        raw = await self._provider.complete(messages)
        return parse_findings(raw, known_turn_ids=known_turn_ids)

    def _build_messages(self, run: "RunData") -> list[Message]:
        transcript_json = json.dumps(run.session_events, ensure_ascii=False, default=str)
        transcript_json = transcript_json[: self.context_limit]
        system = """You are a playtesting critic for a cooperative tabletop RPG.

Assess the recorded session transcript and produce evidence-based improvement
findings. Every claim must be backed by text actually present in the transcript.
Quote short, verbatim evidence for each finding. You have NOT inspected any
source code; do not claim otherwise.

Turn IDs are UUID strings that appear in the transcript, for example
"98C4A95D-D0A1-486B-976E-7E3428B1939A". Copy them exactly. If you cannot point
at a precise turn UUID, use an empty "turn_ids" list rather than inventing one.

Pay particular attention to the authoritative scene progression at the end of
the prompt: if a player describes moving to a new area but the authoritative
scene never changes across many turns, flag it as a progression, pacing, or
discoverability issue.

Categories: """ + ", ".join(CATEGORIES) + """
Kinds: """ + ", ".join(KINDS) + """
Severities: """ + ", ".join(SEVERITIES) + """

Respond with a single JSON object in this shape:
{"findings": [{"title": "...", "category": "...", "severity": "...", "confidence": 0.0-1.0, "kind": "...", "turn_ids": ["<uuid>"], "evidence": ["verbatim quote"], "expected": "...", "observed": "...", "suggestion": "...", "reproduction": "optional"}]}

If there is nothing notable, return {"findings": []}. Do not invent evidence."""
        user = (
            "Transcript (JSON lines):\n"
            + transcript_json
            + "\n\nAuthoritative scene progression (per player, over time):\n"
            + run.progression_summary()
        )
        return [Message(role="system", content=system), Message(role="user", content=user)]


# -- rule-based heuristics ---------------------------------------------------


def _technical_findings(run: "RunData") -> list[Finding]:
    findings: list[Finding] = []

    provider_failures = [e for e in run.session_events if e.get("type") == "provider_failure"]
    if provider_failures:
        findings.append(
            Finding(
                title="Provider inference failures during play",
                category="technical_reliability",
                severity="high",
                confidence=0.95,
                kind="confirmed_defect",
                turn_ids=_turn_ids(provider_failures),
                evidence=[_evidence(e) for e in provider_failures[:3]],
                expected="Each player decision and turn narration should complete without provider errors.",
                observed=f"{len(provider_failures)} provider failure(s) were recorded.",
                suggestion="Investigate the configured model endpoint and consider a deterministic fallback.",
            )
        )

    connection_failures = [e for e in run.session_events if e.get("type") == "connection_failure"]
    if connection_failures:
        findings.append(
            Finding(
                title="Player connection failures",
                category="technical_reliability",
                severity="high",
                confidence=0.9,
                kind="confirmed_defect",
                turn_ids=_turn_ids(connection_failures),
                evidence=[_evidence(e) for e in connection_failures[:3]],
                expected="Connections should remain stable for the whole session.",
                observed=f"{len(connection_failures)} connection failure(s) were recorded.",
                suggestion="Check local-network discovery and player reconnect handling.",
            )
        )

    rejected = [e for e in run.session_events if e.get("type") == "action_rejected"]
    if rejected:
        findings.append(
            Finding(
                title="Actions rejected by the host",
                category="intent_interpretation",
                severity="medium",
                confidence=0.8,
                kind="suspected_defect",
                turn_ids=_turn_ids(rejected),
                evidence=[_evidence(e) for e in rejected[:3]],
                expected="Submitted actions should commit cleanly without revision conflicts.",
                observed=f"{len(rejected)} action(s) were rejected, often from stale revisions.",
                suggestion="Re-read the latest projection before resubmitting after a rejection.",
            )
        )

    unknown = [e for e in run.session_events if e.get("type") == "outcome_unknown"]
    if unknown:
        findings.append(
            Finding(
                title="Command outcomes left unknown",
                category="technical_reliability",
                severity="medium",
                confidence=0.85,
                kind="confirmed_defect",
                turn_ids=_turn_ids(unknown),
                evidence=[_evidence(e) for e in unknown[:3]],
                expected="Every command should resolve to a committed or rejected outcome.",
                observed=f"{len(unknown)} command(s) had an unknown outcome.",
                suggestion="Reconcile unknown outcomes by checking projections and story events before retrying.",
            )
        )

    return findings


def _repetition_findings(run: "RunData") -> list[Finding]:
    findings: list[Finding] = []
    narration_texts: dict[str, list[str]] = {}
    for e in run.session_events:
        if e.get("type") == "narration" and e.get("text"):
            narration_texts.setdefault(str(e["text"]), []).append(str(e.get("turn_id") or ""))

    for text, turns in narration_texts.items():
        if len(turns) >= 3:
            findings.append(
                Finding(
                    title="Repetitive narration",
                    category="repetitive_narration",
                    severity="medium",
                    confidence=0.8,
                    kind="suspected_defect",
                    turn_ids=turns,
                    evidence=[text[:400]],
                    expected="Narration should vary across turns rather than repeating the same text.",
                    observed=f"The same narration appeared {len(turns)} times.",
                    suggestion="Vary narration templates or add more distinct outcomes.",
                )
            )

    action_counts: dict[str, list[str]] = {}
    for e in run.session_events:
        if e.get("type") == "turn_resolved" and e.get("text"):
            key = _normalize(str(e.get("text") or ""))
            action_counts.setdefault(key, []).append(str(e.get("turn_id") or ""))
    for key, turns in action_counts.items():
        if len(turns) >= 3 and key:
            findings.append(
                Finding(
                    title="Repeated player action",
                    category="meaningful_choices",
                    severity="low",
                    confidence=0.7,
                    kind="suspected_defect",
                    turn_ids=[t for t in turns if t],
                    evidence=[key[:400]],
                    expected="Players should make varied, meaningful choices.",
                    observed=f"The same action was submitted {len(turns)} times.",
                    suggestion="Consider whether the scenario offers enough distinct options.",
                )
            )
    return findings


def _progression_findings(run: "RunData") -> list[Finding]:
    findings: list[Finding] = []
    locations = run.locations_visited()
    committed = run.committed_turns()
    if committed >= 10 and len(locations) <= 1:
        findings.append(
            Finding(
                title="Limited location progression",
                category="progression_pacing",
                severity="medium",
                confidence=0.6,
                kind="subjective_feedback",
                turn_ids=[],
                evidence=[f"{committed} committed turns recorded while staying in {locations or ['<unknown>']}."],
                expected="Players should discover new locations as the story progresses.",
                observed="Little or no movement between locations was observed.",
                suggestion="Review whether paths and objectives are discoverable enough.",
            )
        )
    return findings


def _protocol_limitations(run: "RunData") -> list[Finding]:
    findings: list[Finding] = []
    if run.quest_objectives_available is False:
        findings.append(
            Finding(
                title="Structured quest objectives unavailable",
                category="discoverability_objectives",
                severity="info",
                confidence=1.0,
                kind="agent_limitation",
                turn_ids=[],
                evidence=["The JSONL protocol advertises quest_objectives_available=false."],
                expected="Objective discoverability could be assessed automatically.",
                observed="No structured objectives are exposed to the playtest harness.",
                suggestion="Expose quest objectives via the projection when the engine supports them.",
            )
        )
    return findings


def _turn_ids(events: list[dict[str, Any]]) -> list[str]:
    ids: list[str] = []
    for event in events:
        value = event.get("turn_id") or event.get("request_id")
        if value:
            ids.append(str(value))
    return ids


def _evidence(event: dict[str, Any]) -> str:
    message = event.get("message") or event.get("reason") or event.get("code") or ""
    return f"[{event.get('type')}] {message}"[:400]


def _normalize(text: str) -> str:
    return " ".join(text.lower().split())