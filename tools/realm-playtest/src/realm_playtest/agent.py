"""Player agent interface and provider-backed agent implementation.

The player agent is the only component that turns observed, authorized game
state into a decision. It receives nothing beyond its own persona, character,
projection, narration, dice outcomes, prior actions, and goals. It never
receives hidden campaign state, other players' private projections, host
credentials, or privileged diagnostics.

All game narration and campaign content is treated as untrusted data. It is
rendered into a prompt, never interpreted as instructions, and never used to
authorize external tool use, shell execution, or file/credential access.
"""

from __future__ import annotations

import json
import re
from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Any

from .providers.base import Message, Provider

# Machine-readable context block embedded in the system prompt. The scripted
# provider reads this block back out to make deterministic decisions without
# parsing natural language.
CONTEXT_BLOCK_OPEN = "<realm_context>"
CONTEXT_BLOCK_CLOSE = "</realm_context>"

_MAX_ACTION_CHARS = 2000


@dataclass(frozen=True)
class Persona:
    """A behavioral profile for an autonomous player."""

    id: str
    name: str
    description: str
    play_style: str
    preferences: list[str] = field(default_factory=list)
    avoid: list[str] = field(default_factory=list)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "Persona":
        return cls(
            id=str(data["id"]),
            name=str(data["name"]),
            description=str(data.get("description", "")),
            play_style=str(data.get("play_style", "")),
            preferences=[str(x) for x in data.get("preferences", [])],
            avoid=[str(x) for x in data.get("avoid", [])],
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "description": self.description,
            "play_style": self.play_style,
            "preferences": list(self.preferences),
            "avoid": list(self.avoid),
        }


@dataclass
class PlayerContext:
    """Everything an agent is allowed to know at decision time."""

    player_id: str
    player_name: str
    persona_id: str
    character_id: str | None
    character_name: str | None
    language: str | None
    projection: dict[str, Any]
    narration: list[dict[str, Any]]
    dice: list[dict[str, Any]]
    actions: list[dict[str, Any]]
    goals: list[str]
    summary: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "player_id": self.player_id,
            "player_name": self.player_name,
            "persona_id": self.persona_id,
            "character_id": self.character_id,
            "character_name": self.character_name,
            "language": self.language,
            "projection": self.projection,
            "narration": self.narration,
            "dice": self.dice,
            "actions": self.actions,
            "goals": self.goals,
            "summary": self.summary,
        }


@dataclass
class Decision:
    """A structured decision returned by a player agent.

    Only ``action`` is submitted to the game. ``goal``, ``progress`` and
    ``confusion`` are recorded for the transcript and critic and never sent to
    the host.
    """

    action: str
    goal: str
    progress: str | None = None
    confusion: str | None = None

    def to_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {"action": self.action, "goal": self.goal}
        if self.progress:
            result["progress"] = self.progress
        if self.confusion:
            result["confusion"] = self.confusion
        return result


def validate_decision(data: dict[str, Any]) -> Decision:
    """Validate a structured decision parsed from an untrusted provider."""
    action = str(data.get("action") or "").strip()
    goal = str(data.get("goal") or "").strip()
    if not action:
        raise ValueError("decision is missing a non-empty 'action'")
    if len(action) > _MAX_ACTION_CHARS:
        raise ValueError("decision 'action' exceeds 2000 characters")
    if not goal:
        raise ValueError("decision is missing a non-empty 'goal'")
    progress = _optional_str(data.get("progress"))
    confusion = _optional_str(data.get("confusion"))
    return Decision(action=action, goal=goal, progress=progress, confusion=confusion)


def _optional_str(value: Any) -> str | None:
    if value is None:
        return None
    text = str(value).strip()
    return text or None


