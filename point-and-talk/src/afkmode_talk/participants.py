"""Taking in what a participant recorded (``docs/companion-protocol.md``, section 6): its manifest, context lines
and attachments, placed in ``<session>/participants/<folder>/``, and ``afkmode talk attach``.

A manifest is untrusted input, like a web recorder bundle (``bundle.py``): any local process can connect to a
loopback port and name a manifest. So only the files it lists are read; every listed path is checked against a
strict alphabet before any file is touched, must be a regular file under the manifest's own folder reached through
no link or junction, and must match its declared size and SHA-256; the total is capped. Every destination name is
made here: the participant's folder from the recorder's own choice, context files by number, attachments under
``files/`` by their checked relative path.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
from pathlib import Path

from . import extensions, sessions
from .companions import ID_RE, SCHEMA

DIR = "participants"
MARK = "afkmode_companion"                # the key that tags a participant's lines in events.jsonl
MAX_MANIFEST_BYTES = 8 * 1024 * 1024
MAX_FILES = 100_000
MAX_CONTEXT_BYTES = 256 * 1024 * 1024
MAX_DEPTH = 8
PART_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$")
KIND_RE = re.compile(r"^[A-Za-z0-9._:-]{1,100}$")
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
RESERVED = {"con", "prn", "aux", "nul", *(f"com{i}" for i in range(10)), *(f"lpt{i}" for i in range(10))}
REPARSE_POINT = 0x400                     # FILE_ATTRIBUTE_REPARSE_POINT: links and junctions on Windows
BLOCK = 1024 * 1024


class ManifestError(ValueError):
    """The manifest breaks a rule; nothing was taken from it."""


class Missing(ManifestError):
    """A listed file is not in the manifest's folder (an earlier intake may have moved it already)."""


def check_path(name) -> tuple[str, ...]:
    """The parts of a listed path, or ManifestError: relative, ``/``-separated, a strict alphabet per part, no ``..``,
    no drive letter, no backslash, no reserved device name, at most ``MAX_DEPTH`` parts."""
    if not isinstance(name, str) or not name or len(name) > 1024:
        raise ManifestError(f"a listed path is not a usable name: {name!r}"[:200])
    parts = tuple(name.split("/"))
    if len(parts) > MAX_DEPTH:
        raise ManifestError(f"{name!r} is deeper than {MAX_DEPTH} folders"[:200])
    for part in parts:
        if not PART_RE.fullmatch(part) or part.endswith(".") or part.split(".")[0].lower() in RESERVED:
            raise ManifestError(f"{name!r} is not a plain relative path under the manifest's folder"[:200])
    return parts


def _is_link(st: os.stat_result) -> bool:
    return stat.S_ISLNK(st.st_mode) or bool(getattr(st, "st_file_attributes", 0) & REPARSE_POINT)


def source_file(root: Path, parts: tuple[str, ...]) -> Path:
    """The listed file under ``root``: every folder on the way and the file itself are plain (no link, no junction),
    and the file resolves inside ``root``."""
    p = root
    for i, part in enumerate(parts):
        p = p / part
        try:
            st = os.lstat(p)
        except OSError:
            raise Missing(f"{'/'.join(parts)} is listed but missing") from None
        if _is_link(st):
            raise ManifestError(f"{'/'.join(parts)} goes through a link; links are refused")
        last = i == len(parts) - 1
        if (last and not stat.S_ISREG(st.st_mode)) or (not last and not stat.S_ISDIR(st.st_mode)):
            raise ManifestError(f"{'/'.join(parts)} is not a regular file")
    try:
        inside = p.resolve(strict=True).is_relative_to(root)
    except OSError:
        inside = False
    if not inside:
        raise ManifestError(f"{'/'.join(parts)} resolves outside the manifest's folder")
    return p


def read_manifest(path) -> tuple[dict, Path]:
    """(manifest, its folder resolved). The manifest must be a regular file, not a link, of at most 8 MiB."""
    if not isinstance(path, (str, os.PathLike)) or not str(path):
        raise ManifestError("no manifest path")
    p = Path(path)
    if not p.is_absolute():
        raise ManifestError("the manifest path is not absolute")
    try:
        st = os.lstat(p)
    except OSError:
        raise ManifestError(f"the manifest {p} does not exist") from None
    if _is_link(st) or not stat.S_ISREG(st.st_mode):
        raise ManifestError("the manifest is not a regular file (links are refused)")
    if st.st_size > MAX_MANIFEST_BYTES:
        raise ManifestError(f"the manifest is larger than {MAX_MANIFEST_BYTES} bytes")
    try:
        data = json.loads(p.read_bytes().decode("utf-8"))
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        raise ManifestError(f"the manifest is not readable JSON: {exc}"[:300]) from None
    if not isinstance(data, dict) or data.get("schema") != SCHEMA:
        raise ManifestError(f"the manifest's schema is not {SCHEMA}")
    return data, p.parent.resolve()


