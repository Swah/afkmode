"""Import a browser session bundle (``point-and-talk/web``) as an ordinary Point and Talk session.

A bundle is what the web recorder produces on a tester's machine: a zip (the local export) or a folder (the parts a
game uploaded through its own storage) holding ``manifest.json``, the recorded media in chunks per segment
(``media/sNNN-NNNNNN.webm`` or ``.mp4``), and the pointer and game-event tracks as JSON lines
(``pointer/NNNNNN.jsonl``, ``events/NNNNNN.jsonl``), plus optional ``input/NNNNNN.csv`` chunks.
The format is documented in ``web/README.md``.

The bundle comes from someone else's computer, so it is treated as untrusted input:

- Only the files the manifest lists are read, each name must match the fixed layout above (no folders, ``..``,
  drive letters or backslashes), and nothing from the bundle is ever used as a path on this machine: every output
  name is chosen here. In a folder bundle, links and anything resolving outside the folder are refused.
- Each part is copied with its declared size as a hard limit and checked against its SHA-256; the whole bundle
  has a size cap (``--max-gb``).
- FFmpeg reads the media only with the demuxer the format calls for (``-f matroska`` for WebM, ``-f mov`` for MP4).
  Letting FFmpeg guess the format would let a crafted file pick a demuxer that opens other files or URLs (HLS,
  concat), whose content would then end up in the video and in the evidence taken from it.

The media of each recorded segment (the recorder starts a new one after every pause) is remuxed to Matroska and
joined exactly like a paused desktop recording (``segments.py``): the browser's wall-clock times become
``recording.active_intervals``, pointer samples become ``mouse.csv`` and game events ``events.jsonl`` on the same
recording clock, and the microphone is transcribed locally afterwards. Frames, sheets, cursor lookups and the review
work on the result with no special case.
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import shutil
import stat
import zipfile
from datetime import datetime
from pathlib import Path

from . import __version__, extensions, input_track, media, mouse, segments, sessions
from . import config as cfgmod

FORMAT = "afkmode-talk-bundle"
VERSIONS = (1,)
MANIFEST = "manifest.json"
PART_RE = re.compile(r"^(?:media/s(?P<seg>\d{3})-(?P<seq>\d{6})\.(?P<ext>webm|mp4)"
                     r"|(?P<track>pointer|events)/\d{6}\.jsonl|(?P<input>input)/\d{6}\.csv)$")
DEMUXERS = {"webm": "matroska", "mp4": "mov"}     # forced input formats: never let FFmpeg guess (see above)
MAX_MANIFEST_BYTES = 8 * 1024 * 1024
MAX_PARTS = 100_000
MAX_TRACK_BYTES = 512 * 1024 * 1024               # pointer, event and input lines together
DEFAULT_MAX_GB = 8.0
BLOCK = 1024 * 1024
DECK = "afkmode-deck"                             # the recorder of deck.py; its bundles are a Godot game's


class BundleError(ValueError):
    """The bundle is malformed, too large or fails an integrity check. Nothing was imported from it."""


# --- reading the bundle -----------------------------------------------------------------------------------

class _Source:
    def size(self, name: str) -> int: raise NotImplementedError
    def open(self, name: str): raise NotImplementedError
    def names(self) -> set[str]: raise NotImplementedError
    def close(self) -> None: pass


class _ZipSource(_Source):
    def __init__(self, path: Path):
        try:
            self.zf = zipfile.ZipFile(path)
        except zipfile.BadZipFile as exc:
            raise BundleError(f"{path.name} is not a readable zip: {exc}") from None
        self.infos = {}
        for info in self.zf.infolist():
            if info.flag_bits & 0x1:
                raise BundleError(f"{info.filename}: encrypted zip entries are not supported")
            if info.filename in self.infos:
                raise BundleError(f"{info.filename} appears twice in the zip")
            self.infos[info.filename] = info

    def names(self):
        return set(self.infos)

    def size(self, name):
        if name not in self.infos:
            raise BundleError(f"{name} is listed in the manifest but missing from the bundle")
        return self.infos[name].file_size

    def open(self, name):
        self.size(name)
        return self.zf.open(self.infos[name])

    def close(self):
        self.zf.close()


class _DirSource(_Source):
    def __init__(self, path: Path):
        self.root = path.resolve()

    def _file(self, name: str) -> Path:
        p = self.root.joinpath(*name.split("/"))
        try:
            st = p.lstat()
        except FileNotFoundError:
            raise BundleError(f"{name} is listed in the manifest but missing from the bundle") from None
        if not stat.S_ISREG(st.st_mode) or p.is_symlink() or not p.resolve().is_relative_to(self.root):
            raise BundleError(f"{name} is not a regular file inside the bundle folder (links are refused)")
        return p

    def names(self):
        return {p.relative_to(self.root).as_posix() for p in self.root.rglob("*") if p.is_file()}

    def size(self, name):
        return self._file(name).stat().st_size

    def open(self, name):
        return open(self._file(name), "rb")


def _open(path: Path) -> _Source:
    if path.is_dir():
        return _DirSource(path)
    if path.is_file():
        return _ZipSource(path)
    raise FileNotFoundError(path)


def check_part_name(name) -> re.Match:
    """The fixed layout of a bundle part, or BundleError. Anything else (folders, '..', absolute paths, drive
    letters, backslashes, other names) is refused, so a bundle can never name a file outside its own layout."""
    if not isinstance(name, str) or not PART_RE.fullmatch(name):
        raise BundleError(f"unexpected file name in the manifest: {name!r}")
    return PART_RE.fullmatch(name)


def _read_small(src: _Source, name: str, limit: int) -> bytes:
    if src.size(name) > limit:
        raise BundleError(f"{name} is larger than {limit} bytes")
    with src.open(name) as fh:
        data = fh.read(limit + 1)
    if len(data) > limit:
        raise BundleError(f"{name} is larger than {limit} bytes")
    return data


def _num(value, what: str, minimum: float | None = None) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise BundleError(f"{what} must be a number, not {value!r}")
    if minimum is not None and value < minimum:
        raise BundleError(f"{what} must be at least {minimum}, not {value!r}")
    return float(value)


def read_manifest(src: _Source, max_bytes: int) -> dict:
    """Load and validate manifest.json. Raises BundleError for anything unexpected."""
    try:
        m = json.loads(_read_small(src, MANIFEST, MAX_MANIFEST_BYTES).decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise BundleError(f"manifest.json is not valid JSON: {exc}") from None
    if not isinstance(m, dict) or m.get("format") != FORMAT:
        raise BundleError(f"not a Point and Talk bundle (manifest format is not {FORMAT!r})")
    if m.get("version") not in VERSIONS:
        raise BundleError(f"bundle version {m.get('version')!r} is not supported by this afkmode "
                          f"(supported: {', '.join(map(str, VERSIONS))}); update afkmode")
    _num(m.get("started_at_unix"), "started_at_unix", 0)
    parts = m.get("parts")
    if not isinstance(parts, list) or not parts or len(parts) > MAX_PARTS:
        raise BundleError("the manifest lists no parts, or too many")
    seen, total, track_bytes = {}, 0, 0
    for p in parts:
        if not isinstance(p, dict):
            raise BundleError("a manifest part is not an object")
        match = check_part_name(p.get("path"))
        if p["path"] in seen:
            raise BundleError(f"{p['path']} is listed twice")
        size = int(_num(p.get("bytes"), f"{p['path']} bytes", 1))
        if not isinstance(p.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", p["sha256"]):
            raise BundleError(f"{p['path']} has no valid sha256")
        total += size
        if match["track"] or match["input"]:
            track_bytes += size
        seen[p["path"]] = p
    if total > max_bytes:
        raise BundleError(f"the bundle holds {total / 1e6:.1f} MB, over the {max_bytes / 1e6:.1f} MB limit "
                          "(raise it with --max-gb)")
    if track_bytes > MAX_TRACK_BYTES:
        raise BundleError(f"the tracks hold {track_bytes} bytes, over {MAX_TRACK_BYTES}")
    segs = m.get("segments")
    if not isinstance(segs, list) or not segs:
        raise BundleError("the manifest lists no recorded segments")
    for i, seg in enumerate(segs, 1):
        if not isinstance(seg, dict) or seg.get("index") != i or not isinstance(seg.get("parts"), list):
            raise BundleError(f"segment {i} is malformed")
        _num(seg.get("t0_unix"), f"segment {i} t0_unix", 0)
        if seg.get("end_unix") is not None:
            _num(seg["end_unix"], f"segment {i} end_unix", seg["t0_unix"])
        for path in seg["parts"]:
            match = check_part_name(path)
            if path not in seen or not match.group("seg") or int(match.group("seg")) != i:
                raise BundleError(f"segment {i} lists {path!r}, which is not one of its media parts")
    tracks = m.get("tracks") or {}
    for kind in ("pointer", "events", "input"):
        for path in tracks.get(kind) or []:
            match = check_part_name(path)
            if path not in seen or (match["track"] or match["input"]) != kind:
                raise BundleError(f"{kind} track lists {path!r}, which is not one of its parts")
    mime = ((m.get("media") or {}).get("mime_type") or "")
    if not (mime.startswith("video/webm") or mime.startswith("video/mp4")):
        raise BundleError(f"unsupported media type {mime!r} (WebM or MP4 expected)")
    m["_parts"] = seen
    return m


def _copy_part(src: _Source, part: dict, out) -> None:
    """Append one part to an open file, enforcing its declared size and checking its SHA-256."""
    name, expected = part["path"], int(part["bytes"])
    if src.size(name) != expected:
        raise BundleError(f"{name} is {src.size(name)} bytes, the manifest says {expected}")
    digest, done = hashlib.sha256(), 0
    with src.open(name) as fh:
        while True:
            block = fh.read(min(BLOCK, expected - done + 1))
            if not block:
                break
            done += len(block)
            if done > expected:
                raise BundleError(f"{name} is larger than the manifest says")
            digest.update(block)
            out.write(block)
    if done != expected or digest.hexdigest() != part["sha256"]:
        raise BundleError(f"{name} is damaged or incomplete (size or SHA-256 does not match the manifest)")


def _track_lines(src: _Source, m: dict, kind: str):
    for path in (m.get("tracks") or {}).get(kind) or []:
        part = m["_parts"][path]
        data = _read_small(src, path, int(part["bytes"]))
        if len(data) != int(part["bytes"]) or hashlib.sha256(data).hexdigest() != part["sha256"]:
            raise BundleError(f"{path} is damaged or incomplete (size or SHA-256 does not match the manifest)")
        yield from (line for line in data.decode("utf-8", errors="replace").splitlines() if line.strip())


def _read_lines(src: _Source, m: dict, kind: str) -> tuple[list[dict], int]:
    """The JSON objects of a track, in order, and the number of unreadable lines."""
    rows, bad = [], 0
    for line in _track_lines(src, m, kind):
        try:
            item = json.loads(line)
        except ValueError:
            bad += 1
            continue
        if isinstance(item, dict):
            rows.append(item)
        else:
            bad += 1
    return rows, bad


def _import_input(src: _Source, manifest: dict, session: Path, t0: float) -> dict | None:
    spec, consent = manifest.get("input"), manifest.get("consent")
    has_parts = (manifest.get("tracks") or {}).get("input")
    if not isinstance(spec, dict) or not isinstance(consent, dict) or not (
        consent.get("accepted") is True and consent.get("input") is True
    ):
        if has_parts:
            raise BundleError("the input track has no recorded opt-in")
        return None
    policy = spec.get("key_policy")
    if policy not in input_track.POLICIES:
        raise BundleError("the input track has an invalid key policy")
    devices, rows, bad = set(), 0, 0
    with (session / input_track.FILE).open("w", encoding="ascii", newline="\n") as out:
        out.write(input_track.HEADER + "\n")
        for line in _track_lines(src, manifest, "input"):
            if line == input_track.HEADER:
                continue
            entry = input_track.parse_row(line, policy)
            if entry is None:
                bad += 1
                continue
            wall, device, control, state = entry
            out.write(input_track.csv_line((wall - t0, device, control, state)))
            devices.add(device)
            rows += 1
    return {"file": input_track.FILE, "columns": input_track.HEADER, "source": _recorder(manifest),
            "key_policy": policy, "devices": sorted(devices), "rows": rows, "unreadable_lines": bad,
            "t": input_track.AFTER_FFMPEG_START}


def _is_deck(m: dict) -> bool:
    return isinstance(m.get("recorder"), dict) and m["recorder"].get("name") == DECK


def _recorder(m: dict) -> str:
    return "Steam Deck recorder" if _is_deck(m) else "web recorder"


# --- media ------------------------------------------------------------------------------------------------

def remux_args(src: Path, ext: str, out: Path) -> list[str]:
    """FFmpeg arguments that copy a browser segment into Matroska. The input format is always forced."""
    if ext not in DEMUXERS:
        raise BundleError(f"unsupported media extension {ext!r}")
    return [media.tool("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-f", DEMUXERS[ext],
            "-i", str(src), "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-dn", "-sn", str(out)]


# --- import -----------------------------------------------------------------------------------------------

def _git(path: Path | None, *args: str) -> str | None:
    if not path:
        return None
    from .metadata import _git as git
    return git(path, *args)


def _anchor(entry: dict, browser_end) -> None:
    """Place a browser segment on the tester's wall clock.

    MediaRecorder's timestamps do not start at its ``start`` event when a microphone is recorded: the media opens
    with a constant pre-roll (measured 0.04 to 0.2 s, and about 2 s on the first microphone use of a browser
    session), while its end matches the ``stop`` time within a frame. So when the media is longer than the
    segment's wall-clock span, its end is anchored to the stop time and its start moved back by the difference;
    otherwise (no microphone, or frames missing) the start stays at the ``start`` event."""
    if entry.get("error") or not entry.get("duration"):
        return
    start = entry["t0_unix"]
    if browser_end is None:                                  # interrupted: the end is unknown, keep the start
        entry["anchor"] = "start (the segment's end time is unknown)"
        return
    end = float(browser_end)
    lead = entry["duration"] - (end - start)
    entry["browser_t0_unix"] = start
    entry["end_unix"] = round(end, 3)
    if lead > 10:
        entry["anchor"] = "start"
        entry["warning"] = (f"the media is {lead:.1f} s longer than the time recorded, far more than a start-up "
                            "pre-roll; times are counted from the segment's start")
    elif lead > 0:
        entry["t0_unix"] = round(end - entry.get("file_start", 0.0) - entry["duration"], 3)
        entry["preroll_s"] = round(lead, 3)
        entry["anchor"] = "end (media longer than the wall-clock span: start-up pre-roll)"
    else:
        entry["anchor"] = "start"
        if lead < -1:
            entry["warning"] = f"the media is {-lead:.1f} s shorter than the time recorded (frames missing)"


def _identity(name: str | None, path: Path | None, m: dict, commit: str | None, branch: str | None,
              build: str | None) -> dict:
    """Project identity from the build the tester played, never from the importer's current checkout."""
    b = m.get("build") if isinstance(m.get("build"), dict) else {}
    commit = commit or (b.get("commit") if isinstance(b.get("commit"), str) else None)
    info: dict = {"name": name, "path": str(path) if path else None, "engine": "godot" if _is_deck(m) else "web",
                  "branch": branch or (b.get("branch") if isinstance(b.get("branch"), str) else None),
                  "commit": commit, "dirty": b["dirty"] if isinstance(b.get("dirty"), bool) else None,
                  "build": {"version": build or (str(b["version"]) if b.get("version") is not None else None),
                            "source": "--build at import" if build else "build metadata in the bundle"},
                  "identity_captured": ("from the build the tester played (bundle metadata and the importer's "
                                        "--commit/--branch/--build), not from the current checkout")}
    if commit and path and path.exists():
        full = _git(path, "rev-parse", "--verify", "--quiet", f"{commit}^{{commit}}")
        if full:
            info["commit"] = full
            info["commit_subject"] = _git(path, "log", "-1", "--format=%s", full)
            info["remote"] = _git(path, "remote", "get-url", "origin")
        else:
            info["commit_note"] = "this commit is not in the local checkout (fetch it to read the code as played)"
    if not name:
        info["unknown_reason"] = "no project given and no talk.default_project configured"
    elif not path:
        info["unknown_reason"] = f"{name} is not in the afkmode project registry"
    return info


