"""Changed paths, changed line ranges and rename aliases between two snapshots."""
from __future__ import annotations

from collections import Counter
from difflib import SequenceMatcher
from pathlib import PurePosixPath

from .gitutil import git
from .snapshot import Snapshot


def changed_paths(root, current: Snapshot, baseline: Snapshot, base: str | None) -> list[str]:
    if base:
        # Git applies checkout filters (including LFS and CRLF) to the non-text comparison.
        # Untracked files and deleted inputs come from the manifests.
        tracked = git(root, "diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                      "--name-only", "-z", base, "--").decode("utf-8", "replace").split("\0")
        paths = (current.files.keys() ^ baseline.files.keys()) | set(tracked).intersection(current.files)
        return sorted(p for p in paths if p not in current.source or current.files[p] != baseline.files.get(p))
    return sorted(p for p in current.files.keys() | baseline.files.keys()
                  if current.files.get(p) != baseline.files.get(p))


def rename_aliases(old: Snapshot, new: Snapshot) -> dict[str, str]:
    """Map new path -> old path for unique exact or near-identical (>= 80%) content renames."""
    removed = sorted(old.source.keys() - new.source.keys())
    added = sorted(new.source.keys() - old.source.keys())
    forward, reverse = {}, Counter()
    for path in added:
        content = new.source[path]
        same_type = [p for p in removed if PurePosixPath(p).suffix == PurePosixPath(path).suffix]
        candidates = [p for p in same_type if content == old.source[p]]
        if not candidates:
            for previous in same_type:
                match = SequenceMatcher(None, old.source[previous].splitlines(), content.splitlines())
                if match.real_quick_ratio() >= .8 and match.ratio() >= .8:
                    candidates.append(previous)
        forward[path] = candidates
        reverse.update(candidates)
    return {path: c[0] for path, c in forward.items() if len(c) == 1 and reverse[c[0]] == 1}


def unchanged_lines(old: str, new: str) -> dict[int, int]:
    """Map new line number -> old line number for lines that did not change."""
    matcher = SequenceMatcher(None, old.splitlines(), new.splitlines(), autojunk=False)
    return {b + i + 1: a + i + 1 for a, b, count in matcher.get_matching_blocks() for i in range(count)}


def changed_ranges(old: str, new: str) -> list[list[int]]:
    """Inclusive 1-based ranges of lines in ``new`` that are new or edited relative to ``old``."""
    same = unchanged_lines(old, new)
    ranges: list[list[int]] = []
    for number in range(1, len(new.splitlines()) + 1):
        if number in same:
            continue
        if ranges and ranges[-1][1] == number - 1:
            ranges[-1][1] = number
        else:
            ranges.append([number, number])
    return ranges


def describe_changes(paths, current: Snapshot, baseline: Snapshot | None, aliases: dict[str, str]) -> list[dict]:
    """The ``changed`` list of the check input. ``baseline`` None means a full audit (every file, no lines)."""
    out = []
    for path in paths:
        if baseline is None:
            out.append({"path": path, "status": "M", "lines": None, "old_path": None})
            continue
        in_new, in_old = path in current.files, path in baseline.files
        if not in_new:
            out.append({"path": path, "status": "D", "lines": [], "old_path": None})
            continue
        old_path = aliases.get(path)
        status = "R" if old_path else ("M" if in_old else "A")
        lines = None
        if path in current.source:
            old_text = baseline.source.get(old_path or path, "")
            lines = changed_ranges(old_text, current.source[path])
        out.append({"path": path, "status": status, "lines": lines, "old_path": old_path})
    return out