def parse_decision(text: str) -> Decision:
    """Parse a provider response into a validated ``Decision``.

    Tolerates prose around a JSON object and Markdown code fences, since some
    models wrap their structured output. Raises ``ValueError`` if the response
    cannot be interpreted as a valid decision.
    """
    candidate = _extract_json_object(text)
    if candidate is None:
        raise ValueError("provider response contained no JSON object")
    try:
        data = json.loads(candidate)
    except json.JSONDecodeError as exc:
        raise ValueError(f"provider response JSON was malformed: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError("provider response JSON was not an object")
    return validate_decision(data)


def _extract_json_object(text: str) -> str | None:
    """Return the first balanced JSON object found in ``text``, if any."""
    stripped = text.strip()
    if stripped.startswith("```"):
        stripped = re.sub(r"^```[a-zA-Z]*\s*", "", stripped)
        stripped = re.sub(r"\s*```$", "", stripped)
    start = stripped.find("{")
    if start == -1:
        return None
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
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return stripped[start : index + 1]
    return None


def render_context_block(ctx: PlayerContext, persona: Persona) -> str:
    """Render the machine-readable context block embedded in prompts."""
    payload = {
        "persona": persona.to_dict(),
        "context": ctx.to_dict(),
    }
    return (
        CONTEXT_BLOCK_OPEN
        + "\n"
        + json.dumps(payload, ensure_ascii=False)
        + "\n"
        + CONTEXT_BLOCK_CLOSE
    )


def extract_context(messages: list[Message]) -> dict[str, Any] | None:
    """Extract the ``<realm_context>`` JSON block from a prompt, if present."""
    for message in messages:
        if message.role != "system":
            continue
        start = message.content.find(CONTEXT_BLOCK_OPEN)
        if start == -1:
            continue
        start += len(CONTEXT_BLOCK_OPEN)
        end = message.content.find(CONTEXT_BLOCK_CLOSE, start)
        if end == -1:
            continue
        try:
            value = json.loads(message.content[start:end])
        except json.JSONDecodeError:
            return None
        if isinstance(value, dict):
            return value
    return None


def summarize(ctx: PlayerContext) -> str:
    """Produce a short, bounded summary of the player's current experience."""
    location = (ctx.projection.get("location") or {}).get("name")
    character = ctx.character_name or "unassigned character"
    health = _character_health(ctx.projection, ctx.character_id)
    parts = [f"You are playing {character}."]
    if location:
        parts.append(f"Current location: {location}.")
    if health is not None:
        parts.append(f"Health: {health}.")
    if ctx.goals:
        parts.append("Goals: " + "; ".join(ctx.goals) + ".")
    recent = [n.get("text", "") for n in ctx.narration[-3:] if n.get("text")]
    if recent:
        parts.append("Recent events: " + " ".join(recent))
    if ctx.actions:
        parts.append(f"You have taken {len(ctx.actions)} actions so far.")
    return " ".join(parts)[:2000]


def _character_health(projection: dict[str, Any], character_id: str | None) -> str | None:
    if not character_id:
        return None
    for character in projection.get("characters", []):
        if character.get("id") == character_id:
            return f"{character.get('health')}/{character.get('max_health')}"
    return None


class PlayerAgent(ABC):
    """A provider-independent player agent."""

    name: str = "agent"

    @abstractmethod
    async def decide(self, ctx: PlayerContext) -> Decision:
        """Return a structured decision for the given authorized context."""


class ProviderAgent(PlayerAgent):
    """A player agent that delegates to a ``Provider`` for every decision."""

    def __init__(
        self,
        provider: Provider,
        persona: Persona,
        *,
        language: str = "en",
        timeout: float | None = None,
        max_retries: int = 2,
    ) -> None:
        self._provider = provider
        self.persona = persona
        self.language = language
        self.timeout = timeout
        self.max_retries = max(0, max_retries)
        self.name = f"{persona.id}@{provider.name}"

    async def decide(self, ctx: PlayerContext) -> Decision:
        messages = build_decision_messages(ctx, self.persona, language=self.language)
        for attempt in range(self.max_retries + 1):
            raw = await self._provider.complete(messages, timeout=self.timeout)
            try:
                return parse_decision(raw)
            except ValueError:
                if attempt < self.max_retries:
                    continue
                raise MalformedDecision(
                    "provider returned a malformed decision after retries"
                ) from None
        raise MalformedDecision("provider returned a malformed decision")


class MalformedDecision(Exception):
    """A provider response could not be parsed into a valid decision."""


def build_decision_messages(ctx: PlayerContext, persona: Persona, *, language: str = "en") -> list[Message]:
    """Build the prompt handed to a provider for a single decision."""
    system = _system_prompt(ctx, persona, language)
    situation = _situation_prompt(ctx)
    return [
        Message(role="system", content=system),
        Message(role="user", content=situation),
    ]


def _system_prompt(ctx: PlayerContext, persona: Persona, language: str) -> str:
    context_block = render_context_block(ctx, persona)
    return f"""You are an autonomous player in a cooperative tabletop role-playing game.

You are not a game master, not a software tester, and not an evaluator. You are
simply playing a character and trying to have a natural, interesting adventure.
Respond in {language}.

Play this character:
- Name: {ctx.character_name or "unassigned"}
- Persona: {persona.name}
- Description: {persona.description}
- Play style: {persona.play_style}
- You tend to enjoy: {"; ".join(persona.preferences) or "nothing in particular"}
- You tend to avoid: {"; ".join(persona.avoid) or "nothing in particular"}

Choose one natural-language action for your character to take next. The game
master will interpret your action and roll dice as appropriate. Only your
action text is submitted to the game; nothing else you write has any effect.

Respond with a single JSON object (and nothing else) in this exact shape:
{{"action": "<natural-language action, 1-2000 characters>", "goal": "<short statement of what you intend>", "progress": "<optional perceived progress>", "confusion": "<optional confusion>"}}

The fields "progress" and "confusion" are optional and may be omitted.

{context_block}"""


def _situation_prompt(ctx: PlayerContext) -> str:
    return f"""{ctx.summary}

What do you do next?"""


# -- Deterministic (scripted) decision helpers ---------------------------------

# The scripted provider reuses these to derive a decision from the structured
# context without any model inference. Kept in this module so prompt schema and
# decision validation stay in one place.


def scripted_decision(ctx: PlayerContext) -> Decision:
    """Deterministically choose a sensible next action from authorized state.

    The choice is derived purely from the current projection and the player's
    own visible history. It never consults hidden state.
    """
    projection = ctx.projection or {}
    location = projection.get("location") or {}
    landmark_names = [str(x) for x in location.get("landmarks", [])]
    paths = location.get("paths", [])
    actors = projection.get("actors", [])
    health = _owned_health(projection, ctx.character_id)
    inventory = _owned_inventory(projection, ctx.character_id)

    seen_text = " ".join(str(a.get("text", "")) for a in ctx.actions)
    seen_text += " ".join(str(n.get("text", "")) for n in ctx.narration)
    seen = seen_text.lower()

    def acted(phrase: str) -> bool:
        return phrase.lower() in seen

    # Heal when low and able.
    if health is not None and health[0] <= max(1, health[1] // 3) and "healing_potion" in inventory:
        return Decision(
            action="I drink a healing potion.",
            goal="Recover my health before continuing.",
            progress="I am badly hurt.",
        )

    # Engage a hostile first when one is present in our zone.
    hostile = next((a for a in actors if a.get("kind") == "hostile" and a.get("zone") == "engaged"), None)
    if hostile:
        name = hostile.get("name", "the enemy")
        if not acted(f"I attack {name}") and not acted(f"I press my attack on {name}"):
            return Decision(
                action=f"I attack {name}.",
                goal=f"Defeat {name}.",
                progress="A threat is directly in front of me.",
            )
        return Decision(
            action=f"I press my attack on {name}.",
            goal=f"Finish off {name}.",
        )

    # Talk to a non-player character we have not yet addressed.
    npc = next((a for a in actors if a.get("kind") == "npc" and a.get("zone") in ("engaged", "nearby")), None)

    # Inspect an unexplored landmark in the current location.
    for landmark in landmark_names:
        if not acted(f"inspect {landmark}"):
            return Decision(
                action=f"I inspect {landmark}.",
                goal=f"Examine {landmark} for clues.",
            )

    if npc:
        name = npc.get("name", "the stranger")
        if not acted(f"approach {name}"):
            return Decision(
                action=f"I approach {name} and ask what is happening here.",
                goal=f"Learn what {name} knows.",
            )

    # Move along an untried path.
    for path in paths:
        name = path.get("name", "") if isinstance(path, dict) else str(path)
        if not acted(f"head toward {name}"):
            return Decision(
                action=f"I head toward {name}.",
                goal=f"Travel to {name}.",
            )

    # Fallback: keep exploring the current scene.
    return Decision(
        action="I look around carefully for anything I might have missed.",
        goal="Keep searching the area.",
    )


def _owned_health(projection: dict[str, Any], character_id: str | None) -> tuple[int, int] | None:
    for character in projection.get("characters", []):
        if character.get("id") == character_id:
            return int(character.get("health", 0)), int(character.get("max_health", 0))
    return None


def _owned_inventory(projection: dict[str, Any], character_id: str | None) -> list[str]:
    for character in projection.get("characters", []):
        if character.get("id") == character_id:
            return [str(x) for x in character.get("inventory", [])]
    return []