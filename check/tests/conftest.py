"""Generic fixtures: a throwaway Git project and a fake check provider (no real tools needed)."""
import json
import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
import yaml

PROVIDER = textwrap.dedent('''
    import json, os, sys, time
    data = json.load(open(os.environ["AFKMODE_CHECK_INPUT"], encoding="utf-8"))
    mode = sys.argv[1]
    capture = os.environ.get("FAKE_CAPTURE")
    if capture:
        with open(capture, "a", encoding="utf-8") as out:
            out.write(json.dumps(dict(data, cwd=os.getcwd())) + "\\n")
    if mode == "sleep":
        time.sleep(30)
    if mode == "crash":
        sys.exit(7)
    if mode == "garbage":
        print("not json")
        sys.exit(0)
    if mode == "fail":
        print(json.dumps({"schema": "afkmode.findings/1", "check": data["check"], "status": "error",
                          "kind": "setup", "message": "tool missing", "findings": []}))
        sys.exit(2)
    tree = data["tree"]
    files = set(data["files"])
    findings = []
    for path in sorted(files):
        if not path.endswith(".txt"):
            continue
        with open(os.path.join(tree, path), encoding="utf-8") as handle:
            lines = handle.read().replace("\\r\\n", "\\n").splitlines()
        for number, line in enumerate(lines, 1):
            if mode == "token" and line.startswith("BAD "):
                findings.append({"path": path, "line": number, "rule": "bad-token", "severity": "error",
                                 "subject": line[4:], "message": "bad token " + line[4:], "fix": "remove it"})
            if mode == "warn" and line.startswith("BAD "):
                findings.append({"path": path, "line": number, "rule": "bad-token", "severity": "advisory",
                                 "subject": line[4:], "message": "bad token", "fix": ""})
            if mode == "ref" and line.startswith("ref="):
                target = line[4:]
                if target not in files:
                    findings.append({"path": path, "line": number, "rule": "missing-ref", "severity": "error",
                                     "subject": target, "message": "missing " + target, "fix": "restore it"})
    blocked = any(f["severity"] == "error" for f in findings)
    print(json.dumps({"schema": "afkmode.findings/1", "check": data["check"],
                      "status": "blocked" if blocked else "passed", "findings": findings}))
    sys.exit(1 if blocked else 0)
''')


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    for var in ("AFKMODE_PROFILE", "AFKMODE_PROJECT", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.setenv("AFKMODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("AFKMODE_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("AFKMODE_CACHE_DIR", str(tmp_path / "cache"))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    for k, v in (("GIT_AUTHOR_NAME", "t"), ("GIT_AUTHOR_EMAIL", "t@example.invalid"),
                 ("GIT_COMMITTER_NAME", "t"), ("GIT_COMMITTER_EMAIL", "t@example.invalid")):
        monkeypatch.setenv(k, v)
    return tmp_path


class Project:
    def __init__(self, root: Path, provider: Path):
        self.root, self.provider = root, provider

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode("utf-8"))

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, message="work"):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def configure(self, checks, **section):
        cfg = {"check": dict({"inputs": ["*.txt", "*.bin", "data/**"], "exclude": ["docs/**"],
                              "content": ["*.txt"], "timeout_seconds": 30, "checks": checks}, **section)}
        self.write(".afkmode/config.yml", yaml.safe_dump(cfg))

    def spec(self, name, mode, **extra):
        return dict({"name": name, "command": [sys.executable, str(self.provider), mode]}, **extra)

    def settings(self):
        from afkmode_core.config import load
        from afkmode_check import settings
        return settings.parse(load(self.root).section("check"))

    def run(self, **kwargs):
        from afkmode_check import runner
        return runner.run_checks(self.root, self.settings(), **kwargs)

    def snapshot(self, session="s1", **kwargs):
        from afkmode_check import runner
        return runner.capture_session(self.root, self.settings(), session, **kwargs)


def make_project(tmp_path, name="proj"):
    provider = tmp_path / "fake_provider.py"
    provider.write_text(PROVIDER, encoding="utf-8")
    root = tmp_path / name
    root.mkdir()
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=root, check=True)
    subprocess.run(["git", "config", "core.autocrlf", "false"], cwd=root, check=True)
    project = Project(root.resolve(), provider)
    project.write(".gitignore", ".afkmode/local.yml\n")
    return project


@pytest.fixture
def project(tmp_path):
    p = make_project(tmp_path)
    p.write("readme.txt", "hello\n")
    p.configure([])
    p.commit("initial")
    return p
