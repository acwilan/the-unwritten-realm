#!/usr/bin/env python3
"""A fake ``realm-player`` that speaks enough JSONL v1 for client tests.

Usage (as a subprocess)::

    FAKE_SCENARIO=normal python fake_player.py join --host X --name Y ...

Scenarios:
  normal     - admission, one available character, resolves actions
  reject     - submit_action returns host_rejected
  unknown    - submit_action returns outcome_unknown then stays for reconnect
  disconnect - submit_action drops the connection (stays alive for reconnect)
"""

import json
import os
import sys
import uuid

SCENARIO = os.environ.get("FAKE_SCENARIO", "normal")
NOISE = os.environ.get("FAKE_NOISE", "0") == "1"

CHARACTER = {
    "id": "00000000-0000-0000-0000-000000000101",
    "name": "Wayfarer",
    "owner_id": None,
    "scene_id": "inn",
    "health": 12,
    "max_health": 12,
    "inventory": [],
}

PROJECTION = {
    "campaign_id": "00000000-0000-0000-0000-00000000dead",
    "player_id": "00000000-0000-0000-0000-00000000beef",
    "revision": 1,
    "phase": "freePlay",
    "character_id": None,
    "characters": [CHARACTER],
    "location": {
        "id": "inn",
        "name": "The Lantern & Lark",
        "description": "Rain ticks against the shutters.",
        "landmarks": ["the hearth"],
        "paths": [{"id": "cellar", "name": "The Cellar"}],
    },
    "facts": [],
    "actors": [{"id": "a1", "name": "Innkeeper", "kind": "npc", "zone": "nearby",
                "health": 10, "max_health": 10}],
}


def emit(etype, payload, request_id=None):
    obj = {"version": 1, "type": etype, "payload": payload}
    if request_id:
        obj["request_id"] = request_id
    print(json.dumps(obj), flush=True)


def main():
    if NOISE:
        print("this is not json on stdout")
        print("realm-player: fake diagnostic on stderr", file=sys.stderr)

    emit("connection", {"phase": "discovering"})
    emit("admission", {"status": "pending"})
    emit("admission", {"status": "approved"})
    emit("projection", PROJECTION)
    emit("characters", [CHARACTER])

    failed_once = False

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        request = json.loads(line)
        rid = request.get("request_id")
        rtype = request.get("type")

        if rtype == "status":
            emit("projection", PROJECTION, rid)
        elif rtype == "select_character":
            emit("character_selected", {"character_id": request["payload"]["character_id"],
                                        "sequence": 1}, rid)
        elif rtype == "submit_action":
            if not failed_once and SCENARIO == "reject":
                failed_once = True
                emit("error", {"code": "host_rejected", "message": "stale revision"}, rid)
            elif not failed_once and SCENARIO == "unknown":
                failed_once = True
                emit("error", {"code": "outcome_unknown", "message": "no confirmation"}, rid)
            elif not failed_once and SCENARIO == "disconnect":
                failed_once = True
                emit("error", {"code": "outcome_unknown", "message": "connection ended"}, rid)
                emit("disconnected", {"reason": "connection_lost"})
            else:
                emit("turn_resolved", {
                    "turn_id": rid, "first_sequence": 1, "last_sequence": 1,
                    "revision": 1, "duplicate": False,
                }, rid)
                emit("narration", {
                    "event_id": str(uuid.uuid4()), "sequence": 2, "turn_id": rid,
                    "text": "You act, and something happens.",
                })
        elif rtype == "reconnect":
            emit("connection", {"phase": "reconnected"}, rid)
            emit("projection", PROJECTION)
        elif rtype == "quit":
            emit("disconnected", {"reason": "quit"}, rid)
            break


if __name__ == "__main__":
    main()