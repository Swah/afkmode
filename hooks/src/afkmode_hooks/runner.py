"""Run configured commands and read their ``afkmode.findings/1`` output. Never imports afkmode_check."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass, field
from typing import Any

from afkmode_core.platform import hidden_subprocess_kwargs, kill_process_tree

MAX_LISTED = 8


@dataclass
class Outcome:
    label: str
    status: str  # passed | blocked | error
    findings: list[dict[str, Any]] = field(default_factory=list)
    detail: str = ""


def expand(command: list[str], values: dict[str, str]) -> list[str]:
    out = []
    for arg in command:
        arg = str(arg)
        for key, value in values.items():
            arg = arg.replace("{" + key + "}", value)
        out.append(arg)
    return out


def _execute(argv: list[str], cwd: str, timeout: float, env: dict[str, str]) -> tuple[int | None, str, str]:
    """Return (exit code or None on timeout, stdout, stderr)."""
    kwargs = hidden_subprocess_kwargs()
    if sys.platform != "win32":
        kwargs["start_new_session"] = True
    proc = subprocess.Popen(
        argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, encoding="utf-8", errors="replace", **kwargs,
    )
    try:
        out, err = proc.communicate(timeout=max(timeout, 0.1))
        return proc.returncode, out, err
    except subprocess.TimeoutExpired:
        kill_process_tree(proc.pid)
        try:
            proc.kill()
        except OSError:
            pass
        try:
            out, err = proc.communicate(timeout=5)
        except Exception:
            out, err = "", ""
        return None, out or "", err or ""


def parse_findings(text: str) -> list[dict[str, Any]] | None:
    try:
        data = json.loads(text)
    except ValueError:
        return None
    if not isinstance(data, dict) or not str(data.get("schema", "")).startswith("afkmode.findings/"):
        return None
    findings = data.get("findings", [])
    if not isinstance(findings, list):
        return None
    return [f for f in findings if isinstance(f, dict)]


def _first_line(text: str) -> str:
    for line in text.splitlines():
        if line.strip():
            return line.strip()[:200]
    return ""


def run_commands(commands: list[list[str]], values: dict[str, str], cwd: str, timeout_seconds: float,
                 extra_env: dict[str, str] | None = None, expect_findings: bool = True) -> list[Outcome]:
    """Run each command in order inside one shared time budget.

    With ``expect_findings`` false (session-start commands), exit 0 passes whatever the output.
    """
    env = dict(os.environ)
    env.update(extra_env or {})
    deadline = time.monotonic() + timeout_seconds
    outcomes = []
    for command in commands:
        if not isinstance(command, list) or not command:
            outcomes.append(Outcome(str(command), "error", detail="command must be a non-empty list"))
            continue
        argv = expand(command, values)
        label = os.path.basename(argv[0]) + (" " + argv[1] if len(argv) > 1 and not argv[1].startswith("-") else "")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            outcomes.append(Outcome(label, "error", detail="no time left in the hook budget"))
            continue
        try:
            code, out, err = _execute(argv, cwd, remaining, env)
        except OSError as exc:
            outcomes.append(Outcome(label, "error", detail=f"could not start ({type(exc).__name__})"))
            continue
        if code is None:
            outcomes.append(Outcome(label, "error", detail=f"timed out after {timeout_seconds:g}s"))
        elif code == 0 and not expect_findings:
            outcomes.append(Outcome(label, "passed", []))
        elif code in (0, 1) and expect_findings:
            findings = parse_findings(out)
            if findings is None:
                outcomes.append(Outcome(label, "error", detail=f"exit {code} with unparsable output"))
            else:
                outcomes.append(Outcome(label, "passed" if code == 0 else "blocked", findings))
        else:
            detail = _first_line(err) or _first_line(out)
            outcomes.append(Outcome(label, "error", detail=f"exit {code}" + (f": {detail}" if detail else "")))
    return outcomes


def is_debt(finding: dict[str, Any]) -> bool:
    return bool(finding.get("debt"))


def split_findings(outcomes: list[Outcome]) -> tuple[list[dict], list[dict]]:
    """Return (blocking, advisory) findings; debt is dropped."""
    blocking: list[dict] = []
    advisory: list[dict] = []
    for outcome in outcomes:
        live = [f for f in outcome.findings if not is_debt(f)]
        if outcome.status == "blocked":
            errors = [f for f in live if str(f.get("severity", "error")).lower() == "error"]
            blocking += errors or live
            advisory += [f for f in live if f not in (errors or live)]
        else:
            advisory += live
    return blocking, advisory


def findings_key(findings: list[dict[str, Any]]) -> str:
    """Stable identity of a finding set (path, rule, subject; lines move)."""
    import hashlib
    items = sorted((str(f.get("path", "")), str(f.get("rule", "")), str(f.get("subject", ""))) for f in findings)
    return hashlib.sha256(json.dumps(items).encode("utf-8")).hexdigest()[:16]


def format_finding(finding: dict[str, Any]) -> str:
    place = str(finding.get("path", "")) or "(no file)"
    if finding.get("line") not in (None, ""):
        place += f":{finding['line']}"
    text = f"- {place} [{finding.get('rule', 'finding')}] {finding.get('message', '')}".rstrip()
    if finding.get("fix"):
        text += f" Fix: {finding['fix']}"
    return text


def format_findings(findings: list[dict[str, Any]], limit: int = MAX_LISTED) -> str:
    lines = [format_finding(f) for f in findings[:limit]]
    if len(findings) > limit:
        lines.append(f"- ... and {len(findings) - limit} more")
    return "\n".join(lines)


def format_errors(outcomes: list[Outcome]) -> str:
    return "\n".join(f"afkmode: check '{o.label}' did not complete ({o.detail})." for o in outcomes if o.status == "error")
