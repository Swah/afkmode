"""Subprocess helpers with explicit failure kinds."""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
from pathlib import Path

from afkmode_core.platform import hidden_subprocess_kwargs, kill_process_tree

from .model import CheckError


def run(cwd, argv, timeout, stdin: bytes | None = None, env=None) -> subprocess.CompletedProcess:
    """Run a command, killing its process tree on timeout. Raises CheckError('timeout'|'launch')."""
    try:
        proc = subprocess.Popen(argv, cwd=str(cwd), stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                                **hidden_subprocess_kwargs())
    except OSError as error:
        raise CheckError("launch", f"Cannot run {argv[0]} ({error})") from error
    try:
        out, err = proc.communicate(stdin, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        kill_process_tree(proc.pid)
        proc.kill()
        proc.communicate()
        raise CheckError("timeout", f"{argv[0]} exceeded {timeout}s") from error
    return subprocess.CompletedProcess(argv, proc.returncode, out, err)


def git(root, *args, stdin: bytes | None = None) -> bytes:
    result = run(root, ["git", "--no-optional-locks", *args], 60, stdin)
    if result.returncode:
        raise CheckError("baseline", result.stderr.decode("utf-8", "replace").strip() or "git failed")
    return result.stdout


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def json_bytes(value) -> bytes:
    return json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(",", ":")).encode()


def store(path: Path, value) -> None:
    """Atomically write JSON."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        temp = Path(handle.name)
        try:
            handle.write(json_bytes(value))
            handle.close()
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


def read_json(path: Path):
    return json.loads(Path(path).read_bytes())
