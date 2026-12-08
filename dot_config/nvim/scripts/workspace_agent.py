#!/usr/bin/env python3
"""Small provider-neutral agent event recorder for workspace.nvim."""

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time


STATUSES = {
    "starting", "idle", "working", "awaiting_permission", "turn_finished",
    "inactive", "error", "disconnected",
}


def context():
    return (
        os.environ["NVIM_WORKSPACE_AGENT_STATE"],
        os.environ["NVIM_WORKSPACE_AGENT_RUN_ID"],
        os.environ["NVIM_WORKSPACE_AGENT_PROVIDER"],
    )


def update(status=None, *, fresh=False, require_running=False, subagent=None, **fields):
    if status is not None and status not in STATUSES:
        raise ValueError("invalid agent status")
    path, run_id, provider = context()
    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    lock_fd = os.open(path + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        try:
            with open(path, encoding="utf-8") as handle:
                previous = json.load(handle)
        except (FileNotFoundError, ValueError):
            previous = {}
        if not fresh and previous.get("run_id") != run_id:
            return
        if require_running and not previous.get("running"):
            return
        if fresh or previous.get("run_id") != run_id:
            previous = {"run_id": run_id, "provider": provider,
                        "id": os.environ.get("NVIM_WORKSPACE_AGENT_ID", provider),
                        "name": os.environ.get("NVIM_WORKSPACE_AGENT_NAME"),
                        "window": os.environ.get("NVIM_WORKSPACE_AGENT_WINDOW"),
                        "sequence": 0}
        next_state = dict(previous)
        next_state.update(fields)
        if status is not None:
            next_state["status"] = status
        if subagent:
            agent_id, agent_type, agent_status, parent_id = subagent
            children = dict(previous.get("subagents") or {})
            children[agent_id] = {
                "type": agent_type,
                "status": agent_status,
                "parent_id": parent_id,
                "updated_at": int(time.time()),
            }
            next_state["subagents"] = children
        if all(next_state.get(key) == previous.get(key) for key in next_state if key != "sequence"):
            return
        next_state["sequence"] = previous.get("sequence", 0) + 1
        next_state["updated_at"] = int(time.time())
        fd, temporary = tempfile.mkstemp(prefix=".agent-", dir=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(next_state, handle, separators=(",", ":"))
                handle.write("\n")
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    finally:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)


def hook():
    try:
        payload = json.load(sys.stdin)
        event = payload.get("hook_event_name")
        agent_id = payload.get("agent_id")
        if not isinstance(agent_id, str) or not (1 <= len(agent_id) <= 128):
            agent_id = None
        if event in ("SubagentStart", "SubagentStop") and agent_id:
            agent_type = payload.get("agent_type")
            if not isinstance(agent_type, str) or len(agent_type) > 64:
                agent_type = "subagent"
            parent_id = payload.get("parent_agent_id")
            if not isinstance(parent_id, str) or len(parent_id) > 128:
                parent_id = None
            update(require_running=True, subagent=(
                agent_id, agent_type,
                "working" if event == "SubagentStart" else "turn_finished",
                parent_id,
            ))
            return
        if event == "SessionEnd" and agent_id:
            update(require_running=True, subagent=(agent_id, "subagent", "inactive", None))
            return
        status = {
            "SessionStart": "idle",
            "UserPromptSubmit": "working",
            "PermissionRequest": "awaiting_permission",
            "PostToolUse": "working",
            "Stop": "turn_finished",
            "Interrupt": "idle",
        }.get(event)
        if event == "SessionEnd":
            path, _, _ = context()
            try:
                with open(path, encoding="utf-8") as handle:
                    previous = json.load(handle)
                status = "turn_finished" if previous.get("status") == "turn_finished" else "inactive"
            except (FileNotFoundError, ValueError):
                status = "inactive"
            update(status, require_running=True, running=False, event=event)
        elif status and agent_id:
            path, _, _ = context()
            try:
                with open(path, encoding="utf-8") as handle:
                    current = json.load(handle).get("subagents", {}).get(agent_id, {})
            except (FileNotFoundError, ValueError):
                current = {}
            agent_type = current.get("type", "subagent")
            parent_id = current.get("parent_id")
            update(require_running=True, subagent=(agent_id, agent_type, status, parent_id))
        elif status:
            fields = {"running": True, "event": event}
            for key in ("session_id", "turn_id"):
                value = payload.get(key)
                if isinstance(value, str) and len(value) <= 128:
                    fields[key] = value
            update(status, require_running=True, **fields)
    except (AttributeError, KeyError, OSError, TypeError, ValueError):
        # Status reporting must never block or change an agent turn.
        pass


def opencode_event():
    try:
        payload = json.load(sys.stdin)
        event = payload.get("type")
        properties = payload.get("properties") or {}
        if not isinstance(properties, dict):
            return
        path, _, _ = context()
        try:
            with open(path, encoding="utf-8") as handle:
                previous = json.load(handle)
        except (FileNotFoundError, ValueError):
            previous = {}
        children = previous.get("subagents") or {}
        if event == "session.created":
            info = properties.get("info") or {}
            session_id = info.get("id")
            parent_id = info.get("parentID")
            if not isinstance(session_id, str) or len(session_id) > 128:
                return
            if isinstance(parent_id, str) and 0 < len(parent_id) <= 128:
                agent_type = info.get("agent")
                if not isinstance(agent_type, str) or len(agent_type) > 64:
                    agent_type = "subagent"
                update(require_running=True, subagent=(session_id, agent_type, "starting", parent_id))
            else:
                update("idle", require_running=True, session_id=session_id, event=event)
            return
        session_id = properties.get("sessionID")
        if not isinstance(session_id, str) or len(session_id) > 128:
            return
        status = {
            "session.idle": "turn_finished",
            "session.error": "error",
            "session.deleted": "inactive",
            "permission.asked": "awaiting_permission",
        }.get(event)
        if event == "session.status":
            state = properties.get("status") or {}
            status = "turn_finished" if state.get("type") == "idle" else "working"
        if not status:
            return
        if session_id in children:
            child = children[session_id]
            update(require_running=True, subagent=(
                session_id, child.get("type", "subagent"), status, child.get("parent_id"),
            ))
        elif previous.get("session_id") in (None, session_id):
            update(status, require_running=True, session_id=session_id, event=event)
    except (KeyError, OSError, ValueError, TypeError):
        pass


def run(argv):
    if not argv:
        raise ValueError("missing agent command")
    update("starting", fresh=True, running=True, pid=os.getpid(),
           origin=os.environ.get("NVIM_WORKSPACE_AGENT_ORIGIN", "tmux"), event="launch")
    try:
        code = subprocess.call(argv)
    except OSError:
        update("error", running=False, event="launch_failed")
        raise
    path, _, _ = context()
    try:
        with open(path, encoding="utf-8") as handle:
            previous = json.load(handle)
    except (FileNotFoundError, ValueError):
        previous = {}
    status = "error" if code else ("turn_finished" if previous.get("status") == "turn_finished" else "inactive")
    update(status, running=False, event="exit", exit_code=code)
    return code


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "hook":
        hook()
    elif mode == "opencode-event":
        opencode_event()
    elif mode == "emit" and len(sys.argv) == 3:
        update(sys.argv[2], require_running=True, running=True, event="provider")
    elif mode == "run":
        return run(sys.argv[3:] if len(sys.argv) > 2 and sys.argv[2] == "--" else sys.argv[2:])
    else:
        raise ValueError("usage: workspace_agent.py hook|emit STATUS|run -- COMMAND")
    return 0


if __name__ == "__main__":
    sys.exit(main())
