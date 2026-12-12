"""Account choice and the review command. No network, no agent CLI."""

import json
import os
from pathlib import Path

import pytest

from afkmode_talk import config as cfgmod
from afkmode_talk import review

FIRST = {"name": "first", "config_dir": None}
SECOND = {"name": "second", "config_dir": "~/.agent-second"}


def pick(*states):
    return review.choose([FIRST, SECOND], lambda a, s=iter(states): next(s), echo=lambda _: None)["name"]


def test_choice():
    assert pick("ok") == "first"
    assert pick("limit", "ok") == "second"
    assert pick("signed-out", "ok") == "second"
    assert pick("unknown") == "first"          # offline is not a reason to switch accounts
    assert pick("limit", "limit") == "first"   # always opens something


def test_verdict():
    def j(**k):
        return json.dumps(k)
    assert review.verdict(0, j(is_error=False, result="OK"), "") == "ok"
    assert review.verdict(1, j(is_error=True, api_error_status=429, result="x"), "") == "limit"
    assert review.verdict(1, j(is_error=True, result="You've hit your session limit"), "") == "limit"
    assert review.verdict(1, j(is_error=True, result="Not logged in · Please run /login"), "") == "signed-out"
    assert review.verdict(1, "", "ENOTFOUND") == "unknown"


def test_env(monkeypatch):
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", "x")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "x")
    monkeypatch.setenv("CLAUDECODE", "1")
    assert "CLAUDE_CONFIG_DIR" not in review.account_env(FIRST)
    assert "ANTHROPIC_API_KEY" not in review.account_env(SECOND)
    assert review.account_env(SECOND)["CLAUDE_CONFIG_DIR"].endswith(".agent-second")


def test_default_command_runs_the_skill():
    cfg = cfgmod.load()
    argv = review.command(cfg, "S1")
    assert argv[0] == "claude"
    assert argv[-1].startswith("/point-and-talk-review S1 ")
    assert "Review S1" in argv


def test_command_placeholders_and_adapter(profile, tmp_path):
    root = tmp_path / "checkout"
    profile({"talk": {"review": {"command": ["agent", "--dir", "{project_root}", "--session", "{session_dir}",
                                             "--model", "{model}", "--", "{prompt}"],
                                 "model": "big", "adapter": "{project_root}/docs/review.md"}}})
    cfg = cfgmod.load()
    session = tmp_path / "sessions" / "S2"
    argv = review.command(cfg, "S2", session, root)
    assert argv[:7] == ["agent", "--dir", str(root), "--session", str(session), "--model", "big"]
    assert argv[7] == "--"
    assert str(root / "docs" / "review.md") in argv[8]            # the adapter is named in the prompt
    assert argv[8].startswith("/point-and-talk-review S2 ")


def test_no_adapter_means_no_adapter_sentence():
    assert "Project-specific" not in review.prompt(cfgmod.load(), "S3")


def test_relative_adapter_resolves_against_the_project(profile, tmp_path):
    profile({"talk": {"review": {"adapter": "docs/review.md"}}})
    cfg = cfgmod.load()
    assert review.adapter_path(cfg, tmp_path) == tmp_path / "docs" / "review.md"
    assert review.adapter_path(cfg, None) == Path("docs/review.md")


def test_unset_model_drops_the_empty_argument(profile):
    profile({"talk": {"review": {"command": ["agent", "{model}", "--", "{prompt}"]}}})
    assert review.command(cfgmod.load(), "S4")[:2] == ["agent", "--"]


def test_bad_command_is_refused(profile):
    profile({"talk": {"review": {"command": "claude"}}})
    with pytest.raises(ValueError):
        review.command(cfgmod.load(), "S5")


def test_run_needs_a_finished_transcript(tmp_path, capsys):
    session = tmp_path / "S6"
    session.mkdir()
    (session / "session.json").write_text("{}", encoding="utf-8")
    assert review.run(session, cfgmod.load()) == 1
    assert "no finished transcript" in capsys.readouterr().err
