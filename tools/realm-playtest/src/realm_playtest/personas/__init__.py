"""Persona definitions and loading.

Personas are stored as JSON files so they can be edited independently of the
application code. The default directory is this package; callers may override
it with a ``--persona-dir`` path.
"""

from __future__ import annotations

import json
from pathlib import Path

from ..agent import Persona

DEFAULT_PERSONAS_DIR = Path(__file__).resolve().parent

AVAILABLE_PERSONAS = ("explorer", "roleplayer", "casual", "strategist", "chaotic")


class PersonaNotFound(LookupError):
    """Raised when a requested persona id cannot be loaded."""


def load_persona(persona_id: str, directory: str | Path | None = None) -> Persona:
    base = Path(directory) if directory else DEFAULT_PERSONAS_DIR
    path = base / f"{persona_id}.json"
    if not path.is_file():
        raise PersonaNotFound(f"No persona definition at {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PersonaNotFound(f"Could not read persona at {path}: {exc}") from exc
    try:
        persona = Persona.from_dict(data)
    except (KeyError, TypeError, ValueError) as exc:
        raise PersonaNotFound(f"Invalid persona definition at {path}: {exc}") from exc
    if persona.id != persona_id:
        raise PersonaNotFound(f"Persona at {path} has id {persona.id!r}, expected {persona_id!r}")
    return persona


def load_personas(persona_ids: list[str], directory: str | Path | None = None) -> dict[str, Persona]:
    return {persona_id: load_persona(persona_id, directory) for persona_id in persona_ids}