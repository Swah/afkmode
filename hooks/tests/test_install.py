import json

import pytest

from afkmode_core.config import ConfigError
from afkmode_hooks import install
from afkmode_hooks.cli import hook_main  # noqa: F401  (import check)

STOP_CMD = [["afkmode", "check", "run"]]


@pytest.fixture
def seeded(project, configure):
    configure({"stop": {"commands": STOP_CMD}, "session_start": {"commands": [["afkmode", "check", "snapshot"]]},
               "permission_recovery": {"enabled": True}})
    (project / ".claude").mkdir()
    (project / ".codex").mkdir()
    claude = {
        "permissions": {"allow": ["Bash(git status)"]},
        "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "python", "args": ["other.py"], "timeout": 10}]}],
            "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo"}]}],
        },
    }
    codex = {"description": "keep me", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "python3 other.py"}]}]}}
    (project / ".claude" / "settings.json").write_text(json.dumps(claude, indent=2), encoding="utf-8")
    (project / ".codex" / "hooks.json").write_text(json.dumps(codex, indent=2), encoding="utf-8")
    return claude, codex


def load(project, client):
    folder, name = install.CLIENT_FILES[client]
    return json.loads((project / folder / name).read_text(encoding="utf-8"))


def test_install_merges_and_keeps_unrelated(project, seeded):
    claude, codex = seeded
    install.run_install(str(project), "all", False, False)
    c = load(project, "claude")
    assert c["permissions"] == claude["permissions"] and c["hooks"]["PreToolUse"] == claude["hooks"]["PreToolUse"]
    assert c["hooks"]["Stop"][0] == claude["hooks"]["Stop"][0]
    assert c["hooks"]["Stop"][1] == {"hooks": [{"type": "command", "command": "afkmode",
                                                "args": ["hook", "Stop", "--client", "claude"], "timeout": 330}]}
    assert c["hooks"]["SessionStart"][0]["hooks"][0]["timeout"] == 75
    assert c["hooks"]["PermissionRequest"][0]["matcher"] == "Bash|PowerShell"
    assert c["hooks"]["PostToolUse"][0]["matcher"] == "Bash|PowerShell|Read|Glob|Grep"
    assert "PermissionDenied" in c["hooks"]
    x = load(project, "codex")
    assert x["description"] == "keep me" and x["hooks"]["Stop"][0] == codex["hooks"]["Stop"][0]
    assert x["hooks"]["Stop"][1]["hooks"][0] == {"type": "command", "command": "afkmode hook Stop --client codex", "timeout": 330}
    assert "PermissionDenied" not in x["hooks"]


def test_install_is_idempotent(project, seeded, capsys):
    install.run_install(str(project), "all", False, False)
    before = {c: (project / d / n).read_bytes() for c, (d, n) in install.CLIENT_FILES.items()}
    capsys.readouterr()
    install.run_install(str(project), "all", False, False)
    assert capsys.readouterr().out.count("unchanged") == 2
    assert before == {c: (project / d / n).read_bytes() for c, (d, n) in install.CLIENT_FILES.items()}


def test_install_replaces_older_own_entries(project, seeded):
    install.run_install(str(project), "claude", False, False)
    path = project / ".claude" / "settings.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    data["hooks"]["Stop"][1]["hooks"][0]["timeout"] = 1
    data["hooks"]["Stop"].append({"hooks": [{"type": "command", "command": "afkmode hook Stop"}]})  # duplicate old style
    path.write_text(json.dumps(data), encoding="utf-8")
    install.run_install(str(project), "claude", False, False)
    stops = load(project, "claude")["hooks"]["Stop"]
    assert len(stops) == 2 and stops[1]["hooks"][0]["timeout"] == 330


