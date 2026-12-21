"""Static code index of a Godot project: scripts, scenes, resources and autoloads in one SQLite file.

No engine launch, daemon or watcher. Every query first compares ``(mtime_ns, size)`` of the project's files with
the index and parses only what changed, then closes the database, so nothing holds the worktree open.
"""
from __future__ import annotations

import os
import posixpath
import re
import sqlite3
import stat
import time
from dataclasses import dataclass, field
from fnmatch import fnmatchcase
from pathlib import Path

from afkmode_core.config import ConfigError, deep_merge, load, read_yaml
from afkmode_core.registry import find_project

from .resources import RESOURCE_UID, literal, mask
from .settings import GodotSettings, parse

SCHEMA_VERSION = 1
APPLICATION_ID = 0x41464B47  # "AFKG": never rebuild over a database that is not ours
SUFFIXES = (".gd", ".gd.uid", ".tscn", ".tres")
DOC_LIMIT = 110

SCHEMA = (
    "CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, path TEXT UNIQUE, mtime_ns INTEGER, size INTEGER,"
    " class_name TEXT, extends TEXT, tool INTEGER, doc TEXT, uid TEXT)",
    "CREATE TABLE IF NOT EXISTS symbols(file_id INTEGER, kind TEXT, name TEXT, line INTEGER, end_line INTEGER,"
    " signature TEXT, doc TEXT, owner TEXT)",
    "CREATE TABLE IF NOT EXISTS refs(file_id INTEGER, kind TEXT, name TEXT, receiver TEXT, target TEXT,"
    " line INTEGER, func TEXT, text TEXT, type TEXT)",
    "CREATE INDEX IF NOT EXISTS symbols_file ON symbols(file_id)",
    "CREATE INDEX IF NOT EXISTS refs_file ON refs(file_id)",
    "CREATE INDEX IF NOT EXISTS refs_name ON refs(name)",
    "CREATE INDEX IF NOT EXISTS refs_target ON refs(target)",
)


# ---- Project and settings ---------------------------------------------------------------------

def find_root(project: str | None = None, cwd: str | os.PathLike | None = None) -> Path:
    """The Godot project to index: ``project`` (folder or registered name), else the one around ``cwd``.

    AFKMODE_PROJECT is ignored and the search stops at the git work tree, so a linked worktree is never
    answered from another checkout.
    """
    if project:
        folder = Path(os.path.expanduser(project))
        if not (folder / "project.godot").is_file():
            try:
                folder = find_project(project).root
            except OSError as error:
                raise ConfigError(f"cannot look up project '{project}': {error}") from error
        if not (folder / "project.godot").is_file():
            raise ConfigError(f"project '{project}' has no project.godot")
        return folder.resolve()
    start = Path(cwd or os.getcwd()).resolve()
    for folder in (start, *start.parents):
        if (folder / "project.godot").is_file():
            return folder
        if (folder / ".git").exists():
            break
    raise ConfigError("no project.godot in this folder or above it in this work tree; pass --project PATH")


def load_settings(root: Path) -> GodotSettings:
    """The merged ``godot:`` section; project files alone when per-user configuration is out of reach."""
    try:
        section = load(root).section("godot")
    except (ConfigError, OSError):
        section = {}
        names = ["config.yml"]
        if os.environ.get("AFKMODE_IGNORE_PROJECT_LOCAL", "").strip() not in ("1", "true", "yes"):
            names.append("local.yml")
        for name in names:
            section = deep_merge(section, (read_yaml(root / ".afkmode" / name) or {}).get("godot") or {})
    return parse(section, root)


def index_file(settings: GodotSettings) -> Path:
    root = settings.root.resolve()
    path = (root / settings.index_path).resolve()
    if root not in path.parents:
        raise ConfigError(f"godot.index_path must stay inside the project root: {settings.index_path}")
    if path.suffix not in (".sqlite", ".sqlite3", ".db"):
        raise ConfigError(f"godot.index_path must end in .sqlite, .sqlite3 or .db: {settings.index_path}")
    return path


