import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[1] / "dot_config/nvim/scripts/workspace_agent.py"


class WorkspaceAgentTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="workspace-agent-test-")
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "codex.json"
        self.env = dict(os.environ)
        self.env.update({
            "NVIM_WORKSPACE_AGENT_STATE": str(self.path),
            "NVIM_WORKSPACE_AGENT_RUN_ID": "run-one",
            "NVIM_WORKSPACE_AGENT_PROVIDER": "codex",
        })

    def state(self):
        return json.loads(self.path.read_text(encoding="utf-8"))

    def hook(self, event, **fields):
        payload = {"hook_event_name": event, "session_id": "session-one", **fields}
        return subprocess.run(
            [sys.executable, str(SCRIPT), "hook"],
            input=json.dumps(payload), text=True, env=self.env, check=True,
        )

    def test_lifecycle_and_no_prompt_storage(self):
        runner = subprocess.Popen(
            [sys.executable, str(SCRIPT), "run", "--", sys.executable, "-c", "import time; time.sleep(1.5)"],
            env=self.env,
        )
        self.addCleanup(lambda: runner.poll() is None and runner.terminate())
        deadline = time.monotonic() + 2
        while not self.path.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(self.state()["status"], "starting")
        self.hook("SessionStart")
        self.assertEqual(self.state()["status"], "idle")
        self.hook("UserPromptSubmit", prompt="private prompt text", turn_id="turn-one")
        self.assertEqual(self.state()["status"], "working")
        self.assertNotIn("private prompt text", self.path.read_text(encoding="utf-8"))
        self.hook("PermissionRequest")
        self.assertEqual(self.state()["status"], "awaiting_permission")
        self.hook("PostToolUse")
        self.assertEqual(self.state()["status"], "working")
        self.hook("Stop")
        self.assertEqual(self.state()["status"], "turn_finished")
        self.assertEqual(runner.wait(timeout=3), 0)
        self.assertEqual(self.state()["status"], "turn_finished")
        self.assertFalse(self.state()["running"])
        sequence = self.state()["sequence"]
        self.hook("UserPromptSubmit", prompt="late event")
        self.assertEqual(self.state()["sequence"], sequence)

    def test_concurrent_updates_and_stale_run(self):
        # Initialize a running record without launching an external agent.
        import importlib.util
        spec = importlib.util.spec_from_file_location("workspace_agent_test_module", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(os.environ, {key: self.env[key] for key in (
                "NVIM_WORKSPACE_AGENT_STATE", "NVIM_WORKSPACE_AGENT_RUN_ID", "NVIM_WORKSPACE_AGENT_PROVIDER"
            )}):
            module.update("starting", fresh=True, running=True)

        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(lambda number: self.hook("UserPromptSubmit", turn_id=f"turn-{number}"), range(12)))
        self.assertEqual(self.state()["status"], "working")
        self.assertEqual(self.state()["sequence"], 13)
        stale_env = dict(self.env, NVIM_WORKSPACE_AGENT_RUN_ID="old-run")
        subprocess.run([sys.executable, str(SCRIPT), "hook"], input=json.dumps({
            "hook_event_name": "Stop"
        }), text=True, env=stale_env, check=True)
        self.assertEqual(self.state()["sequence"], 13)


if __name__ == "__main__":
    unittest.main()
