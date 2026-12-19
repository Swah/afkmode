"""The contract (``afkmode.desk/1``): reading and checking a triage set, and the paths it may name.

A triage set is one JSON file a project exports. Every path in it is resolved against the set's own folder and must
stay inside it; only the recording's video may sit elsewhere, and only when the set says ``allow_outside``. Names that
come from the browser (a frame, a desk asset) are checked here too, so the server never builds a path from a request
without these functions. ``docs/contract.md`` describes every field.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path

SCHEMA = "afkmode.desk/1"
DECISIONS_SCHEMA = "afkmode.desk.decisions/1"

SAFE_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
SAFE_FILE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$")
FLAG_ID = re.compile(r"^[^\x00-\x1f<>\"'`]{1,60}$")
IMAGE_EXTS = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".webp": "image/webp",
              ".gif": "image/gif"}
VIDEO_EXTS = {".mkv", ".mp4", ".mov", ".webm", ".avi"}
CROP_RE = re.compile(r"^\d{1,5}:\d{1,5}:\d{1,5}:\d{1,5}$")
GRAB_TOKENS = ("{item}", "{mm}", "{ss}", "{t}")
DEFAULT_GRAB = "{item}-{mm}-{ss}.jpg"
COLORS = ["#71e4b2", "#ff938c", "#ffd185", "#c4a5ff", "#89d6ff", "#f0c987", "#94bbff", "#afbbce"]
COLOR_RE = re.compile(r"^(#[0-9A-Fa-f]{3,8}|[a-z]{3,20})$")
DEFAULT_VERDICTS = [
    {"id": "accept", "label": "Accept", "key": "a", "help": "Keep it and act on it."},
    {"id": "reject", "label": "Reject", "key": "r", "help": "Do not pursue it."},
    {"id": "defer", "label": "Defer", "key": "d", "help": "Keep it for a later review."},
]
DEFAULT_NOTES = [{"id": "note", "label": "Note", "placeholder": "Decision, priority or context…", "report": "note"}]
KNOWN_KEYS = {"schema", "id", "title", "subtitle", "record", "nouns", "header", "summary", "suggestion",
              "report_command", "verdicts", "fields", "flags", "notes", "notes_help", "links", "frames",
              "recording", "decisions", "items", "pool"}


class SetError(ValueError):
    """The set does not follow the contract. ``problems`` lists every one found."""

    def __init__(self, problems: list[str]):
        self.problems = problems
        super().__init__("the triage set does not follow afkmode.desk/1:\n- " + "\n- ".join(problems))


class PathRefused(ValueError):
    """A path that would leave the folder it is confined to, or a name that is not a plain file name."""


# --- confinement -------------------------------------------------------------------------------------------

def confined(base: Path, rel: str, what: str) -> Path:
    """``base / rel`` when ``rel`` is relative and stays inside ``base`` once resolved (links included)."""
    if not isinstance(rel, str) or not rel or "\x00" in rel:
        raise PathRefused(f"{what}: not a path")
    candidate = Path(rel)
    if candidate.is_absolute() or candidate.drive or candidate.anchor or ":" in rel:
        raise PathRefused(f"{what}: must be relative to the set's folder, got an absolute path")
    root = base.resolve()
    resolved = (root / candidate).resolve()
    if resolved != root and not resolved.is_relative_to(root):
        raise PathRefused(f"{what}: leaves the set's folder")
    return resolved


def frame_file(frames_dir: Path, name: str) -> Path:
    """The frame called ``name`` in ``frames_dir``: a plain image file name, never a path."""
    if not isinstance(name, str) or not SAFE_FILE.match(name) or ".." in name:
        raise PathRefused("not a frame name")
    if Path(name).suffix.lower() not in IMAGE_EXTS:
        raise PathRefused("not an image")
    path = confined(frames_dir, name, "frame")
    if path.parent != frames_dir.resolve():
        raise PathRefused("not a frame name")
    return path


ASSET_TYPES = {".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8",
               ".js": "text/javascript; charset=utf-8", ".mjs": "text/javascript; charset=utf-8",
               ".json": "application/json; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png",
               ".jpg": "image/jpeg", ".webp": "image/webp", ".ico": "image/x-icon", ".woff2": "font/woff2"}
ASSET_SEGMENT = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$")


def desk_asset(desk_dir: Path, url_path: str) -> Path:
    """A desk's own file for a request path such as ``/app.js`` or ``/css/look.css``. Every segment is a plain
    name (no ``..``, no dot files, no drive, no backslash); the file must be inside the desk's folder."""
    rel = url_path.lstrip("/") or "index.html"
    parts = rel.split("/")
    if any(not ASSET_SEGMENT.match(p) or ".." in p for p in parts):
        raise PathRefused("not a desk file")
    if Path(parts[-1]).suffix.lower() not in ASSET_TYPES:
        raise PathRefused("not a desk file type")
    path = confined(desk_dir, "/".join(parts), "desk file")
    if not path.is_file():
        raise PathRefused("no such desk file")
    return path


