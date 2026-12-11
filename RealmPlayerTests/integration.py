"""Exercise a real Multipeer Connectivity host and two separate JSONL clients."""

import hashlib
import json
import pathlib
import queue
import subprocess
import sys
import tempfile
import threading
import time
import uuid


class Player:
    def __init__(self, binary, name, host, profile, stderr):
        self.process = subprocess.Popen(
            [binary, "join", "--host", host, "--name", name, "--profile", profile,
             "--timeout", "25", "--jsonl"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True,
        )
        self.incoming = queue.Queue()
        self.history = []
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.process.stdout:
            try:
                message = json.loads(line)
                assert message["version"] == 1 and isinstance(message["type"], str), line
                self.incoming.put(message)
            except (ValueError, KeyError, TypeError, AssertionError) as error:
                self.incoming.put(AssertionError(f"Non-protocol stdout: {line!r}: {error}"))
        self.incoming.put(EOFError("Player stdout closed"))

    def send(self, kind, **payload):
        request = str(uuid.uuid4()).upper()
        print(json.dumps(dict(version=1, request_id=request, type=kind, payload=payload)),
              file=self.process.stdin, flush=True)
        return request

    def expect(self, kind, request=None, **fields):
        end = time.monotonic() + 30
        while True:
            try:
                message = self.incoming.get(timeout=max(0, end - time.monotonic()))
                if isinstance(message, Exception):
                    raise message
                self.history.append(message)
            except (queue.Empty, EOFError) as error:
                raise AssertionError(f"Waiting for {kind}, {request}, {fields}. Last events: {self.history[-6:]}") from error
            if message["type"] == "error":
                raise AssertionError(message)
            if (message["type"] == kind and (request is None or message.get("request_id") == request)
                    and all(message["payload"].get(key) == value for key, value in fields.items())):
                return message["payload"]

    def quit(self):
        self.expect("disconnected", self.send("quit"), reason="quit")
        assert self.process.wait(timeout=5) == 0
        self.reader.join(timeout=5)
        while not self.incoming.empty():
            value = self.incoming.get_nowait()
            if isinstance(value, Exception) and not isinstance(value, EOFError):
                raise value


def play_interactively(binary, host, profile, stderr):
    with subprocess.Popen(
        [binary, "join", "--host", host, "--name", "Explorer", "--profile", profile,
         "--timeout", "25"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True,
    ) as process:
        lines = queue.Queue()

        def read_lines():
            for line in process.stdout:
                lines.put(line)
            lines.put("")

        threading.Thread(target=read_lines, daemon=True).start()

        def expect(text):
            deadline = time.monotonic() + 30
            while (line := lines.get(timeout=max(0, deadline - time.monotonic()))):
                if text in line:
                    return
            raise AssertionError(f"Interactive player exited before displaying {text!r}")

        try:
            expect("Admission approved.")
            expect("Inventory:")
            expect(" · yours · ")
            print("inspect the bell", file=process.stdin, flush=True)
            expect("Turn resolved.")
            print("/quit", file=process.stdin, flush=True)
            expect("Disconnected.")
            assert process.wait(timeout=5) == 0
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def run(host_binary, player_binary):
    run_id = uuid.uuid4().hex
    profiles = {name: f"realm-player-e2e-{run_id}-{name}" for name in ("Explorer", "Scout")}
    with tempfile.TemporaryDirectory(prefix="realm-player-e2e-") as directory:
        root = pathlib.Path(directory)
        title = f"Player Test {uuid.uuid4().hex[:8]}"
        with (root / "host.log").open("w+") as host_log, (root / "player.log").open("w+") as player_log:
            host = subprocess.Popen(
                [host_binary, "start", "--name", title, "--provider", "deterministic",
                 "--auto-approve", "--non-interactive", "--data-dir", directory],
                stdout=host_log, stderr=host_log,
            )
            players = []
            try:
                for name, profile in profiles.items():
                    players.append(Player(player_binary, name, title, profile, player_log))
                first, second = players
                for player in players:
                    player.expect("admission", status="approved")
                initial = first.expect("projection")
                characters = [character["id"] for character in initial["characters"]]
                assert len(characters) == 2
                for player, character in zip(players, characters):
                    player.expect("character_selected", player.send("select_character", character_id=character),
                                  character_id=character)
                # Drain all pre-turn broadcasts and explicitly verify both clients see both owners.
                for player in players:
                    view = player.expect("projection", player.send("status"))
                    assert len({character["owner_id"] for character in view["characters"]}) == 2
                for player, observer in ((first, second), (second, first)) * 2:
                    action = player.send("submit_action", text="inspect the bell")
                    outcome = player.expect("turn_resolved", action, turn_id=action)
                    assert outcome["first_sequence"] <= outcome["last_sequence"]
                    observer.expect("projection", revision=outcome["revision"])
                    observer.expect("dice_outcome", turn_id=action)
                    observer.expect("narration", turn_id=action)
                reconnect = first.send("reconnect")
                first.expect("connection", reconnect, phase="reconnected")
                first.expect("projection", first.send("status"), character_id=characters[0])
                for player in players:
                    player.quit()
                play_interactively(player_binary, title, profiles["Explorer"], player_log)
            except Exception:
                for label, log in (("host", host_log), ("players", player_log)):
                    log.seek(0)
                    print(f"{label} diagnostics:\n{log.read()[-9000:]}", file=sys.stderr)
                raise
            finally:
                for process in [*(player.process for player in players), host]:
                    if process.poll() is None:
                        process.terminate()
                        try:
                            process.wait(timeout=8)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait()
                for profile in profiles.values():
                    digest = hashlib.sha256(profile.encode()).hexdigest()
                    service = "com.acwilan.TheUnwrittenRealm.realm-player." + digest
                    subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", service],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=False)
                    lock = pathlib.Path.home() / "Library/Application Support/The Unwritten Realm/Player Profiles"
                    (lock / f"{digest}.lock").unlink(missing_ok=True)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: integration.py PATH_TO_REALM_HOST PATH_TO_REALM_PLAYER")
    run(*sys.argv[1:])
    print("Two independent JSONL players completed four turns and reconnected. Interactive play also passed.")
