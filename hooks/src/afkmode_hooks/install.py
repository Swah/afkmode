"""Install, remove and inspect afkmode hook registrations for Claude Code and Codex.

Registration shapes follow the clients' own formats:

* Claude Code: ``.claude/settings.json``, ``hooks.<Event>[]`` groups with ``command`` plus ``args``.
* Codex: ``.codex/hooks.json``, ``hooks.<Event>[]`` groups with a single ``command`` string.

An entry is ours when its command is the bare ``afkmode`` (or ``afkmode-hook``) command.
Nothing else in the files is touched.
"""
from __future__ import annotations

import copy
import json
from pathlib import Path
from typing import Any

from afkmode_core import config as core_config
from afkmode_core.config import ConfigError
from afkmode_core.registry import find_project

from . import handlers

CLIENT_FILES = {"claude": (".claude", "settings.json"), "codex": (".codex", "hooks.json")}
TIMEOUT_MARGIN = 30
PERMISSION_TIMEOUT = 5
EVENT_ORDER = ("SessionStart", "Stop", "PermissionRequest", "PermissionDenied", "PostToolUse")
PERMISSION_EVENTS = {"claude": ("PermissionRequest", "PermissionDenied", "PostToolUse"),
                     "codex": ("PermissionRequest", "PostToolUse")}
OBSERVED_TOOLS = ("Read", "Glob", "Grep")


def is_own_hook(hook: Any) -> bool:
    if not isinstance(hook, dict):
        return False
    command = hook.get("command")
    if not isinstance(command, str):
        return False
    command = command.strip()
    if command in ("afkmode", "afkmode-hook"):
        args = hook.get("args")
        return command == "afkmode-hook" or (isinstance(args, list) and args[:1] == ["hook"])
    return command.startswith("afkmode hook ") or command.startswith("afkmode-hook ")


def _hook(client: str, event: str, timeout: int) -> dict[str, Any]:
    if client == "claude":
        return {"type": "command", "command": "afkmode",
                "args": ["hook", event, "--client", "claude"], "timeout": timeout}
    return {"type": "command", "command": f"afkmode hook {event} --client codex", "timeout": timeout}


def desired_groups(client: str, settings: dict[str, Any], all_events: bool = False) -> dict[str, dict[str, Any]]:
    """Event name to the group this tool wants installed for the client."""
    def timeout(section: str, default: int) -> int:
        try:
            return int(float((settings.get(section) or {}).get("timeout_seconds", default))) + TIMEOUT_MARGIN
        except (TypeError, ValueError):
            return default + TIMEOUT_MARGIN

    wanted: dict[str, dict[str, Any]] = {}
    if all_events or (settings.get("session_start") or {}).get("commands"):
        wanted["SessionStart"] = {"hooks": [_hook(client, "SessionStart", timeout("session_start", 45))]}
    if all_events or (settings.get("stop") or {}).get("commands"):
        wanted["Stop"] = {"hooks": [_hook(client, "Stop", timeout("stop", 300))]}
    recovery = settings.get("permission_recovery") or {}
    if all_events or recovery.get("enabled"):
        tools = [str(t) for t in (recovery.get("tools") or ["Bash", "PowerShell"])]
        for event in PERMISSION_EVENTS[client]:
            matcher = "|".join(tools + (list(OBSERVED_TOOLS) if event == "PostToolUse" else []))
            wanted[event] = {"matcher": matcher, "hooks": [_hook(client, event, PERMISSION_TIMEOUT)]}
    return wanted


