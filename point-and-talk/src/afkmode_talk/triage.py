"""Triage Board: a local HTML page built from a session's ``findings.json``.

The triage agent writes structured findings; this module validates them and renders ``triage.html`` in the session
folder, deterministically, so no agent spends tokens on markup. The page is static (no server, nothing to wait on):
the owner sets Queue / Discuss / Drop per finding, picks options, changes the queue difficulty, adds notes, and copies a
compact JSON handoff back into the agent's chat. Every finding they can queue shows its fix as a picture or an animation
(``mockup`` makes them quickly), and one about the interface shows at least two proposals. Images are paths inside the session folder only, so the page never loads anything remote.

A finding whose fix depends on timing, an amount or a gesture can also have a ``preview``: a small HTML page the owner
plays with in the board, and the amounts they can adjust in it. The board draws the sliders and hands their values to
the page, and the chosen values are part of the decisions. The page runs in a sandboxed frame and the board never
listens to it, so it cannot change a decision.

``build_page`` writes the same board as one file an agent can publish to a private page (a claude.ai artifact), for an
owner in the Claude desktop app or away from this machine. That page saves the choices with itself, and its Send button
tells the agent, so nothing has to be copied.

``thumbnail`` makes the images a finding shows: a zoomed crop around what the narrator drew, the logged cursor or a
given point for the board's thumbnail, and the full frame for its lightbox.
"""

from __future__ import annotations

import base64
import hashlib
import html
import io
import json
import math
import mimetypes
import re
from pathlib import Path
from urllib.parse import quote

from . import sessions

SCHEMA = 1
FILE = "findings.json"
PAGE = "triage.html"
PAGE_DIR = "triage-page"
PAGE_IMAGE_WIDTH = 1600
PAGE_ANIMATION_WIDTH = 800
# What the published page may use: its own small store for the choices, which only its owner can read or write (the
# choices decide what gets filed), comments, so that Send can wake the agent, and dictation, for the Speak buttons.
PAGE_CAPABILITIES = {"db": {"rules": [{"path": "triage", "read": "owner", "write": "owner"}]}, "comments": {},
                     "dictation": {}}
IMAGE_DIR = "triage"
SECTIONS = ("discuss", "queue", "no_action")
SIZES = ("low", "high", "complex")
DECISIONS = ("queue", "discuss", "drop")
DECISION_KEYS = {"queue": "Q", "discuss": "D", "drop": "X"}
DEFAULT_DECISION = {"discuss": "queue", "queue": "queue", "no_action": "drop"}
ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$")
FINDING_KEYS = {"id", "section", "title", "kind", "size", "priority", "timestamp", "quote", "issue_image", "full_image",
                "fix_preview_image", "no_preview", "ui", "proposed_fix", "cause", "options", "existing_issue", "depends_on",
                "preview"}
OPTION_KEYS = {"id", "label", "description", "recommended", "image"}
MIN_UI_OPTIONS = 2
PREVIEW_KEYS = {"page", "amounts", "note"}
AMOUNT_KEYS = {"id", "label", "min", "max", "step", "value", "unit"}
MAX_AMOUNTS = 5
# A picture a preview page names, in its HTML, CSS or script: a quoted path or url(path).
PREVIEW_PICTURE = re.compile(r"""(?<=["'(])[^"'()<>\s:]+\.(?:png|jpe?g|gif|webp|svg)(?=["')])""", re.I)
# The session's best and worst moments, shown above the findings. Every board has them.
HIGHLIGHTS = {"good": "Best moments", "bad": "Worst moments"}
HIGHLIGHT_KEYS = {"timestamp", "text", "quote", "finding"}
MAX_HIGHLIGHTS = 5
MAX_TITLE_WORDS = 4


class FindingsError(ValueError):
    """findings.json is missing or does not follow the schema. ``problems`` lists every issue found."""

    def __init__(self, problems: list[str]):
        self.problems = problems
        super().__init__("findings.json is not valid:\n- " + "\n- ".join(problems))


# --- loading and validation --------------------------------------------------------------------------------

def _text(value, where: str, problems: list[str], required: bool = False) -> str:
    if value is None or value == "":
        if required:
            problems.append(f"{where}: required")
        return ""
    if not isinstance(value, (str, int, float)) or isinstance(value, bool):
        problems.append(f"{where}: must be text")
        return ""
    return str(value).strip()


def _image(session: Path, value, where: str, problems: list[str], warnings: list[str]) -> dict | None:
    if value is None or value == "":
        return None
    if not isinstance(value, str):
        problems.append(f"{where}: must be a path relative to the session folder")
        return None
    path = value.replace("\\", "/")
    if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", path) or path.startswith("/"):
        problems.append(f"{where}: {value!r} must be a path relative to the session folder, not absolute or a URL")
        return None
    root = session.resolve()
    target = (root / path).resolve()
    try:
        rel = target.relative_to(root).as_posix()
    except ValueError:
        problems.append(f"{where}: {value!r} is outside the session folder")
        return None
    exists = target.is_file()
    if not exists:
        warnings.append(f"{where}: {rel} does not exist; the board shows a placeholder")
    return {"path": rel, "src": quote(rel), "exists": exists}


def _timestamp(value, where: str, problems: list[str]) -> str:
    from .frames import parse_time
    if value is None or value == "":
        return ""
    try:
        t = parse_time(value if isinstance(value, (int, float)) and not isinstance(value, bool) else str(value))
    except ValueError:
        problems.append(f"{where}: {value!r} is not a time (seconds or mm:ss)")
        return ""
    t = int(t)
    return f"{t // 3600}:{t % 3600 // 60:02d}:{t % 60:02d}" if t >= 3600 else f"{t // 60:02d}:{t % 60:02d}"


def _options(session: Path, value, where: str, problems: list[str], warnings: list[str]) -> list[dict]:
    if value is None:
        return []
    if not isinstance(value, list):
        problems.append(f"{where}: must be a list of {{id, label, description, recommended}}")
        return []
    out, seen = [], set()
    for n, opt in enumerate(value):
        w = f"{where}[{n}]"
        if not isinstance(opt, dict):
            problems.append(f"{w}: must be an object")
            continue
        extra = sorted(set(opt) - OPTION_KEYS)
        if extra:
            warnings.append(f"{w}: unknown field(s) ignored: {', '.join(extra)}")
        oid = _text(opt.get("id"), f"{w}.id", problems, required=True)
        if oid and not ID_RE.match(oid):
            problems.append(f"{w}.id: {oid!r} must be short letters, digits, '.', '_' or '-'")
        elif oid in seen:
            problems.append(f"{w}.id: {oid!r} is used twice")
        seen.add(oid)
        out.append({"id": oid, "label": _text(opt.get("label"), f"{w}.label", problems, required=True),
                    "description": _text(opt.get("description"), f"{w}.description", problems),
                    "image": _image(session, opt.get("image"), f"{w}.image", problems, warnings),
                    "recommended": opt.get("recommended") is True})
    if sum(o["recommended"] for o in out) > 1:
        problems.append(f"{where}: at most one option can be recommended")
    elif out and not any(o["recommended"] for o in out):
        warnings.append(f"{where}: no option is recommended; the board will leave it unpicked")
    return out


def _shown(img: dict | None) -> bool:
    return bool(img and img["exists"])


def _check_pictures(f: dict, w: str, problems: list[str]) -> None:
    """The owner judges a fix by looking at it: each one they can queue has a picture, and one about the interface has
    at least two proposals to choose from, each with its own."""
    pictured = [o for o in f["options"] if _shown(o["image"])]
    if f["ui"] is None:
        problems.append(f"{w}.ui: required, true when the fix changes what the person sees or does on screen, else false")
    elif f["ui"] and (len(f["options"]) < MIN_UI_OPTIONS or len(pictured) < len(f["options"])):
        problems.append(f"{w}.options: an interface finding needs at least {MIN_UI_OPTIONS} proposals, each with an "
                        "image (afkmode talk mockup makes one)")
    elif not f["ui"] and not f["no_preview"] and not _shown(f["fix_preview_image"]) and (
            not pictured or len(pictured) < len(f["options"])):
        problems.append(f"{w}: show the fix, with fix_preview_image or an image on every option (afkmode talk mockup "
                        "makes one), or say in no_preview why there is nothing to see")


def _preview_page(session: Path, value, where: str, problems: list[str]) -> str:
    """The preview's HTML with its pictures packed inside, because its sandboxed frame can load nothing."""
    ref = _image(session, value, where, problems, [])
    if not ref or not ref["exists"]:
        problems.append(f"{where}: required, the path of an existing HTML page in the session folder")
        return ""
    page = session / ref["path"]

    def pack(m: re.Match) -> str:
        path = (page.parent / m[0]).resolve()
        if not path.is_relative_to(session.resolve()) or not path.is_file():
            problems.append(f"{where}: its picture {m[0]!r} is not a file in the session folder")
            return m[0]
        kind = mimetypes.guess_type(path.name)[0] or "image/webp"
        return f"data:{kind};base64," + base64.b64encode(path.read_bytes()).decode("ascii")

    return PREVIEW_PICTURE.sub(pack, page.read_text(encoding="utf-8-sig"))


def _preview(session: Path, value, where: str, problems: list[str], warnings: list[str]) -> dict:
    if not isinstance(value, dict):
        problems.append(f"{where}: must be an object {{page, amounts, note}}")
        return {"html": "", "note": "", "amounts": []}
    extra = sorted(set(value) - PREVIEW_KEYS)
    if extra:
        warnings.append(f"{where}: unknown field(s) ignored: {', '.join(extra)}")
    given = value.get("amounts")
    if not isinstance(given, list) or not 1 <= len(given) <= MAX_AMOUNTS:
        problems.append(f"{where}.amounts: a preview needs 1 to {MAX_AMOUNTS} amounts the owner can adjust, each "
                        "{id, label, min, max, step, value, unit}")
        given = []
    amounts, seen = [], set()
    for n, a in enumerate(given):
        w = f"{where}.amounts[{n}]"
        if not isinstance(a, dict):
            problems.append(f"{w}: must be an object")
            continue
        extra = sorted(set(a) - AMOUNT_KEYS)
        if extra:
            warnings.append(f"{w}: unknown field(s) ignored: {', '.join(extra)}")
        aid = _text(a.get("id"), f"{w}.id", problems, required=True)
        if aid and (not ID_RE.match(aid) or aid in seen):
            problems.append(f"{w}.id: {aid!r} must be unique, in short letters, digits, '.', '_' or '-'")
        seen.add(aid)
        numbers = {k: a.get(k) for k in ("min", "max", "step", "value")}
        if any(isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) for v in numbers.values()):
            problems.append(f"{w}: min, max, step and value must be numbers")
        elif not numbers["min"] <= numbers["value"] <= numbers["max"] or not 0 < numbers["step"] <= (
                numbers["max"] - numbers["min"]):
            problems.append(f"{w}: value must be between min and max, and step must fit between them")
        amounts.append({"id": aid, "label": _text(a.get("label"), f"{w}.label", problems, required=True),
                        "unit": _text(a.get("unit"), f"{w}.unit", problems), **numbers})
    return {"html": _preview_page(session, value.get("page"), f"{where}.page", problems),
            "note": _text(value.get("note"), f"{where}.note", problems), "amounts": amounts}