def _number(value) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value)


def plan(manifest: dict, root: Path, session_id: str, participant: str | None, max_bytes: float) -> dict:
    """Check the whole manifest before touching any file. Returns the context files and attachments to take."""
    if manifest.get("session_id") != session_id:
        raise ManifestError("the manifest belongs to another session")
    pid = manifest.get("participant")
    if not isinstance(pid, str) or not ID_RE.fullmatch(pid):
        raise ManifestError("the manifest has no valid participant id")
    if participant is not None and pid != participant:
        raise ManifestError("the manifest names another participant")
    context, attachments = manifest.get("context") or [], manifest.get("attachments") or []
    if not isinstance(context, list) or not isinstance(attachments, list):
        raise ManifestError("context and attachments must be lists")
    if len(context) + len(attachments) > MAX_FILES:
        raise ManifestError(f"more than {MAX_FILES} files listed")
    seen: set[str] = set()

    def checked(name, may_be_gone: bool = False) -> tuple[tuple[str, ...], Path | None]:
        parts = check_path(name)
        key = "/".join(parts).lower()
        if key in seen:
            raise ManifestError(f"{name!r} is listed twice (names are compared without case)"[:200])
        seen.add(key)
        try:
            return parts, source_file(root, parts)
        except Missing:
            if not may_be_gone:
                raise
            return parts, None                   # moved by an earlier intake, or lost: decided per file

    ctx, ctx_bytes = [], 0
    for name in context:
        parts, src = checked(name)
        ctx_bytes += src.stat().st_size
        ctx.append({"path": "/".join(parts), "src": src})
    if ctx_bytes > MAX_CONTEXT_BYTES:
        raise ManifestError(f"the context lines add up to more than {MAX_CONTEXT_BYTES} bytes")
    att, total = [], 0
    for item in attachments:
        if not isinstance(item, dict):
            raise ManifestError("an attachment is not an object")
        parts, src = checked(item.get("path"), may_be_gone=True)
        size = item.get("bytes")
        if isinstance(size, bool) or not isinstance(size, int) or size < 0:
            raise ManifestError(f"{'/'.join(parts)}: bytes must be a whole number")
        digest = item.get("sha256")
        if not isinstance(digest, str) or not HEX64_RE.fullmatch(digest):
            raise ManifestError(f"{'/'.join(parts)}: sha256 must be 64 hex digits")
        kind = item.get("kind")
        if not isinstance(kind, str) or not KIND_RE.fullmatch(kind):
            raise ManifestError(f"{'/'.join(parts)}: kind must be 1 to 100 characters from A-Z a-z 0-9 . _ : -")
        total += size
        label = item.get("label")
        att.append({"path": "/".join(parts), "src": src, "bytes": size, "sha256": digest.lower(), "kind": kind,
                    "t0_unix": _number(item.get("t0_unix")), "t1_unix": _number(item.get("t1_unix")),
                    "label": label[:200] if isinstance(label, str) else None})
    if total > max_bytes:
        raise ManifestError(f"the attachments add up to {total} bytes, over the {max_bytes:.0f} allowed "
                            "(talk.companions.max_gb)")
    notes = manifest.get("notes")
    return {"participant": pid, "context": ctx, "attachments": att, "complete": manifest.get("complete") is not False,
            "notes": [str(n)[:300] for n in notes[:50]] if isinstance(notes, list) else []}


# --- moving the files -----------------------------------------------------------------------------------------

def _hash(path: Path, limit: int) -> tuple[str, int]:
    h, n = hashlib.sha256(), 0
    with open(path, "rb") as fh:
        while True:
            block = fh.read(min(BLOCK, limit + 1 - n))
            if not block:
                break
            n += len(block)
            h.update(block)
            if n > limit:
                break
    return h.hexdigest(), n