def _read_json(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8-sig") or "{}")
    except ValueError as exc:
        raise ConfigError(f"{path} is not valid JSON ({exc}); fix it before installing hooks") from exc
    if not isinstance(data, dict):
        raise ConfigError(f"{path}: top level must be an object")
    return data


def _is_own_group(group: Any) -> bool:
    hooks = group.get("hooks") if isinstance(group, dict) else None
    return isinstance(hooks, list) and bool(hooks) and all(is_own_hook(h) for h in hooks)


def _strip_own(group: Any) -> Any:
    """Remove our hooks from a mixed group; leave it untouched if it has none of ours."""
    if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
        return group
    kept = [h for h in group["hooks"] if not is_own_hook(h)]
    if len(kept) == len(group["hooks"]):
        return group
    return {**group, "hooks": kept}


def sync(data: dict[str, Any], wanted: dict[str, dict[str, Any]]) -> dict[str, Any]:
    """Return data with our entries made to match ``wanted`` (and removed where not wanted)."""
    out = copy.deepcopy(data)
    hooks = out.get("hooks")
    if hooks is not None and not isinstance(hooks, dict):
        raise ConfigError("'hooks' must be an object")
    hooks = hooks if isinstance(hooks, dict) else {}
    for event in list(hooks):
        groups = hooks[event]
        if not isinstance(groups, list):
            continue
        want = wanted.get(event)
        result: list[Any] = []
        placed = False
        for group in groups:
            if _is_own_group(group):
                if want is not None and not placed:
                    result.append(want)
                    placed = True
                continue
            stripped = _strip_own(group)
            if stripped is not group and not stripped["hooks"]:
                continue
            result.append(stripped)
        if want is not None and not placed:
            result.append(want)
        if result:
            hooks[event] = result
        else:
            del hooks[event]
    for event, want in wanted.items():
        if event not in hooks:
            hooks[event] = [want]
    if hooks or ("hooks" in data and not data["hooks"]):
        out["hooks"] = hooks
    else:
        out.pop("hooks", None)
    return out


def _dump(data: dict[str, Any]) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def _resolve(project_arg: str | None):
    project = find_project(project_arg)
    if project is None:
        raise ConfigError("no project found; run inside a project work tree or pass --project NAME|PATH")
    return project


def _clients(choice: str) -> list[str]:
    return list(handlers.CLIENTS) if choice == "all" else [choice]


def _target(root: Path, client: str) -> Path:
    folder, name = CLIENT_FILES[client]
    return root / folder / name


def _settings_for(root: Path) -> dict[str, Any]:
    return handlers.hooks_settings(core_config.load(root))


def _apply(path: Path, old: dict[str, Any], new: dict[str, Any], dry_run: bool, label: str) -> str:
    if new == old:
        return f"{label}: {path} unchanged"
    if new == {}:
        if not dry_run:
            path.unlink()
        return f"{label}: {path} {'would be removed' if dry_run else 'removed'} (nothing else in it)"
    text = _dump(new)
    if dry_run:
        return f"{label}: {path} would be updated\n{text.rstrip()}"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return f"{label}: {path} updated"


def run_install(project_arg, client_choice, dry_run, all_events) -> int:
    project = _resolve(project_arg)
    settings = _settings_for(project.root)
    for client in _clients(client_choice):
        path = _target(project.root, client)
        data = _read_json(path)
        new = sync(data, desired_groups(client, settings, all_events))
        print(_apply(path, data, new, dry_run, client))
    return 0


def run_uninstall(project_arg, client_choice, dry_run) -> int:
    project = _resolve(project_arg)
    for client in _clients(client_choice):
        path = _target(project.root, client)
        if not path.exists():
            print(f"{client}: {path} not present")
            continue
        data = _read_json(path)
        new = sync(data, {})
        print(_apply(path, data, new, dry_run, client))
    return 0


def status(project_root: Path, client: str, settings: dict[str, Any]) -> dict[str, Any]:
    path = _target(project_root, client)
    data = _read_json(path)
    wanted = desired_groups(client, settings)
    installed: dict[str, list[Any]] = {}
    for event, groups in (data.get("hooks") or {}).items():
        own = [g for g in groups if isinstance(groups, list) and _is_own_group(g)]
        if own:
            installed[event] = own
    events = {}
    for event in EVENT_ORDER:
        have, want = installed.get(event), wanted.get(event)
        if have and want:
            events[event] = "installed" if have == [want] else "outdated"
        elif have:
            events[event] = "installed (not configured; install would remove it)"
        elif want:
            events[event] = "missing (configured; run install)"
    return {"file": str(path), "exists": path.exists(), "events": events}


def run_status(project_arg, client_choice, as_json) -> int:
    project = _resolve(project_arg)
    settings = _settings_for(project.root)
    report = {client: status(project.root, client, settings) for client in _clients(client_choice)}
    if as_json:
        print(json.dumps(report, indent=2))
        return 0
    for client, info in report.items():
        print(f"{client}: {info['file']} ({'present' if info['exists'] else 'absent'})")
        for event, state in info["events"].items():
            print(f"  {event}: {state}")
        if not info["events"]:
            print("  no afkmode entries and none configured")
    return 0