def _highlights(value, ids: set, problems: list[str], warnings: list[str]) -> dict:
    """The best and worst moments: ``{"good": [...], "bad": [...]}``, most important first. Both lists are required,
    so that a review never leaves them out; an empty one says that it looked and found none."""
    if not isinstance(value, dict) or any(not isinstance(value.get(k), list) for k in HIGHLIGHTS):
        problems.append('highlights: required, {"good": [...], "bad": [...]} with the session\'s top moments, each '
                        "{timestamp, text, quote, finding} (an empty list if there were none)")
        return {k: [] for k in HIGHLIGHTS}
    out = {}
    for kind in HIGHLIGHTS:
        out[kind] = []
        if len(value[kind]) > MAX_HIGHLIGHTS:
            warnings.append(f"highlights.{kind}: more than {MAX_HIGHLIGHTS} moments; keep the top ones")
        for n, m in enumerate(value[kind]):
            w = f"highlights.{kind}[{n}]"
            if not isinstance(m, dict):
                problems.append(f"{w}: must be an object")
                continue
            extra = sorted(set(m) - HIGHLIGHT_KEYS)
            if extra:
                warnings.append(f"{w}: unknown field(s) ignored: {', '.join(extra)}")
            finding = _text(m.get("finding"), f"{w}.finding", problems)
            if finding and finding not in ids:
                problems.append(f"{w}.finding: {finding!r} is not the id of a finding")
            out[kind].append({"timestamp": _timestamp(m.get("timestamp"), f"{w}.timestamp", problems),
                              "text": _text(m.get("text"), f"{w}.text", problems, required=True),
                              "quote": _text(m.get("quote"), f"{w}.quote", problems), "finding": finding})
    return out


def _refs(value, where: str, problems: list[str]) -> list[str]:
    if value is None or value == "":
        return []
    items = value if isinstance(value, list) else [value]
    out = []
    for item in items:
        text = _text(item, where, problems)
        if text:
            out.append(f"#{text}" if text.isdigit() else text)
    return out


def load(session: Path, path: Path | None = None) -> tuple[dict, list[str]]:
    """Read and validate ``findings.json``. Returns the normalised document and a list of warnings (things the
    board can still show, such as a missing image file). Raises FindingsError listing every problem."""
    path = path or session / FILE
    try:
        raw = json.loads(path.read_text(encoding="utf-8-sig"))
    except FileNotFoundError:
        raise FindingsError([f"{path} does not exist; write it first (see the triage skill's PROCEDURE.md)"]) from None
    except json.JSONDecodeError as exc:
        raise FindingsError([f"{path} is not valid JSON: {exc}"]) from None
    if not isinstance(raw, dict) or not isinstance(raw.get("findings"), list):
        raise FindingsError(['the file must be an object with a "findings" list'])
    problems: list[str] = []
    warnings: list[str] = []
    schema = raw.get("schema", SCHEMA)
    if schema != SCHEMA:
        problems.append(f"schema: {schema!r} is not supported (expected {SCHEMA})")
    # Each round of the same session keeps its own choices, so an answered note does not come back.
    round_no = raw.get("round", 1)
    if isinstance(round_no, bool) or not isinstance(round_no, int) or not 1 <= round_no <= 99:
        problems.append("round: must be a whole number, 1 or more")
        round_no = 1
    findings, ids = [], set()
    for n, f in enumerate(raw["findings"]):
        if not isinstance(f, dict):
            problems.append(f"findings[{n}]: must be an object")
            continue
        fid = _text(f.get("id"), f"findings[{n}].id", problems, required=True)
        w = f"finding {fid or n}"
        if fid and not ID_RE.match(fid):
            problems.append(f"{w}: id must be short letters, digits, '.', '_' or '-'")
        elif fid in ids:
            problems.append(f"{w}: id is used twice")
        ids.add(fid)
        extra = sorted(set(f) - FINDING_KEYS)
        if extra:
            warnings.append(f"{w}: unknown field(s) ignored: {', '.join(extra)}")
        section = f.get("section")
        if section not in SECTIONS:
            problems.append(f"{w}.section: must be one of {', '.join(SECTIONS)}")
            section = "discuss"
        title = _text(f.get("title"), f"{w}.title", problems, required=True)
        if len(title.split()) > MAX_TITLE_WORDS:
            warnings.append(f"{w}.title: {title!r} has more than {MAX_TITLE_WORDS} words; shorten it")
        actionable = section != "no_action"
        size = _text(f.get("size"), f"{w}.size", problems, required=actionable)
        if size and size not in SIZES:
            problems.append(f"{w}.size: must be one of {', '.join(SIZES)}")
        ui = f.get("ui")
        if ui is not None and not isinstance(ui, bool):
            problems.append(f"{w}.ui: must be true or false")
            ui = False
        findings.append({
            "id": fid, "section": section, "title": title,
            "kind": _text(f.get("kind"), f"{w}.kind", problems, required=True),
            "size": size,
            "priority": _text(f.get("priority"), f"{w}.priority", problems),
            "timestamp": _timestamp(f.get("timestamp"), f"{w}.timestamp", problems),
            "quote": _text(f.get("quote"), f"{w}.quote", problems),
            "issue_image": _image(session, f.get("issue_image"), f"{w}.issue_image", problems, warnings),
            "full_image": _image(session, f.get("full_image"), f"{w}.full_image", problems, warnings),
            "fix_preview_image": _image(session, f.get("fix_preview_image"), f"{w}.fix_preview_image", problems,
                                        warnings),
            "no_preview": _text(f.get("no_preview"), f"{w}.no_preview", problems), "ui": ui,
            "proposed_fix": _text(f.get("proposed_fix"), f"{w}.proposed_fix", problems, required=actionable),
            "cause": _text(f.get("cause"), f"{w}.cause", problems),
            "options": _options(session, f.get("options"), f"{w}.options", problems, warnings),
            "existing_issue": (_refs(f.get("existing_issue"), f"{w}.existing_issue", problems) or [""])[0],
            "depends_on": _refs(f.get("depends_on"), f"{w}.depends_on", problems),
        })
        # Only on findings that have one, so that the others keep their key and the choices made on them.
        if f.get("preview") is not None:
            findings[-1]["preview"] = _preview(session, f["preview"], f"{w}.preview", problems, warnings)
        if actionable:
            _check_pictures(findings[-1], w, problems)
    highlights = _highlights(raw.get("highlights"), ids, problems, warnings)
    session_id = _text(raw.get("session_id"), "session_id", problems)
    if not findings and not problems:
        problems.append("findings: the list is empty")
    if problems:
        raise FindingsError(problems + [f"(warning) {w}" for w in warnings])
    meta = sessions.read_json(session / "session.json", {}) or {}
    project = meta.get("project") or {}
    doc = {"round": round_no, "session_id": session_id or meta.get("session_id") or session.name,
           "project": project.get("name") or "", "branch": project.get("branch") or "",
           "commit": (project.get("commit") or "")[:10],
           "duration_s": (meta.get("recording") or {}).get("duration_s"), "highlights": highlights, "findings": findings}
    return doc, warnings


# --- rendering ---------------------------------------------------------------------------------------------

def _e(text) -> str:
    return html.escape(str(text), quote=True)


def _before(f: dict) -> dict | None:
    return f["full_image"] or f["issue_image"]


def _views(f: dict) -> list[dict]:
    """Every picture of a finding, in the order the image viewer shows them."""
    views = [{"key": "before", "label": "Now", "src": _before(f)["src"]}] if _shown(_before(f)) else []
    if _shown(f["fix_preview_image"]):
        views.append({"key": "after", "label": "Fix preview", "src": f["fix_preview_image"]["src"]})
    return views + [{"key": f"option:{o['id']}", "label": f"{o['id']}. {o['label']}", "src": o["image"]["src"]}
                    for o in f["options"] if _shown(o["image"])]


def _fix_view(f: dict) -> dict | None:
    """The picture that stands for the fix: its preview, else the recommended option's, else the first option's."""
    fixes = [v for v in _views(f) if v["key"] != "before"]
    rec = next((f"option:{o['id']}" for o in f["options"] if o["recommended"]), None)
    return next((v for v in fixes if v["key"] in ("after", rec)), fixes[0] if fixes else None)


def _thumb(f: dict, which: str, small: bool = False) -> str:
    label = "Now" if which == "before" else "Fix"
    cls = "thumb small" if small else "thumb"
    if which == "before":
        # Without a crop, the full frame.
        img = f["issue_image"] if _shown(f["issue_image"]) else _before(f) if _shown(_before(f)) else None
        missing = f["issue_image"] or f["full_image"]
        src, view = img and img["src"], "before"
        reason = "Image missing" if missing else "No image"
    else:
        shown = _fix_view(f)
        src, view = shown and shown["src"], shown and shown["key"]
        reason = f["no_preview"] or "No preview"
    if not src:
        return f'<div class="{cls} empty"><span>{_e(reason)}</span></div>'
    mark = " data-fix" if which == "after" else ""
    return (f'<button type="button" class="{cls}" data-lightbox="{_e(view)}"{mark} aria-label="{label}: open full size">'
            f'<img src="{src}" alt="{label}: {_e(f["title"])}" loading="lazy"><span class="cap">{label}</span></button>')


def _tags(f: dict) -> str:
    parts = [f["kind"], (f"P{f['priority']}" if f["priority"].isdigit() else f["priority"])]
    return "".join(f'<span class="tag">{_e(p)}</span>' for p in parts if p)


def _quote(f: dict) -> str:
    if not f["quote"] and not f["timestamp"]:
        return ""
    when = f' <time>[{_e(f["timestamp"])}]</time>' if f["timestamp"] else ""
    said = f"&ldquo;{_e(f['quote'])}&rdquo;" if f["quote"] else ""
    return f'<blockquote class="quote">{said}{when}</blockquote>'