def _copy_checked(src: Path, dest: Path, size: int, digest: str) -> str | None:
    """Copy at most ``size`` bytes, checking the hash on the way. None when it matches, else why not."""
    tmp = dest.with_name(dest.name + ".part")
    h, n = hashlib.sha256(), 0
    try:
        with open(src, "rb") as fin, open(tmp, "wb") as fout:
            while True:
                block = fin.read(min(BLOCK, size + 1 - n))
                if not block:
                    break
                n += len(block)
                if n > size:
                    break
                h.update(block)
                fout.write(block)
        if n != size:
            return f"the file holds {'more' if n > size else n} bytes, not {size}"
        if h.hexdigest() != digest:
            return "the SHA-256 does not match"
        os.replace(tmp, dest)
        return None
    finally:
        tmp.unlink(missing_ok=True)


def _take_file(item: dict, dest: Path, mode: str) -> str | None:
    """Move, copy or reference one attachment. None when taken, else why it was refused. A file already moved here
    by an earlier intake of the same manifest counts as taken when it still matches, so an intake can be resumed."""
    src, size, digest = item["src"], item["bytes"], item["sha256"]
    if src is None:
        if mode != "reference" and dest.is_file() and not dest.is_symlink() and _hash(dest, size) == (digest, size):
            return None
        return "listed but missing"
    if src.stat().st_size != size:
        return f"the file holds {src.stat().st_size} bytes, not {size}"
    if mode == "reference":
        got, n = _hash(src, size)
        return None if (n == size and got == digest) else "the SHA-256 does not match"
    dest.parent.mkdir(parents=True, exist_ok=True)
    if mode == "move":
        same_volume = os.stat(src).st_dev == os.stat(dest.parent).st_dev
        if same_volume:
            got, n = _hash(src, size)
            if n != size or got != digest:
                return "the SHA-256 does not match"
            os.replace(src, dest)
            return None
    why = _copy_checked(src, dest, size, digest)
    if why is None and mode == "move":
        try:
            src.unlink()
        except OSError:
            pass                                      # copied and checked; the application's copy stays
    return why


def clock_span(active: list[dict] | None, t0: float | None, t1: float | None) -> dict:
    """Where an attachment's wall-clock span sits on the recording clock, clamped to the recorded intervals."""
    if not active or t0 is None:
        return {}
    ivs = sorted(active, key=lambda iv: iv["start_unix"])

    def forward(t):                                     # the first recorded moment at or after t
        for iv in ivs:
            if t <= iv["end_unix"]:
                return iv["offset_s"] + max(0.0, t - iv["start_unix"])
        return None

    def backward(t):                                    # the last recorded moment at or before t
        for iv in reversed(ivs):
            if t >= iv["start_unix"]:
                return iv["offset_s"] + (min(t, iv["end_unix"]) - iv["start_unix"])
        return None
    start = forward(t0)
    end = backward(t1 if t1 is not None else t0)
    if start is None or end is None or end < start:
        return {"outside_recording": True}
    return {"offset_s": round(start, 3), "offset_end_s": round(end, 3)}


def take_in(session: Path, manifest_path, settings: dict, participant: str | None = None,
            folder: str | None = None, mode: str | None = None) -> dict:
    """Take in one manifest. Returns the intake part of the participant's entry; raises ManifestError when the
    manifest is refused whole (nothing was moved)."""
    manifest, root = read_manifest(manifest_path)
    max_bytes = float(settings.get("max_gb", 8.0)) * 1e9
    p = plan(manifest, root, session.name, participant, max_bytes)
    mode = mode or settings.get("intake", "move")
    folder = folder or _new_folder(session, p["participant"])
    base = session / DIR / folder
    base.mkdir(parents=True, exist_ok=True)
    meta = sessions.read_json(session / "session.json", {}) or {}
    rec = meta.get("recording") or {}
    active = rec.get("active_intervals")
    file_start = (rec.get("timeline") or {}).get("file_start")

    ctx_dir = base / "context"
    if ctx_dir.exists():
        shutil.rmtree(ctx_dir)
    context = []
    for i, item in enumerate(p["context"], 1):
        ctx_dir.mkdir(parents=True, exist_ok=True)
        dest = ctx_dir / f"{i:06d}.jsonl"
        shutil.copyfile(item["src"], dest)
        context.append({"from": item["path"], "file": dest.relative_to(session).as_posix()})
    shutil.copyfile(Path(manifest_path), base / "manifest.json")

    files, refused, by_kind, total = [], [], {}, 0
    for item in p["attachments"]:
        dest = base / "files" / Path(*item["path"].split("/"))
        try:
            why = _take_file(item, dest, mode)
        except OSError as exc:                       # held open, disk full, a copy that failed: this file only
            why = f"could not be taken: {exc}"[:300]
        if why:
            refused.append({"path": item["path"], "kind": item["kind"], "reason": why})
            continue
        entry = {"path": item["path"], "kind": item["kind"], "bytes": item["bytes"], "sha256": item["sha256"],
                 "t0_unix": item["t0_unix"], "t1_unix": item["t1_unix"], "label": item["label"]}
        if mode == "reference":
            entry["source"] = str(item["src"])
        else:
            entry["file"] = dest.relative_to(session).as_posix()
        span = clock_span(active, item["t0_unix"], item["t1_unix"])
        entry.update(span)
        if file_start is not None and "offset_s" in span:
            entry["video_s"] = round(span["offset_s"] - file_start, 3)
            entry["video_end_s"] = round(span["offset_end_s"] - file_start, 3)
        files.append(entry)
        k = by_kind.setdefault(item["kind"], {"count": 0, "bytes": 0})
        k["count"] += 1
        k["bytes"] += item["bytes"]
        total += item["bytes"]
    return {"participant": p["participant"], "folder": folder, "result": "taken_in", "intake": mode,
            "manifest": str(manifest_path), "complete": p["complete"], "notes": p["notes"],
            "context_files": context, "attachments": {"count": len(files), "bytes": total, "by_kind": by_kind},
            "files": files, "refused": refused}


