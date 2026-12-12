"""Screenshots of the owner's screen are filed only into a private repository (CONTRIBUTING.md, "Testing")."""

import json
from pathlib import Path
from subprocess import CompletedProcess

import pytest

from afkmode_talk import evidence


def test_screenshots_never_go_to_a_public_repository(monkeypatch, tmp_path):
    calls = []

    def fake_gh(args, env=None, payload=None):
        calls.append(args)
        if args == ["--version"]:
            out = "gh version 2.106.1 (2026-12-04)\n"
        elif args == ["issue", "edit", "--help"]:
            out = "    --attach file  Attach an image"
        elif args[:2] == ["auth", "token"]:
            out = "owner-token\n"
        elif args == ["api", "--method", "GET", "repos/owner/project"]:
            out = json.dumps({"private": False, "permissions": {"push": True}})
        else:
            out = "[]"
        return CompletedProcess(args, 0, out, "")

    monkeypatch.setattr(evidence, "_run", fake_gh)
    body = tmp_path / "body.md"
    body.write_text("## Summary\n\nThe problem.\n\n## Reference images\n\n![00:02 What the screen showed](./shot.png)\n", encoding="utf-8")
    (tmp_path / "shot.png").write_bytes(b"png")

    with pytest.raises(RuntimeError, match="must be private"):
        evidence.file_issue("owner/project", "Fix the problem", body, [Path("shot.png")], tmp_path / "issue.json")
    assert not [args for args in calls if args[:2] == ["issue", "create"] or "--attach" in args]