def test_only_configured_events_and_stale_removal(project, configure, seeded):
    install.run_install(str(project), "all", False, False)
    configure({"stop": {"commands": STOP_CMD}})
    install.run_install(str(project), "all", False, False)
    hooks = load(project, "claude")["hooks"]
    assert set(hooks) == {"Stop", "PreToolUse"}
    configure({})
    install.run_install(str(project), "all", False, False)
    assert len(load(project, "claude")["hooks"]["Stop"]) == 1
    install.run_install(str(project), "codex", False, True)  # --all-events
    assert {"SessionStart", "Stop", "PermissionRequest", "PostToolUse"} <= set(load(project, "codex")["hooks"])


def test_dry_run_writes_nothing(project, seeded, capsys):
    before = (project / ".claude" / "settings.json").read_bytes()
    install.run_install(str(project), "claude", True, False)
    assert (project / ".claude" / "settings.json").read_bytes() == before
    assert "would be updated" in capsys.readouterr().out


def test_install_creates_files_when_absent(project, configure):
    configure({"stop": {"commands": STOP_CMD}})
    install.run_install(str(project), "all", False, False)
    assert set(load(project, "codex")["hooks"]) == {"Stop"}
    assert set(load(project, "claude")["hooks"]) == {"Stop"}


def test_nothing_configured_creates_nothing(project, configure):
    configure({})
    install.run_install(str(project), "all", False, False)
    assert not (project / ".claude").exists() and not (project / ".codex").exists()


def test_uninstall_removes_only_own(project, seeded):
    claude, codex = seeded
    install.run_install(str(project), "all", False, False)
    install.run_uninstall(str(project), "all", False)
    assert load(project, "claude") == claude and load(project, "codex") == codex
    install.run_uninstall(str(project), "all", False)  # idempotent


def test_uninstall_removes_file_it_created(project, configure):
    configure({"stop": {"commands": STOP_CMD}})
    install.run_install(str(project), "codex", False, False)
    install.run_uninstall(str(project), "codex", False)
    assert not (project / ".codex" / "hooks.json").exists()


def test_mixed_group_keeps_foreign_hook(project, configure):
    configure({})
    (project / ".claude").mkdir()
    mixed = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "python", "args": ["x.py"]},
                                           {"type": "command", "command": "afkmode", "args": ["hook", "Stop"]}]}]}}
    (project / ".claude" / "settings.json").write_text(json.dumps(mixed), encoding="utf-8")
    install.run_install(str(project), "claude", False, False)
    assert load(project, "claude")["hooks"]["Stop"] == [{"hooks": [{"type": "command", "command": "python", "args": ["x.py"]}]}]


def test_invalid_json_is_not_overwritten(project, configure):
    configure({"stop": {"commands": STOP_CMD}})
    (project / ".claude").mkdir()
    (project / ".claude" / "settings.json").write_text("{oops", encoding="utf-8")
    with pytest.raises(ConfigError):
        install.run_install(str(project), "claude", False, False)
    assert (project / ".claude" / "settings.json").read_text(encoding="utf-8") == "{oops"


def test_no_absolute_paths_written(project, seeded):
    install.run_install(str(project), "all", False, False)
    own = []
    for client in ("claude", "codex"):
        for groups in load(project, client)["hooks"].values():
            own += [json.dumps(h) for g in groups for h in g["hooks"] if install.is_own_hook(h)]
    assert own and not any(str(project) in text or "\\\\" in text or ":/" in text for text in own)


def test_status(project, seeded, capsys):
    install.run_status(str(project), "claude", True)
    report = json.loads(capsys.readouterr().out)["claude"]
    assert report["events"]["Stop"].startswith("missing")
    install.run_install(str(project), "claude", False, False)
    capsys.readouterr()
    install.run_status(str(project), "claude", True)
    assert set(json.loads(capsys.readouterr().out)["claude"]["events"].values()) == {"installed"}


def test_cli_install_via_afkmode_command(project, seeded, capsys):
    from afkmode_core import cli
    assert cli.main(["hooks", "install", "--project", str(project), "--client", "codex", "--dry-run"]) == 0
    assert "would be updated" in capsys.readouterr().out
    assert cli.main(["hooks", "status", "--project", str(project)]) == 0