def _new_folder(session: Path, pid: str) -> str:
    base = re.sub(r"[^A-Za-z0-9_-]+", "-", pid).strip("-")[:40] or "participant"
    meta = sessions.read_json(session / "session.json", {}) or {}
    for entry in meta.get("participants") or []:
        if entry.get("participant") == pid and entry.get("folder"):
            return entry["folder"]                       # attach again: the same folder
    taken = {str(e.get("folder", "")).lower() for e in meta.get("participants") or []}
    if (session / DIR).is_dir():
        taken |= {p.name.lower() for p in (session / DIR).iterdir()}
    name, n = base, 2
    while name.lower() in taken:
        name, n = f"{base}-{n}", n + 1
    return name


# --- events.jsonl -------------------------------------------------------------------------------------------

def _ref_index(entry: dict) -> dict[str, str]:
    """The participant's attachments taken into the session: their manifest path -> their session-relative file."""
    out = {}
    for f in entry.get("files") or []:
        path, file = f.get("path"), f.get("file")
        if isinstance(path, str) and isinstance(file, str) and file.endswith("/" + path):
            out[path] = file
    return out


def _ref_file(index: dict[str, str], ref: str) -> str | None:
    """Where a context line's ``ref`` sits in the session, when it names one of the participant's attachments or a
    folder of them (compared as text with the checked manifest paths; nothing is read). The result is always built
    from an attachment's own stored path, never from the ref."""
    ref = ref.strip("/")
    if not ref:
        return None
    if ref in index:
        return index[ref]
    prefix = ref + "/"
    for path, file in index.items():
        if path.startswith(prefix):
            return file[: len(file) - len(path)] + ref
    return None


