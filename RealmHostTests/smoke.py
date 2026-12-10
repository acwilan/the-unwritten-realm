"""Smoke-test the standalone process with the deterministic provider."""

import json
from pathlib import Path
import signal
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
    print("CLI smoke passed (start, SIGTERM, list, resume, SIGINT, and interactive commands).")


if __name__ == "__main__":
    main(sys.argv[1])