def _options_html(f: dict) -> str:
    if not f["options"]:
        return ""
    cards = []
    for o in f["options"]:
        rec = '<span class="rec">Recommended</span>' if o["recommended"] else ""
        desc = f'<span class="odesc">{_e(o["description"])}</span>' if o["description"] else ""
        # The picture is part of the button: clicking it picks the option. Its corner opens it full size.
        shown = _shown(o["image"])
        pic = f'<img class="opic" src="{o["image"]["src"]}" alt="{_e(o["label"])}" loading="lazy">' if shown else ""
        zoom = (f'<button type="button" class="ozoom" data-lightbox="option:{_e(o["id"])}" '
                f'aria-label="{_e(o["label"])}: open full size" title="Open full size">&#x2922;</button>' if shown else "")
        cards.append(f'<div class="ocard"><button type="button" class="option" data-option="{_e(o["id"])}" '
                     f'aria-pressed="false">{pic}<span class="ohead"><span class="oid">{_e(o["id"])}</span>'
                     f'<span class="olabel">{_e(o["label"])}</span>{rec}</span>{desc}</button>{zoom}</div>')
    pictured = " pictured" if any(_shown(o["image"]) for o in f["options"]) else ""
    return (f'<div class="options{pictured}" role="group" aria-label="Options">{"".join(cards)}</div>'
            '<p class="option-status" role="status" hidden>No option picked</p>')


def _play(f: dict) -> str:
    """Opens the finding's preview. The amounts chosen in it stand beside the button."""
    if "preview" not in f:
        return ""
    return ('<p class="play-line"><button type="button" class="play" data-play title="Play the preview (P)">'
            '&#9654; Play preview</button><span class="amounts"></span></p>')


def _facts(f: dict) -> str:
    rows = []
    if f["cause"]:
        rows.append(f'<p class="fact"><b>Cause</b> {_e(f["cause"])}</p>')
    if f["existing_issue"]:
        rows.append(f'<p class="fact"><b>Existing</b> {_e(f["existing_issue"])}</p>')
    if f["depends_on"]:
        rows.append(f'<p class="fact"><b>Depends on</b> {_e(", ".join(f["depends_on"]))}</p>')
    return "".join(rows)


def _decide(f: dict) -> str:
    buttons = "".join(f'<button type="button" class="seg {d}" data-decide="{d}" aria-pressed="false" '
                      f'title="{d.capitalize()} ({DECISION_KEYS[d]})">'
                      f'{d.capitalize()}</button>' for d in DECISIONS)
    return f'<div class="decide" role="group" aria-label="Decision for {_e(f["id"])}">{buttons}</div>'


def _size(f: dict) -> str:
    """The difficulty the task is queued with (it picks the model). Pressing it changes it."""
    return ('<button type="button" class="size" data-size title="Queue difficulty: it picks the model that does the '
            'task. Click to change (L)"></button>')


def _mic(f: dict) -> str:
    """Hidden until the page finds that it can take dictation: from the browser, or on a published page from Claude."""
    return (f'<button type="button" class="mic" hidden aria-pressed="false" aria-label="Dictate a note for {_e(f["id"])}" '
            f'title="Dictate a note"><svg viewBox="0 0 16 16" aria-hidden="true"><rect x="5.5" y="1" width="5" height="8.5" '
            f'rx="2.5"/><path d="M3 7.5a5 5 0 0 0 10 0M8 12.5V15"/></svg><span>Speak</span></button>')


def _note(f: dict, always: bool) -> str:
    hidden = "" if always else " hidden"
    return (f'<div class="note-wrap"{hidden}><textarea class="note" rows="2" maxlength="2000" '
            f'aria-label="Note for {_e(f["id"])}" placeholder="Note for the agent (optional)"></textarea>'
            f'<p class="heard" hidden></p></div>')


def _card(f: dict) -> str:
    # Pictures of the options are on their buttons.
    options_pictured = any(_shown(o["image"]) for o in f["options"])
    thumbs = _thumb(f, "before") + (_thumb(f, "after") if _shown(f["fix_preview_image"]) or not options_pictured else "")
    fix = f'<p class="fix"><b>Proposed</b> {_e(f["proposed_fix"])}</p>' if f["proposed_fix"] else ""
    return (f'<article class="item card" id="f-{_e(f["id"])}" data-id="{_e(f["id"])}" '
            f'data-default="{DEFAULT_DECISION[f["section"]]}" data-note-always="1">'
            f'<div class="thumbs">{thumbs}</div><div class="body">'
            f'<header class="head"><span class="fid">{_e(f["id"])}</span><h3>{_e(f["title"])}</h3>'
            f'<span class="tags">{_tags(f)}</span></header>'
            f'{_quote(f)}{fix}{_options_html(f)}{_play(f)}{_facts(f)}'
            f'<div class="controls">{_decide(f)}{_size(f)}{_mic(f)}</div>{_note(f, True)}</div></article>')


def _row(f: dict) -> str:
    fix = _thumb(f, "after", small=True) if f["section"] != "no_action" else ""
    full = _before(f)
    big = (f'<button type="button" class="full" data-lightbox="before"><img src="{full["src"]}" '
           f'alt="Screenshot: {_e(f["title"])}" loading="lazy"></button>' if full and full["exists"] else "")
    detail = (f'<div class="detail" hidden><div class="detail-text">{_quote(f)}{_options_html(f)}{_facts(f)}'
              f'</div>{big}</div>')
    line = _e(f["proposed_fix"]) or "&nbsp;"
    return (f'<article class="item row" id="f-{_e(f["id"])}" data-id="{_e(f["id"])}" '
            f'data-default="{DEFAULT_DECISION[f["section"]]}">'
            f'<div class="row-main"><div class="row-thumbs">{_thumb(f, "before", small=True)}{fix}</div>'
            f'<button type="button" class="expand" aria-expanded="false">'
            f'<span class="row-title"><span class="fid">{_e(f["id"])}</span><span class="title">{_e(f["title"])}</span>'
            f'</span><span class="line">{line}</span></button>'
            f'<span class="tags">{_tags(f)}</span>'
            f'<div class="controls">{_decide(f)}{_size(f)}<button type="button" class="note-btn" '
            f'aria-label="Add a note" title="Add a note">Note</button>{_mic(f)}</div></div>'
            f'{_play(f)}{detail}{_note(f, False)}</article>')


def _moments(highlights: dict) -> str:
    """The best and worst moments, side by side above the findings."""
    lists = []
    for kind, title in HIGHLIGHTS.items():
        rows = []
        for m in highlights[kind]:
            when = f'<time>{_e(m["timestamp"])}</time> ' if m["timestamp"] else ""
            said = f' <q>{_e(m["quote"])}</q>' if m["quote"] else ""
            link = f' <a class="fid" href="#f-{_e(m["finding"])}">{_e(m["finding"])}</a>' if m["finding"] else ""
            rows.append(f'<li>{when}{_e(m["text"])}{said}{link}</li>')
        body = f'<ol>{"".join(rows)}</ol>' if rows else '<p class="hint">None in this session.</p>'
        lists.append(f'<section class="moments {kind}"><h2>{title}</h2>{body}</section>')
    return f'<div class="highlights">{"".join(lists)}</div>'