def merge_context(session: Path) -> dict | None:
    """Rewrite the companion lines of ``events.jsonl`` from every participant's stored context and the marks.
    Lines from other sources are kept as they are, so running it again changes nothing."""
    meta = sessions.read_json(session / "session.json", {}) or {}
    rec = meta.get("recording") or {}
    start, end = rec.get("started_at_unix"), rec.get("ended_at_unix")
    active, file_start = rec.get("active_intervals"), (rec.get("timeline") or {}).get("file_start")
    if start is None or end is None:
        return None
    events_path = session / extensions.EVENTS_FILE
    kept = []
    if events_path.is_file():
        items, _ = extensions.read_event_lines(events_path)
        kept = [e for e in items if MARK not in e]
    added, unreadable, untimed = [], 0, 0
    for entry in meta.get("participants") or []:
        folder = entry.get("folder")
        items: list[dict] = []
        for ctx in entry.get("context_files") or []:
            path = session / ctx.get("file", "")
            if not path.is_file() or not path.resolve().is_relative_to(session.resolve()):
                continue
            lines, bad = extensions.read_event_lines(path)
            unreadable += bad
            items.extend(lines)
        # one participant's files are aligned together, so a state key carries in once, whichever file it is in
        aligned, no_time = extensions.align_events(items, start, end, file_start, active)
        untimed += no_time
        refs = _ref_index(entry)
        for e in aligned:
            e[MARK] = folder
            e.pop("ref_file", None)
            ref = e.get("ref")
            if isinstance(ref, str) and refs:
                found = _ref_file(refs, ref)
                if found:
                    e["ref_file"] = found
        added.extend(aligned)
    for mark in (meta.get("companions") or {}).get("marks") or []:
        event = {"t": mark.get("t"), "type": "mark", "label": mark.get("label"), "source": "companion request"}
        aligned, _ = extensions.align_events([event], start, end, file_start, active)
        for e in aligned:
            e[MARK] = mark.get("folder")
        added.extend(aligned)
    if not added and not events_path.is_file():
        return None
    merged = sorted(kept + added, key=lambda e: (e.get("offset_s") is None, e.get("offset_s") or 0.0))
    events_path.write_text("".join(json.dumps(e, ensure_ascii=False, default=str) + "\n" for e in merged),
                           encoding="utf-8")
    from .context import write_timeline
    write_timeline(session)
    summary = meta.get("events") or {"file": extensions.EVENTS_FILE, "sources": [],
                                     "window_unix": [round(start, 3), round(end, 3)],
                                     "offset_s": "seconds since the recording started, paused time excluded",
                                     "video_s": "seconds on the video file's timeline"}
    sources = [s for s in summary.get("sources") or [] if s != "companion"]
    if added:
        sources.append("companion")
    summary.update(sources=sources, count=len(merged),
                   companion={"count": len(added), "unreadable_lines": unreadable, "without_timestamp": untimed})
    meta["events"] = summary
    sessions.write_json(session / "session.json", meta)
    return summary


def store(session: Path, entries: list[dict], companions: dict | None = None) -> None:
    """Write participant entries into ``session.json`` (an entry replaces the one with the same participant id),
    and the first participant's build as the project's when it has none."""
    meta = sessions.read_json(session / "session.json", {}) or {}
    current = [e for e in meta.get("participants") or []
               if e.get("participant") not in {n.get("participant") for n in entries}]
    meta["participants"] = current + entries
    if companions is not None:
        meta["companions"] = companions
    project = meta.get("project")
    if isinstance(project, dict) and not project.get("build"):
        for e in entries:
            if e.get("build"):
                project["build"] = dict(e["build"], source=f"reported by participant {e.get('participant')}")
                break
    sessions.write_json(session / "session.json", meta)


def take_in_all(session: Path, settings: dict, entries: list[dict]) -> list[dict]:
    """The host's intake at the stop: each entry from ``Manager.report()`` with a manifest is taken in. Never
    raises; a refusal is recorded in the entry."""
    out = []
    for entry in entries:
        entry = dict(entry)
        if entry.get("result") == "finalized" and entry.get("manifest"):
            try:
                entry.update(take_in(session, entry["manifest"], settings, participant=entry.get("participant"),
                                     folder=entry.get("folder")))
            except ManifestError as exc:
                entry.update(result="refused")
                entry.setdefault("errors", []).append(str(exc))
            except Exception as exc:                     # never fail a recording
                entry.update(result="refused")
                entry.setdefault("errors", []).append(f"intake failed: {type(exc).__name__}: {exc}"[:500])
        out.append(entry)
    return out


def attach(session: Path, manifest_path, settings: dict, mode: str | None = None) -> dict:
    """``afkmode talk attach``: take in a manifest after the session ended. Raises ManifestError when refused."""
    state = sessions.status(session).get("state")
    from .recorder import LIVE_STATES
    if state in LIVE_STATES:
        raise ManifestError(f"the session is still {state}; attach once it has stopped")
    manifest_path = Path(manifest_path).absolute()
    with sessions.Lock(session / "process.lock"):
        meta = sessions.read_json(session / "session.json", {}) or {}
        manifest, _ = read_manifest(manifest_path)
        pid = manifest.get("participant")
        previous = next((e for e in meta.get("participants") or [] if e.get("participant") == pid), {})
        result = take_in(session, manifest_path, settings, folder=previous.get("folder"), mode=mode)
        entry = {**{k: v for k, v in previous.items() if k not in ("errors", "refused", "files")}, **result,
                 "attached_afterwards": True}
        if previous.get("result"):
            entry["result_at_stop"] = previous.get("result")
        store(session, [entry])
        merge_context(session)
    return entry
