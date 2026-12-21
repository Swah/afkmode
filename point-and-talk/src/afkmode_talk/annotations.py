"""``annotations.jsonl``: one line per red-marker drawing made while recording (hold ``talk.draw_hotkey``).

Each line: ``start`` and ``end`` (key down and key up) on the same clock as mouse.csv, ``bbox`` ``[x, y, w, h]`` of the
strokes in video pixels (null when they lie outside the captured area) and ``strokes``, the number left after undo.
``cancelled`` marks a drawing dropped with Escape. At the end of the recording ``video_start_s`` and ``video_end_s``
are added: the same moments on the file timeline that transcripts, ``frames`` and ``thumb`` use. The strokes are in
the video itself, complete at ``end`` and visible for a few more frames.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

from . import sessions

FILE = "annotations.jsonl"
CLOCK = ("start and end: seconds on the recording clock, as mouse.csv; video_start_s and video_end_s: seconds on the "
         "file timeline, as transcript.md and afkmode talk frames")
JUST_AFTER_S = 2.0       # a remark or a chosen time often lands just after the marks were cleared


def read(path: Path) -> list[dict]:
    """The drawings in the file, oldest first. Lines cut by a crash are skipped."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return []
    out = []
    for line in text.splitlines():
        try:
            item = json.loads(line)
            item["start"], item["end"] = float(item["start"]), float(item["end"])
        except (ValueError, KeyError, TypeError):
            continue
        out.append(item)
    return sorted(out, key=lambda a: a["start"])


def write(path: Path, items: list[dict]) -> None:
    tmp = path.with_suffix(".jsonl.tmp")
    tmp.write_text("".join(json.dumps(a) + "\n" for a in items), encoding="utf-8")
    os.replace(tmp, path)


def append(path: Path, item: dict) -> None:
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(item) + "\n")


def add_video_times(session: Path, file_start: float) -> None:
    path = session / FILE
    items = read(path)
    if items:
        write(path, [{**a, "video_start_s": round(a["start"] - file_start, 3),
                      "video_end_s": round(a["end"] - file_start, 3)} for a in items])


def at(session: Path, t: float) -> dict | None:
    """The drawing on screen at file time ``t``, or the last one that ended up to ``JUST_AFTER_S`` before it."""
    items = read(session / FILE)
    if not items:
        return None
    from . import mouse
    rec = (sessions.read_json(session / "session.json", {}) or {}).get("recording") or {}
    offset, _source = mouse.file_start(session, rec)
    clock = t + offset
    near = [a for a in items if a.get("bbox") and not a.get("cancelled")
            and a["start"] - 0.05 <= clock <= a["end"] + JUST_AFTER_S]
    if not near:
        return None
    best = max(near, key=lambda a: a["start"])
    return {"start": round(best["start"] - offset, 3), "end": round(best["end"] - offset, 3), "bbox": best["bbox"],
            "strokes": best.get("strokes")}
