import concurrent.futures
import json
import os
from pathlib import Path
import shutil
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

    def opencode(self, event, properties):
        subprocess.run(
            [sys.executable, str(SCRIPT), "opencode-event"],
            input=json.dumps({"type": event, "properties": properties}),
            text=True, env=self.env, check=True,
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
        self.hook("SubagentStart", agent_id="agent-123", agent_type="Explore",
                  prompt="private subagent prompt")
        self.assertEqual(self.state()["subagents"]["agent-123"]["status"], "working")
        self.assertEqual(self.state()["subagents"]["agent-123"]["type"], "Explore")
        self.assertNotIn("private subagent prompt", self.path.read_text(encoding="utf-8"))
        self.hook("SubagentStop", agent_id="agent-123", agent_type="Explore",
                  last_assistant_message="private answer")
        self.assertEqual(self.state()["subagents"]["agent-123"]["status"], "turn_finished")
        self.assertNotIn("private answer", self.path.read_text(encoding="utf-8"))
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

    def test_opencode_child_session_tree(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("workspace_agent_opencode_test", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(os.environ, self.env):
            module.update("starting", fresh=True, running=True)
        self.opencode("session.created", {"info": {"id": "root", "title": "private prompt"}})
        self.opencode("session.status", {"sessionID": "root", "status": {"type": "busy"}})
        self.assertEqual(self.state()["status"], "working")
        self.opencode("session.created", {"info": {
            "id": "child-one", "parentID": "root", "agent": "explore", "title": "private subagent prompt",
        }})
        self.opencode("session.created", {"info": {
            "id": "grandchild", "parentID": "child-one", "agent": "review",
        }})
        self.opencode("session.status", {"sessionID": "child-one", "status": {"type": "busy"}})
        self.opencode("session.idle", {"sessionID": "child-one"})
        self.assertEqual(self.state()["subagents"]["child-one"]["status"], "turn_finished")
        self.assertEqual(self.state()["subagents"]["grandchild"]["parent_id"], "child-one")
        self.assertNotIn("private", self.path.read_text(encoding="utf-8"))

    @unittest.skipUnless(shutil.which("node"), "Node.js is required for the OpenCode plugin test")
    def test_opencode_plugin_forwards_events(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("workspace_agent_plugin_test", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(os.environ, self.env):
            module.update("starting", fresh=True, running=True)
        plugin = SCRIPT.with_name("opencode-workspace-plugin.js")
        env = dict(self.env, NVIM_WORKSPACE_AGENT_SCRIPT=str(SCRIPT),
                   NVIM_WORKSPACE_AGENT_PYTHON=sys.executable)
        code = ("const {WorkspaceAgent}=await import(process.argv[1]); "
                "const plugin=await WorkspaceAgent(); "
                "await plugin.event({event:{type:'session.created',"
                "properties:{info:{id:'plugin-root',title:'private title'}}}})")
        subprocess.run(["node", "--input-type=module", "-e", code, plugin.as_uri()],
                       env=env, check=True)
        deadline = time.monotonic() + 2
        while self.state().get("session_id") != "plugin-root" and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertEqual(self.state()["session_id"], "plugin-root")
        self.assertNotIn("private title", self.path.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