# ---- Files ------------------------------------------------------------------------------------

def discover(settings: GodotSettings) -> dict[str, tuple[int, int]]:
    """In-scope files as ``{relative path: (mtime_ns, size)}``.

    Skips what Godot's own scan skips: dot folders, and folders with a .gdignore or their own project.godot.
    Links that leave the project are skipped too.
    """
    root = os.path.realpath(settings.root)
    prune = [p for p in settings.exclude if p.endswith("*")]
    found: dict[str, tuple[int, int]] = {}
    followed = {root}
    pending = [""]
    while pending:
        folder = pending.pop()
        try:
            entries = list(os.scandir(os.path.join(root, folder)))
        except OSError:
            continue
        if folder and any(e.name in (".gdignore", "project.godot") for e in entries):
            continue
        for entry in entries:
            path = folder + entry.name
            try:
                info = entry.stat(follow_symlinks=False)
                directory = entry.is_dir()
                if not directory and not (entry.name.endswith(SUFFIXES) or path == "project.godot"):
                    continue
                # Windows junctions are reparse points that is_symlink() does not report.
                if entry.is_symlink() or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                    real = os.path.realpath(entry.path)
                    if os.path.commonpath([root, real]) != root or directory and real in followed:
                        continue
                    if directory:
                        followed.add(real)
                if directory:
                    if not entry.name.startswith(".") and not any(fnmatchcase(path + "/", p) for p in prune):
                        pending.append(path + "/")
                elif not any(fnmatchcase(path, p) for p in settings.exclude):
                    info = os.stat(entry.path)
                    found[path] = (info.st_mtime_ns, info.st_size)
            except (OSError, ValueError):  # gone, unreadable, or on another drive
                continue
    return found


def read_text(path: Path) -> str | None:
    try:
        return path.read_bytes().decode("utf-8-sig", "replace").replace("\r\n", "\n")
    except OSError:
        return None


# ---- Parsing ----------------------------------------------------------------------------------

@dataclass
class Parsed:
    class_name: str = ""
    extends: str = ""
    tool: bool = False
    doc: str = ""
    uid: str = ""
    symbols: list[tuple] = field(default_factory=list)  # kind, name, line, end_line, signature, doc, owner
    refs: list[tuple] = field(default_factory=list)  # kind, name, receiver, target, line, func, text, receiver type


ANNOTATION = r"@\w+(?:[ \t]*\((?:[^()]|\([^()]*\))*\))?"
CLASS_NAME = re.compile(rf"^(?:{ANNOTATION}\s+)*class_name\s+(\w+)", re.M)
EXTENDS = re.compile(rf"^(?:{ANNOTATION}\s+)*(?:class_name\s+\w+\s+)?extends\s+(\x00|[\w.]+)", re.M)
INNER_CLASS = re.compile(rf"^([ \t]*)(?:{ANNOTATION}[ \t]+)*class\s+(\w+)(?:\s+extends\s+(\x00|[\w.]+))?[^\n:]*:", re.M)
FUNC = re.compile(rf"^([ \t]*)(?:{ANNOTATION}[ \t]+)*((?:static\s+)?func)\s+(\w+)\s*\(", re.M)
SIGNAL = re.compile(r"^([ \t]*)signal\s+(\w+)[ \t]*(\()?", re.M)
VAR = re.compile(rf"^([ \t]*)((?:{ANNOTATION}\s*)+)(?:static\s+)?var\s+(\w+)", re.M)
EXPORT = re.compile(r"@export(?!_(?:group|subgroup|category)\b)")
CONST = re.compile(r"^(const|enum)\s+(\w+)", re.M)
RETURNS = re.compile(r"\s*->\s*[\w.]+(?:\[[^\]\n]*\])?")
MEMBER = re.compile(r"(?:@export|@onready|@rpc|@warning_ignore|static\b|var\b|const\b|func\b|signal\b|enum\b|class\b)")
TOP_LEVEL = re.compile(r"(?:static\s+)?(?:func|class|signal|var|const|enum)\s+\w|class_name\b|extends\b|@")

