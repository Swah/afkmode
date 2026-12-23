"""Desks: the triage UX variants. Each is a folder here (``<name>/index.html`` and its assets, ``desk.json`` for
its description and version) that talks to the server only through the API; a project may also name a folder of
its own with ``--ui``. See ``docs/writing-a-desk.md``."""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,39}$")
DEFAULT = "classic"


@dataclass
class Desk:
    name: str
    folder: Path
    version: str
    description: str


def _read(folder: Path, name: str) -> Desk:
    meta = {}
    manifest = folder / "desk.json"
    if manifest.is_file():
        try:
            meta = json.loads(manifest.read_text(encoding="utf-8"))
        except ValueError as exc:
            raise ValueError(f"{manifest}: not valid JSON ({exc})") from exc
    return Desk(name=str(meta.get("name") or name), folder=folder.resolve(), version=str(meta.get("version") or "0"),
                description=str(meta.get("description") or ""))


def available() -> list[Desk]:
    """The desks shipped with afkmode-triage-desk."""
    return [_read(p, p.name) for p in sorted(HERE.iterdir())
            if p.is_dir() and NAME_RE.match(p.name) and (p / "index.html").is_file()]


def resolve(ui: str | None) -> Desk:
    """A shipped desk by name, or a folder of the project's own holding an ``index.html``."""
    ui = ui or DEFAULT
    if NAME_RE.match(ui) and (HERE / ui / "index.html").is_file():
        return _read(HERE / ui, ui)
    folder = Path(ui).expanduser()
    if folder.is_dir() and (folder / "index.html").is_file():
        return _read(folder, folder.name)
    names = ", ".join(d.name for d in available())
    raise ValueError(f"no desk {ui!r}: give one of {names}, or a folder holding an index.html")
