"""Join, select an available character, and play one turn."""

import json
import subprocess
import sys
import uuid


def play(host, name):
    with subprocess.Popen(
        ["realm-player", "join", "--host", host, "--name", name, "--jsonl"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8",
    ) as player:
        def send(kind, **payload):
            request_id = str(uuid.uuid4())
            message = dict(version=1, type=kind, request_id=request_id, payload=payload)
            print(json.dumps(message), file=player.stdin, flush=True)
            return request_id

        def receive(kind, request_id=None):
            for line in player.stdout:
                event = json.loads(line)
                if event["version"] != 1:
                    raise RuntimeError("Unsupported JSONL version")
                if event["type"] == "error":
                    raise RuntimeError(event["payload"]["message"])
                if event["type"] == "narration":
                    print(event["payload"]["text"])
                if event["type"] == kind and (
                    request_id is None or event.get("request_id", "").lower() == request_id.lower()
                ):
                    return event["payload"]
            raise RuntimeError("realm-player disconnected")

        try:
            view = receive("projection")
            if "character_id" not in view:
                character = next((entry for entry in view["characters"] if "owner_id" not in entry), None)
                if character is None:
                    raise RuntimeError("No characters are available")
                receive("character_selected", send("select_character", character_id=character["id"]))
                view = receive("projection", send("status"))
            print(f"Location: {view['location']['name']}")
            outcome = receive("turn_resolved", send("submit_action", text="I inspect the bell."))
            print(f"Turn {outcome['turn_id']} committed through event {outcome['last_sequence']}")
            receive("disconnected", send("quit"))
        finally:
            player.stdin.close()
            try:
                player.wait(timeout=5)
            except subprocess.TimeoutExpired:
                player.terminate()
                player.wait(timeout=5)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: realm_player.py HOST NAME")
    play(*sys.argv[1:])
