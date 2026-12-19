"""Incremental transcript recording.

A run writes a shared ``session.jsonl`` plus one private JSONL file per player
under ``players/<name>.jsonl``. Everything is appended and flushed as it
happens so partial results survive an interrupted run. A ``manifest.json``
captures run configuration and identifiers and is rewritten as the run
progresses.
"""

from __future__ import annotations

import json
import time
from pathlib import Path
from typing import Any, TextIO


class Transcript:
    """Append-only, line-oriented recorder for a single playtest run."""

    def __init__(self, run_dir: str | Path) -> None:
        self.run_dir = Path(run_dir)
        self.players_dir = self.run_dir / "players"
        self.players_dir.mkdir(parents=True, exist_ok=True)
        self.session_path = self.run_dir / "session.jsonl"
        self._session: TextIO = self.session_path.open("a", encoding="utf-8")
        self._players: dict[str, TextIO] = {}

    # -- shared session log --------------------------------------------------

    def record(self, event_type: str, **fields: Any) -> None:
        self._write(self._session, event_type, fields)

    # -- per-player private log ---------------------------------------------

    def player_record(self, player_name: str, event_type: str, **fields: Any) -> None:
        if player_name not in self._players:
            path = self.players_dir / f"{player_name}.jsonl"
            self._players[player_name] = path.open("a", encoding="utf-8")
        self._write(self._players[player_name], event_type, fields)

    # -- manifest ------------------------------------------------------------

    def write_manifest(self, manifest: dict[str, Any]) -> None:
        path = self.run_dir / "manifest.json"
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        tmp.replace(path)

    # -- lifecycle -----------------------------------------------------------

    def close(self) -> None:
        for handle in [self._session, *self._players.values()]:
            try:
                handle.close()
            except OSError:
                pass
        self._players.clear()

    @staticmethod
    def _write(handle: TextIO, event_type: str, fields: dict[str, Any]) -> None:
        row = {"ts": time.time(), "type": event_type}
        row.update(fields)
        handle.write(json.dumps(row, ensure_ascii=False, default=_default) + "\n")
        handle.flush()


def _default(value: Any) -> Any:
    if isinstance(value, Path):
        return str(value)
    return str(value)