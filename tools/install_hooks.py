#!/usr/bin/env python3
"""Enable the afkmode privacy hooks (pre-commit, commit-msg, pre-push) for this clone."""
import argparse
import subprocess
import sys
from pathlib import Path

HOOKS = ("pre-commit", "commit-msg", "pre-push")

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument("--login", metavar="NAME", help="your GitHub login; stored as git config afkmode.login for the pre-push author name check")
args = ap.parse_args()

root = Path(__file__).resolve().parent.parent
r = subprocess.run(["git", "config", "core.hooksPath", "tools/hooks"], cwd=root)
if r.returncode != 0:
    sys.exit("could not set core.hooksPath (is this a git clone?)")
for name in HOOKS:
    hook = root / "tools" / "hooks" / name
    if not hook.is_file():
        sys.exit("missing hook: tools/hooks/%s" % name)
    try:
        hook.chmod(0o755)
    except OSError:
        pass
    # Keep the executable bit in the index even on filesystems without one.
    subprocess.run(["git", "update-index", "--chmod=+x", "--", "tools/hooks/" + name], cwd=root)
if args.login:
    if subprocess.run(["git", "config", "afkmode.login", args.login], cwd=root).returncode != 0:
        sys.exit("could not set afkmode.login")
print("privacy hooks enabled: %s (core.hooksPath = tools/hooks)" % ", ".join(HOOKS))
