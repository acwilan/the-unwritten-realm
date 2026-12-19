"""Optional real-process integration test.

Runs a full autonomous playtest with the real ``realm-host`` and two real
``realm-player`` processes using deterministic providers, then verifies the
transcript, report, and re-review path. Skipped when the binaries are not
available.
"""

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
BUILT_PLAYER = REPO_ROOT / ".build" / "realm-player" / "Build" / "Products" / "Debug" / "realm-player"

HOST_BINARY = shutil.which("realm-host")
PLAYER_BINARY = BUILT_PLAYER if BUILT_PLAYER.is_file() else shutil.which("realm-player")


@unittest.skipUnless(HOST_BINARY and PLAYER_BINARY, "realm-host and realm-player binaries not available")
class TestRealProcessIntegration(unittest.IsolatedAsyncioTestCase):
    async def test_deterministic_two_player_playtest(self):
        from realm_playtest.orchestrator import Orchestrator, RunConfig
        from realm_playtest.report import load_run
        from realm_playtest.orchestrator import review

        turns = int(os.environ.get("REALM_PLAYTEST_TURNS", "22"))
        run_id = f"integration-{uuid.uuid4().hex[:8]}"
        with tempfile.TemporaryDirectory() as tmp:
            config = RunConfig(
                run_id=run_id,
                campaign="bell-beneath-the-inn",
                dm_provider="deterministic",
                player_provider="scripted",
                critic_provider="rule-based",
                players=["explorer", "roleplayer"],
                language="en",
                max_turns=turns,
                output=tmp,
                host_executable=HOST_BINARY,
                player_executable=str(PLAYER_BINARY),
                player_timeout=60.0,
                no_progress_turns=1000,  # rely on max_turns for this smoke test
            )
            result = await Orchestrator(config).run()
            self.assertEqual(result["termination"], "max_turns")
            self.assertGreaterEqual(result["committed_turns"], turns)

            run_dir = Path(result["run_dir"])
            self.assertTrue((run_dir / "session.jsonl").is_file())
            self.assertTrue((run_dir / "report.md").is_file())
            self.assertTrue((run_dir / "findings.json").is_file())

            # Re-review the same transcript without replaying.
            reviewed = await review(run_dir, critic="rule-based")
            self.assertIn("findings", reviewed)

            run = load_run(run_dir)
            self.assertGreaterEqual(run.committed_turns(), turns)


if __name__ == "__main__":
    unittest.main()