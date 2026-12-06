"""Check provider: reads ``AFKMODE_CHECK_INPUT`` and reports ``afkmode.findings/1`` JSON."""
from __future__ import annotations

import json
import os
from pathlib import Path

from afkmode_core.config import ConfigError, load

from . import engine, resources
from .settings import GodotSettings, parse

SCHEMA = "afkmode.findings/1"
INPUT_SCHEMA = "afkmode.check-input/1"
RULES = ("resources", "parser", "engine")


def finding(path, line, rule, severity, subject, message, fix) -> dict:
    return {"path": path, "line": line, "rule": rule, "severity": severity, "subject": subject,
            "message": message, "fix": fix}


def read_text(tree: Path, path: str) -> str | None:
    try:
        return (tree / path).read_bytes().decode("utf-8-sig", "replace").replace("\r\n", "\n")
    except OSError:
        return None


def resource_findings(settings: GodotSettings, data: dict) -> list[dict]:
    tree = Path(data["tree"])
    files = set(data["files"])
    suffixes = tuple(settings.source_extensions)
    source = {}
    for path in sorted(files):
        if path.endswith(suffixes) and settings.selected(path):
            text = read_text(tree, path)
            if text is not None:
                source[path] = text
    hits = resources.review(source, files, settings.resource_calls)
    return [finding(h.path, h.line, resources.RULE, "error", h.subject, h.message,
                    "Restore the resource or update its reference and UID.") for h in hits]


def parser_findings(settings: GodotSettings, data: dict) -> list[dict]:
    engine.verify_engine(settings)
    engine.require_import(settings)
    full = bool(data.get("full"))
    changed = {c["path"]: c for c in data["changed"]}
    candidates = sorted(p for p, c in changed.items()
                        if c["status"] != "D" and p.endswith(".gd") and settings.selected(p)
                        and settings.in_script_dirs(p) and (settings.root / p).is_file())
    results = engine.check_scripts(settings, candidates)
    found: dict[tuple, dict] = {}
    for path in candidates:
        diagnostics, code, output = results[path]
        errors = [d for d in diagnostics if d.kind == "error"]
        for d in errors:
            found[(d.path, d.line, "error", d.message)] = finding(
                d.path, d.line, "parser-error", "error", d.message, d.message,
                "Fix the script error reported by Godot and rerun the check.")
        if code and not errors:
            tail = " | ".join(output.strip().splitlines()[-3:])
            found[(path, 1, "error", "exit")] = finding(
                path, 1, "parser-error", "error", f"exit code {code}", f"Godot could not load the script ({tail})",
                "Fix the script error reported by Godot and rerun the check.")
        for d in diagnostics:
            if d.kind != "warning":
                continue
            lines = (changed.get(d.path) or {}).get("lines") if not full else None
            if not full and d.path not in changed:
                continue
            if lines is not None and not any(a <= d.line <= b for a, b in lines):
                continue
            found[(d.path, d.line, "warning", d.message)] = finding(
                d.path, d.line, "parser-warning", "warning", d.message, d.message,
                "Review the affected declaration or expression in Godot.")
    return list(found.values())


def review(data: dict, rules: tuple[str, ...], settings: GodotSettings) -> list[dict]:
    findings: list[dict] = []
    baseline = data.get("role") == "baseline"
    if "engine" in rules and not baseline:
        engine.verify_engine(settings)
        engine.require_import(settings)
    if "resources" in rules:
        findings += resource_findings(settings, data)
    if "parser" in rules and not baseline:
        findings += parser_findings(settings, data)
    return sorted(findings, key=lambda f: (f["path"], f["line"], f["rule"], f["subject"]))


def report(check: str, status: str, findings: list[dict], **extra) -> dict:
    return dict({"schema": SCHEMA, "check": check, "status": status, "findings": findings}, **extra)


def run_provider(rules: tuple[str, ...], input_path: str | os.PathLike | None = None) -> tuple[dict, int]:
    """Returns ``(report, exit code)`` following the check contract (0 passed, 1 blocked, 2 error)."""
    check = "godot"
    try:
        path = input_path or os.environ.get("AFKMODE_CHECK_INPUT")
        if not path:
            raise engine.SetupError("setup", "AFKMODE_CHECK_INPUT is not set; run this through 'afkmode check run'")
        data = json.loads(Path(path).read_bytes())
        if data.get("schema") != INPUT_SCHEMA:
            raise engine.SetupError("setup", f"Unsupported check input schema {data.get('schema')!r}")
        check = data.get("check") or check
        root = Path(data["project_root"])
        settings = parse(load(root).section("godot"), root)
        findings = review(data, rules, settings)
    except engine.SetupError as error:
        return report(check, "error", [], kind=error.kind, message=str(error)), 2
    except (ConfigError, OSError, ValueError, KeyError, TypeError) as error:
        return report(check, "error", [], kind="setup", message=f"{type(error).__name__}: {error}"), 2
    blocked = any(f["severity"] == "error" for f in findings)
    return report(check, "blocked" if blocked else "passed", findings), 1 if blocked else 0
