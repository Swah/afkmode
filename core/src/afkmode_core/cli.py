"""The ``afkmode`` command. Other tools add subcommands via the ``afkmode.commands`` entry point group."""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from importlib import metadata

import yaml

from . import __version__
from .config import ConfigError, load
from .platform import hidden_subprocess_kwargs
from .registry import find_project, registry

REPO_URL = "https://github.com/Swah/afkmode"
TOOL_FOLDERS = {"check": "check", "hooks": "hooks", "talk": "point-and-talk", "point-and-talk": "point-and-talk", "godot": "packs/godot",
                "desk": "triage-desk"}


def _command_entry_points():
    return metadata.entry_points(group="afkmode.commands")


def _cmd_config(args) -> int:
    project = find_project(args.project)
    cfg = load(project.root if project else None)
    data = cfg.section(args.section) if args.section else cfg.data
    if args.json:
        print(json.dumps(data, indent=2, ensure_ascii=False, default=str))
    else:
        print(yaml.safe_dump(data, sort_keys=False, allow_unicode=True), end="")
    if args.explain:
        print(f"project: {project.name + ' ' + str(project.root) if project else '(none)'}", file=sys.stderr)
        for src in cfg.sources:
            print(f"source [{src.layer}]: {src.path}", file=sys.stderr)
    return 0


def _cmd_projects(args) -> int:
    reg = registry()
    if args.json:
        print(json.dumps({name: str(path) for name, path in reg.items()}, indent=2))
    else:
        for name, path in reg.items():
            print(f"{name}\t{path}")
    return 0


def _cmd_version(args) -> int:
    print(__version__)
    return 0


def install_command(tools: list[str], source: str = "git") -> list[str]:
    for tool in tools:
        if tool != "queue" and tool not in TOOL_FOLDERS:
            raise ConfigError(f"unknown tool '{tool}' (choose from: queue, {', '.join(TOOL_FOLDERS)})")
    if source == "git":
        def spec(name, folder):
            return f"{name} @ git+{REPO_URL}#subdirectory={folder}"
    elif source.startswith("path:") and len(source) > 5:
        base = source[5:].rstrip("/\\")

        def spec(name, folder):
            return f"{base}/{folder}"
    else:
        raise ConfigError("--source must be 'git' or 'path:DIR'")
    cmd = ["uv", "tool", "install", "--reinstall"]
    cmd.append(spec("afkmode-core", "core"))
    for tool in tools:
        if tool in TOOL_FOLDERS:
            cmd += ["--with", spec("afkmode-" + TOOL_FOLDERS[tool].split("/")[-1], TOOL_FOLDERS[tool])]
    return cmd


def _cmd_install(args) -> int:
    tools = list(dict.fromkeys(args.tools))
    cmd = install_command(tools, args.source)
    if "queue" in tools:
        print("queue is a PowerShell folder (Windows PowerShell 5.1 compatible), not a Python package: clone "
              f"{REPO_URL} and set queue.Engine.Checkout to that clone in machine.yml (the machine layer).")
    if args.dry_run:
        print(" ".join(f'"{c}"' if " " in c else c for c in cmd))
        return 0
    return subprocess.run(cmd, check=False, **hidden_subprocess_kwargs()).returncode


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="afkmode", description="afkmode: let coding agents keep working while you are away.")
    sub = parser.add_subparsers(dest="command", metavar="COMMAND")

    p = sub.add_parser("config", help="print the merged configuration")
    p.add_argument("--project", help="project name or path")
    p.add_argument("--section", help="print only this top-level section")
    p.add_argument("--json", action="store_true", help="JSON instead of YAML")
    p.add_argument("--explain", action="store_true", help="list contributing files on stderr")
    p.set_defaults(func=_cmd_config)

    p = sub.add_parser("projects", help="list registered projects")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=_cmd_projects)

    p = sub.add_parser("version", help="print the version")
    p.set_defaults(func=_cmd_version)

    p = sub.add_parser("install", help="install afkmode tools with uv")
    p.add_argument("tools", nargs="+", metavar="TOOL", help="queue, check, hooks, talk, desk, godot")
    p.add_argument("--dry-run", action="store_true", help="print the command instead of running it")
    p.add_argument("--source", default="git", help="'git' (default) or 'path:DIR' (a local checkout)")
    p.set_defaults(func=_cmd_install)

    for ep in _command_entry_points():
        try:
            ep.load()(sub)
        except Exception as exc:
            print(f"afkmode: command plugin '{ep.name}' failed to load: {exc}", file=sys.stderr)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    func = getattr(args, "func", None)
    if func is None:
        parser.print_help(sys.stderr)
        return 2
    try:
        rc = func(args)
    except ConfigError as exc:
        print(f"afkmode: {exc}", file=sys.stderr)
        return 2
    return 0 if rc is None else int(rc)


if __name__ == "__main__":
    sys.exit(main())
