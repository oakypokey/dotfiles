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

    def test_opencode_requires_ancestry_to_managed_root(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("workspace_agent_ancestry_test", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(os.environ, self.env):
            module.update("starting", fresh=True, running=True)
        self.opencode("session.status", {"sessionID": "ses_foreign_root", "status": {"type": "busy"}})
        self.opencode("session.updated", {"info": {"id": "ses_foreign_root", "title": "Foreign rename"}})
        self.assertNotIn("session_id", self.state())
        self.opencode("session.created", {"info": {"id": "ses_managed_root"}})
        self.opencode("session.created", {"info": {
            "id": "ses_foreign_child", "parentID": "ses_foreign_root", "agent": "explore"}})
        self.assertNotIn("ses_foreign_child", self.state().get("subagents", {}))
        self.opencode("session.created", {"info": {
            "id": "ses_grandchild", "parentID": "ses_known_child", "agent": "review"}})
        self.assertNotIn("ses_grandchild", self.state().get("subagents", {}))
        self.opencode("session.created", {"info": {
            "id": "ses_known_child", "parentID": "ses_managed_root", "agent": "explore"}})
        state = self.state()
        self.assertEqual(state["subagents"]["ses_known_child"]["parent_id"], "ses_managed_root")
        self.assertEqual(state["subagents"]["ses_grandchild"]["parent_id"], "ses_known_child")
        self.assertNotIn("ses_foreign_child", state["subagents"])
        self.opencode("session.created", {"info": {
            "id": "ses_cycle_a", "parentID": "ses_cycle_b", "agent": "explore"}})
        self.opencode("session.created", {"info": {
            "id": "ses_cycle_b", "parentID": "ses_cycle_a", "agent": "review"}})
        state = self.state()
        self.assertNotIn("ses_cycle_a", state["subagents"])
        self.assertNotIn("ses_cycle_b", state["subagents"])

    def test_titles_are_explicit_root_metadata_and_children_retain_partial_updates(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("workspace_agent_title_test", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with mock.patch.dict(os.environ, self.env):
            module.update("starting", fresh=True, running=True)
        self.opencode("session.created", {"info": {"id": "root"}})
        self.opencode("session.created", {"info": {
            "id": "child", "parentID": "root", "agent": "explore", "title": "prompt leak"}})
        self.opencode("session.updated", {"info": {"id": "unrelated", "title": "wrong root"}})
        self.assertNotIn("title", self.state())
        self.opencode("session.updated", {"info": {"id": "root", "title": "Renamed"}})
        self.assertEqual(self.state()["title"], "Renamed")
        self.opencode("session.status", {"sessionID": "child", "status": {"type": "busy"}})
        self.opencode("session.updated", {"info": {"id": "child", "parentID": "root"}})
        child = self.state()["subagents"]["child"]
        self.assertEqual(child["type"], "explore")
        self.assertEqual(child["status"], "working")
        self.assertEqual(child["parent_id"], "root")
        self.assertNotIn("prompt leak", self.path.read_text(encoding="utf-8"))

    def test_hook_records_transcript_path_metadata_without_payload_text(self):
        transcript = "/tmp/provider-session.jsonl"
        self.path.write_text(json.dumps({"run_id": "run-one", "provider": "claude",
            "running": True, "sequence": 0, "subagents": {}}), encoding="utf-8")
        self.hook("SubagentStart", agent_id="child", agent_type="Explore",
                  agent_transcript_path=transcript, prompt="private")
        child = self.state()["subagents"]["child"]
        self.assertEqual(child["transcript_path"], transcript)
        self.assertNotIn("private", self.path.read_text(encoding="utf-8"))

    def test_codex_subagent_stop_uses_immediate_parent_rollout(self):
        self.path.write_text(json.dumps({"run_id": "run-one", "provider": "codex",
            "running": True, "sequence": 0}), encoding="utf-8")
        parent = "a0000000-0000-0000-0000-000000000001"
        child = "a0000000-0000-0000-0000-000000000002"
        self.env["CODEX_HOME"] = self.temporary.name
        sessions = Path(self.temporary.name) / "sessions"
        prefix = "rollout-2026-01-01T00-00-00-"
        self.hook("SubagentStop", agent_id=child,
                  transcript_path=str(sessions / f"{prefix}{parent}.jsonl"),
                  agent_transcript_path=str(sessions / f"{prefix}{child}.jsonl"))
        stopped = self.state()["subagents"][child]
        self.assertEqual(stopped["parent_id"], parent)
        self.assertEqual(stopped["transcript_path"], str(sessions / f"{prefix}{child}.jsonl"))

    def test_codex_subagent_start_uses_matching_rollout_and_prefers_explicit_path(self):
        self.path.write_text(json.dumps({"run_id": "run-one", "provider": "codex",
            "running": True, "sequence": 0}), encoding="utf-8")
        parent = "a0000000-0000-0000-0000-000000000001"
        child = "a0000000-0000-0000-0000-000000000002"
        wrong_child = "a0000000-0000-0000-0000-000000000003"
        self.env["CODEX_HOME"] = self.temporary.name
        sessions = Path(self.temporary.name) / "sessions"
        prefix = "rollout-2026-01-01T00-00-00-"
        child_rollout = str(sessions / f"{prefix}{child}.jsonl")
        Path(child_rollout).parent.mkdir(parents=True, exist_ok=True)
        Path(child_rollout).write_text(json.dumps({"type": "session_meta", "payload": {
            "id": child,
            "source": {"subagent": {"thread_spawn": {"parent_thread_id": parent}}},
        }}) + "\n", encoding="utf-8")
        self.hook("SubagentStart", agent_id=child, transcript_path=child_rollout)
        started = self.state()["subagents"][child]
        self.assertEqual(started["transcript_path"], child_rollout)
        self.assertEqual(started["parent_id"], parent)

        self.hook("SubagentStart", agent_id=wrong_child,
                  transcript_path=child_rollout)
        self.assertNotIn("transcript_path", self.state()["subagents"][wrong_child])

        explicit = str(sessions / "explicit-child.jsonl")
        self.hook("SubagentStart", agent_id=child, transcript_path=child_rollout,
                  agent_transcript_path=explicit, parent_agent_id="explicit-parent")
        child_state = self.state()["subagents"][child]
        self.assertEqual(child_state["transcript_path"], explicit)
        self.assertEqual(child_state["parent_id"], "explicit-parent")

    @unittest.skipUnless(shutil.which("node"), "Node.js is required for the OpenCode plugin test")
    def test_opencode_editor_request_context_fails_open(self):
        plugin = SCRIPT.with_name("opencode-workspace-plugin.js")
        code = """
const { WorkspaceAgent } = await import(process.argv[1])
const plugin = await WorkspaceAgent()
const transform = plugin['experimental.chat.system.transform']
const withEditor = { system: ['existing'] }
await transform({}, withEditor)
if (withEditor.system.join(',') !== 'existing,file metadata') process.exit(1)
process.env.NVIM_WORKSPACE_EDITOR_COMMAND = JSON.stringify(['/missing-editor'])
const withoutEditor = { system: ['existing'] }
await transform({}, withoutEditor)
if (withoutEditor.system.join(',') !== 'existing') process.exit(2)
"""
        env = dict(self.env, NVIM_WORKSPACE_EDITOR_COMMAND=json.dumps(
            [sys.executable, "-c", "print('file metadata')"],
        ))
        subprocess.run(["node", "--input-type=module", "-e", code, plugin.as_uri()],
                       env=env, check=True)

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
                "properties:{info:{id:'plugin-root',title:'private title'}}}}); "
                "await plugin.event({event:{type:'session.updated',"
                "properties:{info:{id:'plugin-root',title:'New name'}}}})")
        subprocess.run(["node", "--input-type=module", "-e", code, plugin.as_uri()],
                       env=env, check=True)
        deadline = time.monotonic() + 2
        while self.state().get("session_id") != "plugin-root" and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertEqual(self.state()["session_id"], "plugin-root")
        self.assertEqual(self.state()["title"], "New name")
        self.assertNotIn("private title", self.path.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
