"""``afkmode-godot review`` (check provider) and ``check-setup``; also ``afkmode godot ...``."""
from __future__ import annotations

import argparse
import json
import sys

from afkmode_core.config import ConfigError, load
from afkmode_core.registry import find_project

from . import engine, provider
from .settings import parse


def _rules(value: str) -> tuple[str, ...]:
    rules = tuple(r.strip() for r in value.split(",") if r.strip())
    unknown = [r for r in rules if r not in provider.RULES]
    if unknown or not rules:
        raise argparse.ArgumentTypeError(f"rules must be a comma list of {', '.join(provider.RULES)}")
    return rules


def _cmd_review(args) -> int:
    result, code = provider.run_provider(args.rules, args.input)
    print(json.dumps(result, ensure_ascii=True, sort_keys=True))
    return code


def _cmd_setup(args) -> int:
    try:
        project = find_project(args.project)
        if project is None:
            raise engine.SetupError("setup", "No project: use --project or run inside a project")
        settings = parse(load(project.root).section("godot"), project.root)
        version = engine.verify_engine(settings)
        imported = engine.import_ready(settings)
    except engine.SetupError as error:
        print(f"Godot setup error: {error.kind}: {error}")
        return 2
    except ConfigError as error:
        print(f"Godot setup error: {error}")
        return 2
    print(f"Godot {version} ready; project {'imported' if imported else 'NOT imported'}")
    return 0 if imported else 2


def add_subcommands(parser: argparse.ArgumentParser) -> None:
    sub = parser.add_subparsers(dest="godot_command", metavar="SUBCOMMAND")
    p = sub.add_parser("review", help="check provider: run the Godot rules for 'afkmode check' (reads AFKMODE_CHECK_INPUT)")
    p.add_argument("--rules", type=_rules, default=("resources", "parser"),
                   help="comma list of resources, parser, engine (default: resources,parser)")
    p.add_argument("--input", help="check input file (default: $AFKMODE_CHECK_INPUT)")
    p.set_defaults(func=_cmd_review)
    p = sub.add_parser("check-setup", help="verify the engine executable, version and import cache")
    p.add_argument("--project", help="project name or path")
    p.set_defaults(func=_cmd_setup)
    parser.set_defaults(func=lambda a: (parser.print_help(sys.stderr), 2)[1])


def register(subparsers) -> None:
    add_subcommands(subparsers.add_parser("godot", help="Godot pack: review, check-setup"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="afkmode-godot", description="afkmode Godot checks.")
    add_subcommands(parser)
    args = parser.parse_args(argv)
    return int(args.func(args) or 0)


if __name__ == "__main__":
    sys.exit(main())