def _script_json(data) -> str:
    return (json.dumps(data, ensure_ascii=True, separators=(",", ":"))
            .replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026"))


def _store_id(doc: dict) -> str:
    return doc["session_id"] + (f"_round{doc['round']}" if doc["round"] > 1 else "")


def render(doc: dict, online: bool = False) -> str:
    findings = doc["findings"]
    by = {s: [f for f in findings if f["section"] == s] for s in SECTIONS}
    data = {
        "session": doc["session_id"], "store": _store_id(doc), "online": online,
        "findings": [{
            "id": f["id"], "key": hashlib.sha256(json.dumps(f, sort_keys=True).encode()).hexdigest()[:16],
            "title": f["title"], "def": DEFAULT_DECISION[f["section"]],
            "options": [o["id"] for o in f["options"]],
            "rec": next((o["id"] for o in f["options"] if o["recommended"]), None),
            "size": f["size"] or "high", "views": _views(f),
            "choices": [{"id": o["id"], "label": o["label"]} for o in f["options"]] if "preview" in f else [],
            "preview": f.get("preview"),
        } for f in findings],
    }
    head = [doc["project"], doc["session_id"], f"round {doc['round']}" if doc["round"] > 1 else ""]
    if doc["branch"] or doc["commit"]:
        head.append(" ".join(x for x in (doc["branch"], doc["commit"] and f"@ {doc['commit']}") if x))
    if doc["duration_s"]:
        m, s = divmod(int(doc["duration_s"]), 60)
        head.append(f"{m}:{s:02d} recorded")
    sub = " &middot; ".join(_e(h) for h in head if h)

    def section(key: str, title: str, hint: str, body: str, extra: str = "") -> str:
        if not by[key]:
            return ""
        return (f'<section class="sec sec-{key}"><header class="sec-head"><h2>{title} '
                f'<span class="count">{len(by[key])}</span></h2><p class="hint">{hint}</p>{extra}</header>'
                f'{body}</section>')

    parts = [
        _moments(doc["highlights"]),
        section("discuss", "Needs discussion", "Design decisions and uncertain fixes. They are queued with the "
                "selected option unless you change it. Choose Discuss to talk about one first.",
                "".join(_card(f) for f in by["discuss"])),
        section("queue", "Ready to queue", "Filed as proposed unless you change them. Click a row for details.",
                '<div class="rows">' + "".join(_row(f) for f in by["queue"]) + "</div>",
                '<button type="button" class="link" data-all="queue">Reset all to Queue</button>'),
    ]
    if by["no_action"]:
        parts.append(f'<details class="sec sec-no_action"><summary><h2>Duplicates / no action '
                     f'<span class="count">{len(by["no_action"])}</span></h2><span class="hint">Dropped unless you '
                     f'change them.</span></summary><div class="rows">'
                     f'{"".join(_row(f) for f in by["no_action"])}</div></details>')
    return (TEMPLATE.replace("{{HEAD}}", PAGE_HEAD if online else LOCAL_HEAD)
            .replace("{{PICTURES}}", PAGE_PICTURES if online else "")
            .replace("{{SUBMIT}}", PAGE_SUBMIT if online else LOCAL_SUBMIT)
            .replace("{{TITLE}}", _e(f"Triage · {doc['project'] or doc['session_id']}"))
            .replace("{{SUB}}", sub).replace("{{SECTIONS}}", "".join(parts))
            .replace("{{STYLE}}", STYLE).replace("{{SCRIPT}}", SCRIPT).replace("{{DATA}}", _script_json(data)))


def build(session: Path, open_browser: bool = True) -> dict:
    """Validate findings.json, write triage.html next to it and open it in the default browser."""
    doc, warnings = load(session)
    page = session / PAGE
    page.write_text(render(doc), encoding="utf-8", newline="\n")
    opened = False
    if open_browser:
        import webbrowser
        opened = webbrowser.open(page.resolve().as_uri())
    counts = {s: sum(f["section"] == s for f in doc["findings"]) for s in SECTIONS}
    return {"page": str(page), "opened": opened, "findings": len(doc["findings"]), "sections": counts,
            "warnings": warnings}


def _pack(path: Path) -> str:
    """A picture as a small data URL. An animation stays one."""
    from PIL import Image, ImageSequence

    packed = io.BytesIO()
    with Image.open(path) as im:
        if getattr(im, "is_animated", False):
            frames, times = [], []
            for frame in ImageSequence.Iterator(im):
                times.append(frame.info.get("duration", 100))
                small = frame.convert("RGB")
                small.thumbnail((PAGE_ANIMATION_WIDTH, PAGE_ANIMATION_WIDTH), Image.LANCZOS)
                frames.append(small)
            frames[0].save(packed, "WEBP", save_all=True, append_images=frames[1:], duration=times, loop=0, quality=72,
                           method=4)
        else:
            small = im.convert("RGB")
            small.thumbnail((PAGE_IMAGE_WIDTH, PAGE_IMAGE_WIDTH), Image.LANCZOS)
            small.save(packed, "WEBP", quality=78, method=6)
    return "data:image/webp;base64," + base64.b64encode(packed.getvalue()).decode("ascii")


def build_page(session: Path, folder: Path | None = None) -> dict:
    """Write the board as one file, ``index.html`` in ``folder`` (default: ``triage-page/`` in the session), and
    return what an agent needs to publish it. The images the board shows are packed inside, scaled down for a mobile
    connection; nothing else of the session leaves it. ``folder`` is for an agent that may only publish from its own
    project's folders."""
    doc, warnings = load(session)
    out = (folder or session / PAGE_DIR).resolve()
    out.mkdir(parents=True, exist_ok=True)
    images: dict[str, str] = {}
    for f in doc["findings"]:
        for img in (f["issue_image"], f["full_image"], f["fix_preview_image"], *(o["image"] for o in f["options"])):
            if _shown(img) and img["src"] not in images:
                images[img["src"]] = _pack(session / img["path"])
    text = render(doc, online=True)
    # Each picture is stored once; the script gives it to every element that shows it.
    text = re.sub(r'(<img(?: class="opic")?) src="', r'\1 data-src="', text).replace("{{IMAGES}}", json.dumps(images))
    page = out / "index.html"
    page.write_text(text, encoding="utf-8", newline="\n")
    return {"title": f"Triage: {doc['project'] or doc['session_id']}",
            "files": [{"as": "index.html", "path": str(page)}],
            "capabilities": PAGE_CAPABILITIES, "decisions": f"triage/{_store_id(doc)}",
            "bytes": page.stat().st_size, "findings": len(doc["findings"]), "warnings": warnings}


# --- thumbnails --------------------------------------------------------------------------------------------

def _point(text: str) -> tuple[float, float]:
    m = re.match(r"^\s*(-?\d+(?:\.\d+)?)\s*[:,x]\s*(-?\d+(?:\.\d+)?)\s*$", text)
    if not m:
        raise ValueError(f"Not a point: {text!r} (use X:Y in image pixels)")
    return float(m.group(1)), float(m.group(2))


def thumbnail(session: Path, fid: str, t: float | None = None, image: str | None = None, center: str | None = None,
              crop: str | None = None, zoom: float = 3.0, width: int = 480) -> dict:
    """Make ``triage/<id>_issue.jpg`` (a zoomed crop) and, from a time, ``triage/<id>_full.jpg`` (the whole frame).
    The crop is centred on ``center``; else, at or just after a red-marker drawing, on the drawing, widened to hold all
    of it; else on the cursor. The cursor is ringed when the session logged it, except over a drawing. Returns paths
    relative to the session, ready to paste into findings.json as ``issue_image`` and ``full_image``."""
    from PIL import Image

    if not ID_RE.match(fid):
        raise ValueError(f"{fid!r}: use the finding id (letters, digits, '.', '_' or '-')")
    if (t is None) == (image is None):
        raise ValueError("Give a time (-t) or an existing image (--image), not both.")
    if zoom < 1:
        raise ValueError("--zoom must be at least 1")
    out_dir = session / IMAGE_DIR
    out_dir.mkdir(exist_ok=True)
    result: dict = {"id": fid}
    focus = _point(center) if center else None
    marks = None                                  # the drawing's box in the (cropped) frame's pixels
    if t is not None:
        from . import annotations, frames, mouse
        drawing = annotations.at(session, t) if focus is None else None
        if drawing:
            x, y, w, h = drawing["bbox"]
            if crop:
                cw, ch, cx, cy = mouse.parse_crop(crop)
                left, top = max(0, x - cx), max(0, y - cy)
                w, h = min(cw, x - cx + w) - left, min(ch, y - cy + h) - top
                x, y = left, top
            if w > 0 and h > 0:                   # else the drawing is outside the crop
                marks = (w, h)
                focus = (x + w / 2, y + h / 2)
                result.update(focus_from="annotation", annotation=drawing)
        try:
            item = frames.extract(session, [t], fmt="jpg", crop=crop, mark_cursor=marks is None, subdir=IMAGE_DIR)[0]
        except FileNotFoundError as exc:          # no mouse.csv (mouse.NoMouseLog) or no recording
            if not sessions.recording_file(session):
                raise
            item = frames.extract(session, [t], fmt="jpg", crop=crop, subdir=IMAGE_DIR)[0]
            result["cursor_note"] = str(exc)
        source = Path(item["path"])
        result["actual"] = item["actual"]
        cur = item.get("cursor") or {}
        if focus is None and cur.get("x") is not None and cur.get("in_frame", True):
            focus = (float(cur["x"]), float(cur["y"]))
            result["focus_from"] = "cursor"
        with Image.open(source) as im:
            full = im.convert("RGB")
        full_path = out_dir / f"{fid}_full.jpg"
        full.save(full_path, quality=88)
        result["full_image"] = full_path.relative_to(session).as_posix()
    else:
        source = Path(image)
        if not source.is_absolute():
            source = session / source
        with Image.open(source) as im:
            full = im.convert("RGB")
        try:
            result["full_image"] = source.resolve().relative_to(session.resolve()).as_posix()
        except ValueError:                        # outside the session: keep a copy so the board can show it
            full_path = out_dir / f"{fid}_full.jpg"
            full.save(full_path, quality=88)
            result["full_image"] = full_path.relative_to(session).as_posix()
    if focus is None:
        result["note"] = "no cursor or --center: the thumbnail is the whole frame, scaled down"
        box = (0, 0, full.width, full.height)
    else:
        result.setdefault("focus_from", "center")
        result["focus"] = [round(focus[0]), round(focus[1])]
        share = 1 / zoom                          # of the frame's width and height that the thumbnail shows
        if marks:
            share = min(1.0, max(share, 1.2 * marks[0] / full.width, 1.2 * marks[1] / full.height))
        bw, bh = max(1, round(full.width * share)), max(1, round(full.height * share))
        x0 = min(max(0, round(focus[0] - bw / 2)), full.width - bw)
        y0 = min(max(0, round(focus[1] - bh / 2)), full.height - bh)
        box = (x0, y0, x0 + bw, y0 + bh)
    thumb = full.crop(box)
    if thumb.width > width:
        thumb = thumb.resize((width, max(1, round(thumb.height * width / thumb.width))), Image.LANCZOS)
    issue_path = out_dir / f"{fid}_issue.jpg"
    thumb.save(issue_path, quality=88)
    result["issue_image"] = issue_path.relative_to(session).as_posix()
    result["box"] = list(box)
    return result


# --- page template -----------------------------------------------------------------------------------------

LOCAL_HEAD = """<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' file: data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">"""

# The page's host sets the content security policy of a published board.
PAGE_HEAD = """<meta name="claude:search" content="A triage board: a list of playtest findings with screenshots and proposed fixes. The owner sets each one to Queue, Discuss or Drop, picks options, adds notes and sends the decisions.">"""

PAGE_PICTURES = """<script id="images" type="application/json">{{IMAGES}}</script>
"""

LOCAL_SUBMIT = """<button type="button" class="submit" data-copy>Copy triage decisions</button>"""
PAGE_SUBMIT = """<button type="button" class="link" data-copy>Copy</button>
  <button type="button" class="submit" data-send>Send decisions</button>"""

TEMPLATE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
{{HEAD}}
<title>{{TITLE}}</title>
<style>{{STYLE}}</style>
</head>
<body>
<header class="top"><h1>Triage Board</h1><p class="sub">{{SUB}}</p>
<p class="keys"><kbd>J</kbd> <kbd>K</kbd> next, previous &middot; <kbd>Q</kbd> Queue &middot; <kbd>D</kbd> Discuss &middot; <kbd>X</kbd> Drop &middot; <kbd>1</kbd>&ndash;<kbd>9</kbd> option &middot; <kbd>L</kbd> difficulty &middot; <kbd>N</kbd> note, <kbd>Esc</kbd> to leave it<span class="mic-key" hidden> &middot; <kbd>S</kbd> speak</span> &middot; <kbd>E</kbd> details &middot; <kbd>I</kbd> image<span class="play-key" hidden> &middot; <kbd>P</kbd> play preview</span></p></header>
<main>{{SECTIONS}}</main>
<footer class="bar">
  <div class="counts" aria-live="polite"><b data-count="queue">0</b> Queue &middot; <b data-count="discuss">0</b> Discuss &middot; <b data-count="drop">0</b> Drop<span class="changed-count" hidden></span></div>
  <span class="status" role="status"></span>
  <button type="button" class="link" data-reset>Reset</button>
  {{SUBMIT}}
  <textarea class="payload" readonly hidden aria-label="Triage decisions to paste into the agent chat"></textarea>
</footer>
<dialog id="lightbox" aria-label="Image viewer">
  <div class="lb-head">
    <strong class="lb-title"></strong>
    <div class="tabs" role="tablist"></div>
    <button type="button" class="lb-close" aria-label="Close">&times;</button>
  </div>
  <div class="lb-body"></div>
</dialog>
<dialog id="player" aria-label="Preview">
  <div class="lb-head">
    <strong class="lb-title"></strong>
    <div class="tabs" role="group" aria-label="Options"></div>
    <button type="button" class="lb-close" aria-label="Close">&times;</button>
  </div>
  <div class="stage"></div>
  <div class="knobs"></div>
  <p class="limits"><span></span><button type="button" class="link" data-proposed>Back to the proposed amounts</button></p>
</dialog>
<script id="triage-data" type="application/json">{{DATA}}</script>
{{PICTURES}}<script>{{SCRIPT}}</script>
</body>
</html>
"""

STYLE = """
:root{--bg:#f5f6f8;--panel:#fff;--ink:#1d2129;--muted:#5d6675;--line:#dde1e7;--accent:#2f6fde;
--q:#1f8a4c;--d:#c77700;--x:#8a8f98;--shadow:0 1px 2px rgba(0,0,0,.06),0 2px 8px rgba(0,0,0,.05);color-scheme:light dark}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){--bg:#15171b;--panel:#1e2127;--ink:#e7e9ee;--muted:#9aa3b2;--line:#323844;
--accent:#6b9cff;--q:#3fbf74;--d:#f0a030;--x:#8a8f98;--shadow:none}}
:root[data-theme=light]{color-scheme:light}
:root[data-theme=dark]{color-scheme:dark;--bg:#15171b;--panel:#1e2127;--ink:#e7e9ee;--muted:#9aa3b2;--line:#323844;
--accent:#6b9cff;--q:#3fbf74;--d:#f0a030;--x:#8a8f98;--shadow:none}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif;padding-bottom:84px}
.top{padding:18px 24px 6px;max-width:1180px;margin:0 auto}
h1{margin:0;font-size:20px}.sub{margin:2px 0 0;color:var(--muted)}
main{max-width:1180px;margin:0 auto;padding:0 24px}
.keys{margin:6px 0 0;color:var(--muted);font-size:12px}
kbd{font:600 11px ui-monospace,Consolas,monospace;border:1px solid var(--line);border-bottom-width:2px;border-radius:4px;padding:0 4px;background:var(--panel)}
.highlights{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:12px;margin-top:16px}
.moments{padding:12px 16px;background:var(--panel);border:1px solid var(--line);border-top:4px solid var(--q);border-radius:10px;box-shadow:var(--shadow)}
.moments.bad{border-top-color:var(--d)}.moments ol{margin:8px 0 0;padding-left:20px}.moments li{margin:6px 0}
.moments time{font-weight:600;font-variant-numeric:tabular-nums}.moments q{color:var(--muted);font-style:italic}.moments a{text-decoration:none}
.item{scroll-margin:16px 0 100px}.item:focus{outline:none}.item.current{outline:2px solid var(--accent);outline-offset:2px}
.sec{margin:18px 0}.sec-head{display:flex;align-items:baseline;gap:12px;flex-wrap:wrap;margin-bottom:8px}
h2{margin:0;font-size:16px}.count{display:inline-block;min-width:22px;padding:0 6px;border-radius:10px;background:var(--line);
font-size:12px;text-align:center;color:var(--ink)}.hint{margin:0;color:var(--muted);font-size:13px}
.item{background:var(--panel);border:1px solid var(--line);border-radius:10px;box-shadow:var(--shadow);border-left:4px solid var(--line)}
.item[data-decision=queue]{border-left-color:var(--q)}.item[data-decision=discuss]{border-left-color:var(--d)}
.item[data-decision=drop]{border-left-color:var(--x)}.item[data-decision=drop] .title,.item[data-decision=drop] h3{text-decoration:line-through;color:var(--muted)}
.card{display:flex;gap:16px;padding:14px;margin-bottom:12px}
.thumbs{display:flex;gap:8px;flex:none;align-items:flex-start}
.thumb{position:relative;display:block;width:200px;height:132px;padding:0;border:1px solid var(--line);border-radius:8px;
overflow:hidden;background:#000;cursor:zoom-in}
.thumb img{width:100%;height:100%;object-fit:cover;display:block}
.thumb .cap{position:absolute;left:6px;bottom:6px;background:rgba(0,0,0,.7);color:#fff;font-size:11px;padding:1px 6px;border-radius:4px}
.thumb.small{width:104px;height:66px;border-radius:6px}.thumb.small .cap{left:3px;bottom:3px;font-size:10px;padding:0 4px}
.row-thumbs{display:flex;gap:4px;flex:none}
.thumb.empty{display:flex;align-items:center;justify-content:center;background:repeating-linear-gradient(45deg,var(--bg),var(--bg) 6px,var(--panel) 6px,var(--panel) 12px);
color:var(--muted);font-size:12px;text-align:center;padding:4px;cursor:default}
.body{flex:1;min-width:0}
.head{display:flex;align-items:center;gap:8px;flex-wrap:wrap}.head h3{margin:0;font-size:16px}
.fid{font:600 11px ui-monospace,Consolas,monospace;color:var(--muted);border:1px solid var(--line);border-radius:4px;padding:0 4px}
.tags{display:flex;gap:4px;flex-wrap:wrap;align-items:center}.head .tags{margin-left:auto}
.changed-count,.item.changed .fid::after{color:var(--d);font-weight:600}.changed-count{font-size:13px}
.item.changed .fid::after{content:" changed"}
.tag{font-size:11px;color:var(--muted);background:var(--bg);border:1px solid var(--line);border-radius:4px;padding:0 5px}
.quote{margin:8px 0;padding:2px 0 2px 10px;border-left:3px solid var(--line);color:var(--muted);font-style:italic}
.quote time{font-style:normal;font-family:ui-monospace,Consolas,monospace;font-size:12px}
.fix{margin:6px 0}.fix b,.fact b{display:inline-block;min-width:74px;color:var(--muted);font-weight:600;font-size:12px}
.fact{margin:4px 0;font-size:13px}
.options{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:8px;margin:10px 0}
.options.pictured{grid-template-columns:repeat(auto-fill,minmax(270px,1fr))}
.ocard{position:relative;display:flex}.option{flex:1;min-width:0;display:flex;flex-direction:column;text-align:left;padding:8px 10px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--ink);cursor:pointer;font:inherit}
.option:hover{border-color:var(--accent)}
.option[aria-pressed=true]{border-color:var(--accent);box-shadow:inset 0 0 0 1px var(--accent);background:var(--panel)}
.opic{width:100%;aspect-ratio:16/10;object-fit:contain;background:#000;border-radius:5px;margin-bottom:7px}
.ozoom{position:absolute;top:13px;right:15px;width:28px;height:28px;padding:0;border:0;border-radius:6px;background:rgba(0,0,0,.62);color:#fff;font-size:15px;line-height:1;cursor:zoom-in}
.size{border:0;background:none;color:var(--muted);font:inherit;font-size:12px;padding:4px 2px;cursor:pointer;text-decoration:underline dotted;text-underline-offset:3px}
.size:hover{color:var(--accent)}.size.edited{color:var(--accent);font-weight:600}
.option-status{margin:0 0 8px;color:var(--muted);font-size:12px}
.ohead{display:flex;gap:6px;align-items:center;flex-wrap:wrap}.oid{font:600 12px ui-monospace,Consolas,monospace;color:var(--accent)}
.olabel{font-weight:600}.odesc{display:block;margin-top:2px;color:var(--muted);font-size:13px}
.rec{font-size:10px;text-transform:uppercase;letter-spacing:.04em;color:var(--q);border:1px solid var(--q);border-radius:3px;padding:0 4px}
.controls{display:flex;gap:8px;align-items:center;margin-top:8px}
.decide{display:inline-flex;border:1px solid var(--line);border-radius:7px;overflow:hidden;flex:none}
.seg{border:0;border-right:1px solid var(--line);background:var(--panel);color:var(--ink);padding:5px 12px;font:inherit;font-size:13px;cursor:pointer}
.seg:last-child{border-right:0}.seg:hover{background:var(--bg)}
.seg.queue[aria-pressed=true]{background:var(--q);color:#fff}.seg.discuss[aria-pressed=true]{background:var(--d);color:#fff}
.seg.drop[aria-pressed=true]{background:var(--x);color:#fff}
.note-wrap{margin-top:8px}.note{width:100%;min-height:38px;resize:vertical;border:1px solid var(--line);border-radius:7px;
background:var(--bg);color:var(--ink);padding:6px 8px;font:inherit;font-size:13px}
.rows{display:flex;flex-direction:column;gap:6px}
.row{padding:6px 10px 6px 6px}
.row-main{display:flex;align-items:center;gap:12px}
.row .controls{margin-top:0;margin-left:auto}
.expand{flex:1;min-width:0;text-align:left;background:none;border:0;color:inherit;font:inherit;padding:2px 0;cursor:pointer}
.row-title{display:flex;gap:8px;align-items:center}.row-title .title{font-weight:600}
.line{display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--muted);font-size:13px}
.expand[aria-expanded=true] .line{white-space:normal}
.row .tags{flex:none;max-width:200px;justify-content:flex-end}
.note-btn{border:1px solid var(--line);background:var(--panel);color:var(--muted);border-radius:6px;padding:4px 8px;font:inherit;font-size:12px;cursor:pointer}
.mic{display:inline-flex;align-items:center;gap:4px;border:1px solid var(--line);background:var(--panel);color:var(--muted);border-radius:6px;
padding:4px 8px;font:inherit;font-size:12px;cursor:pointer}.mic svg{width:13px;height:13px;fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round}
.mic[aria-pressed=true]{background:#c62f2f;border-color:#c62f2f;color:#fff}.heard{margin:4px 0 0;color:var(--muted);font-size:13px;font-style:italic}
.detail{display:flex;gap:16px;padding:8px 4px 4px 116px}.detail-text{flex:1;min-width:0}
.full{flex:none;padding:0;border:1px solid var(--line);border-radius:8px;overflow:hidden;background:#000;cursor:zoom-in;max-width:46%}
.full img{display:block;max-width:100%;max-height:300px}
.row .note-wrap{padding-left:116px}
details.sec>summary{display:flex;align-items:baseline;gap:12px;cursor:pointer;list-style:none;padding:8px 0}
details.sec>summary::before{content:"\\25B8";color:var(--muted)}details.sec[open]>summary::before{content:"\\25BE"}
.link{background:none;border:0;color:var(--accent);cursor:pointer;font:inherit;font-size:13px;padding:0}
.bar{position:fixed;left:0;right:0;bottom:0;display:flex;align-items:center;gap:16px;flex-wrap:wrap;padding:12px 24px;
background:var(--panel);border-top:1px solid var(--line);box-shadow:0 -2px 10px rgba(0,0,0,.08)}
.counts{font-size:15px}.counts b{font-size:17px}.status{color:var(--q);font-size:13px;margin-left:auto}
.submit{background:var(--accent);color:#fff;border:0;border-radius:8px;padding:9px 18px;font:600 14px system-ui,sans-serif;cursor:pointer}
.payload{flex-basis:100%;height:56px;font:12px ui-monospace,Consolas,monospace;border:1px solid var(--line);border-radius:6px;
background:var(--bg);color:var(--ink);padding:6px}
dialog{border:0;border-radius:12px;padding:0;width:min(96vw,1500px);max-height:94vh;background:var(--panel);color:var(--ink)}
dialog::backdrop{background:rgba(0,0,0,.72)}
.lb-head{display:flex;align-items:center;gap:16px;padding:10px 14px;border-bottom:1px solid var(--line)}
.lb-title{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.tabs{display:inline-flex;border:1px solid var(--line);border-radius:7px;overflow:hidden}
.tabs button{border:0;border-right:1px solid var(--line);background:var(--panel);color:var(--ink);padding:5px 12px;font:inherit;cursor:pointer}
.tabs button:last-child{border-right:0}.tabs button[aria-selected=true]{background:var(--accent);color:#fff}
.tabs button[hidden]{display:none}
.lb-close{border:0;background:none;color:var(--ink);font-size:26px;line-height:1;cursor:pointer}
.lb-body{display:flex;gap:12px;padding:12px;justify-content:center;align-items:flex-start;overflow:auto;max-height:calc(94vh - 56px)}
.pane{margin:0;flex:1;display:flex;flex-direction:column;align-items:center;min-width:0}
.pane img{max-width:100%;max-height:calc(94vh - 110px);object-fit:contain;border-radius:6px;background:#000}
.pane figcaption{margin-top:6px;color:var(--muted);font-size:12px}
.lb-body:not(.side) figcaption{display:none}.lb-body.side{flex-wrap:wrap}.lb-body.side .pane{flex:1 1 40%}
.pane img{cursor:zoom-in}.pane.zoom{align-items:flex-start;overflow:auto}
.pane.zoom img{cursor:zoom-out;max-width:none;width:max(200%,1100px);max-height:none}
.play-line{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin:8px 0}.row .play-line{padding-left:116px}
.play{border:1px solid var(--accent);background:var(--panel);color:var(--accent);border-radius:7px;padding:5px 12px;font:inherit;font-weight:600;cursor:pointer}
.play:hover{background:var(--accent);color:#fff}.amounts{color:var(--muted);font-size:13px}
#player[open]{display:flex;flex-direction:column;height:94vh}
.stage{flex:1;min-height:0;background:#000}.stage iframe{display:block;width:100%;height:100%;border:0;background:#fff}
.knobs{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:8px 24px;padding:12px 16px 4px}
.knob{display:grid;grid-template-columns:1fr auto;gap:2px 8px}.knob input{grid-column:1/-1;width:100%;margin:0;accent-color:var(--accent)}
.knob output{font-weight:600;font-variant-numeric:tabular-nums}.knob.edited output{color:var(--accent)}
.limits{display:flex;gap:16px;align-items:center;justify-content:space-between;margin:0;padding:4px 16px 12px;color:var(--muted);font-size:13px}
.limits .link{flex:none}
@media (max-width:760px){
.row .play-line{padding-left:0}.play{min-height:44px;font-size:15px}.amounts{font-size:15px}
#player[open]{height:100dvh}.knobs{grid-template-columns:minmax(0,1fr);max-height:38dvh;overflow:auto}.knob input{height:36px}
body{font-size:16px;padding-bottom:128px}
.top{padding:14px 14px 4px}main{padding:0 10px}.keys{display:none}.sub{font-size:13px;overflow-wrap:anywhere}
.sec{margin:20px 0}.item{scroll-margin:12px 0 140px}
.card{flex-direction:column;gap:12px;padding:12px}
.thumbs{width:100%}.card .thumb{flex:1;min-width:0;width:auto;height:auto;aspect-ratio:16/10}
.head h3{font-size:18px}.head .tags{margin-left:0;flex-basis:100%}.tag{font-size:13px;padding:2px 7px}
.fix b,.fact b{display:block;font-size:13px}.fact,.odesc,.option-status,.hint,.line{font-size:15px}
.options,.options.pictured{grid-template-columns:minmax(0,1fr)}.option{padding:12px}.ozoom{width:44px;height:44px}.rec{font-size:12px}
.controls,.row .controls{width:100%;margin:10px 0 0;flex-wrap:wrap}
.decide{flex:1 1 100%;display:flex}.seg{flex:1;min-height:46px;font-size:16px;font-weight:600}
.note,.payload{font-size:16px}.note{min-height:64px;padding:10px}
.row{padding:10px}.row-main{display:grid;grid-template-columns:minmax(0,1fr);gap:8px;align-items:start}
.row-title{align-items:flex-start}.row-title .fid{flex:none;margin-top:3px}.row .line{white-space:normal;margin-top:4px}
.row .tags{grid-column:1/-1;max-width:none;justify-content:flex-start;margin-top:8px}.row .controls{grid-column:1/-1}
.note-btn,.mic,.size{min-height:44px;padding:8px 14px;font-size:15px}
.detail,.row .note-wrap{padding-left:0}.detail{flex-direction:column}.full{max-width:100%}
.link{min-height:44px;padding:0 6px;font-size:15px}
.bar{gap:4px 12px;padding:10px 12px}.counts{flex:1 1 auto;font-size:14px}.counts b{font-size:16px}
.status{order:-1;flex-basis:100%;margin:0;font-size:14px}.status:empty{display:none}.submit{flex:1 1 100%;min-height:46px;font-size:16px}
dialog{width:100vw;max-width:100vw;height:100dvh;max-height:100dvh;border-radius:0}
dialog[open]{display:flex;flex-direction:column}
.lb-head{flex-wrap:wrap;gap:8px}.lb-title{order:0}.lb-close{order:1;min-width:44px;min-height:44px}.tabs{order:2;flex:1 1 100%}
.tabs{overflow-x:auto}.tabs button{flex:1;min-height:44px;font-size:14px;white-space:nowrap}
.lb-body{flex:1;max-height:none;min-height:0;padding:8px;align-items:center}.lb-body.side{flex-direction:column;justify-content:flex-start}
.pane{width:100%;max-height:100%}.lb-body.side .pane{flex:none;max-height:none}.pane img{max-height:none}
}
"""

SCRIPT = r"""
(() => {
  'use strict';
  const DECISIONS = ['queue', 'discuss', 'drop'];
  const NOTE_HINT = 'Note for the agent (optional)';
  const DROP_HINT = "Why drop this? (optional \u2014 archived so future reviews don't repeat it)";
  const data = JSON.parse(document.getElementById('triage-data').textContent);
  const byId = new Map(data.findings.map(f => [f.id, f]));
  const storeKey = 'afkmode-triage:' + data.store;
  const packed = document.getElementById('images');        // a published board carries its pictures
  const pictures = packed ? JSON.parse(packed.textContent) : {};
  document.querySelectorAll('img[data-src]').forEach(i => { i.src = pictures[i.dataset.src]; });
  const state = {};
  const read = key => { try { return JSON.parse(localStorage.getItem(key) || '{}') || {}; } catch (e) { return {}; } };
  // k: the finding's content (its key) that the choices were made on. A finding reworked since then starts over from
  // its defaults, keeps the note, and stays marked as changed until the owner decides on it again.
  const SIZES = ['low', 'high'];         // what the button goes through; a finding proposed as another size keeps it too
  const sizes = f => SIZES.includes(f.size) ? SIZES : [...SIZES, f.size];
  const amounts = f => f.preview ? f.preview.amounts : [];
  const proposed = f => Object.fromEntries(amounts(f).map(a => [a.id, a.value]));
  const fresh = f => ({d: f.def, o: f.rec || null, z: f.size, n: '', k: f.key, a: proposed(f)});
  function take(f, saved) {
    const s = saved || {};
    const base = fresh(f);
    const same = s.k === f.key;
    state[f.id] = {
      d: same && DECISIONS.includes(s.d) ? s.d : base.d,
      o: same && f.options.includes(s.o) ? s.o : base.o,
      z: same && sizes(f).includes(s.z) ? s.z : base.z,
      n: typeof s.n === 'string' ? s.n : base.n,
      k: typeof s.k === 'string' ? s.k : base.k,
      a: base.a,
    };
    for (const a of amounts(f)) {
      const v = same && s.a ? s.a[a.id] : null;
      if (typeof v === 'number' && v >= a.min && v <= a.max) base.a[a.id] = v;
    }
  }
  const here = read(storeKey);
  data.findings.forEach(f => take(f, here[f.id]));
  const items = new Map([...document.querySelectorAll('.item')].map(el => [el.dataset.id, el]));
  const keep = (key, value) => { try { localStorage.setItem(key, JSON.stringify(value)); } catch (e) { /* private mode */ } };
  // Every change goes through here, with the finding it touched (none: all of them).
  function save(id) {
    keep(storeKey, state);
    if (cloud) cloud.changed(id ? [id] : data.findings.map(f => f.id));
  }

  const shown = (a, v) => v + (a.unit ? (/^\w/.test(a.unit) ? ' ' : '') + a.unit : '');

  function render(id) {
    const el = items.get(id), s = state[id];
    if (!el) return;
    el.dataset.decision = s.d;
    el.classList.toggle('changed', s.k !== byId.get(id).key);
    el.querySelectorAll('[data-decide]').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.decide === s.d)));
    el.querySelectorAll('[data-option]').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.option === s.o)));
    const size = el.querySelector('[data-size]');
    size.hidden = s.d === 'drop';
    size.textContent = s.z + ' difficulty';
    size.classList.toggle('edited', s.z !== byId.get(id).size);
    // The small picture of the fix follows the picked option.
    const fix = el.querySelector('[data-fix]'), pick = byId.get(id).views.find(v => v.key === 'option:' + s.o);
    if (fix && pick && fix.dataset.lightbox !== pick.key) {
      fix.dataset.lightbox = pick.key;
      fix.querySelector('img').src = pictures[pick.src] || pick.src;
    }
    el.querySelectorAll('.option-status').forEach(status => { status.hidden = Boolean(s.o); });
    const line = el.querySelector('.amounts');
    if (line) line.textContent = amounts(byId.get(id)).map(a => a.label + ' ' + shown(a, s.a[a.id])).join(' \u00b7 ');
    const note = el.querySelector('.note');
    if (note && note.value !== s.n) note.value = s.n;
    // Only a queue or discuss item (its default is not drop) asks why it is dropped.
    if (note) note.placeholder = s.d === 'drop' && el.dataset.default !== 'drop' ? DROP_HINT : NOTE_HINT;
    const wrap = el.querySelector('.note-wrap');
    if (wrap && el.dataset.noteAlways !== '1') {
      wrap.hidden = !(s.d !== el.dataset.default || s.n || el.dataset.noteOpen === '1');
    }
  }

  function counts() {
    const c = {queue: 0, discuss: 0, drop: 0};
    for (const id in state) c[state[id].d]++;
    document.querySelectorAll('[data-count]').forEach(b => { b.textContent = c[b.dataset.count]; });
    const changed = data.findings.filter(f => state[f.id].k !== f.key).length;
    const line = document.querySelector('.changed-count');
    line.hidden = !changed;
    line.textContent = ' (' + changed + ' changed since you decided)';
  }

  function payload() {
    const out = {triage: data.session, queue: [], discuss: [], drop: []};
    const option = {}, difficulty = {}, amount = {}, note = {};
    for (const f of data.findings) {
      const s = state[f.id];
      out[s.d].push(f.id);
      if (s.d !== 'drop' && s.o) option[f.id] = s.o;
      if (s.d !== 'drop') difficulty[f.id] = s.z;
      if (s.d !== 'drop' && f.preview) amount[f.id] = s.a;
      const n = s.n.trim();
      if (n) note[f.id] = n;
    }
    if (Object.keys(option).length) out.option = option;
    if (Object.keys(difficulty).length) out.difficulty = difficulty;
    if (Object.keys(amount).length) out.amounts = amount;
    if (Object.keys(note).length) out.note = note;
    return JSON.stringify(out);
  }

  const status = document.querySelector('.status');
  const out = document.querySelector('.payload');
  function flash(text) { status.textContent = text; }

  // Dictation. processLocally keeps the audio on this machine: a browser that would send it to a server gets no button.
  // A published page may not use the microphone itself: Claude listens and gives it the words (claudeSpeech below).
  const SR = data.online ? null : window.SpeechRecognition || window.webkitSpeechRecognition;
  const speech = {langs: [navigator.language || 'en-US'], processLocally: true};
  const MIC_ERRORS = {
    'not-allowed': 'The browser blocked the microphone. Allow it for this page, then try again.',
    'audio-capture': 'No microphone found.',
    'no-speech': 'No speech heard.',
  };
  let mic = null;                         // the note being dictated: {id, rec, ended, stop}
  let finishing = Promise.resolve();      // settles once the last stopped recognition delivered its words

  async function speechState() {
    try { return await SR.available(speech); } catch (e) { return 'unavailable'; }
  }

  function hear(id, text) {
    const line = items.get(id).querySelector('.heard');
    line.textContent = text;
    line.hidden = !text;
  }

  function micButton(id, on) {
    const b = items.get(id).querySelector('.mic');
    b.setAttribute('aria-pressed', String(on));
    b.querySelector('span').textContent = on ? 'Stop' : 'Speak';
  }

  // The last words arrive after stop(), so whoever needs the whole note awaits this.
  function stopMic(discard) {
    const m = mic;
    if (!m) return finishing;
    mic = null;
    micButton(m.id, false);
    hear(m.id, '');
    if (m.stop) {
      m.dropped = Boolean(discard);
      if (!discard) hear(m.id, 'Finishing\u2026');
      finishing = Promise.race([m.stop().catch(() => {}), new Promise(ok => setTimeout(ok, 4000))]);
    } else if (m.rec) {
      if (discard) m.rec.abort(); else { hear(m.id, 'Finishing\u2026'); m.rec.stop(); }
      finishing = Promise.race([m.ended, new Promise(ok => setTimeout(ok, 4000))]);
    }
    return finishing;
  }

  async function dictate(id) {
    const before = stopMic();
    const m = mic = {id, rec: null, ended: null};
    micButton(id, true);
    items.get(id).dataset.noteOpen = '1';
    render(id);
    flash('');
    hear(id, 'Starting the microphone\u2026');
    await before;
    if (mic === m) hear(id, 'Starting the microphone\u2026');   // the previous dictation clears its line
    const ready = mic === m && await speechState();
    if (mic !== m) return;                // stopped, or another note took over
    if (ready !== 'available') {
      hear(id, 'Getting the speech model (first use only)\u2026');
      let ok = false;
      try { ok = await SR.install(speech); } catch (e) { /* refused or offline */ }
      if (mic !== m) return;
      if (!ok) { stopMic(); flash('The speech model was not installed, so dictation is off.'); return; }
    }
    const rec = m.rec = new SR();
    rec.lang = speech.langs[0];
    rec.processLocally = true;
    rec.continuous = true;
    rec.interimResults = true;
    rec.unspokenPunctuation = true;
    const waiting = () => mic === m ? 'Listening\u2026' : 'Finishing\u2026';
    rec.onstart = () => hear(id, waiting());
    rec.onresult = ev => {
      let partial = '';
      for (let i = ev.resultIndex; i < ev.results.length; i++) {
        const words = ev.results[i][0].transcript.trim();
        if (!ev.results[i].isFinal) { partial += ' ' + words; continue; }
        const n = state[id].n;
        state[id].n = n && words && !/\s$/.test(n) ? n + ' ' + words : n + words;
      }
      render(id); save(id);
      hear(id, partial.trim() || waiting());
    };
    rec.onerror = ev => {
      if (ev.error !== 'aborted') flash(MIC_ERRORS[ev.error] || 'Dictation stopped: ' + ev.error);
    };
    m.ended = new Promise(ok => {
      rec.onend = () => {
        if (mic === m) { mic = null; micButton(id, false); }
        if (!mic || mic.id !== id) hear(id, '');
        ok();
      };
    });
    try { rec.start(); } catch (e) { rec.onend(); flash('Dictation did not start: ' + e.message); }
  }

  const showMics = on => document.querySelectorAll('.mic, .mic-key').forEach(b => { b.hidden = !on; });
  if (SR && SR.available) speechState().then(s => { if (s !== 'unavailable') showMics(true); });

  // Dictation on a published page. One session listens at a time, and its last words arrive after stop(), so the words
  // go to the note whose session is open (`open`), not to the one just pressed (`mic`).
  const CLAUDE_ERRORS = {
    not_granted: 'Dictation is blocked. Allow it in this page\u2019s Permissions menu and in the browser, then try again.',
    unavailable: 'Dictation is not available here.',
    rate_limited: 'Dictation is busy. Try again in a moment.',
    time_limit: 'Dictation stopped after an hour. Press Speak to go on.',
    stopped: '', viewer_stopped: '', hidden: '', dismissed: '',
  };
  let claudeSpeech = null;                // start(id): must be called straight from the click or key press
  if (data.online && window.claude && window.claude.use) window.claude.use('dictation').then(d => {
    if (!d) return;                       // the mobile apps, Firefox, Safari: the device's own dictation still works
    let open = null;
    const waiting = () => mic === open ? 'Listening\u2026' : 'Finishing\u2026';
    function failed(code) {
      const text = CLAUDE_ERRORS[code];
      if (text !== '') flash(text || 'Dictation stopped working. Try again.');
      if (code === 'unavailable') showMics(false);
    }
    function closed(m) {
      if (mic === m) { mic = null; micButton(m.id, false); }
      if (!mic || mic.id !== m.id) hear(m.id, '');
      if (open === m) open = mic;         // the note pressed while the last words were arriving
    }
    d.onPartial(({text}) => { if (open && !open.dropped) hear(open.id, text.trim() || waiting()); });
    d.onFinal(({text}) => {
      if (!open || open.dropped) return;
      const s = state[open.id];
      const gap = !s.n || /\s$/.test(s.n);
      s.n += gap ? text.trimStart() : (open.spoke || /^\s/.test(text) ? '' : ' ') + text;
      open.spoke = true;
      render(open.id); save(open.id);
    });
    d.onState(({state: now, reason}) => {
      if (!open) return;
      if (now === 'listening') hear(open.id, waiting());
      else if (now === 'idle') { closed(open); failed(reason); }
    });
    claudeSpeech = id => {
      stopMic();
      const m = mic = {id, stop: () => d.stop()};
      open = open || m;
      d.start().catch(e => {
        const live = mic === m || open === m;      // onState may have told already
        closed(m);
        if (live) failed(e && e.code);
      });
      micButton(id, true);
      items.get(id).dataset.noteOpen = '1';
      render(id);
      flash('');
      hear(id, 'Starting the microphone\u2026');
    };
    showMics(true);
  }).catch(() => { /* no dictation in this view */ });

  async function copy() {
    await stopMic();
    const text = payload();
    out.hidden = false;
    out.value = text;
    let ok = false;
    try { await navigator.clipboard.writeText(text); ok = true; } catch (e) {
      out.focus(); out.select();
      try { ok = document.execCommand('copy'); } catch (e2) { ok = false; }
    }
    flash(ok ? 'Copied. Paste it into the agent chat.' : 'Select the text below and copy it into the agent chat.');
    out.dispatchEvent(new CustomEvent('triage-copied', {detail: text, bubbles: true}));
  }

  // The published board keeps the choices in the page's own store, so every device of the owner and the agent see the
  // same ones. Until the store has answered, and whenever it cannot, they stay in this browser and Copy still works.
  const cloud = data.online ? (() => {
    const unsentKey = storeKey + ':unsaved';
    const mine = new Set(Object.keys(read(unsentKey)).filter(id => byId.has(id)));   // changed here, not stored yet
    let doc = null, timer = 0, writing = null, thread = null, sentAt = '', first = true;
    const remember = () => keep(unsentKey, Object.fromEntries([...mine].map(id => [id, 1])));

    async function push(sent) {
      clearTimeout(timer);
      while (writing) await writing;
      if (!doc) return false;
      if (!mine.size && !sent) return true;
      const ids = [...mine];
      mine.clear();
      const body = {state: JSON.parse(JSON.stringify(state)), payload: payload(), sent: Boolean(sent),
        at: new Date().toISOString()};
      writing = doc.set(body).then(() => true, () => false);
      const ok = await writing;
      writing = null;
      if (!ok) ids.forEach(id => mine.add(id));
      remember();
      if (!ok) flash('Not saved online yet. Your choices are kept on this device.');
      else if (!sent) flash(sentAt ? 'Saved. Send again to include this change.' : 'Saved');
      return ok;
    }

    function arrived(snap) {
      if (snap.metadata.fromCache || snap.metadata.hasPendingWrites) return;
      const body = snap.exists ? snap.data() : {};
      const typing = document.activeElement && document.activeElement.closest('.item');
      for (const f of data.findings) {
        const got = body.state && body.state[f.id];
        if (!got || mine.has(f.id) || (typing && typing.dataset.id === f.id)) continue;
        take(f, got);
        render(f.id);
      }
      counts();
      keep(storeKey, state);
      if (body.sent) sentAt = body.at;
      if (!doc) return;
      if (mine.size) { clearTimeout(timer); timer = setTimeout(push, 700); }
      else if (first && body.sent) flash('These decisions were already sent.');
      first = false;
    }

    (async () => {
      const db = window.claude && window.claude.use ? await window.claude.use('db') : null;
      if (!db) { flash('Choices stay on this device. Use Copy, then paste in the chat.'); return; }
      const ref = db.doc('triage/' + data.store);
      ref.onSnapshot(snap => { if (!snap.metadata.fromCache) doc = ref; arrived(snap); },
        () => { doc = null; flash('Online saving stopped. Use Copy, then paste in the chat.'); });
    })().catch(() => flash('Choices stay on this device. Use Copy, then paste in the chat.'));

    return {
      changed(ids) {
        ids.forEach(id => mine.add(id));
        remember();
        clearTimeout(timer);
        timer = setTimeout(push, 700);
      },
      async send(button) {
        button.disabled = true;
        flash('Sending\u2026');
        try {
          await stopMic();
          if (!await push(true)) { await copy(); return; }
          sentAt = new Date().toISOString();
          let told = false;
          try {
            const comments = await window.claude.use('comments');
            if (comments && await comments.canSendToClaude() === 'available') {
              const n = d => data.findings.filter(f => state[f.id].d === d).length;
              const text = 'Triage decisions sent for ' + data.session + ': ' + n('queue') + ' queue, ' + n('discuss')
                + ' discuss, ' + n('drop') + ' drop.';
              const target = thread ? {threadId: thread} : {anchor: await comments.anchorFor(document.querySelector('.top'))};
              thread = (await comments.sendToClaude({...target, text})).threadId;
              told = true;
            }
          } catch (e) { /* not allowed, or no agent is listening: the chat still works */ }
          flash(told ? 'Sent. Claude will confirm in the chat.' : 'Saved. Now write \u201cdone\u201d in the chat.');
        } finally { button.disabled = false; }
      },
    };
  })() : null;

  // Lightbox
  const lb = document.getElementById('lightbox');
  const lbBody = lb.querySelector('.lb-body');
  function show(view) {
    lbBody.classList.toggle('side', view === 'side');
    lb.querySelectorAll('.pane').forEach(p => { p.classList.remove('zoom'); p.hidden = !(view === 'side' || p.dataset.pane === view); });
    lb.querySelectorAll('[data-tab]').forEach(t => t.setAttribute('aria-selected', String(t.dataset.tab === view)));
  }
  function openLightbox(id, view) {
    const f = byId.get(id);
    if (!f || !f.views.length) return;
    if (!f.views.some(v => v.key === view)) view = f.views[0].key;
    lb.querySelector('.lb-title').textContent = id + ' \u00b7 ' + f.title;
    const tabs = f.views.length > 1 ? [...f.views, {key: 'side', label: 'Side by side'}] : [];
    lb.querySelector('.tabs').replaceChildren(...tabs.map(v => {
      const tab = document.createElement('button');
      tab.type = 'button';
      tab.setAttribute('role', 'tab');
      tab.dataset.tab = v.key;
      tab.textContent = v.label;
      return tab;
    }));
    lbBody.replaceChildren(...f.views.map(v => {
      const pane = document.createElement('figure'), img = document.createElement('img'), cap = document.createElement('figcaption');
      pane.className = 'pane';
      pane.dataset.pane = v.key;
      img.src = pictures[v.src] || v.src;
      img.alt = cap.textContent = v.label;
      pane.append(img, cap);
      return pane;
    }));
    show(view);
    if (typeof lb.showModal === 'function') lb.showModal(); else lb.setAttribute('open', '');
  }
  lb.addEventListener('click', ev => {
    const tab = ev.target.closest('[data-tab]');
    if (tab) { show(tab.dataset.tab); return; }
    if (ev.target.matches('.pane img')) { ev.target.closest('.pane').classList.toggle('zoom'); return; }
    if (ev.target === lb || ev.target.closest('.lb-close')) lb.close();
  });

  // The preview player. The page runs in a sandboxed frame. It is told the picked option and the amounts when it loads
  // and at each change; nothing it sends back is read.
  const player = document.getElementById('player');
  let playing = null;                     // {id, frame}
  function tell() {
    const s = state[playing.id];
    playing.frame.contentWindow.postMessage({option: s.o, amounts: {...s.a}}, '*');
  }
  function drawPlayer() {
    const f = byId.get(playing.id), s = state[playing.id];
    player.querySelectorAll('[data-pick]').forEach(b => b.setAttribute('aria-selected', String(b.dataset.pick === s.o)));
    for (const a of amounts(f)) {
      const knob = player.querySelector('[data-amount="' + a.id + '"]');
      knob.value = s.a[a.id];
      knob.parentNode.classList.toggle('edited', s.a[a.id] !== a.value);
      knob.parentNode.querySelector('output').textContent = shown(a, s.a[a.id]);
    }
    player.querySelector('[data-proposed]').hidden = amounts(f).every(a => s.a[a.id] === a.value);
  }
  function play(id) {
    const f = byId.get(id), frame = document.createElement('iframe');
    playing = {id, frame};
    player.querySelector('.lb-title').textContent = id + ' \u00b7 ' + f.title;
    player.querySelector('.tabs').hidden = !f.choices.length;
    player.querySelector('.tabs').replaceChildren(...f.choices.map(o => {
      const b = document.createElement('button');
      b.type = 'button';
      b.dataset.pick = o.id;
      b.textContent = o.id + '. ' + o.label;
      return b;
    }));
    player.querySelector('.knobs').replaceChildren(...amounts(f).map(a => {
      const knob = document.createElement('label'), name = document.createElement('span'), input = document.createElement('input');
      knob.className = 'knob';
      name.textContent = a.label;
      input.type = 'range';
      input.dataset.amount = a.id;
      input.min = a.min; input.max = a.max; input.step = a.step;
      knob.append(name, document.createElement('output'), input);
      return knob;
    }));
    player.querySelector('.limits span').textContent = f.preview.note || 'A mockup, not the real thing.';
    frame.setAttribute('sandbox', 'allow-scripts');
    frame.title = 'Preview of ' + f.title;
    frame.onload = () => { if (playing && playing.frame === frame) tell(); };
    frame.srcdoc = f.preview.html;
    player.querySelector('.stage').replaceChildren(frame);
    drawPlayer();
    player.showModal();
  }
  function chose() {
    const id = playing.id;
    state[id].k = byId.get(id).key;
    drawPlayer(); tell(); render(id); counts(); save(id);
  }
  player.addEventListener('input', ev => {
    if (!ev.target.dataset.amount) return;
    state[playing.id].a[ev.target.dataset.amount] = Number(ev.target.value);
    chose();
  });
  player.addEventListener('click', ev => {
    const t = ev.target.closest('button');
    if (ev.target === player || (t && t.classList.contains('lb-close'))) { player.close(); stopPlaying(); }
    else if (t && t.dataset.pick) { state[playing.id].o = t.dataset.pick; chose(); }
    else if (t && 'proposed' in t.dataset) { state[playing.id].a = proposed(byId.get(playing.id)); chose(); }
  });
  // Esc closes it too, and that event can arrive after another preview was opened.
  player.addEventListener('close', () => { if (!player.open) stopPlaying(); });
  function stopPlaying() {
    playing = null;
    player.querySelector('.stage').replaceChildren();
  }
  document.querySelector('.play-key').hidden = !data.findings.some(f => f.preview);

  document.addEventListener('click', ev => {
    const t = ev.target.closest('button');
    if (!t || lb.contains(t) || player.contains(t)) return;
    const el = t.closest('.item');
    const id = el && el.dataset.id;
    if (t.dataset.decide && id) {
      state[id].d = t.dataset.decide;
      state[id].k = byId.get(id).key;
      render(id); counts(); save(id);
    } else if (t.dataset.option && id) {
      state[id].o = t.dataset.option;      // an option never changes the Queue / Discuss / Drop decision
      state[id].k = byId.get(id).key;
      render(id); counts(); save(id);
    } else if ('size' in t.dataset && id) {
      const all = sizes(byId.get(id));
      state[id].z = all[(all.indexOf(state[id].z) + 1) % all.length];
      state[id].k = byId.get(id).key;
      render(id); counts(); save(id);
    } else if ('play' in t.dataset && id) {
      play(id);
    } else if (t.dataset.lightbox && id) {
      openLightbox(id, t.dataset.lightbox);
    } else if (t.classList.contains('expand') && el) {
      const open = t.getAttribute('aria-expanded') !== 'true';
      t.setAttribute('aria-expanded', String(open));
      el.querySelector('.detail').hidden = !open;
    } else if (t.classList.contains('note-btn') && el) {
      el.dataset.noteOpen = '1';
      render(id);
      el.querySelector('.note').focus();
    } else if (t.classList.contains('mic') && id) {
      if (mic && mic.id === id) stopMic(); else if (claudeSpeech) claudeSpeech(id); else dictate(id);
    } else if (t.dataset.all) {
      document.querySelectorAll('.sec-queue .item[data-id]').forEach(el => {
        state[el.dataset.id].d = 'queue';
        render(el.dataset.id);
      });
      counts(); save();
    } else if ('reset' in t.dataset) {
      if (t.dataset.reset !== 'sure') {       // a second press confirms: a published page may not open dialogs
        t.dataset.reset = 'sure';
        t.textContent = 'Press again to reset all';
        setTimeout(() => { t.dataset.reset = ''; t.textContent = 'Reset'; }, 4000);
        return;
      }
      t.dataset.reset = '';
      t.textContent = 'Reset';
      stopMic(true);
      for (const f of data.findings) state[f.id] = fresh(f);
      items.forEach(el2 => { delete el2.dataset.noteOpen; });
      data.findings.forEach(f => render(f.id)); counts(); save();
      out.hidden = true; flash('');
    } else if ('copy' in t.dataset) {
      copy();
    } else if ('send' in t.dataset) {
      cloud.send(t);
    }
  });

  document.addEventListener('input', ev => {
    if (!ev.target.classList.contains('note')) return;
    const id = ev.target.closest('.item').dataset.id;
    state[id].n = ev.target.value;
    save(id);
  });

  // Keyboard. Each key presses the current finding's own button, so it does exactly what a click does.
  let current = null;
  const onView = el => !el.closest('details:not([open])');     // not in a collapsed section
  function select(el, focus) {
    if (el !== current) {
      if (current) current.classList.remove('current');
      current = el;
      el.classList.add('current');
    }
    if (!focus) return;
    el.tabIndex = -1;
    el.focus({preventScroll: true});
    el.scrollIntoView({block: 'nearest'});
  }
  function move(step) {
    const shown = [...items.values()].filter(onView);
    const at = shown.indexOf(current);
    const el = at < 0 ? shown[0] : shown[at + step];
    if (el) select(el, true);
  }
  const KEYS = {q: '[data-decide=queue]', d: '[data-decide=discuss]', x: '[data-decide=drop]', s: '.mic:not([hidden])',
    l: '[data-size]:not([hidden])', e: '.expand', i: '[data-lightbox]', p: '[data-play]'};
  document.addEventListener('focusin', ev => {
    const el = ev.target.closest('.item');
    if (el) select(el);
  });
  document.addEventListener('keydown', ev => {
    if (ev.ctrlKey || ev.metaKey || ev.altKey || ev.isComposing || lb.open || player.open) return;
    if (ev.target.closest('textarea')) {
      if (ev.key === 'Escape' && current && current.contains(ev.target)) select(current, true);
      return;
    }
    const key = ev.key.toLowerCase();
    if (key === 'j' || key === 'k') move(key === 'j' ? 1 : -1);
    else if (!current || !onView(current)) return;
    else if (key === 'n') {
      current.dataset.noteOpen = '1';
      render(current.dataset.id);
      current.querySelector('.note').focus();
    } else {
      const digit = /^(?:Digit|Numpad)([1-9])$/.exec(ev.code);      // by position: AZERTY types digits with Shift
      const button = digit ? current.querySelectorAll('[data-option]')[digit[1] - 1]
        : Object.hasOwn(KEYS, key) && !ev.repeat ? current.querySelector(KEYS[key]) : null;
      if (!button) return;
      if (digit && !button.getClientRects().length) current.querySelector('.expand').click();   // show what is picked
      button.click();
    }
    ev.preventDefault();
  });

  data.findings.forEach(f => render(f.id));
  counts();
  window.triageBoard = {payload, state};
})();
"""
