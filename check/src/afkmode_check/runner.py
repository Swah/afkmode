"""Run the project's declared checks against a base commit, a session snapshot or the whole tree."""
from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import time
import uuid
from dataclasses import asdict
from fnmatch import fnmatchcase
from pathlib import Path

from . import __version__, state
from .debt import split_debt
from .diff import changed_paths, describe_changes, rename_aliases
from .gitutil import digest, git, json_bytes, read_json, run, store
from .model import INPUT_SCHEMA, SCHEMA, CheckError, Finding, blocking
from .settings import CheckSpec, Settings
from .snapshot import Snapshot, commit_snapshot, materialize, resolve_commit, working_snapshot

SNAPSHOT_SCHEMA = "afkmode.check-snapshot/1"


def real_root(root) -> Path:
    root = Path(root).resolve(strict=True)
    top = Path(os.fsdecode(git(root, "rev-parse", "--show-toplevel").strip())).resolve()
    if top != root:
        raise CheckError("setup", f"Expected the Git checkout root: {root}")
    return root


# --- session snapshots -------------------------------------------------------------------------

def capture_session(root: Path, settings: Settings, session: str, refresh: bool = False) -> dict:
    """Store the work tree as the baseline of ``session``. An existing baseline is kept unless ``refresh``."""
    path = state.session_snapshot_path(root, session)
    created = refresh or not path.is_file()
    if created:
        snap = working_snapshot(root, settings.scope)
        store(path, dict(asdict(snap), schema=SNAPSHOT_SCHEMA))
    else:
        snap = load_session(root, settings, session)
    return {"schema": SNAPSHOT_SCHEMA, "session": session, "path": str(path), "created": created,
            "files": len(snap.files), "root": str(root)}


def load_session(root: Path, settings: Settings, session: str) -> Snapshot:
    path = state.session_snapshot_path(root, session)
    if not path.is_file():
        raise CheckError("baseline", f"No snapshot for session '{session}'. Run 'afkmode check snapshot' first")
    data = read_json(path)
    try:
        snap = Snapshot(data["root"], data["scope"], data["files"], data["source"])
    except (KeyError, TypeError) as exc:
        raise CheckError("baseline", f"Invalid baseline contents in {path}") from exc
    if snap.root != str(root) or snap.scope != settings.scope.identity():
        raise CheckError("baseline", "Baseline checkout or project input scope does not match")
    if not all(isinstance(t, dict) and all(isinstance(v, str) for v in t.values()) for t in (snap.files, snap.source)):
        raise CheckError("baseline", f"Invalid baseline contents in {path}")
    return snap


# --- providers ---------------------------------------------------------------------------------

def resolve_command(argv: tuple[str, ...]) -> list[str]:
    """Find the executable on PATH, or next to this Python (a venv's scripts folder)."""
    argv = list(argv)
    if shutil.which(argv[0]) is None:
        here = Path(sys.executable).parent
        for candidate in (here / argv[0], here / (argv[0] + ".exe"), here / "Scripts" / (argv[0] + ".exe")):
            if candidate.is_file():
                argv[0] = str(candidate)
                break
    return argv


def parse_output(stdout: bytes) -> dict | None:
    text = stdout.decode("utf-8", "replace").strip()
    for candidate in (text, text.splitlines()[-1] if text else ""):
        try:
            value = json.loads(candidate)
        except ValueError:
            continue
        if isinstance(value, dict) and value.get("schema") == SCHEMA:
            return value
    return None


def invoke(spec: CheckSpec, root: Path, *, role: str, tree: Path, files: list[str], changed: list[dict],
           base: str | None, session: str | None, full: bool) -> list[Finding]:
    """Run one provider once and return its findings. Raises CheckError for any failure."""
    scratch = state.scratch_dir(root)
    scratch.mkdir(parents=True, exist_ok=True)
    payload = {"schema": INPUT_SCHEMA, "check": spec.name, "role": role, "project_root": str(root),
               "tree": str(tree), "base": base, "snapshot": session, "full": full, "files": files,
               "changed": changed}
    handle, name = tempfile.mkstemp(dir=scratch, prefix="input-", suffix=".json")
    input_path = Path(name)
    try:
        with os.fdopen(handle, "wb") as stream:
            stream.write(json_bytes(payload))
        env = dict(os.environ, AFKMODE_CHECK_INPUT=str(input_path))
        # Commands always run in the project root (where config and relative tool paths live);
        # the tree to analyze is given in the input file.
        result = run(root, resolve_command(spec.command),
                     spec.timeout_seconds, env=env)
    finally:
        input_path.unlink(missing_ok=True)
    report = parse_output(result.stdout)
    tail = (result.stderr.decode("utf-8", "replace").strip() or result.stdout.decode("utf-8", "replace").strip())[-1500:]
    if result.returncode not in (0, 1, 2):
        raise CheckError("provider", f"{spec.name} exited with code {result.returncode}. {tail}")
    if report is None:
        raise CheckError("provider", f"{spec.name} produced no {SCHEMA} report (exit {result.returncode}). {tail}")
    if report.get("status") == "error" or result.returncode == 2:
        raise CheckError(str(report.get("kind") or "provider"), str(report.get("message") or tail or "check failed"))
    entries = report.get("findings")
    if not isinstance(entries, list):
        raise CheckError("provider", f"{spec.name} returned findings that are not a list")
    return [Finding.from_dict(e) for e in entries]


