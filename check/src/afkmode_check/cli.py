"""``afkmode check ...`` (registered through the ``afkmode.commands`` entry point) and ``afkmode-check``."""
from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

from afkmode_core.config import ConfigError, load
from afkmode_core.registry import find_project

from . import runner, settings as settings_mod, state
from .gitutil import store
from .model import CheckError, error_report


def _context(args):
    project = find_project(args.project)
    if project is None:
        raise CheckError("setup", "No project: use --project, AFKMODE_PROJECT or run inside a project with .afkmode/config.yml")
    cfg = load(project.root)
    return runner.real_root(project.root), settings_mod.parse(cfg.section("check"))


def _emit(args, report: dict) -> None:
    if getattr(args, "json", False):
        print(json.dumps(report, ensure_ascii=True, sort_keys=True))
        return
    status = report["status"]
    if status == "error":
        print(f"Check error: {report.get('kind', 'setup')}: {report.get('message', '')}")
    else:
        names = ", ".join(f"{c['name']}={c['status']}" for c in report.get("checks", [])) or "no checks configured"
        print(f"Check {status} in {report.get('seconds', 0)}s ({names})")
    for f in report.get("findings", []):
        print(runner.diagnostic(f))
    if report.get("debt"):
        print(f"{len(report['debt'])} finding(s) existed at the baseline (debt, not blocking)")


def _guard(args, func) -> int:
    try:
        report = func()
    except (CheckError, ConfigError, OSError, ValueError, KeyError, TypeError) as error:
        report = error_report(error)
    _emit(args, report)
    return runner.exit_code(report)


def _cmd_snapshot(args) -> int:
    def go():
        root, settings = _context(args)
        result = runner.capture_session(root, settings, args.session, refresh=args.refresh)
        return dict(result, status="captured", check="all", findings=[])
    args.json = True  # the snapshot command always prints JSON
    return _guard(args, go)


def _cmd_forget(args) -> int:
    """Delete one session's snapshot and latest report (a host that is done with the session)."""
    def go():
        # No settings and no checkout needed: the folder a task is done with may already be gone.
        if not args.project:
            raise CheckError("setup", "forget needs --project")
        folder = state.session_dir(Path(args.project).expanduser().resolve(), args.session)
        existed = folder.is_dir()
        if existed:
            shutil.rmtree(folder, ignore_errors=True)
        return {"schema": "afkmode.findings/1", "status": "forgotten", "check": "all", "findings": [], "existed": existed}
    args.json = True
    return _guard(args, go)


def _cmd_run(args) -> int:
    def go():
        if sum(bool(x) for x in (args.session, args.base, args.full)) != 1:
            raise CheckError("setup", "Choose exactly one of --session, --base or --full")
        root, settings = _context(args)
        report = runner.run_checks(root, settings, base=args.base, session=args.session, full=args.full)
        if args.session:
            store(state.session_dir(root, args.session) / "latest.json", report)
        return report
    return _guard(args, go)


def _cmd_list(args) -> int:
    try:
        _root, settings = _context(args)
    except (CheckError, ConfigError) as error:
        print(f"Check error: {error}", file=sys.stderr)
        return 2
    rows = [{"name": c.name, "command": list(c.command), "paths": list(c.paths),
             "timeout_seconds": c.timeout_seconds, "debt": c.debt, "cache": c.cache} for c in settings.checks]
    if args.json:
        print(json.dumps({"checks": rows}, indent=2))
    else:
        for row in rows:
            print(f"{row['name']}\t{' '.join(row['command'])}")
    return 0


def add_subcommands(parser: argparse.ArgumentParser) -> None:
    sub = parser.add_subparsers(dest="check_command", metavar="SUBCOMMAND")
    p = sub.add_parser("snapshot", help="capture the work tree as the baseline of a session (prints JSON)")
    p.add_argument("--session", required=True, help="session identifier")
    p.add_argument("--project", help="project name or path")
    p.add_argument("--refresh", action="store_true", help="replace an existing snapshot of this session")
    p.set_defaults(func=_cmd_snapshot)

    p = sub.add_parser("forget", help="delete a session's snapshot (prints JSON)")
    p.add_argument("--session", required=True, help="session identifier")
    p.add_argument("--project", help="project name or path")
    p.set_defaults(func=_cmd_forget)

    p = sub.add_parser("run", help="run the declared checks and report findings (exit 0 passed, 1 blocked, 2 error)")
    p.add_argument("--session", help="compare with this session's snapshot")
    p.add_argument("--base", help="compare with this commit (also covers staged, unstaged and untracked work)")
    p.add_argument("--full", action="store_true", help="audit every file; nothing is debt")
    p.add_argument("--json", action="store_true", help="machine-readable output (afkmode.findings/1)")
    p.add_argument("--project", help="project name or path")
    p.set_defaults(func=_cmd_run)

    p = sub.add_parser("list", help="list the declared checks")
    p.add_argument("--json", action="store_true")
    p.add_argument("--project", help="project name or path")
    p.set_defaults(func=_cmd_list)
    parser.set_defaults(func=lambda a: (parser.print_help(sys.stderr), 2)[1])


def register(subparsers) -> None:
    """Entry point for the ``afkmode.commands`` group."""
    add_subcommands(subparsers.add_parser("check", help="changed-code checks: snapshot, run, list"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="afkmode-check", description="afkmode changed-code checks.")
    add_subcommands(parser)
    args = parser.parse_args(argv)
    return int(args.func(args) or 0)


if __name__ == "__main__":
    sys.exit(main())
