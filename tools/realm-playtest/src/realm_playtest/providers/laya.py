"""Laya player-decision provider.

Laya is a non-autoregressive "System 1" decision model: it does not generate
text, it answers typed questions (``choice`` / ``score`` / ``noul``) with
calibrated probabilities in one forward pass. This provider uses the ``laya``
Python package directly (``laya.Agent`` + ``agent.predict``) to choose the
player's next action from a set of candidate actions derived from the
authorized projection.

The natural-language action submitted to the game is templated from the option
Laya picks; Laya never sees hidden campaign state, other players' projections,
or host credentials, and it is never given tool/shell/file access.
"""

from __future__ import annotations

import asyncio
import json
from typing import Any

from ..agent import (
    Decision,
    PlayerContext,
    _owned_health,
    _owned_inventory,
    extract_context,
    scripted_decision,
)
from .base import Message, Provider, ProviderConfig, ProviderError

# The English encoder checkpoint has a ~512-token context; keep the state well
# under that so the decision is made on the salient scene rather than truncated
# text.
_MAX_STATE_CHARS = 1800

_FALLBACK_JSON = '{"action": "I look around the room.", "goal": "Get my bearings."}'

_CHOICE_INSTRUCTIONS = (
    "Given the current situation and the adventurer's goals, which single "
    "action should they take next?"
)


def _seen_text(ctx: PlayerContext) -> str:
    text = " ".join(str(a.get("text", "")) for a in ctx.actions)
    text += " ".join(str(n.get("text", "")) for n in ctx.narration)
    return text