# --- the run -----------------------------------------------------------------------------------

def _cache_key(spec: CheckSpec, role: str, snap: Snapshot, changed: list[dict], full: bool) -> str:
    return digest(json_bytes([__version__, asdict(spec), role, full, sorted(snap.files.items()), changed]))


def _cached(root: Path, spec: CheckSpec, key: str):
    if not spec.cache:
        return None
    path = state.cache_dir(root) / (key + ".json")
    if path.is_file():
        try:
            return [Finding.from_dict(e) for e in read_json(path)]
        except (ValueError, CheckError):
            return None
    return None


def _remember(root: Path, spec: CheckSpec, key: str, findings: list[Finding]) -> None:
    if spec.cache:
        store(state.cache_dir(root) / (key + ".json"), [f.to_dict() for f in findings])


def run_checks(root, settings: Settings, *, base: str | None = None, session: str | None = None,
               full: bool = False) -> dict:
    """Run every declared check and aggregate the result in the ``afkmode.findings/1`` schema."""
    start = time.monotonic()
    root = real_root(root)
    if sum(bool(x) for x in (base, session, full)) != 1:
        raise CheckError("setup", "Choose exactly one of a base commit, a session snapshot or a full audit")
    base = resolve_commit(root, base) if base else None
    current = working_snapshot(root, settings.scope, hash_assets=session is not None or full)
    baseline = None
    if base:
        baseline = commit_snapshot(root, settings.scope, base)
    elif session:
        baseline = load_session(root, settings, session)
    if baseline is not None:
        paths = changed_paths(root, current, baseline, base)
        aliases = rename_aliases(baseline, current)
    else:
        paths, aliases = sorted(current.files), {}
    changed = describe_changes(paths, current, baseline, aliases)
    files = sorted(current.files)
    entries, collected, debt_found, errors = [], [], [], []
    base_tree: list[Path] = []  # materialized lazily, removed at the end

    def baseline_tree() -> Path:
        if not base_tree:
            folder = state.scratch_dir(root) / ("baseline-" + uuid.uuid4().hex[:12])
            materialize(baseline, folder)
            base_tree.append(folder)
        return base_tree[0]

    blocked = False
    try:
        for spec in settings.checks:
            entry = {"name": spec.name, "status": "skipped", "seconds": 0.0, "cached": False}
            entries.append(entry)
            if not paths and not full:
                entry["reason"] = "no changes"
                continue
            if spec.paths and not any(fnmatchcase(c["path"], p) for c in changed for p in spec.paths):
                entry["reason"] = "no matching changes"
                continue
            if settings.fail_fast and blocked and not full:
                entry["reason"] = "fail_fast"
                continue
            began = time.monotonic()
            try:
                key = _cache_key(spec, "current", current, changed, full)
                findings = _cached(root, spec, key)
                entry["cached"] = findings is not None
                if findings is None:
                    findings = invoke(spec, root, role="current", tree=root, files=files, changed=changed,
                                      base=base, session=session, full=full)
                    _remember(root, spec, key, findings)
                if baseline is not None and spec.debt and findings:
                    bkey = _cache_key(spec, "baseline", baseline, [], False)
                    previous = _cached(root, spec, bkey)
                    if previous is None:
                        previous = invoke(spec, root, role="baseline", tree=baseline_tree(),
                                          files=sorted(baseline.files), changed=[], base=None, session=None,
                                          full=False)
                        _remember(root, spec, bkey, previous)
                    findings, debt = split_debt(findings, previous, aliases, baseline, current)
                    debt_found += [(f, spec.name) for f in debt]
                collected += [(f, spec.name) for f in findings]
                entry["status"] = "blocked" if blocking(findings) else "passed"
                blocked = blocked or entry["status"] == "blocked"
            except CheckError as error:
                entry.update(status="error", kind=error.kind, message=str(error))
                errors.append(error)
            entry["seconds"] = round(time.monotonic() - began, 3)
    finally:
        for folder in base_tree:
            shutil.rmtree(folder, ignore_errors=True)

    def dump(items):
        return [dict(f.to_dict(), check=name) for f, name in sorted(items, key=lambda p: (p[0], p[1]))]

    if errors:
        status = "error"
    elif blocked:
        status = "blocked"
    elif not paths and not full or all(e["status"] == "skipped" for e in entries):
        status = "skipped"
    else:
        status = "passed"
    report = {"schema": SCHEMA, "check": "all", "status": status, "scope": "full" if full else "changed",
              "base": base, "snapshot": session, "changed_paths": paths, "checks": entries,
              "findings": dump(collected), "debt": dump(debt_found), "seconds": round(time.monotonic() - start, 3)}
    if errors:
        report["kind"] = errors[0].kind
        report["message"] = "; ".join(str(e) for e in errors)
    return report


def exit_code(report: dict) -> int:
    return {"blocked": 1, "error": 2}.get(report.get("status"), 0)


def diagnostic(f: dict) -> str:
    message = f["message"].rstrip(".")
    return f"{f['path']}:{f['line']}: [{f['severity']} {f['rule']}] {message}. {f.get('fix', '')}".rstrip()
