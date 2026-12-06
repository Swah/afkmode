"""Debt: findings that already existed at the baseline do not block."""
from __future__ import annotations

from collections import Counter

from .diff import unchanged_lines
from .model import Finding
from .snapshot import Snapshot


def split_debt(findings: list[Finding], previous: list[Finding], aliases: dict[str, str],
               old: Snapshot, new: Snapshot) -> tuple[list[Finding], list[Finding]]:
    """Return ``(new_findings, debt)``.

    A current finding is debt when the baseline had a finding with the same path (following renames),
    rule and subject. Matches on an unchanged line (same text before and after) are consumed first, so a
    new occurrence of an old problem is still reported; occurrence counts are preserved.
    """
    budget = Counter(f.key() for f in previous)
    old_sites = Counter((f.key(), f.line) for f in previous)
    line_maps: dict[str, dict[int, int]] = {}
    unresolved, debt = [], []
    for f in findings:
        before = aliases.get(f.path, f.path)
        key = f.key(before)
        if budget[key]:
            if f.path not in line_maps:
                line_maps[f.path] = unchanged_lines(old.source.get(before, ""), new.source.get(f.path, ""))
            site = (key, line_maps[f.path].get(f.line))
            if old_sites[site]:
                old_sites[site] -= 1
                budget[key] -= 1
                debt.append(f)
                continue
        unresolved.append(f)
    result = []
    for finding in unresolved:
        key = finding.key(aliases.get(finding.path))
        if budget[key]:
            budget[key] -= 1
            debt.append(finding)
        else:
            result.append(finding)
    return result, debt
