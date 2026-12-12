"""Command line: ``afkmode hook``, ``afkmode hooks`` and the standalone ``afkmode-hook``."""
from __future__ import annotations

import argparse
import json
import sys

from afkmode_core.config import ConfigError

from . import handlers, install


def _read_stdin() -> str:
    try:
        return sys.stdin.buffer.read().decode("utf-8", errors="replace")
    except Exception:
        return ""


def _run_hook(event: str, client: str | None) -> int:
    answer = handlers.dispatch(event, client, _read_stdin())
    print(json.dumps(answer, ensure_ascii=True))
    return 0


def _cmd_hook(args) -> int:
    return _run_hook(args.event, args.client)


def _cmd_install(args) -> int:
    return install.run_install(args.project, args.client, args.dry_run, args.all_events)


def _cmd_uninstall(args) -> int:
    return install.run_uninstall(args.project, args.client, args.dry_run)


def _cmd_status(args) -> int:
    return install.run_status(args.project, args.client, args.json)


def _add_hook_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("event", help="SessionStart, Stop, PermissionRequest, PermissionDenied or PostToolUse")
    p.add_argument("--client", choices=handlers.CLIENTS, help="claude or codex (auto-detected if omitted)")


def register(sub) -> None:
    """Entry point for the ``afkmode.commands`` group."""
    p = sub.add_parser("hook", help="handle one hook event (payload JSON on stdin)")
    _add_hook_args(p)
    p.set_defaults(func=_cmd_hook)

    hooks = sub.add_parser("hooks", help="install or inspect hook registrations")
    hsub = hooks.add_subparsers(dest="hooks_command", metavar="ACTION", required=True)
    for name, func, text in (("install", _cmd_install, "merge afkmode hook entries into client settings"),
                             ("uninstall", _cmd_uninstall, "remove afkmode hook entries"),
                             ("status", _cmd_status, "show what is installed")):
        q = hsub.add_parser(name, help=text)
        q.add_argument("--client", choices=("claude", "codex", "all"), default="all")
        q.add_argument("--project", help="project name or path (default: the current git work tree)")
        if name != "status":
            q.add_argument("--dry-run", action="store_true", help="show what would change without writing")
        if name == "install":
            q.add_argument("--all-events", action="store_true", help="install every event, even without configured work")
        if name == "status":
            q.add_argument("--json", action="store_true")
        q.set_defaults(func=func)


class _Quiet(argparse.ArgumentParser):
    def error(self, message):  # a bad invocation must not look like a blocking hook failure
        raise ValueError(message)


def hook_main(argv: list[str] | None = None) -> int:
    parser = _Quiet(prog="afkmode-hook", description="Handle one Claude Code or Codex hook event.")
    _add_hook_args(parser)
    try:
        args = parser.parse_args(argv)
    except ValueError as exc:
        print(json.dumps({"systemMessage": f"afkmode-hook: {exc}"}))
        return 0
    return _run_hook(args.event, args.client)


if __name__ == "__main__":
    sys.exit(hook_main())