def candidate_actions(ctx: PlayerContext) -> list[tuple[str, str, str]]:
    """Return ``(key, action_text, goal_text)`` options for the current scene.

    Options are derived only from the authorized projection and the player's
    own visible history. The final "search" option is always present so there
    is always something to choose.
    """
    projection = ctx.projection or {}
    location = projection.get("location") or {}
    actors = projection.get("actors") or []
    health = _owned_health(projection, ctx.character_id)
    inventory = _owned_inventory(projection, ctx.character_id)
    seen = _seen_text(ctx).lower()

    def acted(phrase: str) -> bool:
        return phrase.lower() in seen

    options: list[tuple[str, str, str]] = []

    if health is not None and health[0] <= max(1, health[1] // 3) and "healing_potion" in inventory:
        options.append(("heal", "I drink a healing potion.", "Recover my health before continuing."))

    hostile = next((a for a in actors if a.get("kind") == "hostile" and a.get("zone") == "engaged"), None)
    if hostile:
        name = str(hostile.get("name") or "the enemy")
        if not acted(f"I attack {name}"):
            options.append((f"attack:{name}", f"I attack {name}.", f"Defeat {name}."))
        else:
            options.append((f"press:{name}", f"I press my attack on {name}.", f"Finish off {name}."))
        options.append(("defend", "I take a defensive stance and brace for the next attack.",
                        "Protect myself from harm."))

    for landmark in location.get("landmarks", []):
        landmark = str(landmark)
        if not acted(f"inspect {landmark}"):
            options.append((f"inspect:{landmark}", f"I inspect {landmark}.",
                            f"Examine {landmark} for clues."))

    for actor in actors:
        if actor.get("kind") == "npc" and actor.get("zone") in ("engaged", "nearby"):
            name = str(actor.get("name") or "the stranger")
            if not acted(f"approach {name}"):
                options.append((f"talk:{name}", f"I approach {name} and ask what is happening here.",
                                f"Learn what {name} knows."))

    for path in location.get("paths", []):
        name = path.get("name", "") if isinstance(path, dict) else str(path)
        if name and not acted(f"head toward {name}"):
            options.append((f"move:{name}", f"I head toward {name}.", f"Travel to {name}."))

    options.append(("search", "I look around carefully for anything I might have missed.",
                    "Keep searching the area."))
    return options


def laya_state(ctx: PlayerContext) -> str:
    """Render a compact natural-language description of the current scene."""
    projection = ctx.projection or {}
    location = projection.get("location") or {}
    parts: list[str] = [f"Location: {location.get('name') or 'an unknown place'}."]
    if location.get("description"):
        parts.append(str(location["description"]))
    if location.get("landmarks"):
        parts.append("Landmarks: " + ", ".join(str(x) for x in location["landmarks"]) + ".")
    if location.get("paths"):
        parts.append("Paths: " + ", ".join(
            (p.get("name") if isinstance(p, dict) else str(p)) for p in location["paths"]
        ) + ".")
    if actors := projection.get("actors") or []:
        parts.append("Present: " + ", ".join(
            f"{a.get('name')} ({a.get('kind')})" for a in actors
        ) + ".")
    if ctx.character_name:
        parts.append(f"You are {ctx.character_name}.")
    health = _owned_health(projection, ctx.character_id)
    if health is not None:
        parts.append(f"Health {health[0]}/{health[1]}.")
    inventory = _owned_inventory(projection, ctx.character_id)
    if inventory:
        parts.append("Inventory: " + ", ".join(inventory) + ".")
    if ctx.goals:
        parts.append("Goals: " + "; ".join(ctx.goals) + ".")
    recent = [str(n.get("text", "")) for n in ctx.narration[-3:] if n.get("text")]
    if recent:
        parts.append("Recent events: " + " ".join(recent))
    return "\n".join(parts)[:_MAX_STATE_CHARS]


def build_questions(candidates: list[tuple[str, str, str]]) -> dict[str, Any]:
    return {
        "action": {
            "type": "choice",
            "instructions": _CHOICE_INSTRUCTIONS,
            "criteria": {key: f"{action} ({goal})" for key, action, goal in candidates},
        }
    }


def map_laya_decision(
    ctx: PlayerContext,
    candidates: list[tuple[str, str, str]],
    answers: dict[str, Any],
) -> Decision:
    """Translate a Laya ``choice`` answer into a validated ``Decision``."""
    lookup = {key: (action, goal) for key, action, goal in candidates}
    answer = answers.get("action") or {}
    chosen = answer.get("choice")
    action, goal = lookup.get(chosen, (None, None))
    if action is None:
        _, action, goal = candidates[0] if candidates else ("", _FALLBACK_ACTION, "Keep searching.")

    confidence = answer.get("answer_confidence")
    abstain = answer.get("abstain")
    route = answer.get("route")
    prediction_set = answer.get("prediction_set") or []

    confusion: str | None = None
    if abstain is True or route == "review" or (isinstance(prediction_set, list) and len(prediction_set) > 1):
        confusion = "The decision model was uncertain about what to do next."
    elif isinstance(confidence, (int, float)) and confidence < 0.5:
        confusion = f"Low confidence ({confidence:.2f}) in this action."

    return Decision(action=action, goal=goal, confusion=confusion)


_FALLBACK_ACTION = "I look around carefully."


def _import_laya():
    import laya  # noqa: PLC0415

    return laya


class LayaProvider(Provider):
    """A provider backed by the ``laya`` Python package.

    The model is loaded lazily on the first decision (the checkpoint download
    and build happen once and are cached by the package). ``config.model``
    selects a checkpoint: ``""``/``"english"`` (default), ``"multilingual"``,
    ``"typed-decisions"``, ``"vegaml"``, or a full Hugging Face repo id.
    """

    name = "laya"

    def __init__(self, config: ProviderConfig | None = None) -> None:
        self.config = config or ProviderConfig(kind="laya")
        self._agent: Any = None
        self._init_lock = asyncio.Lock()

    async def complete(
        self,
        messages: list[Message],
        *,
        timeout: float | None = None,
        max_tokens: int | None = None,
    ) -> str:
        payload = extract_context(messages)
        if payload is None:
            return _FALLBACK_JSON
        ctx_data = payload.get("context")
        if not isinstance(ctx_data, dict):
            return _FALLBACK_JSON
        try:
            ctx = PlayerContext(**ctx_data)
        except TypeError:
            return _FALLBACK_JSON
        decision = await self._decide(ctx)
        return json.dumps(decision.to_dict(), ensure_ascii=False)

    async def _decide(self, ctx: PlayerContext) -> Decision:
        candidates = candidate_actions(ctx)
        if not candidates:
            return scripted_decision(ctx)
        agent = await self._get_agent()
        state = laya_state(ctx)
        questions = build_questions(candidates)
        out = await self._predict(agent, state, questions)
        answers = (out or {}).get("answers") if isinstance(out, dict) else {}
        if not isinstance(answers, dict):
            return scripted_decision(ctx)
        return map_laya_decision(ctx, candidates, answers)

    async def _get_agent(self) -> Any:
        if self._agent is not None:
            return self._agent
        async with self._init_lock:
            if self._agent is not None:
                return self._agent
            self._agent = await asyncio.to_thread(self._load_agent)
            return self._agent

    def _load_agent(self) -> Any:
        try:
            laya = _import_laya()
        except ImportError as exc:
            raise ProviderError(
                "The 'laya' package is not installed. Install it with: pip install laya"
            ) from exc
        model = (self.config.model or "").strip()
        try:
            if model in ("", "english"):
                return laya.Agent()
            if model == "multilingual":
                return laya.Agent("convaiinnovations/laya-multilingual")
            if model == "typed-decisions":
                return laya.Agent("convaiinnovations/laya-typed-decisions")
            if model == "vegaml":
                return laya.Agent(vegaml=True)
            return laya.Agent(model)
        except Exception as exc:  # noqa: BLE001 - surface as a provider error
            raise ProviderError(f"Could not load the Laya model: {exc}") from exc

    async def _predict(self, agent: Any, state: str, questions: dict[str, Any]) -> Any:
        return await asyncio.to_thread(agent.predict, state, questions)