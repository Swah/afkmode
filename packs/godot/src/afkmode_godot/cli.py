"""``afkmode-godot``: ``review`` (check provider), ``check-setup`` and the code map; also ``afkmode godot ...``."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from afkmode_core.config import ConfigError, load
from afkmode_core.registry import find_project

from . import engine, index, provider, queries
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


def _cmd_portable(args) -> int:
    from . import portable
    try:
        print(portable.write(Path(args.folder)))
    except OSError as error:
        print(f"afkmode godot: cannot write the copy: {error}", file=sys.stderr)
        return 2
    return 0


def _limit(value: str) -> int:
    if not value.isdigit() or not int(value):
        raise argparse.ArgumentTypeError("must be a positive number")
    return int(value)


def _cmd_query(args) -> int:
    """Run one code-map query against the up-to-date index and print it."""
    try:
        settings = index.load_settings(index.find_root(args.project))
        location = index.index_file(settings).relative_to(settings.root.resolve()).as_posix()
        data, lines = index.with_index(settings, lambda con, stats: args.query(con, stats, args, location),
                                       rebuild=getattr(args, "rebuild", False))
    except ConfigError as error:
        print(f"afkmode godot: {error}", file=sys.stderr)
        return 2
    try:
        from . import portable
        portable.refresh(settings)
    except (ConfigError, OSError) as error:  # the answer does not depend on it
        print(f"afkmode godot: the portable copy was not updated: {error}", file=sys.stderr)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    print(json.dumps(data, ensure_ascii=False, separators=(",", ":")) if args.json else "\n".join(lines))
    return 0


def _add_queries(sub) -> None:
    def add(name, summary, query, limited=True):
        p = sub.add_parser(name, help=summary, description=summary)
        p.add_argument("--project", help="project name or path (default: the project.godot above the current folder)")
        p.add_argument("--json", action="store_true", help="JSON instead of text")
        if limited:
            p.add_argument("--limit", type=_limit, help=f"most results to print (default: "
                           f"{queries.MAP_LIMIT if name == 'map' else queries.DEFAULT_LIMIT})")
        p.set_defaults(func=_cmd_query, query=query)
        return p

    p = add("map", "project overview: autoloads, scenes, and every script with its one-line responsibility",
            lambda con, stats, a, _: queries.project_map(con, a.limit, a.path, a.hierarchy, a.compact))
    p.add_argument("--path", metavar="PREFIX", help="only this folder, such as scripts/ui")
    p.add_argument("--hierarchy", action="store_true", help="group scripts by inheritance instead of folder")
    p.add_argument("--compact", action="store_true", help="leave out the responsibility lines")
    p = add("symbol", "find classes, autoloads, functions, signals, constants and exports by name",
            lambda con, stats, a, _: queries.symbol(con, a.name, a.limit))
    p.add_argument("name", help="full or partial name, or Class.member")
    p = add("callers", "every use of a function, class, signal or autoload member, in scripts and scenes",
            lambda con, stats, a, _: queries.callers(con, a.name, a.limit))
    p.add_argument("name", help="exact name, or Class.member")
    p = add("signals", "all signals with emitter and listener counts, or one signal's emitters and listeners",
            lambda con, stats, a, _: queries.signals(con, a.name, a.limit))
    p.add_argument("name", nargs="?", help="signal name, or Class.signal")
    p = add("deps", "what a script or scene extends, loads and uses, and what uses it",
            lambda con, stats, a, _: queries.deps(con, a.target, a.limit))
    p.add_argument("target", help="script or scene path, class_name or autoload")
    p = add("index", "index statistics; queries refresh the index themselves",
            lambda con, stats, a, location: queries.status(con, stats, location), limited=False)
    group = p.add_mutually_exclusive_group()
    group.add_argument("--status", action="store_true", help="print statistics (the default)")
    group.add_argument("--rebuild", action="store_true", help="drop the index and build it again")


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
    _add_queries(sub)
    p = sub.add_parser("portable", help="write a self-contained copy of the code map for a sandboxed agent")
    p.add_argument("folder", help="folder to create, or an earlier copy to update")
    p.set_defaults(func=_cmd_portable)
    parser.set_defaults(func=lambda a: (parser.print_help(sys.stderr), 2)[1])


def register(subparsers) -> None:
    add_subcommands(subparsers.add_parser("godot", help="Godot pack: review, check-setup, map, symbol, callers, signals, deps, index"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="afkmode-godot", description="afkmode Godot checks and code map.")
    add_subcommands(parser)
    args = parser.parse_args(argv)
    return int(args.func(args) or 0)


if __name__ == "__main__":
    sys.exit(main())
