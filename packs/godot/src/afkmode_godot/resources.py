"""Static resource-path rule: literal preload/load calls and scene ext_resource entries must resolve.

Godot owns syntax and semantic analysis. This rule only adds project-wide context the parser does not
enforce at edit time: that a referenced file exists, accounting for ``uid://`` identifiers that survive
a file move.
"""
from __future__ import annotations

import json
import posixpath
import re
from dataclasses import dataclass

RULE = "missing-resource"

# Mask comments and strings in one pass so example text cannot act like code. Offsets are preserved so
# the string tokens consumed by the rule can be recovered.
TOKENS = re.compile(r"""\#[^\n]*|""" + "'''" + r"""(?:\\.|(?!''').)*'''|"""
                    + r'''"""(?:\\.|(?!""").)*"""|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*' ''',
                    re.DOTALL | re.VERBOSE)
EXT_RESOURCE = re.compile(r"^\s*\[ext_resource\s+")
RESOURCE_PATH = re.compile(r'\bpath="res://([^"\\]+)"')
RESOURCE_UID = re.compile(r'\buid\s*=\s*"(uid://[a-z0-9]+)"')


@dataclass(frozen=True)
class Hit:
    path: str
    line: int
    subject: str
    message: str


def mask(content: str) -> tuple[str, dict[int, str]]:
    """``content`` with comments blanked and each string replaced by ``\\x00`` plus blanks (same length, same
    lines), and the masked string tokens by offset."""
    tokens: dict[int, str] = {}

    def replace(match: re.Match) -> str:
        value = match[0]
        if value.startswith("#"):
            return " " * len(value)
        tokens[match.start()] = value
        return "\x00" + re.sub(r"[^\n]", " ", value[1:])

    return TOKENS.sub(replace, content), tokens


def literal(token: str) -> str | None:
    """The value of a simple string literal; None for raw strings, triple quotes or exotic escapes."""
    if len(token) >= 6 and token.startswith(("'''", '"""')):
        return None
    if token.startswith("'"):
        if "\\" in token[1:-1].replace("\\'", ""):
            return None
        return token[1:-1].replace("\\'", "'")
    try:
        return json.loads(token)
    except ValueError:
        return None


def known_uids(source: dict[str, str], paths: set[str]) -> set[str]:
    """UIDs defined by ``.uid`` sidecars, scene/resource headers and ``.import`` files of existing files."""
    uids = set()
    for path, text in source.items():
        if path.endswith(".uid") and path.removesuffix(".uid") in paths:
            uids.add(text.strip())
        elif path.endswith((".tscn", ".tres")) or path.endswith(".import") and path.removesuffix(".import") in paths:
            head = text.split("\n", 1)[0] if not path.endswith(".import") else text.split("\n[deps]", 1)[0]
            if head.startswith(("[gd_scene", "[gd_resource", "[remap]")):
                if match := RESOURCE_UID.search(head):
                    uids.add(match[1])
    return uids


def review(source: dict[str, str], paths: set[str], calls: tuple[str, ...] = ("preload",)) -> list[Hit]:
    """``source``: text of the files to analyze; ``paths``: every project file that exists."""
    literal_call = re.compile(r"(?<![.\w])(?P<call>" + "|".join(re.escape(c) for c in calls)
                              + r")\s*\(\s*\x00\s*\)")
    uids = known_uids(source, paths)
    hits: list[Hit] = []

    def resource(path: str, line: int, target: str) -> None:
        if target and posixpath.normpath(target) not in paths:
            hits.append(Hit(path, line, target, f"Missing project file res://{target}"))

    for path, content in sorted(source.items()):
        if path.endswith(".gd"):
            code, tokens = mask(content)
            for match in literal_call.finditer(code):
                offset = code.index("\x00", match.start(), match.end())
                key = literal(tokens[offset])
                if key is None:
                    continue
                line = code.count("\n", 0, match.start()) + 1
                if key.startswith("res://"):
                    resource(path, line, key[6:])
                elif key.startswith("uid://") and key not in uids:
                    hits.append(Hit(path, line, key, f"Unknown resource UID {key}"))
        elif path.endswith((".tscn", ".tres")):
            for line, text in enumerate(content.splitlines(), 1):
                if EXT_RESOURCE.match(text) and (target := RESOURCE_PATH.search(text)):
                    uid = RESOURCE_UID.search(text)
                    if not uid or uid[1] not in uids:
                        resource(path, line, target[1])
    return hits
