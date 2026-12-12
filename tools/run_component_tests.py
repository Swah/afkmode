"""Run each component's tests in its own throwaway environment, as the CI `components` job does.

Every folder with a pyproject.toml (top level and packs/) is installed editable, with core, into an isolated
uv environment, so the tests import this checkout's code (a queue worktree's, not an installed afkmode).

    python tools/run_component_tests.py            # every component
    python tools/run_component_tests.py core hooks # some of them
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def components() -> list[str]:
    found = [p.parent for p in sorted(ROOT.glob("*/pyproject.toml")) + sorted(ROOT.glob("packs/*/pyproject.toml"))]
    return [p.relative_to(ROOT).as_posix() for p in found]


def main(argv: list[str]) -> int:
    uv = shutil.which("uv")
    if not uv:
        print("uv was not found on PATH: install it (https://docs.astral.sh/uv/) to run the component tests.")
        return 2
    every = components()
    chosen = argv or every
    unknown = [name for name in chosen if name not in every]
    if unknown:
        print(f"unknown component(s): {', '.join(unknown)}; known: {', '.join(every)}")
        return 2
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    failed = []
    for name in chosen:
        print(f"== {name}", flush=True)
        if not (ROOT / name / "tests").is_dir():
            print("no tests")
            continue
        packages = ["--with-editable", "./core"]
        if name != "core":
            packages += ["--with-editable", f"./{name}"]
        command = [uv, "run", "--isolated", "--no-project", "--quiet", *packages, "--with", "pytest",
                   "python", "-m", "pytest", f"{name}/tests", "-q", "-p", "no:cacheprovider"]
        if subprocess.call(command, cwd=ROOT, env=env) != 0:
            failed.append(name)
    if failed:
        print(f"FAILED: {', '.join(failed)}")
        return 1
    print(f"ok: {', '.join(chosen)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