def grab_name(template: str, item_id: str, t: float) -> str:
    """The file name of a frame grabbed for ``item_id`` at ``t`` seconds. Only the fixed tokens are replaced
    (never ``str.format``), and the result must be a plain image file name."""
    minutes, seconds = divmod(max(0.0, t), 60.0)
    name = (template.replace("{item}", item_id).replace("{mm}", f"{int(minutes):02d}")
            .replace("{ss}", f"{seconds:05.2f}").replace("{t}", f"{t:.3f}"))
    if not SAFE_FILE.match(name) or ".." in name or Path(name).suffix.lower() not in IMAGE_EXTS:
        raise PathRefused(f"grab name {name!r} is not a plain image file name")
    return name


def grab_pattern(template: str, item_id: str) -> re.Pattern:
    """Matches the names ``grab_name`` makes for one item, so frames grabbed earlier are listed with it."""
    out = re.escape(template)
    for token, rx in (("{item}", re.escape(item_id)), ("{mm}", r"\d{2,}"), ("{ss}", r"\d{2}\.\d{2}"),
                      ("{t}", r"\d+\.\d{3}")):
        out = out.replace(re.escape(token), rx)
    return re.compile("^" + out + "$")


# --- the set -----------------------------------------------------------------------------------------------

@dataclass
class DeskSet:
    """A loaded, checked set: ``data`` is what the page receives, the paths are resolved and confined."""
    path: Path
    data: dict
    frames_dir: Path
    decisions_path: Path
    preview_path: Path
    video: Path | None = None
    talk_session: str = ""
    crop: str = ""
    warnings: list = field(default_factory=list)

    @property
    def id(self) -> str:
        return self.data["id"]

    @property
    def folder(self) -> Path:
        return self.path.parent

    def item_ids(self) -> list[str]:
        return [i["id"] for i in self.data["items"]]


def _text(value, where: str, problems: list, required: bool = False, limit: int = 200_000) -> str:
    if value is None or value == "":
        if required:
            problems.append(f"{where}: required")
        return ""
    if isinstance(value, bool) or not isinstance(value, (str, int, float)):
        problems.append(f"{where}: must be text")
        return ""
    text = str(value)
    if len(text) > limit:
        problems.append(f"{where}: longer than {limit} characters")
    return text


def _list(value, where: str, problems: list) -> list:
    if value is None:
        return []
    if not isinstance(value, list):
        problems.append(f"{where}: must be a list")
        return []
    return value


def _dict(value, where: str, problems: list) -> dict:
    if value is None:
        return {}
    if not isinstance(value, dict):
        problems.append(f"{where}: must be an object")
        return {}
    return value