CALL = re.compile(r"(?:([$%][\w/%]+|(?<!\w)[A-Za-z_]\w*|[)\]\x00])\s*\.\s*)?(?<![\w@$%])([A-Za-z_]\w*)\s*\(")
NOT_CALLS = frozenset("if elif while for match and or not in is as return func assert await when super preload load".split())
CAPITALIZED = re.compile(r"[$%][A-Za-z_][\w/%]*|(?<![\w.@])([A-Z]\w*)(?:\s*\.\s*([A-Za-z_]\w*)(?!\w|\s*\())?")
AWAIT = re.compile(r"\bawait\s+(?:([$%]?[\w.$%/]*?)\.)?([A-Za-z_]\w*)(?![\w.]|\s*[.(\[])")
STRING_CALLS = frozenset("Callable call callv call_deferred call_group rpc rpc_id has_method".split())
TYPED = re.compile(r"\b(?:var|for)\s+(\w+)(?:\s*:\s*([A-Z]\w*)\b(?!\s*\[)|\s*:?=\s*([A-Z]\w*)\s*\.\s*new\s*\()?")
PARAMETER = re.compile(r"\s*(\w+)(?:\s*:\s*([A-Z]\w*)\b(?!\s*\[))?")
ANY_FUNC = re.compile(r"\bfunc\b[ \t]*\w*[ \t]*\(")
OWN_RECEIVER = re.compile(r"(?:(?<![\w.)\]$%/])|(?<![\w.])self\s*\.\s*)(?!self\b)(\w+)\s*\.\s*(?:\w+\s*\.\s*)?$")
LOADING = re.compile(r"(?<!\w)(preload|load)\s*\(\s*$")
BB_STYLE = re.compile(r"\[/?(?:b|i|u|s|code|codeblock|kbd|center|br|color|url|lb|rb)(?:[ =][^\]]*)?\]")
BB_LINK = re.compile(r"\[(?:(?:method|member|signal|param|enum|constant|annotation|theme_item)\s+)?([\w.@]+)\]")


