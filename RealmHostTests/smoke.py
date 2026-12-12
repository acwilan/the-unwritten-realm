"""Smoke-test the standalone process with the deterministic provider."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import http.client
import json
from pathlib import Path
import secrets
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid


def stop_after_start(binary, data, args, shutdown_signal):
    output = data / "output.txt"
    log = data / "activity.jsonl"
    options = [
        "--provider", "deterministic", "--auto-approve", "--non-interactive",
        "--data-dir", str(data), "--jsonl", str(log),
    ]
    with output.open("w") as terminal, subprocess.Popen(
        [binary, *args, *options], stdin=subprocess.DEVNULL, stdout=terminal,
        stderr=subprocess.STDOUT,
    ) as host:
        try:
            for _ in range(100):
                if "Advertising local session" in output.read_text():
                    break
                if host.poll() is not None:
                    raise RuntimeError(output.read_text())
                time.sleep(0.05)
            else:
                raise RuntimeError(f"Host did not advertise: {output.read_text()}")
            host.send_signal(shutdown_signal)
            assert host.wait(timeout=12) == 0, output.read_text()
            assert "Session stopped" in output.read_text()
        finally:
            if host.poll() is None:
                host.kill()
                host.wait()
    entries = [json.loads(line) for line in log.read_text().splitlines()]
    assert entries[-1]["message"] == "Session stopped"


def stop_with_open_admin_input(binary, data, save):
    output = data / "interactive.txt"
    with output.open("w") as terminal, subprocess.Popen(
        [binary, "resume", "--save", save, "--provider", "deterministic", "--data-dir", str(data)],
        stdin=subprocess.PIPE, stdout=terminal, stderr=subprocess.STDOUT, text=True,
    ) as host:
        try:
            host.stdin.write("save\n")
            host.stdin.flush()
            for _ in range(100):
                if "Saved campaign checkpoint" in output.read_text():
                    break
                if host.poll() is not None:
                    raise RuntimeError(output.read_text())
                time.sleep(0.05)
            else:
                raise RuntimeError(f"Admin input stalled host logging: {output.read_text()}")
            host.send_signal(signal.SIGTERM)
            assert host.wait(timeout=12) == 0, output.read_text()
            assert "Session stopped" in output.read_text()
        finally:
            if host.poll() is None:
                host.kill()
                host.wait()


@contextmanager
def running_host(binary, data, *args):
    with tempfile.TemporaryDirectory(prefix="realm-host-output-") as log_directory:
        output_path = Path(log_directory) / "host.txt"
        with output_path.open("w") as terminal, subprocess.Popen(
            [binary, *args, "--provider", "deterministic", "--auto-approve", "--non-interactive",
             "--data-dir", str(data)],
            stdin=subprocess.DEVNULL, stdout=terminal, stderr=subprocess.STDOUT,
        ) as host:
            try:
                for _ in range(150):
                    output = output_path.read_text()
                    if "Advertising local session" in output:
                        break
                    if host.poll() is not None:
                        raise RuntimeError(output)
                    time.sleep(0.05)
                else:
                    raise RuntimeError(f"Host did not advertise: {output}")
                yield host
            finally:
                if host.poll() is None:
                    host.send_signal(signal.SIGTERM)
                    try:
                        status = host.wait(timeout=12)
                    except subprocess.TimeoutExpired:
                        host.kill()
                        host.wait()
                        raise
                    assert status == 0, output_path.read_text()


def test_custom_campaigns(binary, data):
    def cli(*args, fails_with=None):
        result = subprocess.run(
            [binary, *args, "--data-dir", str(data)], capture_output=True, text=True, timeout=12
        )
        if fails_with is not None:
            assert result.returncode != 0 and fails_with in result.stderr, result
        else:
            result.check_returncode()
        return result

    def write(definition, filename):
        path = data / filename
        path.write_text(json.dumps(definition))
        return str(path)

    def saves():
        return {path for path in data.iterdir() if (path / "campaign-snapshot-v1.json").is_file()}

    definition = json.loads(
        (Path(__file__).resolve().parents[1] / "docs/examples/signal-at-low-tide.json").read_text()
    )
    campaign = definition["id"]
    original = write(definition, "original.json")
    replacement = write({**definition, "title": "New Signal"}, "replacement.json")
    alternate = write({**definition, "id": "another-signal"}, "alternate.json")
    invalid = write({**definition, "startingSceneID": "missing"}, "invalid.json")
    duplicate = write({**definition, "characters": definition["characters"] * 2}, "duplicate.json")
    unsupported = write({**definition, "schemaVersion": 2}, "unsupported.json")
    reserved = "bell-beneath-the-inn"
    protected = write({**definition, "id": reserved}, "protected.json")

    cli("campaigns", "upsert", "--file", protected, fails_with="is protected")
    cli("campaigns", "delete", "--campaign", reserved, fails_with="is protected")
    cli("campaigns", "upsert", "--file", original)
    cli("campaigns", "upsert", "--file", invalid, fails_with="startingSceneID")
    cli("campaigns", "upsert", "--file", duplicate, fails_with="duplicates entity")
    cli("campaigns", "upsert", "--file", unsupported, fails_with="Unsupported schemaVersion")
    assert definition["title"] in cli("campaigns", "list").stdout
    cli("start", "--provider", "deterministic", "--campaign", campaign, "--max-players", "2",
        fails_with="between 1 and 1")
    assert not saves()

    catalog = data / "campaigns"
    (catalog / "bad-entry.json").write_text("{")
    (catalog / "linked-entry.json").symlink_to(original)
    listing = cli("campaigns", "list")
    assert "bad-entry.json" in listing.stderr and "linked-entry.json" in listing.stderr
    assert definition["title"] in listing.stdout
    cli("start", "--provider", "deterministic", "--campaign", "linked-entry", fails_with="Symbolic links")
    linked = write({**definition, "id": "linked-entry"}, "linked.json")
    cli("campaigns", "upsert", "--file", linked, fails_with="Symbolic links")
    cli("campaigns", "delete", "--campaign", "linked-entry", fails_with="Symbolic links")

    start = ["start", "--campaign", campaign, "--language", "es"]
    with running_host(binary, data, *start) as first:
        save, = saves()
        settings = json.loads((save / "host.json").read_text())
        assert settings == {"name": definition["title"], "maxPlayers": 1, "definitionID": campaign}
        snapshot = save / "campaign-snapshot-v1.json"
        state = json.loads(snapshot.read_text())["state"]
        assert state["language"] == "es"
        assert state["world"]["currentSceneID"] == definition["startingSceneID"]
        assert state["world"]["scenes"]["causeway"]["name"] == "The Stone Causeway"
        with running_host(binary, data, *start, "--max-players", "1"):
            cli("campaigns", "upsert", "--file", replacement, fails_with="is locked")
            cli("campaigns", "delete", "--campaign", campaign, fails_with="is locked")
            cli("campaigns", "upsert", "--file", alternate)
            cli("campaigns", "delete", "--campaign", "another-signal")
        cli("campaigns", "delete", "--campaign", campaign, fails_with="is locked")
        first.kill()
        assert first.wait(timeout=12) == -signal.SIGKILL

    cli("campaigns", "upsert", "--file", replacement)
    assert "New Signal" in cli("campaigns", "list").stdout
    previous_saves = saves()
    with running_host(binary, data, *start):
        new_save, = saves() - previous_saves
        assert json.loads((new_save / "host.json").read_text())["name"] == "New Signal"
    cli("campaigns", "delete", "--campaign", campaign)
    cli("start", "--provider", "deterministic", "--campaign", campaign, fails_with="Unknown campaign")
    with running_host(binary, data, "resume", "--save", save.name):
        cli("campaigns", "upsert", "--file", original, fails_with="is locked")
        assert json.loads(snapshot.read_text())["state"]["world"] == state["world"]
        assert json.loads((save / "host.json").read_text()) == settings
    cli("campaigns", "upsert", "--file", replacement)
    cli("campaigns", "delete", "--campaign", campaign)


def test_management(binary, data):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    token = secrets.token_hex(32)
    token_file = data.parent / "management-token"
    token_file.touch(mode=0o600)
    token_file.write_text(token + "\n")

    def request(method, path, payload=None, *, raw=None, authorization=token, content_type="application/json"):
        headers = {}
        if authorization:
            headers["Authorization"] = "Bearer " + authorization
        body = raw if raw is not None else json.dumps(payload) if payload is not None else None
        if body is not None:
            headers["Content-Type"] = content_type
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=12)
        try:
            conn.request(method, "/v1/" + path, body=body, headers=headers)
            response = conn.getresponse()
            content = response.read()
            assert response.getheader("Cache-Control") == "no-store"
            return response.status, json.loads(content) if content else None
        finally:
            conn.close()

    def expect(code, method, path, payload=None, **kwargs):
        status, result = request(method, path, payload, **kwargs)
        assert status == code, (status, result, method, path)
        return result

    log = data.parent / "management.log"
    with log.open("w") as output, subprocess.Popen(
        [binary, "serve", "--token-file", str(token_file), "--port", str(port), "--data-dir", str(data)],
        stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
    ) as host:
        try:
            for _ in range(100):
                try:
                    assert expect(200, "GET", "status") == {"state": "idle"}
                    break
                except ConnectionRefusedError:
                    if host.poll() is not None:
                        raise RuntimeError(log.read_text())
                    time.sleep(0.05)
            else:
                raise RuntimeError(log.read_text())

            listeners = subprocess.check_output(
                ["/usr/sbin/lsof", "-nP", "-a", "-p", str(host.pid), "-iTCP", "-sTCP:LISTEN"], text=True
            )
            assert "127.0.0.1:" + str(port) + " (LISTEN)" in listeners
            assert "*:" + str(port) not in listeners
            assert expect(401, "GET", "status", authorization=None)["code"] == "unauthorized"
            expect(401, "GET", "missing", authorization="a" * 64)
            token_file.chmod(0o644)
            bad_token = subprocess.run([binary, "mcp", "--token-file", str(token_file)],
                                       capture_output=True, text=True, timeout=10)
            token_file.chmod(0o600)
            assert bad_token.returncode != 0 and bad_token.stdout == "" and "0600" in bad_token.stderr
            assert token not in bad_token.stderr
            expect(404, "GET", "missing")
            assert expect(415, "POST", "sessions", {}, content_type="text/plain")["code"] == "unsupported_media_type"
            expect(400, "POST", "sessions", raw="{")
            assert expect(413, "POST", "sessions", raw=b"x" * 1_048_577)["code"] == "body_too_large"
            expect(413, "GET", "status", raw=b"x" * 1_048_577)
            expect(404, "POST", "sessions/resume", {"saveID": str(uuid.uuid4()), "provider": "deterministic"})
            assert expect(200, "GET", "status")["state"] == "idle"
            definition = json.loads(
                (Path(__file__).resolve().parents[1] / "docs/examples/signal-at-low-tide.json").read_text()
            )
            path = "campaigns/" + definition["id"]
            expect(400, "PUT", path, {**definition, "startingSceneID": "missing"})
            expect(400, "PUT", "campaigns/other-id", definition)
            expect(204, "PUT", path, definition)

            launch = {"provider": "deterministic", "definitionID": definition["id"], "language": "es"}
            with ThreadPoolExecutor(max_workers=2) as threads:
                results = list(threads.map(lambda _: request("POST", "sessions", launch), range(2)))
            assert sorted(status for status, _ in results) == [201, 409], results
            started = next(value["session"] for status, value in results if status == 201)
            session_path = "sessions/" + started["id"]
            save_id = started["campaignID"]
            assert expect(200, "GET", session_path + "/players") == {"pending": [], "admitted": []}
            for action in ("approve", "reject", "kick"):
                expect(404, "POST", f"{session_path}/players/{uuid.uuid4()}/{action}")
            expect(409, "PUT", path, definition)
            expect(409, "DELETE", path)
            expect(204, "POST", session_path + "/save")
            expect(204, "DELETE", session_path)
            assert expect(200, "GET", "status") == {"state": "idle"}
            expect(204, "DELETE", path)
            saves = expect(200, "GET", "campaigns")["saves"]
            assert [save["id"] for save in saves] == [save_id]

            resumed = expect(201, "POST", "sessions/resume", {"saveID": save_id, "provider": "deterministic"})["session"]
            assert resumed["campaignID"] == save_id and resumed["id"] != started["id"] and resumed["language"] == "es"
            expect(404, "DELETE", session_path)
            test_mcp(binary, token_file, port, resumed["id"])

            host.send_signal(signal.SIGTERM)
            assert host.wait(timeout=15) == 0, log.read_text()
            output.flush()
            assert "Session stopped" in log.read_text()
            assert token not in log.read_text()
        finally:
            if host.poll() is None:
                host.kill()
                host.wait()

    with running_host(binary, data, "resume", "--save", save_id):
        pass


def test_mcp(binary, token_file, port, session):
    with subprocess.Popen(
        [binary, "mcp", "--token-file", str(token_file), "--api-url", f"http://127.0.0.1:{port}"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    ) as bridge:
        def send(method, params=None, identifier=None):
            message = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                message["params"] = params
            if identifier is not None:
                message["id"] = identifier
            bridge.stdin.write(json.dumps(message) + "\n")
            bridge.stdin.flush()
            if identifier is None:
                return None
            assert select.select([bridge.stdout], [], [], 10)[0], method
            response = json.loads(bridge.stdout.readline())
            assert response["id"] == identifier and "result" in response, response
            return response["result"]

        try:
            send("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                "clientInfo": {"name": "realm-host-smoke", "version": "1"}}, 1)
            send("notifications/initialized")
            tools = {item["name"]: item for item in send("tools/list", {}, 2)["tools"]}
            assert len(tools) == 12 and tools["realm_status"]["annotations"]["readOnlyHint"]
            assert tools["realm_stop_session"]["annotations"]["destructiveHint"]
            status = send("tools/call", {"name": "realm_status", "arguments": {}}, 3)
            assert status["structuredContent"]["session"]["id"] == session
            args = {"name": "realm_checkpoint", "arguments": {"sessionID": session}}
            assert send("tools/call", args, 4)["structuredContent"] == {"ok": True}
            args["arguments"]["sessionID"] = str(uuid.uuid4())
            result = send("tools/call", args, 5)
            assert result["isError"] and result["structuredContent"]["code"] == "not_found"
            bridge.stdin.close()
            assert bridge.wait(timeout=10) == 0
            assert bridge.stdout.read() == ""
        finally:
            if bridge.poll() is None:
                bridge.kill()
                bridge.wait()


def main(binary):
    assert "realm-host resume" in subprocess.check_output([binary, "--help"], text=True)
    with tempfile.TemporaryDirectory(prefix="realm-host-smoke-") as temp:
        data = Path(temp)
        stop_after_start(binary, data, ["start", "--name", "CLI smoke"], signal.SIGTERM)
        save, = [path for path in data.iterdir() if path.is_dir()]
        assert str(uuid.UUID(save.name)).upper() == save.name
        snapshot = json.loads((save / "campaign-snapshot-v1.json").read_text())
        assert snapshot["state"]["party"]["players"] == []
        assert "CLI smoke" in subprocess.check_output(
            [binary, "campaigns", "list", "--data-dir", str(data)], text=True
        )
        # Existing host metadata predates definition IDs.
        settings_path = save / "host.json"
        legacy_settings = json.loads(settings_path.read_text())
        legacy_settings.pop("definitionID")
        settings_path.write_text(json.dumps(legacy_settings))
        stop_after_start(binary, data, ["resume", "--save", save.name], signal.SIGINT)
        resumed = json.loads((save / "campaign-snapshot-v1.json").read_text())["state"]
        for key in ("campaignID", "revision", "language", "rngState", "difficulty"):
            assert resumed[key] == snapshot["state"][key]
        assert resumed["party"]["players"] == []
        admin = subprocess.run(
            [binary, "resume", "--save", save.name, "--provider", "deterministic", "--data-dir", str(data)],
            input="help\nstatus\nplayers\nsave\nstop\n", capture_output=True, text=True, timeout=12, check=True,
        )
        assert "approve <player-id>" in admin.stdout
        assert "0 connected" in admin.stdout
        assert "Saved campaign checkpoint" in admin.stdout
        stop_with_open_admin_input(binary, data, save.name)
        custom_data = data / "custom"
        custom_data.mkdir()
        test_custom_campaigns(binary, custom_data)
        test_management(binary, data / "managed")
    print("CLI, management API, and MCP smoke tests passed.")


if __name__ == "__main__":
    main(sys.argv[1])