def _item(raw, where: str, problems: list, full: bool) -> dict | None:
    if not isinstance(raw, dict):
        problems.append(f"{where}: must be an object")
        return None
    iid = raw.get("id")
    if not isinstance(iid, str) or not SAFE_ID.match(iid):
        problems.append(f"{where}.id: required, letters, digits, '.', '_' or '-' (at most 64)")
        return None
    where = f"{where} ({iid})"
    item = {"id": iid, "title": _text(raw.get("title"), f"{where}.title", problems, required=True, limit=500)}
    fields = {}
    for key, value in _dict(raw.get("fields"), f"{where}.fields", problems).items():
        if not isinstance(key, str) or not SAFE_ID.match(key):
            problems.append(f"{where}.fields: bad field id {key!r}")
            continue
        fields[key] = _text(value, f"{where}.fields.{key}", problems, limit=20_000)
    item["fields"] = fields
    sections = []
    if "body" in raw and "sections" in raw:
        problems.append(f"{where}: give sections or body, not both")
    if isinstance(raw.get("body"), str):
        sections = [{"label": "", "text": raw["body"], "quote": False}]
    for n, sec in enumerate(_list(raw.get("sections"), f"{where}.sections", problems)):
        if not isinstance(sec, dict):
            problems.append(f"{where}.sections[{n}]: must be an object")
            continue
        sections.append({"label": _text(sec.get("label"), f"{where}.sections[{n}].label", problems, limit=200),
                         "text": _text(sec.get("text"), f"{where}.sections[{n}].text", problems),
                         "quote": bool(sec.get("quote"))})
    item["sections"] = sections
    for key in ("group", "where"):
        item[key] = _text(raw.get(key), f"{where}.{key}", problems, limit=500)
    if not full:
        return item
    frames, seen = [], set()
    for n, fr in enumerate(_list(raw.get("frames"), f"{where}.frames", problems)):
        fr = {"file": fr} if isinstance(fr, str) else fr
        name = fr.get("file") if isinstance(fr, dict) else None
        if not isinstance(name, str) or not SAFE_FILE.match(name) or ".." in name \
                or Path(name).suffix.lower() not in IMAGE_EXTS:
            problems.append(f"{where}.frames[{n}]: file must be a plain image file name (no folder)")
            continue
        if name in seen:
            continue
        seen.add(name)
        frames.append({"file": name, "aside": _text(fr.get("aside"), f"{where}.frames[{n}].aside", problems, limit=300)})
    item["frames"] = frames
    related = []
    for n, rel in enumerate(_list(raw.get("related"), f"{where}.related", problems)):
        rel = {"id": rel} if isinstance(rel, str) else rel
        rid = rel.get("id") if isinstance(rel, dict) else None
        if not isinstance(rid, str) or not SAFE_ID.match(rid):
            problems.append(f"{where}.related[{n}]: bad id")
            continue
        related.append({"id": rid, "why": _text(rel.get("why"), f"{where}.related[{n}].why", problems, limit=500)})
    item["related"] = related
    sug = raw.get("suggestion")
    if sug is not None:
        sug = _dict(sug, f"{where}.suggestion", problems)
        item["suggestion"] = {"verdict": _text(sug.get("verdict"), f"{where}.suggestion.verdict", problems, limit=64),
                              "target": _text(sug.get("target"), f"{where}.suggestion.target", problems, limit=200),
                              "fields": {str(k): _text(v, f"{where}.suggestion.fields.{k}", problems, limit=200)
                                         for k, v in _dict(sug.get("fields"), f"{where}.suggestion.fields",
                                                           problems).items()},
                              "why": _text(sug.get("why"), f"{where}.suggestion.why", problems, limit=20_000)}
    else:
        item["suggestion"] = None
    return item


