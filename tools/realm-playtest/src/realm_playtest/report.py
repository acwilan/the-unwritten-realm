"""Run data loading, metrics, and report rendering."""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any


def load_events(path: Path) -> list[dict[str, Any]]:
    if not path.is_file():
        return []
    events: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            events.append({"ts": None, "type": "unparseable", "line": line[:500]})
    return events


@dataclass
class RunData:
    """A loaded playtest run: manifest, shared session, and per-player logs."""

    run_dir: Path
    manifest: dict[str, Any]
    session_events: list[dict[str, Any]]
    player_events: dict[str, list[dict[str, Any]]] = field(default_factory=dict)

    @property
    def quest_objectives_available(self) -> bool | None:
        return self.manifest.get("quest_objectives_available")

    def turn_ids(self) -> set[str]:
        ids: set[str] = set()
        for event in self.session_events:
            for key in ("turn_id", "request_id"):
                value = event.get(key)
                if value:
                    ids.add(str(value))
        return ids

    def committed_turns(self) -> int:
        ids: set[str] = set()
        for event in self.session_events:
            if event.get("type") == "turn_resolved" and event.get("turn_id"):
                ids.add(str(event["turn_id"]))
        return len(ids)

    def locations_visited(self) -> list[str]:
        locations: list[str] = []
        seen: set[str] = set()
        for events in self.player_events.values():
            for event in events:
                if event.get("type") != "projection":
                    continue
                location = event.get("location") or {}
                location_id = location.get("id")
                if location_id and location_id not in seen:
                    seen.add(str(location_id))
                    locations.append(str(location_id))
        return locations

    def progression_summary(self) -> str:
        """Return a compact per-player authoritative-location timeline."""
        lines: list[str] = []
        for name in sorted(self.player_events):
            locations: list[str] = []
            for event in self.player_events[name]:
                if event.get("type") != "projection":
                    continue
                location = event.get("location") or {}
                label = location.get("name") or location.get("id")
                if label and (not locations or locations[-1] != str(label)):
                    locations.append(str(label))
            lines.append(f"  {name}: " + (" -> ".join(locations) if locations else "(no location data)"))
        return "\n".join(lines) if lines else "  (no location data)"

    def submitted_actions(self) -> list[dict[str, Any]]:
        return [e for e in self.session_events if e.get("type") == "action_submitted"]


def load_run(run_dir: str | Path) -> RunData:
    run_dir = Path(run_dir)
    manifest_path = run_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8")) if manifest_path.is_file() else {}
    session = load_events(run_dir / "session.jsonl")
    players: dict[str, list[dict[str, Any]]] = {}
    players_dir = run_dir / "players"
    if players_dir.is_dir():
        for path in sorted(players_dir.glob("*.jsonl")):
            players[path.stem] = load_events(path)
    return RunData(run_dir=run_dir, manifest=manifest, session_events=session, player_events=players)