def _mouse_csv(rows: list[dict], t0: float, size: tuple[int, int] | None, declared: tuple[int, int] | None,
               out: Path) -> dict:
    """Pointer samples as mouse.csv (seconds since t0, video pixels, button bitmask), for segments.finalize."""
    sx = sy = 1.0
    if size and declared and declared[0] and declared[1]:
        sx, sy = size[0] / declared[0], size[1] / declared[1]
    lines, skipped, kinds = [], 0, set()
    for r in rows:
        try:
            t, x, y = (_num(r.get(k), k) for k in ("t", "x", "y"))
            b = int(r.get("b") or 0)
        except (BundleError, TypeError, ValueError):
            skipped += 1
            continue
        if not 0 <= b <= 7:
            skipped += 1
            continue
        if isinstance(r.get("type"), str):
            kinds.add(r["type"][:16])
        lines.append((t - t0, round(x * sx), round(y * sy), b))
    lines.sort(key=lambda row: row[0])
    out.write_text(mouse.HEADER + "\n" + "".join(f"{t:.3f},{x},{y},{b}\n" for t, x, y, b in lines),
                   encoding="ascii", newline="\n")
    return {"rows": len(lines), "skipped_rows": skipped, "pointer_types": sorted(kinds)}


def import_bundle(bundle: Path, cfg: dict, project: str | None = None, commit: str | None = None,
                  branch: str | None = None, build: str | None = None, note: str | None = None,
                  tester: str | None = None, max_gb: float = DEFAULT_MAX_GB, process: bool = True,
                  echo=print) -> Path:
    """Validate the bundle, build a session from it and (unless ``process`` is False) transcribe it locally.
    The bundle itself is only read. A bundle that fails validation leaves no session behind."""
    bundle = Path(bundle).resolve()
    src = _open(bundle)
    session = None
    try:
        m = read_manifest(src, int(max_gb * 1e9))
        unlisted = sorted(n for n in src.names() if n != MANIFEST and n not in m["_parts"])
        name, path = cfgmod.resolve_project(cfg, project or cfg.get("default_project"))
        t0 = float(m["started_at_unix"])
        session = sessions.new_session_dir(Path(cfg["sessions_dir"]), name, when=datetime.fromtimestamp(t0))
        work = session / segments.DIR
        work.mkdir()

        segs = []
        for seg in m["segments"]:
            if not seg["parts"]:
                continue
            ext = PART_RE.fullmatch(seg["parts"][0])["ext"]
            raw = work / f"browser-{seg['index']:03d}.{ext}"
            with open(raw, "wb") as out:
                for p in seg["parts"]:
                    _copy_part(src, m["_parts"][p], out)
            mkv = segments.segment_path(session, len(segs) + 1)
            echo(f"Remuxing segment {seg['index']} ({raw.stat().st_size / 1e6:.1f} MB)...")
            try:
                media.run(remux_args(raw, ext, mkv), timeout=600)
            except RuntimeError as exc:
                detail = str(exc).strip().splitlines()[-1]
                raise BundleError(f"segment {seg['index']} is not readable {ext.upper()} media ({detail})") from None
            raw.unlink()
            entry = {"file": mkv.relative_to(session).as_posix(), "t0_unix": round(float(seg["t0_unix"]), 3),
                     "end_unix": None, "browser_segment": seg["index"]}
            segments.describe(session, entry)
            end = seg.get("end_unix")
            if (end is None and isinstance(seg.get("last_data_unix"), (int, float))
                    and not isinstance(seg["last_data_unix"], bool) and seg["last_data_unix"] >= seg["t0_unix"]):
                end = seg["last_data_unix"]              # the tab died: its last chunk arrived about then
                entry["end_from"] = "last_data_unix (the recording was interrupted)"
            _anchor(entry, end)
            segs.append(entry)
        if not segs:
            raise BundleError("the bundle holds no recorded media")
        bad = [s for s in segs if s.get("error")]
        if len(bad) == len(segs):
            raise BundleError("no recorded segment could be read: " + "; ".join(s["error"] for s in bad))

        first = next(s for s in segs if not s.get("error"))
        tl0 = media.timeline(session / first["file"])
        v0 = tl0["video"][0] if tl0["video"] else {}
        mm = m.get("media") or {}
        mouse_meta = {"file": mouse.FILE, "source": f"{_recorder(m)}: pointer events", "origin": [0, 0],
                      "origin_source": "pointer positions in the game window, scaled to the video" if _is_deck(m) else
                                       "web recorder: pointer positions mapped by the browser onto the recorded "
                                       "canvas frame (video pixels), so resizing or scaling the canvas is accounted for",
                      "t": "seconds since recording.started_at_unix (the tester's clock)"}
        pointer_rows, pointer_bad = _read_lines(src, m, "pointer")
        mouse_meta.update(_mouse_csv(pointer_rows, t0, (v0.get("width"), v0.get("height")),
                                     (mm.get("width"), mm.get("height")), session / mouse.FILE))
        if pointer_bad:
            mouse_meta["unreadable_lines"] = pointer_bad
        game_events, events_bad = _read_lines(src, m, "events")

        ended = m.get("ended_at_unix")
        ended = float(ended) if isinstance(ended, (int, float)) else max(s.get("end_unix") or 0 for s in segs)
        recorder = m.get("recorder") if isinstance(m.get("recorder"), dict) else {}
        meta = {
            "schema": 1, "session_id": session.name, "created_at": sessions.now_iso(),
            "project": _identity(name, path, m, commit, branch, build), "note": note,
            "source": {"kind": "web-bundle", "format": FORMAT, "version": m["version"],
                       "bundle_session_id": str(m.get("session_id") or "")[:64],
                       "recorder": {k: str(recorder.get(k))[:300] for k in ("name", "version", "user_agent")
                                    if recorder.get(k) is not None},
                       "consent": m.get("consent"), "metadata": m.get("metadata") or {},
                       "submitted_by": tester, "imported_from": str(bundle), "imported_at": sessions.now_iso(),
                       "interrupted": bool(m.get("interrupted")), "recorder_errors": (m.get("errors") or [])[:100],
                       "unlisted_files_ignored": unlisted[:50]},
            "recording": {"file": "recording.mkv", "started_at": m.get("started_at"), "stopped_at": m.get("ended_at"),
                          "started_at_unix": round(t0, 3), "ended_at_unix": round(ended, 3),
                          "settings": {"mic_track": 0, "backend": "steam-deck" if _is_deck(m) else "browser", "mime_type": mm.get("mime_type"),
                                       "fps": mm.get("fps"), "video_bits_per_second": mm.get("video_bits_per_second"),
                                       "audio_bits_per_second": mm.get("audio_bits_per_second"),
                                       "pointer_composited": bool(mm.get("pointer_composited")),
                                       "canvas": m.get("canvas")},
                          "segments": segs, "pauses": m.get("pauses") or [], "mouse": mouse_meta},
            "transcription": None, "tool_version": __version__,
        }
        input_meta = _import_input(src, m, session, t0)
        if input_meta:
            meta["recording"]["input"] = input_meta
        sessions.write_json(session / "session.json", meta)
        echo(f"Joining {len(segs)} segment(s)...")
        rec = segments.finalize(session)

        meta = sessions.read_json(session / "session.json", {})
        out = session / "recording.mkv"
        tl = media.timeline(out)
        meta["recording"]["timeline"] = tl
        meta["recording"]["duration_s"] = tl["duration"]
        aligned, untimed = extensions.align_events(game_events, t0, ended, tl["file_start"], rec["active_intervals"])
        if game_events or (m.get("tracks") or {}).get("events"):
            (session / extensions.EVENTS_FILE).write_text(
                "".join(json.dumps(e, ensure_ascii=False, default=str) + "\n" for e in aligned), encoding="utf-8")
            meta["events"] = {"file": extensions.EVENTS_FILE, "count": len(aligned), "sources": [_recorder(m)],
                              "unreadable_lines": events_bad, "without_timestamp": untimed,
                              "window_unix": [round(t0, 3), round(ended, 3)],
                              "offset_s": "seconds since the recording started, paused time excluded",
                              "video_s": "seconds on the video file's timeline"}
        sessions.write_json(session / "session.json", meta)
        if meta.get("events"):
            from .context import write_timeline
            write_timeline(session)
        sessions.set_status(session, "imported")
    except BaseException:
        src.close()
        if session is not None:
            shutil.rmtree(session, ignore_errors=True)
        raise
    src.close()
    echo(f"Imported: {session}")
    if process:
        from . import transcribe
        transcribe.process(session, cfg, echo=echo)
    return session
