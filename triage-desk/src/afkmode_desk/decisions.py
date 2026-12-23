"""The decisions file (``afkmode.desk.decisions/1``): the one file the Desk writes, atomically, on every change.

Each decision carries the desk (the UX) and its version that last changed it, and ``writers`` counts the changes each
desk made, so variants tried side by side can be compared from the file alone.
"""
from __future__ import annotations

import datetime as dt
import json
import os
from pathlib import Path

from .contract import DECISIONS_SCHEMA, SAFE_FILE, DeskSet

TEXT_LIMIT = 20_000


def now() -> str:
    return dt.datetime.now().isoformat(timespec="seconds")


def empty(set_id: str) -> dict:
    return {"schema": DECISIONS_SCHEMA, "set": set_id, "done": False, "general": "", "updated": "",
            "decisions": {}, "writers": {}}


def load(path: Path, set_id: str) -> dict:
    """The decisions so far, or an empty file's content. A file for another set is refused."""
    if not path.is_file():
        return empty(set_id)
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("schema") != DECISIONS_SCHEMA:
        raise ValueError(f"{path.name} is not an {DECISIONS_SCHEMA} file")
    if data.get("set") != set_id:
        raise ValueError(f"{path.name} holds the decisions of set {data.get('set')!r}, not {set_id!r}")
    base = empty(set_id)
    base.update(data)
    return base


def save(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    data["updated"] = now()
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, indent=1, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def _text(value, what: str) -> str:
    if value is None:
        return ""
    if not isinstance(value, str):
        raise ValueError(f"{what}: must be text")
    if len(value) > TEXT_LIMIT:
        raise ValueError(f"{what}: too long")
    return value


def clean(desk_set: DeskSet, raw) -> dict:
    """A decision from the browser, checked against the set's vocabularies, empty values dropped."""
    if not isinstance(raw, dict):
        raise ValueError("decision: must be an object")
    s = desk_set.data
    out: dict = {}
    verdict = _text(raw.get("verdict"), "verdict")
    if verdict:
        if verdict not in {v["id"] for v in s["verdicts"]}:
            raise ValueError(f"verdict: {verdict!r} is not one of the set's verdicts")
        out["verdict"] = verdict
    target = _text(raw.get("target"), "target").strip()
    if target:
        out["target"] = target[:200]
    fields = {}
    editable = {f["id"]: f for f in s["fields"] if f["edit"]}
    for key, value in (raw.get("fields") or {}).items():
        if key not in editable:
            raise ValueError(f"fields: {key!r} cannot be changed")
        value = _text(value, f"fields.{key}")
        if value and value not in editable[key]["values"]:
            raise ValueError(f"fields.{key}: {value!r} is not one of its values")
        if value:
            fields[key] = value
    if fields:
        out["fields"] = fields
    notes = {}
    note_ids = {n["id"] for n in s["notes"]}
    for key, value in (raw.get("notes") or {}).items():
        if key not in note_ids:
            raise ValueError(f"notes: {key!r} is not one of the set's notes")
        value = _text(value, f"notes.{key}")
        if value:
            notes[key] = value
    if notes:
        out["notes"] = notes
    flag_ids = {f["id"] for f in s["flags"]}
    flags = []
    for flag in raw.get("flags") or []:
        if flag not in flag_ids:
            raise ValueError(f"flags: {flag!r} is not one of the set's flags")
        if flag not in flags:
            flags.append(flag)
    if flags:
        out["flags"] = flags
    frames = []
    for fr in raw.get("frames") or []:
        if not isinstance(fr, dict) or not isinstance(fr.get("file"), str) or not SAFE_FILE.match(fr["file"]):
            raise ValueError("frames: each needs a plain file name")
        frames.append({"file": fr["file"], "caption": _text(fr.get("caption"), "frames.caption")})
    if frames:
        out["frames"] = frames
    return out


def record_change(data: dict, desk: dict) -> None:
    """Count one change by ``desk`` ({"name", "version"}) in ``writers``."""
    key = f"{desk['name']}@{desk['version']}"
    w = data.setdefault("writers", {}).setdefault(key, {"first": now(), "last": "", "changes": 0})
    w["last"] = now()
    w["changes"] += 1


def set_decision(data: dict, item_id: str, decision: dict, desk: dict) -> None:
    if decision:
        decision["by"] = {"desk": desk["name"], "version": desk["version"]}
        decision["at"] = now()
        data["decisions"][item_id] = decision
    else:
        data["decisions"].pop(item_id, None)
    record_change(data, desk)