def _verdicts(raw, problems: list) -> list:
    out, seen = [], set()
    for n, v in enumerate(_list(raw, "verdicts", problems) if raw is not None else DEFAULT_VERDICTS):
        if not isinstance(v, dict) or not isinstance(v.get("id"), str) or not SAFE_ID.match(v["id"]):
            problems.append(f"verdicts[{n}]: needs an id (letters, digits, '.', '_' or '-')")
            continue
        if v["id"] in seen:
            problems.append(f"verdicts[{n}]: {v['id']} given twice")
            continue
        seen.add(v["id"])
        key = _text(v.get("key"), f"verdicts[{n}].key", problems, limit=1)
        if key and not re.match(r"^[a-z]$", key):
            problems.append(f"verdicts[{n}].key: one lower-case letter")
            key = ""
        color = _text(v.get("color"), f"verdicts[{n}].color", problems, limit=20) or COLORS[n % len(COLORS)]
        if not COLOR_RE.match(color):
            problems.append(f"verdicts[{n}].color: a #hex colour or a CSS colour name")
            color = COLORS[n % len(COLORS)]
        label = _text(v.get("label"), f"verdicts[{n}].label", problems, limit=60) or v["id"].capitalize()
        verdict = {"id": v["id"], "label": label, "key": key,
                   "help": _text(v.get("help"), f"verdicts[{n}].help", problems, limit=300),
                   "color": color, "heading": _text(v.get("heading"), f"verdicts[{n}].heading", problems,
                                                     limit=200) or label,
                   "note_required": bool(v.get("note_required")), "target": None}
        if v.get("target") is not None:
            t = _dict(v.get("target"), f"verdicts[{n}].target", problems)
            verdict["target"] = {"label": _text(t.get("label"), f"verdicts[{n}].target.label", problems,
                                                limit=100) or "Target",
                                 "placeholder": _text(t.get("placeholder"), "target.placeholder", problems, limit=100),
                                 "report": _text(t.get("report"), "target.report", problems, limit=100) or "target:",
                                 "required": bool(t.get("required", True)),
                                 "upper": bool(t.get("upper"))}
        out.append(verdict)
    return out


def _fields(raw, problems: list) -> list:
    out = []
    for n, f in enumerate(_list(raw, "fields", problems)):
        if not isinstance(f, dict) or not isinstance(f.get("id"), str) or not SAFE_ID.match(f["id"]):
            problems.append(f"fields[{n}]: needs an id")
            continue
        values = [_text(x, f"fields[{n}].values", problems, limit=100) for x in _list(f.get("values"), "values", problems)]
        chip = f.get("chip", "")
        if chip not in ("", "bare", "labelled", "card"):
            problems.append(f"fields[{n}].chip: bare, labelled, card or empty")
            chip = ""
        out.append({"id": f["id"], "label": _text(f.get("label"), f"fields[{n}].label", problems, limit=60)
                    or f["id"].capitalize(), "values": values, "edit": bool(f.get("edit")) and bool(values),
                    "filter": bool(f.get("filter")) and bool(values), "filter_sort": bool(f.get("filter_sort")),
                    "list": int(f.get("list") or 0),
                    "chip": chip, "links": bool(f.get("links")),
                    "strong": [str(x) for x in _list(f.get("strong"), "strong", problems)]})
    return out


def _flags(raw, problems: list) -> list:
    out = []
    for n, f in enumerate(_list(raw, "flags", problems)):
        f = {"id": f} if isinstance(f, str) else f
        if not isinstance(f, dict) or not isinstance(f.get("id"), str) or not FLAG_ID.match(f["id"]):
            problems.append(f"flags[{n}]: needs an id (text, no quotes or angle brackets, at most 60)")
            continue
        out.append({"id": f["id"], "label": _text(f.get("label"), f"flags[{n}].label", problems, limit=60) or f["id"],
                    "help": _text(f.get("help"), f"flags[{n}].help", problems, limit=300),
                    "primary": bool(f.get("primary"))})
    return out


def _notes(raw, problems: list) -> list:
    out = []
    for n, f in enumerate(_list(raw, "notes", problems) if raw is not None else DEFAULT_NOTES):
        if not isinstance(f, dict) or not isinstance(f.get("id"), str) or not SAFE_ID.match(f["id"]):
            problems.append(f"notes[{n}]: needs an id")
            continue
        label = _text(f.get("label"), f"notes[{n}].label", problems, limit=60) or f["id"].capitalize()
        out.append({"id": f["id"], "label": label,
                    "placeholder": _text(f.get("placeholder"), f"notes[{n}].placeholder", problems, limit=200),
                    "report": _text(f.get("report"), f"notes[{n}].report", problems, limit=100) or label.lower()})
    return out


def _links(raw, problems: list) -> list:
    out = []
    for n, rule in enumerate(_list(raw, "links", problems)):
        if not isinstance(rule, dict) or not isinstance(rule.get("pattern"), str):
            problems.append(f"links[{n}]: needs a pattern")
            continue
        try:
            re.compile(rule["pattern"])
        except re.error as exc:
            problems.append(f"links[{n}].pattern: {exc}")
            continue
        url = rule.get("url")
        if rule.get("item"):
            out.append({"pattern": rule["pattern"], "item": True, "url": ""})
        elif isinstance(url, str) and re.match(r"^https?://[^\s\"'<>]+$", url):
            out.append({"pattern": rule["pattern"], "item": False, "url": url})
        else:
            problems.append(f"links[{n}]: give item: true, or a url starting with http:// or https:// ($1 for a group)")
    return out