def compute_metrics(run: RunData, findings: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    findings = findings or []
    committed = run.committed_turns()
    rejected = _count(run.session_events, "action_rejected")
    provider_failures = _count(run.session_events, "provider_failure")
    connection_failures = _count(run.session_events, "connection_failure")
    locations = run.locations_visited()

    actions = [e.get("text") for e in run.submitted_actions() if e.get("text")]
    unique_actions = len({_normalize(a) for a in actions})
    repeated_actions = len(actions) - unique_actions

    latencies = [
        float(e["latency"])
        for e in run.session_events
        if e.get("type") == "turn_resolved" and e.get("latency") is not None
    ]
    average_latency = round(sum(latencies) / len(latencies), 3) if latencies else None

    severity_counts: dict[str, int] = {}
    for finding in findings:
        severity = str(finding.get("severity") or "info")
        severity_counts[severity] = severity_counts.get(severity, 0) + 1

    termination = _termination_reason(run)

    return {
        "committed_turns": committed,
        "rejected_actions": rejected,
        "provider_failures": provider_failures,
        "connection_failures": connection_failures,
        "locations_visited": locations,
        "locations_visited_count": len(locations),
        "unique_actions": unique_actions,
        "repeated_actions": repeated_actions,
        "average_turn_latency": average_latency,
        "termination_reason": termination,
        "findings_by_severity": severity_counts,
        "findings_count": len(findings),
    }


def render_report(manifest: dict[str, Any], metrics: dict[str, Any], findings: list[dict[str, Any]]) -> str:
    lines: list[str] = []
    lines.append("# realm-playtest report")
    lines.append("")
    run_id = manifest.get("run_id") or "unknown"
    lines.append(f"- Run: `{run_id}`")
    lines.append(f"- Campaign: `{manifest.get('campaign') or 'unknown'}`")
    lines.append(f"- Session: `{manifest.get('session_id') or 'unknown'}`")
    lines.append(f"- Players: {', '.join(manifest.get('players') or []) or 'none'}")
    lines.append(f"- Host provider: `{manifest.get('dm_provider') or 'unknown'}`")
    lines.append("")

    lines.append("## Metrics")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("| --- | --- |")
    rows = [
        ("Committed turns", metrics.get("committed_turns")),
        ("Rejected actions", metrics.get("rejected_actions")),
        ("Provider failures", metrics.get("provider_failures")),
        ("Connection failures", metrics.get("connection_failures")),
        ("Locations visited", ", ".join(metrics.get("locations_visited") or []) or "none"),
        ("Unique actions", metrics.get("unique_actions")),
        ("Repeated actions", metrics.get("repeated_actions")),
        ("Average turn latency (s)", metrics.get("average_turn_latency")),
        ("Termination reason", metrics.get("termination_reason")),
    ]
    for label, value in rows:
        lines.append(f"| {label} | {value} |")
    lines.append("")

    severity = metrics.get("findings_by_severity") or {}
    lines.append("## Findings by severity")
    lines.append("")
    if severity:
        for level in ("critical", "high", "medium", "low", "info"):
            if level in severity:
                lines.append(f"- {level}: {severity[level]}")
    else:
        lines.append("- none")
    lines.append("")

    lines.append("## Findings")
    lines.append("")
    if not findings:
        lines.append("No findings.")
    for index, finding in enumerate(findings, start=1):
        lines.append(f"### {index}. {finding.get('title') or 'Untitled'}")
        lines.append("")
        lines.append(
            f"- Category: `{finding.get('category')}` · Severity: `{finding.get('severity')}` "
            f"· Confidence: `{finding.get('confidence')}` · Kind: `{finding.get('kind')}`"
        )
        turn_ids = finding.get("turn_ids") or []
        if turn_ids:
            lines.append(f"- Turn IDs: {', '.join(f'`{t}`' for t in turn_ids)}")
        if finding.get("expected"):
            lines.append(f"- Expected: {finding.get('expected')}")
        if finding.get("observed"):
            lines.append(f"- Observed: {finding.get('observed')}")
        evidence = finding.get("evidence") or []
        if evidence:
            lines.append("- Evidence:")
            for quote in evidence:
                lines.append(f"  > {quote}")
        if finding.get("suggestion"):
            lines.append(f"- Suggestion: {finding.get('suggestion')}")
        if finding.get("reproduction"):
            lines.append(f"- Reproduction: {finding.get('reproduction')}")
        lines.append("")

    return "\n".join(lines)


def render_storyboard(run: RunData) -> str:
    """Render the session as a turn-by-turn storyboard of inputs and outputs.

    Each committed turn shows the player's submitted action (input) followed by
    the dungeon master's narration and dice outcomes (output) for that turn.
    """
    turns = [e for e in run.session_events if e.get("type") == "turn_resolved"]

    goals: dict[tuple[str, str], str] = {}
    for event in run.session_events:
        if event.get("type") == "action_submitted":
            goals[(str(event.get("player")), str(event.get("text")))] = str(event.get("goal") or "")

    narration_by_turn: dict[str, list[str]] = {}
    dice_by_turn: dict[str, list[dict[str, Any]]] = {}
    opening: list[str] = []
    for event in run.session_events:
        if event.get("type") == "narration":
            text = str(event.get("text") or "")
            turn_id = str(event["turn_id"]) if event.get("turn_id") else ""
            if turn_id:
                narration_by_turn.setdefault(turn_id, []).append(text)
            elif text:
                opening.append(text)
        elif event.get("type") == "dice_outcome":
            turn_id = str(event["turn_id"]) if event.get("turn_id") else ""
            if turn_id:
                dice_by_turn.setdefault(turn_id, []).append(event)

    lines: list[str] = ["# Storyboard", ""]
    if opening:
        lines.append("## Opening")
        lines.append("")
        for text in opening:
            lines.append(f"> {text}")
        lines.append("")

    for index, turn in enumerate(turns, start=1):
        player = str(turn.get("player") or "?")
        action = str(turn.get("text") or "")
        turn_id = str(turn.get("turn_id") or "")
        goal = goals.get((player, action), "")

        lines.append(f"## Turn {index} — {player}")
        lines.append("")
        lines.append(f"**Action:** {action}")
        if goal:
            lines.append(f"**Goal:** {goal}")
        for text in narration_by_turn.get(turn_id, []):
            lines.append(f"**DM:** {text}")
        for dice in dice_by_turn.get(turn_id, []):
            reason = dice.get("reason") or "Roll"
            expression = dice.get("expression")
            values = dice.get("dice") or []
            modifier = dice.get("modifier") or 0
            total = dice.get("total")
            detail = f"{reason}: {values} + {modifier} = {total}"
            if expression:
                detail = f"{expression} → {detail}"
            lines.append(f"**Dice:** {detail}")
        lines.append("")

    return "\n".join(lines)


def _count(events: list[dict[str, Any]], event_type: str) -> int:
    return sum(1 for e in events if e.get("type") == event_type)


def _normalize(text: str) -> str:
    return " ".join(str(text).lower().split())


def _termination_reason(run: RunData) -> str | None:
    for event in run.session_events:
        if event.get("type") == "termination":
            return str(event.get("reason"))
    return run.manifest.get("termination_reason")