def clip(text: str, limit: int) -> str:
    text = " ".join(text.split())
    if len(text) <= limit:
        return text
    cut = text[:limit - 3]
    return (cut.rsplit(" ", 1)[0] if " " in cut[limit // 2:] else cut).rstrip(" ,;:") + "..."


def _without_pointers(match: re.Match) -> str:
    """Drops a parenthesis that only points elsewhere: an issue number or a documentation path."""
    return "" if re.search(r"#\d|\bdocs/|\.md\b", match[0]) else match[0]


def summary(lines: list[str], name: str = "") -> str:
    """The first sentence of a ``##`` block's first paragraph, without markup."""
    words = []
    for line in lines:
        line = line.lstrip("#").strip()
        if line.startswith(("@tutorial", "@deprecated", "@experimental")):
            continue
        if not line and words:
            break
        if line:
            words.append(line)
    text = BB_LINK.sub(r"\1", BB_STYLE.sub("", " ".join(words)))
    text = re.sub(r"\s*\([^()]*\)", _without_pointers, text)
    text = text.replace("`", "").replace("*", "").strip()
    if name:
        text = re.sub(rf"^{re.escape(name)}(?:\.gd)?\s*(?:[:\u2013\u2014]|--?\s)\s*", "", text)
    return clip(re.split(r"(?<=[.!?])\s+(?=[^a-z])", text, maxsplit=1)[0], DOC_LIMIT)


def script_doc(lines: list[str], name: str) -> str:
    """The script's own ``##`` block: the first one, unless it sits directly on a member."""
    for start, line in enumerate(lines):
        if line.startswith("##"):
            end = start
            while end < len(lines) and lines[end].startswith("##"):
                end += 1
            attached = end < len(lines) and MEMBER.match(lines[end])
            return "" if attached else summary(lines[start:end], name)
        if MEMBER.match(line):
            break
    return ""


def close_paren(code: str, start: int) -> int:
    """Offset just past the bracket closing the one at ``start`` (or the end of its line when unclosed)."""
    depth = 0
    for match in re.compile(r"[(\[{)\]}]").finditer(code, start):
        depth += 1 if match[0] in "([{" else -1
        if not depth:
            return match.end()
    end = code.find("\n", start)
    return len(code) if end < 0 else end


def arguments(code: str, start: int) -> list[tuple[int, int]]:
    """Spans of the top-level arguments of the call whose ``(`` is at ``start``."""
    end = close_paren(code, start) - 1
    spans, depth, begin = [], 0, start + 1
    for at in range(start + 1, end):
        char = code[at]
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif char == "," and not depth:
            spans.append((begin, at))
            begin = at + 1
    if code[begin:end].strip():
        spans.append((begin, end))
    return spans


def resource_path(value: str, path: str) -> str:
    """``res://a.gd`` and paths relative to the script become project paths; ``uid://`` stays."""
    if value.startswith("uid://"):
        return value
    if value.startswith("res://"):
        return posixpath.normpath(value[6:])
    return posixpath.normpath(posixpath.join(posixpath.dirname(path), value))


def parse_script(path: str, text: str) -> Parsed:
    code, tokens = mask(text)
    lines, code_lines = text.split("\n"), code.split("\n")
    out = Parsed()
    offsets = [0]
    for line in code_lines:
        offsets.append(offsets[-1] + len(line) + 1)

    def line_of(offset: int) -> int:
        low, high = 0, len(code_lines) - 1
        while low < high:
            middle = (low + high + 1) // 2
            if offsets[middle] <= offset:
                low = middle
            else:
                high = middle - 1
        return low + 1

    def source(start: int, end: int) -> str:
        """The original text of a span, without its comments."""
        parts, at = [], start
        for offset in sorted(o for o in tokens if start <= o < end):
            parts += [code[at:offset], tokens[offset]]
            at = offset + len(tokens[offset])
        return re.sub(r"([(\[]) | (?=[)\]])", r"\1", " ".join("".join([*parts, code[at:end]]).split()))

    def string(start: int, end: int) -> str | None:
        """The value of an argument that is one string literal ("x", &"x")."""
        found = re.fullmatch(r"\s*[&^]?(\x00)\s*", code[start:end])
        return literal(tokens[start + found.start(1)]) if found else None

    # Lines that start a statement (not inside brackets or a continued line), with their indentation.
    statements: list[tuple[int, int]] = []
    depth, continued = 0, False
    for number, line in enumerate(code_lines, 1):
        body = line.strip()
        if not body:
            continue
        if line[0] not in " \t" and TOP_LEVEL.match(line):
            depth, continued = 0, False  # a half-written line above must not swallow the rest of the file
        if not depth and not continued:
            statements.append((number, len(line) - len(line.lstrip())))
        depth = max(0, depth + sum(body.count(c) for c in "([{") - sum(body.count(c) for c in ")]}"))
        continued = body.endswith("\\")

    def block_end(first: int, last: int, indent: int) -> int:
        """Last line of the block whose header spans lines first..last."""
        stop = next((n for n, i in statements if n > last and i <= indent), len(lines) + 1)
        end = stop - 1
        while end > last and (not lines[end - 1].strip() or lines[end - 1].lstrip().startswith("#")):
            end -= 1
        return max(end, last)

    def doc_of(line: int) -> str:
        above, at = [], line - 1
        while at > 0:
            body = lines[at - 1].strip()
            if body.startswith("##"):
                above.insert(0, body)
            elif not body.startswith("@") or MEMBER.search(re.sub(ANNOTATION, "", body)):
                break
            at -= 1
        trailing = re.search(r"##.*$", lines[line - 1])
        if not above and trailing and not code_lines[line - 1][trailing.start():].strip():
            above = [trailing[0]]
        return summary(above)

    if found := CLASS_NAME.search(code):
        out.class_name = found[1]
    if found := EXTENDS.search(code):
        base = found[1]
        if base == "\x00":
            value = literal(tokens[found.start(1)])
            base = "res://" + resource_path(value, path) if value and not value.startswith("uid://") else value or ""
        out.extends = base
    out.tool = bool(re.search(r"^@tool\b", code, re.M))
    out.doc = script_doc(lines, out.class_name)
    if out.class_name:
        line = line_of(CLASS_NAME.search(code).start(1))
        out.symbols.append(("class", out.class_name, line, len(lines), out.extends, out.doc, ""))

    # Blocks first: they give every other line its inner class and enclosing function.
    owner_at, func_at = [""] * (len(lines) + 2), [""] * (len(lines) + 2)
    for found in INNER_CLASS.finditer(code):
        first, last = line_of(found.start(2)), line_of(found.end())
        end = block_end(first, last, len(found[1]))
        base = "" if found[3] == "\x00" else found[3] or ""
        out.symbols.append(("class", found[2], first, end, base, doc_of(first), owner_at[first]))
        name = ".".join(filter(None, (owner_at[first], found[2])))
        owner_at[first + 1:end + 1] = [name] * (end - first)
    functions = set()
    for found in FUNC.finditer(code):
        first, end = line_of(found.start(3)), close_paren(code, found.end() - 1)
        if returns := RETURNS.match(code, end):
            end = returns.end()
        last = block_end(first, line_of(end - 1), len(found[1]))
        functions.add(found[3])
        out.symbols.append((" ".join(found[2].split()), found[3], first, last,
                            clip(source(found.start(3), end), 200), doc_of(first), owner_at[first]))
        func_at[first:last + 1] = [found[3]] * (last + 1 - first)
    for found in SIGNAL.finditer(code):
        line = line_of(found.start(2))
        end = close_paren(code, found.start(3)) if found[3] else found.end(2)
        out.symbols.append(("signal", found[2], line, line_of(end - 1), clip(source(found.start(2), end), 200),
                            doc_of(line), owner_at[line]))
    for found in VAR.finditer(code):
        exports = list(EXPORT.finditer(found[2]))
        if exports:
            line = line_of(found.start(3))
            declared = source(found.start(2) + exports[0].start(), offsets[line] - 1).rstrip(": ")
            out.symbols.append(("export", found[3], line, line, clip(declared, 160), doc_of(line), owner_at[line]))
    for found in CONST.finditer(code):
        line, brace = line_of(found.start(2)), code.find("{", found.end())
        multiline = found[1] == "enum" and brace >= 0 and not code[found.end():brace].strip()
        end = close_paren(code, brace) if multiline else offsets[line] - 1
        out.symbols.append((found[1], found[2], line, line_of(max(end - 1, 0)), clip(source(found.start(2), end), 160),
                            doc_of(line), ""))

    # Declared types of variables and parameters, by enclosing function ("" for members).
    # Untyped ones count too: they hide a typed member of the same name.
    types: dict[tuple[str, str], list[tuple[int, str]]] = {}

    def scope(line: int) -> str:
        return ".".join(filter(None, (owner_at[line], func_at[line])))

    for found in TYPED.finditer(code):
        types.setdefault((scope(line_of(found.start(1))), found[1]), []).append((found.start(), found[2] or found[3] or ""))
    for found in ANY_FUNC.finditer(code):
        for start, end in arguments(code, found.end() - 1):
            if parameter := PARAMETER.match(code, start, end):
                types.setdefault((scope(line_of(start)), parameter[1]), []).append((start, parameter[2] or ""))

    def type_of(receiver: str, line: int, offset: int) -> str:
        """The declared type of a plain ``receiver.`` (or ``self.receiver.``) before ``offset``."""
        if not receiver.isidentifier():
            return ""
        found = OWN_RECEIVER.search(code, max(0, offset - 200), offset)
        if not found or found[1] != receiver:
            return ""
        if func_at[line]:
            local = [declared for declared in types.get((scope(line), receiver), ()) if declared[0] <= offset]
            if local and not re.match(r"self\b", found[0]):
                return max(local)[1]
        member = types.get((owner_at[line], receiver))
        return member[0][1] if member else ""

    seen = set()

    def ref(kind: str, name: str, receiver: str, target: str, offset: int) -> None:
        line = line_of(offset)
        key = (kind, name, receiver, target, line)
        if key not in seen:
            seen.add(key)
            out.refs.append((*key, scope(line), clip(lines[line - 1], 120), type_of(receiver, line, offset)))

    def callable_name(start: int, end: int) -> str:
        """The method a connect() argument names: ``_on_x``, ``node._on_x.bind(1)``, ``Callable(self, "_on_x")``."""
        value = code[start:end].strip()
        if re.match(r"func\b", value):
            return "(lambda)"
        if found := re.match(r"\s*Callable\s*\(", code[start:end]):
            spans = arguments(code, start + found.end() - 1)
            return string(*spans[-1]) or "" if spans else ""
        value = re.sub(r"\s*\.\s*(?:un)?bindv?\s*\(.*$", "", value, flags=re.S)
        found = re.fullmatch(r"(?:.*\.\s*)?([A-Za-z_]\w*)", value, re.S)
        return found[1] if found else ""

    for found in CALL.finditer(code):
        receiver, name, at = found[1] or "", found[2], found.start(2)
        if name in NOT_CALLS and not (receiver and name == "load"):
            continue
        if re.search(r"\b(?:func|signal|class)\s+$", code[max(0, at - 12):at]):
            continue
        receiver = {")": "()", "]": "[]", "\x00": '""'}.get(receiver, receiver)
        spans = arguments(code, found.end() - 1) if name in ("connect", "emit_signal") or name in STRING_CALLS else []
        if name == "emit" and receiver:
            before = re.search(r"(?:([$%][\w/%]+|\w+|[)\]])\s*\.\s*)?\w+\s*\.\s*$", code[max(0, at - 200):at])
            ref("emit", receiver, before[1] or "" if before else "", "", at)
        elif name == "emit_signal" and spans:
            if signal := string(*spans[0]):
                ref("emit", signal, receiver, "", at)
        elif name == "connect" and spans:
            signal = string(*spans[0])
            if signal is None and receiver:
                before = re.search(r"(?:([$%][\w/%]+|\w+|[)\]])\s*\.\s*)?\w+\s*\.\s*$", code[max(0, at - 200):at])
                ref("connect", receiver, before[1] or "" if before else "", callable_name(*spans[0]), at)
            elif signal and len(spans) > 1:
                method = string(*spans[2]) if len(spans) > 2 else None
                ref("connect", signal, receiver, method or callable_name(*spans[1]), at)
        else:
            ref("call", name, receiver, "", at)
            if name in STRING_CALLS:
                for span in spans:
                    if (value := string(*span)) and value.isidentifier():
                        ref("string", value, receiver, "", at)
    for found in AWAIT.finditer(code):
        if found[2] not in ("func", "null"):
            ref("await", found[2], (found[1] or "").rsplit(".", 1)[-1], "", found.start(2))
    for found in CAPITALIZED.finditer(code):
        if found[1] and not re.search(r"\b(?:class_name|class|enum|const|signal|func)\s+$", code[max(0, found.start() - 16):found.start()]):
            ref("use", found[1], "", found[2] or "", found.start(1))
    if functions:
        own = re.compile(r"(?:(?<![\w.$%/@])|(?<=self\.))(?:" + "|".join(sorted(functions)) + r")\b(?!\s*[(:=])")
        for found in own.finditer(code):
            ref("ref", found[0], "", "", found.start())
    for offset, token in tokens.items():
        value = literal(token) or ""
        loading = LOADING.search(code, max(0, offset - 40), offset)
        if len(value) > 6 and value.startswith(("res://", "uid://")) or loading and value and "://" not in value:
            ref(loading[1] if loading else "path", "", "", resource_path(value, path), offset)
    return out


TAG = re.compile(r"^\[(gd_scene|gd_resource|ext_resource|node|connection)\b(.*)\]\s*$")
ATTRIBUTE = re.compile(r'(\w+)\s*=\s*(?:"((?:\\.|[^"\\])*)"|ExtResource\(\s*"?([^")\s]+)"?\s*\)|([^\s"\]]+))')
SCRIPT_LINE = re.compile(r'^script\s*=\s*ExtResource\(\s*"?([^")\s]+)"?\s*\)')
METHOD_TRACK = re.compile(r'"method"\s*:\s*&?"(\w+)"')


def parse_scene(path: str, text: str) -> Parsed:
    """A ``.tscn`` or ``.tres``: resources, mounted scripts, connections, animation method tracks."""
    out = Parsed()
    resources: dict[str, str] = {}
    scripts: dict[str, str] = {}
    connections = []
    node = "."
    for number, line in enumerate(text.split("\n"), 1):
        if found := TAG.match(line):
            tag = found[1]
            values = {m[1]: next((g for g in m.groups()[1:] if g is not None), "") for m in ATTRIBUTE.finditer(found[2])}
            if tag in ("gd_scene", "gd_resource"):
                if uid := RESOURCE_UID.search(line):
                    out.uid = uid[1]
            elif tag == "ext_resource":
                target = resource_path(values.get("path") or values.get("uid", ""), path)
                resources[values.get("id", "")] = target
                out.refs.append(("ext_resource", "", values.get("uid", ""), target, number, "", values.get("type", "")))
            elif tag == "node":
                parent = values.get("parent")
                node = "." if parent is None else posixpath.normpath(posixpath.join(parent, values.get("name", "")))
            else:
                connections.append((number, values))
        elif (found := SCRIPT_LINE.match(line)) and found[1] in resources:
            scripts[node] = resources[found[1]]
            out.refs.append(("script", "", "", resources[found[1]], number, node, ""))
        elif '"method"' in line:
            for found in METHOD_TRACK.finditer(line):
                out.refs.append(("track", found[1], "", "", number, node, f'animation calls "{found[1]}"'))
    for number, values in connections:
        signal, origin, to, method = (values.get(k, "") for k in ("signal", "from", "to", "method"))
        # receiver: script of the emitting node; func: script of the listening node.
        out.refs.append(("connection", signal, scripts.get(origin, ""), method, number, scripts.get(to, ""),
                         f"[connection] {origin}.{signal} -> {to}.{method}"))
    return out


def parse_project(text: str) -> Parsed:
    out, section = Parsed(), ""
    for number, line in enumerate(text.split("\n"), 1):
        if found := re.match(r"^\[(\w+)\]", line):
            section = found[1]
        elif section == "autoload" and (found := re.match(r'^"?([\w ]+)"?\s*=\s*"(\*?)([^"]+)"', line)):
            target = resource_path(found[3], "")
            out.symbols.append(("autoload", found[1], number, number, target, "" if found[2] else "disabled", ""))
            out.refs.append(("autoload", "", "", target, number, "", clip(line, 120)))
        elif section == "application" and (found := re.match(r'^run/main_scene\s*=\s*"([^"]+)"', line)):
            out.refs.append(("main_scene", "", "", resource_path(found[1], ""), number, "", clip(line, 120)))
    return out


def parse_file(path: str, text: str) -> Parsed:
    if path.endswith(".gd"):
        return parse_script(path, text)
    if path.endswith(".uid"):
        return Parsed(uid=text.strip())
    return parse_project(text) if path == "project.godot" else parse_scene(path, text)


# ---- Storage ----------------------------------------------------------------------------------

@dataclass
class SyncStats:
    parsed: int = 0
    removed: int = 0
    seconds: float = 0.0
    memory: bool = False


class _Rebuild(Exception):
    """The index has another schema version."""


def _open(path: Path | None) -> sqlite3.Connection:
    if path is None:
        con = sqlite3.connect(":memory:", isolation_level=None)
    else:
        if not path.parent.is_dir():
            path.parent.mkdir(parents=True)
            # Untracked files would make `git worktree remove` refuse; ignored ones do not.
            (path.parent / ".gitignore").write_text("*\n", encoding="utf-8")
        con = sqlite3.connect(str(path), timeout=2, isolation_level=None)
    try:
        con.row_factory = sqlite3.Row
        con.execute("PRAGMA synchronous=OFF")  # a lost index is rebuilt
        if not con.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchone():
            con.execute("BEGIN IMMEDIATE")
            for statement in SCHEMA:
                con.execute(statement)
            con.execute(f"PRAGMA application_id={APPLICATION_ID}")
            con.execute(f"PRAGMA user_version={SCHEMA_VERSION}")
            con.execute("COMMIT")
        elif con.execute("PRAGMA application_id").fetchone()[0] != APPLICATION_ID:
            raise ConfigError(f"godot.index_path names a database that is not a Godot index: {path.name}")
        elif con.execute("PRAGMA user_version").fetchone()[0] != SCHEMA_VERSION:
            raise _Rebuild
        return con
    except BaseException:
        con.close()
        raise


def sync(con: sqlite3.Connection, settings: GodotSettings) -> SyncStats:
    started = time.perf_counter()
    known = {r["path"]: (r["mtime_ns"], r["size"]) for r in con.execute("SELECT path, mtime_ns, size FROM files")}
    present = discover(settings)
    stale = [p for p in known if p not in present]
    changed = []
    for path, key in sorted(present.items()):
        if known.get(path) != key:
            text = read_text(settings.root / path)
            if text is None:
                stale += [path] if path in known else []
            else:
                changed.append((path, key, parse_file(path, text)))
    if stale or changed:
        con.execute("BEGIN IMMEDIATE")
        for path in [*stale, *(c[0] for c in changed)]:
            for table in ("symbols", "refs"):
                con.execute(f"DELETE FROM {table} WHERE file_id IN (SELECT id FROM files WHERE path=?)", (path,))
            con.execute("DELETE FROM files WHERE path=?", (path,))
        for path, (mtime_ns, size), p in changed:
            file_id = con.execute(
                "INSERT INTO files(path, mtime_ns, size, class_name, extends, tool, doc, uid) VALUES(?,?,?,?,?,?,?,?)",
                (path, mtime_ns, size, p.class_name, p.extends, p.tool, p.doc, p.uid)).lastrowid
            con.executemany("INSERT INTO symbols VALUES(?,?,?,?,?,?,?,?)", [(file_id, *s) for s in p.symbols])
            con.executemany("INSERT INTO refs VALUES(?,?,?,?,?,?,?,?,?)", [(file_id, *r[:7], r[7] if len(r) > 7 else "") for r in p.refs])
        con.execute("COMMIT")
    return SyncStats(len(changed), len(stale), time.perf_counter() - started)


_UNAVAILABLE = re.compile(r"locked|readonly|read-only|unable to open|disk|not authorized", re.I)


def with_index(settings: GodotSettings, query, rebuild: bool = False):
    """Sync, run ``query(connection, stats)`` and close the database before returning its result.

    A damaged or outdated index is rebuilt. One that cannot be written (a read-only sandbox, another
    process holding it) is replaced by an in-memory index for this call.
    """
    path: Path | None = index_file(settings)
    for last in (False, True):
        con = None
        try:
            if rebuild and path.exists():
                rebuild = False
                _open(path).close()  # refuses a database that is not ours
                raise _Rebuild
            con = _open(path)
            return query(con, sync(con, settings))
        except (_Rebuild, sqlite3.DatabaseError) as error:
            if isinstance(error, sqlite3.OperationalError) and _UNAVAILABLE.search(str(error)):
                break
            if last:
                raise
        except PermissionError:
            break
        finally:
            if con is not None:
                con.close()
        try:
            path.unlink(missing_ok=True)
        except OSError:
            break
    con = _open(None)
    try:
        stats = sync(con, settings)
        stats.memory = True
        return query(con, stats)
    finally:
        con.close()
