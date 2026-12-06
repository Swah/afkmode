#!/usr/bin/env python3
"""Enable the afkmode pre-commit privacy hook for this clone."""
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
r = subprocess.run(["git", "config", "core.hooksPath", "tools/hooks"], cwd=root)
if r.returncode != 0:
    sys.exit("could not set core.hooksPath (is this a git clone?)")
try:
    (root / "tools" / "hooks" / "pre-commit").chmod(0o755)
except OSError:
    pass
print("pre-commit privacy hook enabled (core.hooksPath = tools/hooks)")
