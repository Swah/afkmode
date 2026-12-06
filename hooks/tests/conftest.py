import json
import os
import subprocess
import sys

import pytest

from afkmode_core import config

FAKE_CHECKER = '''\
import json, os, sys
data_path, code = sys.argv[1], int(sys.argv[2])
with open(data_path + ".log", "a", encoding="utf-8") as log:
    log.write(json.dumps({"argv": sys.argv[3:], "cwd": os.getcwd(),
                          "client": os.environ.get("AFKMODE_CLIENT")}) + "\\n")
if code == 99:
    sys.stdout.write("not json")
else:
    sys.stdout.write(open(data_path, encoding="utf-8").read())
sys.exit(code if code != 99 else 0)
'''


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    for var in ("AFKMODE_PROFILE", "AFKMODE_PROJECT", "CLAUDE_PROJECT_DIR", "CLAUDECODE"):
        monkeypatch.delenv(var, raising=False)
    for key in [k for k in os.environ if k.startswith("CODEX_")]:
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("AFKMODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("AFKMODE_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    monkeypatch.setenv("USERPROFILE", str(tmp_path / "home"))
    monkeypatch.setenv("AFKMODE_TEST_OPT_OUT", "")
    # Only this checkout's defaults, whatever else is installed.
    from afkmode_core import DEFAULTS_FILE as core_defaults
    from afkmode_hooks import DEFAULTS_FILE as hooks_defaults

    class EP:
        def __init__(self, name, path):
            self.name, self._path = name, path

        def load(self):
            return self._path

    monkeypatch.setattr(config, "_defaults_entry_points",
                        lambda: [EP("core", core_defaults), EP("hooks", hooks_defaults)])


@pytest.fixture
def checker(tmp_path):
    script = tmp_path / "fake_checker.py"
    script.write_text(FAKE_CHECKER, encoding="utf-8")

    def make(name, code, findings=None, status=None, extra=()):
        data = tmp_path / f"{name}.json"
        status = status or {0: "passed", 1: "blocked"}.get(code, "error")
        data.write_text(json.dumps({"schema": "afkmode.findings/1", "check": name, "status": status,
                                    "findings": findings or []}), encoding="utf-8")
        return [sys.executable, str(script), str(data), str(code), *extra]

    return make


@pytest.fixture
def project(tmp_path):
    root = tmp_path / "proj"
    (root / ".afkmode").mkdir(parents=True)
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)

    return root


@pytest.fixture
def configure(project):
    import yaml

    def write(hooks_section):
        (project / ".afkmode" / "config.yml").write_text(yaml.safe_dump({"hooks": hooks_section}), encoding="utf-8")
        return project

    return write
