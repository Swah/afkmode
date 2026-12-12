"""Headless Godot invocations. Every launch passes ``--headless``; no editor or game window is ever opened."""
from __future__ import annotations

import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from afkmode_core.platform import hidden_subprocess_kwargs, kill_process_tree

from .settings import GodotSettings

WARNING = re.compile(r"^WARNING:\s+(.+)$")
ERROR = re.compile(r"^SCRIPT ERROR:\s+(?:Parse Error:\s*)?(.+)$")
SITE = re.compile(r"^\s+at: GDScript::reload \(res://([^:]+):(\d+)\)\s*$")
HEADLESS = ["--headless", "--audio-driver", "Dummy"]
# --debug turns on script warnings. The break flags keep a script error from waiting on console input.
DEBUG = ["--debug", "--ignore-error-breaks", "--skip-breakpoints"]


class SetupError(Exception):
    def __init__(self, kind: str, message: str):
        super().__init__(message)
        self.kind = kind


@dataclass(frozen=True)
class Diagnostic:
    path: str
    line: int
    kind: str  # "warning" | "error"
    message: str


def _run(argv: list[str], cwd: Path, timeout: float) -> tuple[int, str]:
    try:
        proc = subprocess.Popen(argv, cwd=str(cwd), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, **hidden_subprocess_kwargs())
    except OSError as error:
        raise SetupError("launch", f"Cannot run {argv[0]} ({error})") from error
    try:
        out, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired as error:
        kill_process_tree(proc.pid)
        proc.kill()
        proc.communicate()
        raise SetupError("timeout", f"{Path(argv[0]).name} exceeded {timeout:g}s") from error
    return proc.returncode, out.decode("utf-8", "replace")


def verify_engine(settings: GodotSettings) -> str:
    """Check the configured executable and, when configured, its exact version. Returns the version."""
    if not settings.engine:
        raise SetupError("setup", "godot.engine is not configured")
    exe = Path(settings.engine[0])
    if not exe.is_file():
        raise SetupError("setup", f"Missing Godot executable {exe}")
    code, output = _run([*settings.engine, *HEADLESS, "--version"], settings.root, 15)
    actual = output.strip().splitlines()[-1].strip() if output.strip() else ""
    if code:
        raise SetupError("setup", f"Godot --version failed with exit code {code}")
    if settings.engine_version and settings.engine_version != actual:
        raise SetupError("setup", f"Expected Godot {settings.engine_version}, got {actual!r}")
    return actual


def import_ready(settings: GodotSettings) -> bool:
    return (settings.root / settings.import_marker).is_file()


def require_import(settings: GodotSettings) -> None:
    if not import_ready(settings):
        raise SetupError("setup", f"No Godot project import cache ({settings.import_marker}). Import this checkout first.")


def parse_output(output: str) -> list[Diagnostic]:
    """Pair each ``WARNING:`` / ``SCRIPT ERROR:`` line with the ``at: GDScript::reload`` line after it."""
    lines = output.splitlines()
    found: dict[tuple, Diagnostic] = {}
    for text, location in zip(lines, lines[1:]):
        site = SITE.match(location)
        if not site:
            continue
        for pattern, kind in ((WARNING, "warning"), (ERROR, "error")):
            if match := pattern.match(text):
                d = Diagnostic(site[1], int(site[2]), kind, match[1].strip())
                found[(d.path, d.line, d.kind, d.message)] = d
                break
    return sorted(found.values(), key=lambda d: (d.path, d.line, d.kind, d.message))


def check_script(settings: GodotSettings, path: str) -> tuple[list[Diagnostic], int, str]:
    """Parse one script headless with warnings on. Returns ``(diagnostics, exit code, raw output)``."""
    argv = [*settings.engine, *HEADLESS, *DEBUG, "--path", str(settings.root), "--check-only",
            "--script", "res://" + path]
    code, output = _run(argv, settings.root, settings.parser_timeout_seconds)
    return parse_output(output), code, output


def check_scripts(settings: GodotSettings, paths: list[str]) -> dict[str, tuple[list[Diagnostic], int, str]]:
    if settings.parser_jobs <= 1 or len(paths) < 2:
        return {p: check_script(settings, p) for p in paths}
    with ThreadPoolExecutor(max_workers=settings.parser_jobs) as pool:
        return dict(zip(paths, pool.map(lambda p: check_script(settings, p), paths)))
