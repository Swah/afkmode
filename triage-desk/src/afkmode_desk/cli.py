"""Command line: ``afkmode desk <command>`` (through the ``afkmode.commands`` entry point) and ``afkmode-desk``."""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

from . import SKILL_DIR, __version__
from . import decisions as dec
from . import desks
from .contract import SetError, load_set


def _configured_ui() -> str | None:
    """``desk.ui`` from the afkmode configuration of the project around the current folder, if any."""
    try:
        from afkmode_core.config import load
        from afkmode_core.registry import find_project
        project = find_project(None)
        ui = (load(project.root if project else None).section("desk") or {}).get("ui")
        if ui and project and not desks.NAME_RE.match(str(ui)):
            ui = str((Path(project.root) / ui).resolve())
        return ui
    except Exception:
        return None


def _load(path: str):
    try:
        return load_set(path)
    except SetError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return None


def cmd_serve(a) -> int:
    from .server import PortTaken, serve
    s = _load(a.set)
    if s is None:
        return 2
    try:
        desk = desks.resolve(a.ui or _configured_ui())
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    try:
        return serve(s.path, desk, port=a.port, open_page=not a.no_open,
                     decisions_path=Path(a.decisions).resolve() if a.decisions else None)
    except PortTaken as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


def cmd_list(a) -> int:
    for d in desks.available():
        print(f"{d.name}\t{d.version}\t{d.description}")
    return 0


def cmd_report(a) -> int:
    s = _load(a.set)
    if s is None:
        return 2
    path = Path(a.decisions).resolve() if a.decisions else s.decisions_path
    try:
        data = dec.load(path, s.id)
    except (ValueError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    from .report import report
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stdout.write(report(s, data) + "\n")
    return 0


def cmd_check(a) -> int:
    s = _load(a.set)
    if s is None:
        return 1
    for w in s.warnings:
        print(f"warning: {w}")
    missing = [f"{i['id']}: frame {f['file']} is not in the frames folder" for i in s.data["items"]
               for f in i["frames"] if not (s.frames_dir / f["file"]).is_file()]
    for m in missing:
        print(f"warning: {m}")
    try:
        dec.load(s.decisions_path, s.id)
    except (ValueError, OSError) as exc:
        print(f"error: decisions: {exc}")
        return 1
    print(f"ok: set {s.id}, {len(s.data['items'])} item(s), {len(s.data['pool'])} in the pool; decisions to "
          f"{s.decisions_path}")
    return 0


def cmd_contract(a) -> int:
    """The contract (docs/contract.md), so an agent writing a set reads the version installed."""
    from . import CONTRACT_FILE
    path = CONTRACT_FILE if CONTRACT_FILE.is_file() else Path(__file__).resolve().parents[2] / "docs" / "contract.md"
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stdout.write(path.read_text(encoding="utf-8"))
    return 0


def cmd_skill_path(a) -> int:
    folder = SKILL_DIR if (SKILL_DIR / "SKILL.md").is_file() else \
        Path(__file__).resolve().parents[2] / "skills" / "triage-desk"
    print(folder)
    return 0


def add_commands(sub) -> None:
    p = sub.add_parser("serve", help="serve a triage set on 127.0.0.1 and open its page")
    p.add_argument("set", help="the triage set (afkmode.desk/1 JSON)")
    p.add_argument("--ui", help="the desk: a name from `afkmode desk list` or a folder with an index.html "
                                "(default: desk.ui from the config, else classic)")
    p.add_argument("--port", type=int, default=0, help="the port on 127.0.0.1; 0 (default) picks a free one. "
                                                       "A port already in use is refused")
    p.add_argument("--no-open", action="store_true", help="do not open the page in the browser")
    p.add_argument("--decisions", help="write the decisions here instead of where the set says")
    p.set_defaults(func=cmd_serve)
    p = sub.add_parser("list", help="the desks available, with a line each")
    p.set_defaults(func=cmd_list)
    p = sub.add_parser("report", help="the owner's choices as Markdown, for an agent")
    p.add_argument("set")
    p.add_argument("--decisions", help="read the decisions from here instead of where the set says")
    p.set_defaults(func=cmd_report)
    p = sub.add_parser("check", help="check a set against the contract (afkmode.desk/1)")
    p.add_argument("set")
    p.set_defaults(func=cmd_check)
    p = sub.add_parser("contract", help="print the contract a set and its decisions follow (afkmode.desk/1)")
    p.set_defaults(func=cmd_contract)
    p = sub.add_parser("skill-path", help="the folder of the triage-desk agent skill")
    p.set_defaults(func=cmd_skill_path)


def register(sub) -> None:
    """Entry point for the ``afkmode.commands`` group: adds ``afkmode desk``."""
    p = sub.add_parser("desk", help="Triage Desk: decide a set of items one at a time on a local page")
    add_commands(p.add_subparsers(dest="desk_cmd", required=True, metavar="COMMAND"))


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="afkmode-desk", description=f"Triage Desk {__version__}")
    add_commands(parser.add_subparsers(dest="desk_cmd", required=True, metavar="COMMAND"))
    args = parser.parse_args(argv)
    return args.func(args) or 0