def load_set(path: str | Path) -> DeskSet:
    """Read and check the set at ``path``. Raises ``SetError`` listing every problem."""
    path = Path(path).resolve()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise SetError([f"{path.name}: no such file"])
    except (OSError, ValueError) as exc:
        raise SetError([f"{path.name}: not readable JSON ({exc})"])
    if not isinstance(raw, dict):
        raise SetError(["the set must be a JSON object"])
    problems: list[str] = []
    warnings = [f"unknown key {k!r} (ignored)" for k in raw if k not in KNOWN_KEYS]
    if raw.get("schema") != SCHEMA:
        problems.append(f"schema: must be {SCHEMA!r}")
    sid = raw.get("id")
    if not isinstance(sid, str) or not SAFE_ID.match(sid):
        problems.append("id: required, letters, digits, '.', '_' or '-' (at most 64)")
        sid = "set"
    nouns = {"item": "item", "items": "items", "set": "set"}
    for key, value in _dict(raw.get("nouns"), "nouns", problems).items():
        if key in nouns:
            nouns[key] = _text(value, f"nouns.{key}", problems, limit=40) or nouns[key]
    header = []
    for n, pair in enumerate(_list(raw.get("header"), "header", problems)):
        if isinstance(pair, list) and len(pair) == 2:
            header.append([_text(pair[0], f"header[{n}]", problems, limit=100),
                           _text(pair[1], f"header[{n}]", problems, limit=5000)])
        else:
            problems.append(f"header[{n}]: a [key, value] pair")
    data = {
        "schema": SCHEMA, "id": sid,
        "title": _text(raw.get("title"), "title", problems, limit=200) or f"{sid} · triage",
        "subtitle": _text(raw.get("subtitle"), "subtitle", problems, limit=1000),
        "record": _text(raw.get("record"), "record", problems, limit=500),
        "nouns": nouns, "header": header,
        "summary": _text(raw.get("summary"), "summary", problems),
        "suggestion": {"why": _text(_dict(raw.get("suggestion"), "suggestion", problems).get("why"),
                                    "suggestion.why", problems)},
        "report_command": _text(raw.get("report_command"), "report_command", problems, limit=500),
        "verdicts": _verdicts(raw.get("verdicts"), problems),
        "fields": _fields(raw.get("fields"), problems),
        "flags": _flags(raw.get("flags"), problems),
        "notes": _notes(raw.get("notes"), problems),
        "notes_help": _text(raw.get("notes_help"), "notes_help", problems, limit=500),
        "links": _links(raw.get("links"), problems),
    }
    folder = path.parent

    def inside(rel, what, default):
        try:
            return confined(folder, rel if rel not in (None, "") else default, what)
        except PathRefused as exc:
            problems.append(str(exc))
            return folder / default

    frames = _dict(raw.get("frames"), "frames", problems)
    frames_dir = inside(frames.get("dir"), "frames.dir", "frames")
    template = _text(frames.get("grab_name"), "frames.grab_name", problems, limit=120) or DEFAULT_GRAB
    probe = template
    for token in GRAB_TOKENS:
        probe = probe.replace(token, "x")
    if "{item}" not in template or "{" in probe or "}" in probe:
        problems.append("frames.grab_name: must hold {item}; the only tokens are " + ", ".join(GRAB_TOKENS))
    else:
        try:
            grab_name(template, "x", 0.0)
        except PathRefused as exc:
            problems.append(f"frames.grab_name: {exc}")
    data["frames"] = {"grab_name": template,
                      "pick": _text(frames.get("pick"), "frames.pick", problems, limit=60) or "Keep",
                      "pick_help": _text(frames.get("pick_help"), "frames.pick_help", problems, limit=300),
                      "report": _text(frames.get("report"), "frames.report", problems, limit=60) or "frames",
                      "caption_placeholder": _text(frames.get("caption_placeholder"), "frames.caption_placeholder",
                                                   problems, limit=200) or "Caption"}
    decisions_path = inside(raw.get("decisions"), "decisions", path.stem + ".decisions.json")
    if decisions_path.suffix.lower() != ".json":
        problems.append("decisions: must be a .json file")
    rec = _dict(raw.get("recording"), "recording", problems)
    preview_path = inside(rec.get("preview"), "recording.preview", "preview.mp4")
    if preview_path.suffix.lower() != ".mp4":
        problems.append("recording.preview: must be an .mp4 file")
    video, talk_session = None, ""
    if rec.get("talk_session"):
        talk_session = _text(rec.get("talk_session"), "recording.talk_session", problems, limit=120)
        if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$", talk_session) or ".." in talk_session:
            problems.append("recording.talk_session: a session id, not a path")
            talk_session = ""
    if rec.get("video"):
        text = _text(rec.get("video"), "recording.video", problems, limit=1000)
        if "://" in text:
            problems.append("recording.video: a file, not a URL")
        elif Path(text).is_absolute():
            if rec.get("allow_outside") is True:
                video = Path(text).resolve()
            else:
                problems.append("recording.video: an absolute path needs recording.allow_outside: true")
        else:
            try:
                video = confined(folder, text, "recording.video")
            except PathRefused as exc:
                problems.append(str(exc))
        if video is not None and video.suffix.lower() not in VIDEO_EXTS:
            problems.append("recording.video: must be " + ", ".join(sorted(VIDEO_EXTS)))
            video = None
    if talk_session and video:
        problems.append("recording: give talk_session or video, not both")
    crop = _text(rec.get("crop"), "recording.crop", problems, limit=40)
    if crop and crop != "auto" and not CROP_RE.match(crop):
        problems.append("recording.crop: W:H:X:Y in pixels, or auto")
    data["recording"] = {"talk_session": talk_session, "has_video": bool(talk_session or video)}

    items, ids = [], set()
    for n, raw_item in enumerate(_list(raw.get("items"), "items", problems)):
        item = _item(raw_item, f"items[{n}]", problems, full=True)
        if item is None:
            continue
        if item["id"] in ids:
            problems.append(f"items[{n}]: id {item['id']} given twice")
            continue
        ids.add(item["id"])
        items.append(item)
    data["items"] = items
    pool = {}
    for key, raw_item in _dict(raw.get("pool"), "pool", problems).items():
        item = _item(raw_item, f"pool.{key}", problems, full=False)
        if item is not None:
            if item["id"] != key:
                problems.append(f"pool.{key}: its id is {item['id']}")
            pool[item["id"]] = item
    data["pool"] = pool
    verdict_ids = {v["id"] for v in data["verdicts"]}
    for item in items:
        sug = item.get("suggestion")
        if sug and sug["verdict"] and sug["verdict"] not in verdict_ids:
            warnings.append(f"{item['id']}: suggested verdict {sug['verdict']!r} is not one of the verdicts (not shown)")
    if problems:
        raise SetError(problems)
    return DeskSet(path=path, data=data, frames_dir=frames_dir, decisions_path=decisions_path,
                   preview_path=preview_path, video=video, talk_session=talk_session, crop=crop, warnings=warnings)


def with_grabbed_frames(desk_set: DeskSet) -> dict:
    """The set's data with each item's frames grabbed from the recording since the set was written added, as
    named frames, before the frames shown only aside."""
    data = desk_set.data
    try:
        present = sorted(p.name for p in desk_set.frames_dir.iterdir() if p.is_file())
    except OSError:
        return data
    template = data["frames"]["grab_name"]
    items = []
    for item in data["items"]:
        have = {f["file"] for f in item["frames"]}
        pattern = grab_pattern(template, item["id"])
        extra = [{"file": n, "aside": ""} for n in present if n not in have and pattern.match(n)]
        if extra:
            frames = list(item["frames"])
            at = next((i for i, f in enumerate(frames) if f["aside"]), len(frames))
            frames[at:at] = extra
            item = dict(item, frames=frames)
        items.append(item)
    return dict(data, items=items)
