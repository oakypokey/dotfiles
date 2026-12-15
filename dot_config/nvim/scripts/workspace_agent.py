#!/usr/bin/env python3
"""Small provider-neutral agent event recorder for workspace.nvim."""

import fcntl
import json
import os
import re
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


def update(status=None, *, fresh=False, require_running=False, subagent=None, opencode=None, **fields):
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
        child_transcript = fields.pop("_child_transcript_path", None)
        if fresh or previous.get("run_id") != run_id:
            previous = {"run_id": run_id, "provider": provider,
                        "id": os.environ.get("NVIM_WORKSPACE_AGENT_ID", provider),
                        "name": os.environ.get("NVIM_WORKSPACE_AGENT_NAME"),
                        "window": os.environ.get("NVIM_WORKSPACE_AGENT_WINDOW"),
                        "tmux_session": os.environ.get("NVIM_WORKSPACE_AGENT_TMUX_SESSION"),
                        "sequence": 0}
        next_state = dict(previous)
        if fields.get("event") == "SessionStart" and fields.get("session_id") != previous.get("session_id"):
            for key in ("title", "transcript_path", "subagents", "turn_id"):
                next_state.pop(key, None)
        next_state.update(fields)
        if status is not None:
            next_state["status"] = status
        if subagent:
            agent_id, agent_type, agent_status, parent_id = subagent
            children = dict(previous.get("subagents") or {})
            child = dict(children.get(agent_id) or {})
            child["type"] = agent_type or child.get("type") or "subagent"
            child["status"] = agent_status or child.get("status") or "starting"
            child["parent_id"] = parent_id or child.get("parent_id")
            # Provider transcript paths are metadata only; transcript content is never read here.
            transcript = child_transcript
            if isinstance(transcript, str) and os.path.isabs(transcript) and len(transcript) <= 4096:
                child["transcript_path"] = transcript
            children[agent_id] = child
            child["updated_at"] = int(time.time())
            next_state["subagents"] = children
        if opencode:
            apply_opencode_event(next_state, *opencode)
        if next_state == previous:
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


def editor_snapshot():
    command = os.environ.get("NVIM_WORKSPACE_EDITOR_COMMAND")
    if not command:
        return ""
    try:
        result = subprocess.run([*json.loads(command), "--snapshot"], check=True, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=0.9)
        return result.stdout.strip()
    except (subprocess.SubprocessError, OSError, TypeError, ValueError):
        return ""


