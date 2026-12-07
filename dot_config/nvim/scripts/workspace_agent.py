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


def update(status, *, fresh=False, require_running=False, **fields):
    if status not in STATUSES:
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
            previous = {"run_id": run_id, "provider": provider, "sequence": 0}
        next_state = dict(previous)
        next_state.update(fields)
        next_state["status"] = status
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
        elif status:
            fields = {"running": True, "event": event}
            for key in ("session_id", "turn_id"):
                value = payload.get(key)
                if isinstance(value, str) and len(value) <= 128:
                    fields[key] = value
            update(status, require_running=True, **fields)
    except (KeyError, OSError, ValueError):
        # Status reporting must never block or change an agent turn.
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
    elif mode == "emit" and len(sys.argv) == 3:
        update(sys.argv[2], require_running=True, running=True, event="provider")
    elif mode == "run":
        return run(sys.argv[3:] if len(sys.argv) > 2 and sys.argv[2] == "--" else sys.argv[2:])
    else:
        raise ValueError("usage: workspace_agent.py hook|emit STATUS|run -- COMMAND")
    return 0


if __name__ == "__main__":
    sys.exit(main())
