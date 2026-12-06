"""Which GitHub login publishes evidence, and what it refuses. No network, no gh."""

import base64
import subprocess
from unittest import mock

import pytest

from afkmode_talk import evidence

REPO = {"private": True, "permissions": {"push": True}}


def account(monkeypatch, code, out):
    monkeypatch.setenv("GH_TOKEN", "ambient")
    with mock.patch.object(evidence.subprocess, "run",
                           return_value=subprocess.CompletedProcess([], code, out, "")) as run:
        env = evidence._account_env("owner/project")
    assert run.call_args.args[0][-1] == "owner"
    assert "GH_TOKEN" not in run.call_args.kwargs["env"]
    return env["GH_TOKEN"]


def test_account(monkeypatch):
    assert account(monkeypatch, 0, "owner-token\n") == "owner-token"
    assert account(monkeypatch, 1, "") == "ambient"


@pytest.mark.parametrize("info", [{**REPO, "private": False}, {**REPO, "permissions": {"push": False}}, {}])
def test_refusals(info):
    with mock.patch.object(evidence, "_gh", return_value=info), pytest.raises(RuntimeError):
        evidence._check_repo("owner/project", {})


def test_publish_creates_branch_once_and_uses_one_login(tmp_path):
    env, files, refs = {"GH_TOKEN": "t"}, {}, set()

    def gh(args, payload=None, env=None):
        assert env == {"GH_TOKEN": "t"}
        url = args[0]
        if url == "repos/owner/project":
            return REPO
        if "/git/ref/" in url:
            if not refs:
                raise RuntimeError("HTTP 404")
            return {}
        if url.endswith("/git/refs"):
            refs.add(payload["ref"])
        if "/contents/" in url:
            path = url.split("/contents/")[1].split("?")[0]
            if payload:
                files[path] = len(base64.b64decode(payload["content"]))
            elif path not in files:
                raise RuntimeError("HTTP 404")
            return {"size": files[path], "sha": "s"}
        return {"sha": "s"}

    img = tmp_path / "a b.jpg"
    img.write_bytes(b"123")
    with mock.patch.object(evidence, "_gh", gh), mock.patch.object(evidence, "_account_env", return_value=env):
        for _ in range(2):
            out = evidence.publish("owner/project", "s1", [img])
    assert refs == {"refs/heads/qa-evidence"}
    assert out[0]["url"] == "https://github.com/owner/project/blob/qa-evidence/sessions/s1/a%20b.jpg?raw=true"


def test_only_images_and_short_clips_are_published(tmp_path):
    bad = tmp_path / "notes.txt"
    bad.write_text("x", encoding="utf-8")
    with pytest.raises(ValueError):
        evidence.publish("owner/project", "s1", [bad])
