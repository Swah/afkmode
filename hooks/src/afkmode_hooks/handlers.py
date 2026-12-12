"""Hook event handlers and the dispatcher. Answers in the client's own output format."""
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import yaml

from afkmode_core import config as core_config
from afkmode_core.registry import find_project

from . import DEFAULTS_FILE, permission, runner, state

CLIENTS = ("claude", "codex")
BLOCKING_LIMIT = 8
ADVISORY_LIMIT = 4
EVENTS = ("SessionStart", "Stop", "PermissionRequest", "PermissionDenied", "PostToolUse")


def _defaults() -> dict[str, Any]:
    try:
        return yaml.safe_load(DEFAULTS_FILE.read_text(encoding="utf-8")).get("hooks", {})
    except (OSError, yaml.YAMLError, AttributeError):
        return {}


def hooks_settings(cfg: core_config.ResolvedConfig | None) -> dict[str, Any]:
    return core_config.deep_merge(_defaults(), cfg.section("hooks") if cfg else {})


def opted_out(settings: dict[str, Any], env: dict[str, str] | None = None) -> bool:
    env = os.environ if env is None else env
    names = settings.get("opt_out_env") or []
    if isinstance(names, str):
        names = [names]
    return any(env.get(str(n), "") not in ("", "0") for n in names)


def detect_client(payload: dict[str, Any], env: dict[str, str] | None = None) -> str:
    env = os.environ if env is None else env
    if payload.get("turn_id") is not None:
        return "codex"
    if env.get("CLAUDE_PROJECT_DIR") or env.get("CLAUDECODE"):
        return "claude"
    if any(key.startswith("CODEX_") for key in env):
        return "codex"
    return "claude"


def _project(payload: dict[str, Any], env: dict[str, str]):
    candidates = []
    if env.get("CLAUDE_PROJECT_DIR"):
        candidates.append(env["CLAUDE_PROJECT_DIR"])
    if isinstance(payload.get("cwd"), str) and payload["cwd"]:
        candidates.append(payload["cwd"])
    candidates.append(os.getcwd())
    for cwd in candidates:
        if os.path.isdir(cwd):
            project = find_project(cwd=cwd)
            if project:
                return project
    return None


def _values(payload: dict[str, Any], client: str, root: Path) -> dict[str, str]:
    return {
        "session_id": str(payload.get("session_id") or ""),
        "project_root": str(root),
        "client": client,
        "transcript_path": str(payload.get("transcript_path") or ""),
    }


def _timeout(section: dict[str, Any], default: float) -> float:
    try:
        return float(section.get("timeout_seconds", default))
    except (TypeError, ValueError):
        return default


def _commands(section: dict[str, Any]) -> list[list[str]]:
    commands = section.get("commands") or []
    return commands if isinstance(commands, list) else []


def _message(text: str) -> dict[str, Any]:
    return {"systemMessage": text} if text else {}


def handle_session_start(payload, client, root, settings) -> dict[str, Any]:
    section = settings.get("session_start") or {}
    commands = _commands(section)
    if not commands:
        return {}
    outcomes = runner.run_commands(commands, _values(payload, client, root), str(root), _timeout(section, 45),
                                   {"AFKMODE_CLIENT": client, "AFKMODE_HOOK_EVENT": "SessionStart",
                                    "AFKMODE_SESSION_ID": str(payload.get("session_id") or "")},
                                   expect_findings=False)
    return _message(runner.format_errors(outcomes))


def handle_stop(payload, client, root, settings) -> dict[str, Any]:
    section = settings.get("stop") or {}
    commands = _commands(section)
    if not commands:
        return {}
    outcomes = runner.run_commands(commands, _values(payload, client, root), str(root), _timeout(section, 300),
                                   {"AFKMODE_CLIENT": client, "AFKMODE_HOOK_EVENT": "Stop",
                                    "AFKMODE_SESSION_ID": str(payload.get("session_id") or "")})
    blocking, advisory = runner.split_findings(outcomes)
    errors = runner.format_errors(outcomes)
    session_id = str(payload.get("session_id") or "")
    path = state.session_path(client, session_id) if session_id else None
    if not blocking:
        if path and path.exists():
            state.write(path, {})  # a clean result ends any previous block
        parts = []
        if advisory:
            parts.append("afkmode: advisory findings\n" + runner.format_findings(advisory, ADVISORY_LIMIT))
        if errors:
            parts.append(errors)
        return _message("\n".join(parts))

    # Loop guard: the continuation after a block (stop_hook_active, same turn id, or the identical
    # finding set already blocked with no clean or changed result in between) only reports.
    key = runner.findings_key(blocking)
    turn = str(payload.get("turn_id") or "")
    last = state.read(path).get("last_block") if path else None
    last = last if isinstance(last, dict) else {}
    active = bool(payload.get("stop_hook_active"))
    repeat = bool(last) and (last.get("key") == key or (turn and last.get("turn") == turn))
    block_once = bool(section.get("block_once", True))
    listing = runner.format_findings(blocking, BLOCKING_LIMIT)
    if not active and not (block_once and repeat):
        if path:
            state.write(path, {"last_block": {"key": key, "turn": turn}})
            state.prune(path.parent)
        reason = f"afkmode: {len(blocking)} blocking finding(s). Repair them, then finish.\n{listing}"
        if advisory:
            reason += "\nAdvisory:\n" + runner.format_findings(advisory, ADVISORY_LIMIT)
        if errors:
            reason += "\n" + errors
        return {"decision": "block", "reason": reason}
    text = f"afkmode: {len(blocking)} blocking finding(s) still unresolved after the repair pass; not blocking again.\n{listing}"
    if errors:
        text += "\n" + errors
    return _message(text)


def handle_permission(payload, client, root, settings) -> dict[str, Any]:
    section = settings.get("permission_recovery") or {}
    if not section.get("enabled"):
        return {}
    return permission.handle(payload, str(root), section)


def dispatch(event: str, client: str | None, stdin_text: str, env: dict[str, str] | None = None) -> dict[str, Any]:
    """Compute the answer for one hook call. Never raises."""
    env = dict(os.environ) if env is None else env
    try:
        if event not in EVENTS:
            return {}
        try:
            payload: Any = json.loads(stdin_text.lstrip(chr(0xFEFF)) or "{}")
        except ValueError:
            payload = None
        if not isinstance(payload, dict):
            if event in ("SessionStart", "Stop"):
                return {"systemMessage": f"afkmode hooks: the {event} payload is not a JSON object; skipped."}
            return {}  # permission events stay quiet: no decision keeps the normal flow
        client = client or detect_client(payload, env)
        project = _project(payload, env)
        if project is None:
            return {}
        cfg = core_config.load(project.root)
        settings = hooks_settings(cfg)
        if opted_out(settings, env):
            return {}
        if event == "SessionStart":
            return handle_session_start(payload, client, project.root, settings)
        if event == "Stop":
            return handle_stop(payload, client, project.root, settings)
        payload["hook_event_name"] = event
        return handle_permission(payload, client, project.root, settings)
    except Exception as exc:  # a hook must never take the session down
        return {"systemMessage": f"afkmode hooks: {event} handler failed ({type(exc).__name__}); continuing without it."}
