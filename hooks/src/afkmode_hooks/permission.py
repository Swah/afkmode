"""Permission recovery: decline the first few consecutive shell permission requests with a nudge.

Port of a PowerShell hook. It only declines; it never approves anything. State holds counters and
command hashes only.
"""
from __future__ import annotations

import os
import time
from typing import Any

from . import state

WINDOW_SECONDS = 600
LOCK_WAIT_SECONDS = 1.0
LOCK_STALE_SECONDS = 10
HANDLED = ("PermissionRequest", "PermissionDenied", "PostToolUse")
RETRY_REASON = "Classifier unavailable"
MESSAGE = (
    "This command needed a permission prompt and may have a simpler equivalent. Try a native tool "
    "(Read, Glob, Grep, Edit, Write) or one simple, scoped command per call instead of a chained one, "
    "with the same effects. Do not repeat this command, bypass a deny or sandbox restriction, or change "
    "the operation. If authorization is needed, ask normally."
)


class _Lock:
    def __init__(self, path):
        self.path = path
        self.held = False

    def __enter__(self):
        deadline = time.monotonic() + LOCK_WAIT_SECONDS
        while True:
            try:
                os.close(os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY))
                self.held = True
                return self
            except FileExistsError:
                try:
                    if time.time() - os.stat(self.path).st_mtime > LOCK_STALE_SECONDS:
                        os.unlink(self.path)
                        continue
                except OSError:
                    pass
            except OSError:
                return self
            if time.monotonic() >= deadline:
                return self
            time.sleep(0.02)

    def __exit__(self, *exc):
        if self.held:
            try:
                os.unlink(self.path)
            except OSError:
                pass


def _fresh(now: int) -> dict[str, Any]:
    return {"started": now, "count": 0, "total": 0, "hashes": [], "autoRetry": 0}


def _load(path, now: int) -> dict[str, Any]:
    old = state.read(path)
    try:
        started = int(old["started"])
        if now - started < WINDOW_SECONDS:
            return {"started": started, "count": int(old.get("count", 0)), "total": int(old.get("total", 0)),
                    "hashes": [str(h) for h in old.get("hashes", [])], "autoRetry": int(old.get("autoRetry", 0))}
    except (KeyError, TypeError, ValueError):
        pass
    return _fresh(now)


def handle(payload: dict[str, Any], project_root: str, settings: dict[str, Any], now: int | None = None) -> dict[str, Any]:
    """Return the hook output for a PermissionRequest, PermissionDenied or PostToolUse payload ({} = no decision)."""
    event = payload.get("hook_event_name")
    session_id = payload.get("session_id")
    if not session_id or event not in HANDLED:
        return {}
    now = int(time.time()) if now is None else now
    declines = max(int(settings.get("declines", 2)), 0)
    total_cap = max(declines * 3, 1)
    tools = settings.get("tools") or []
    key = state.digest(os.path.normcase(os.path.abspath(project_root)).lower() + "\n" + str(session_id))
    directory = state.folder("permission")
    path = directory / (key + ".json")
    output: dict[str, Any] = {}
    with _Lock(str(path) + ".lock") as lock:
        if not lock.held:
            return {}
        current = _load(path, now)
        if event == "PostToolUse":
            if current["count"] > 0:
                current["count"] = 0
                current["hashes"] = []
        elif event == "PermissionDenied":
            if payload.get("reason") != RETRY_REASON or current["autoRetry"] >= 1:
                return {}
            current["autoRetry"] += 1
            output = {"hookSpecificOutput": {"hookEventName": "PermissionDenied", "retry": True}}
        else:
            tool = payload.get("tool_name")
            if tool and tools and tool not in tools:
                return {}
            tool_input = payload.get("tool_input")
            command = str(tool_input.get("command", "")) if isinstance(tool_input, dict) else ""
            command = command.strip()
            if not command:
                return {}
            digest = state.digest(command)
            if current["count"] >= declines or current["total"] >= total_cap or digest in current["hashes"]:
                return {}
            current["count"] += 1
            current["total"] += 1
            current["hashes"].append(digest)
            output = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                             "decision": {"behavior": "deny", "interrupt": False, "message": MESSAGE}}}
        state.write(path, current)
    state.prune(directory)
    return output