def codex_rollout_id(path):
    if not isinstance(path, str) or not os.path.isabs(path):
        return None
    root = os.path.realpath(os.path.join(os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"), "sessions"))
    path = os.path.realpath(path)
    if os.path.commonpath((root, path)) != root:
        return None
    match = re.fullmatch(
        r"rollout-.+?-(?P<id>[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl",
        os.path.basename(path),
    )
    return match["id"] if match else None


def codex_rollout_parent(path, agent_id):
    """Read only the bounded session metadata record from a validated child rollout."""
    if codex_rollout_id(path) != agent_id:
        return None
    try:
        if not os.path.isfile(path):
            return None
        with open(path, "rb") as handle:
            first_line = handle.readline(65537)
        if len(first_line) > 65536 or not first_line.endswith(b"\n"):
            return None
        record = json.loads(first_line)
        if not isinstance(record, dict) or record.get("type") != "session_meta":
            return None
        payload = record.get("payload")
        if not isinstance(payload, dict) or payload.get("id") != agent_id:
            return None
        parent = payload.get("parent_thread_id")
        if not parent:
            source = payload.get("source")
            subagent = source.get("subagent") if isinstance(source, dict) else None
            spawn = subagent.get("thread_spawn") if isinstance(subagent, dict) else None
            parent = spawn.get("parent_thread_id") if isinstance(spawn, dict) else None
        if (isinstance(parent, str) and parent != agent_id
                and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", parent)):
            return parent
    except (OSError, UnicodeError, ValueError, TypeError):
        pass
    return None


def hook():
    try:
        payload = json.load(sys.stdin)
        event = payload.get("hook_event_name")
        provider = os.environ.get("NVIM_WORKSPACE_AGENT_PROVIDER")
        agent_id = payload.get("agent_id")
        if not isinstance(agent_id, str) or not (1 <= len(agent_id) <= 128):
            agent_id = None
        if event in ("SubagentStart", "SubagentStop") and agent_id:
            agent_type = payload.get("agent_type")
            if not isinstance(agent_type, str) or len(agent_type) > 64:
                agent_type = None
            parent_id = payload.get("parent_agent_id")
            if not isinstance(parent_id, str) or len(parent_id) > 128:
                parent_id = None
            transcript = payload.get("agent_transcript_path")
            if provider == "codex" and event == "SubagentStart":
                # Codex 0.174.0 supplies the child's rollout as transcript_path on start.
                if not transcript and codex_rollout_id(payload.get("transcript_path")) == agent_id:
                    transcript = payload["transcript_path"]
                if not parent_id:
                    parent_id = codex_rollout_parent(transcript, agent_id)
            elif provider == "codex" and event == "SubagentStop" and not parent_id:
                # Codex resolves transcript_path from the immediate parent on SubagentStop.
                parent_id = codex_rollout_id(payload.get("transcript_path"))
            update(require_running=True, subagent=(
                agent_id, agent_type,
                "working" if event == "SubagentStart" else "turn_finished",
                parent_id,
            ), _child_transcript_path=transcript)
            if provider == "codex" and event == "SubagentStop":
                print("{}")
            return
        if event == "SessionEnd" and agent_id:
            update(require_running=True, subagent=(agent_id, None, "inactive", None))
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
            transcript = payload.get("agent_transcript_path")
            if provider == "codex" and codex_rollout_id(payload.get("transcript_path")) == agent_id:
                transcript = payload["transcript_path"]
            update(require_running=True, subagent=(agent_id, None, status, None),
                   _child_transcript_path=transcript)
        elif status:
            fields = {"running": True, "event": event}
            for key in ("session_id", "turn_id"):
                value = payload.get(key)
                if isinstance(value, str) and len(value) <= 128:
                    fields[key] = value
            title = payload.get("session_title") or payload.get("session_name")
            if isinstance(title, str) and title.strip() and len(title) <= 200:
                fields["title"] = title.strip()
            transcript = payload.get("transcript_path")
            if isinstance(transcript, str) and os.path.isabs(transcript) and len(transcript) <= 4096:
                fields["transcript_path"] = transcript
            update(status, require_running=True, **fields)
        if event == "UserPromptSubmit" and os.environ.get("NVIM_WORKSPACE_AGENT_PROVIDER") in ("claude", "codex"):
            snapshot = editor_snapshot()
            if snapshot:
                print(json.dumps({"hookSpecificOutput": {
                    "hookEventName": event,
                    "additionalContext": snapshot,
                }}))
    except (AttributeError, KeyError, OSError, TypeError, ValueError):
        # Status reporting must never block or change an agent turn.
        pass


def apply_opencode_event(state, session_id, parent_id, agent_type, status, event, title):
    root_id = state.get("session_id")
    children = dict(state.get("subagents") or {})
    pending = dict(state.get("_opencode_pending") or {})

    def reaches_root(child_id, parent):
        if not root_id or child_id == root_id:
            return False
        seen = {child_id}
        while parent != root_id:
            if not isinstance(parent, str) or parent in seen:
                return False
            seen.add(parent)
            ancestor = children.get(parent)
            if not isinstance(ancestor, dict):
                return False
            parent = ancestor.get("parent_id")
        return True

    if parent_id:
        if session_id == parent_id or session_id == root_id:
            return
        old = children.get(session_id) or pending.get(session_id) or {}
        child = {
            "parent_id": parent_id,
            "type": agent_type or old.get("type", "subagent"),
            "status": status or old.get("status", "starting"),
        }
        if reaches_root(session_id, parent_id):
            children[session_id] = child
            pending.pop(session_id, None)
        elif len(pending) < 256 or session_id in pending:
            pending[session_id] = child
    elif session_id == root_id or (root_id is None and event == "session.created"):
        root_id = session_id
        state.update(session_id=session_id, event=event)
        if title:
            state["title"] = title
        if status:
            state["status"] = status
    elif status and session_id in children and reaches_root(session_id, children[session_id].get("parent_id")):
        children[session_id] = dict(children[session_id], status=status)
    elif status and session_id in pending:
        pending[session_id] = dict(pending[session_id], status=status)
    else:
        return

    # A child may arrive before its parent. Only proven chains are published.
    while pending:
        ready = {
            child_id: child for child_id, child in pending.items()
            if reaches_root(child_id, child.get("parent_id"))
        }
        if not ready:
            break
        for child_id, child in ready.items():
            # A previous promotion in this batch may change the path.
            if reaches_root(child_id, child.get("parent_id")):
                children[child_id] = pending.pop(child_id)

    if children:
        state["subagents"] = children
    if pending:
        state["_opencode_pending"] = pending
    else:
        state.pop("_opencode_pending", None)


def opencode_event():
    try:
        payload = json.load(sys.stdin)
        event = payload.get("type")
        properties = payload.get("properties") or {}
        if not isinstance(properties, dict):
            return
        if event in ("session.created", "session.updated", "session.deleted"):
            info = properties.get("info") or {}
            if not isinstance(info, dict):
                return
            session_id = info.get("id")
            parent_id = info.get("parentID")
            if not isinstance(session_id, str) or not 0 < len(session_id) <= 128:
                return
            if parent_id is not None and (not isinstance(parent_id, str) or not 0 < len(parent_id) <= 128):
                return
            agent_type = info.get("agent")
            if not isinstance(agent_type, str) or len(agent_type) > 64:
                agent_type = None
            title = info.get("title")
            if not (event == "session.updated" and isinstance(title, str) and title.strip()
                    and len(title) <= 200 and not re.fullmatch(r"New session - \d{4}-\d\d-\d\dT.*", title)):
                title = None
            status = {"session.created": "idle", "session.deleted": "inactive"}.get(event)
            if parent_id and event == "session.created":
                status = None
            update(require_running=True, opencode=(session_id, parent_id, agent_type, status, event,
                                                    title.strip() if title else None))
            return
        session_id = properties.get("sessionID")
        if not isinstance(session_id, str) or not 0 < len(session_id) <= 128:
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
        update(require_running=True, opencode=(session_id, None, None, status, event, None))
    except (KeyError, OSError, ValueError, TypeError):
        pass


def cleanup_agent_session():
    session = os.environ.get("NVIM_WORKSPACE_AGENT_TMUX_SESSION")
    socket = os.environ.get("NVIM_WORKSPACE_TMUX_SOCKET")
    agent_id = os.environ.get("NVIM_WORKSPACE_AGENT_ID")
    workspace_id = os.environ.get("NVIM_WORKSPACE_ID")
    path = os.environ.get("NVIM_WORKSPACE_PATH")
    if not all((session, socket, agent_id, workspace_id, path)):
        return
    try:
        result = subprocess.run(
            ["tmux", "-L", socket, "list-sessions", "-F",
             "#{session_name}\t#{session_id}\t#{@workspace_id}\t#{@workspace_agent_owner}\t#{@workspace_path}"],
            capture_output=True, text=True, timeout=1, check=True)
        session_id = next((fields[1] for fields in (
            line.split("\t") for line in result.stdout.splitlines())
            if len(fields) == 5 and fields[0] == session and fields[2:] == [workspace_id, agent_id, path]), None)
        if not session_id:
            return
        subprocess.run(["tmux", "-L", socket, "kill-session", "-t", session_id],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1, check=False)
    except (OSError, subprocess.SubprocessError):
        pass


def run(argv):
    if not argv:
        raise ValueError("missing agent command")
    update("starting", fresh=True, running=True, pid=os.getpid(),
           origin=os.environ.get("NVIM_WORKSPACE_AGENT_ORIGIN", "tmux"), event="launch")
    try:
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
    finally:
        cleanup_agent_session()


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
