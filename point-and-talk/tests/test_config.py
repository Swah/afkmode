"""Configuration resolved through afkmode's layers: registry projects, hotkeys, review accounts, env overrides."""
from pathlib import Path

import pytest

from afkmode_talk import config as cfgmod
from afkmode_talk import hotkeys

from conftest import write_project_config


def test_defaults_cover_every_setting():
    cfg = cfgmod.load()
    assert cfg["capture"]["backend"] == "ddagrab"
    assert cfg["capture"]["log_mouse"] is True
    assert cfg["audio"] == {"mic_device": None, "system_device": None}
    assert cfg["transcription"]["model"] == "large-v3-turbo"
    assert cfg["transcription"]["language"] == "auto"
    assert cfg["hotkey"] == "Ctrl+Alt+Shift+R"
    assert cfg["hotkeys"] == {}
    assert cfg["general_hotkey"] is None
    assert cfg["auto_process"] is True and cfg["auto_review"] is False and cfg["sounds"] is True
    assert cfg["open_folder"] is True and cfg["overlay"] is True and cfg["overlay_position"] == "top-right"
    assert cfg["review"]["accounts"] == []
    assert cfg["review"]["command"][0] == "claude"
    assert cfg["events"]["file"] is None


def test_default_sessions_dir_is_computed_per_user(tmp_path):
    cfg = cfgmod.load()
    home = tmp_path / "home"
    assert Path(cfg["sessions_dir"]) == (home / "Videos" / "afkmode").resolve()


def test_profile_overrides_defaults_and_env_overrides_profile(profile, monkeypatch, tmp_path):
    profile({"talk": {"sessions_dir": str(tmp_path / "from-profile"), "transcription": {"model": "small"}}})
    cfg = cfgmod.load()
    assert cfg["sessions_dir"] == str((tmp_path / "from-profile").resolve())
    assert cfg["transcription"]["model"] == "small"
    assert cfg["transcription"]["beam_size"] == 5          # untouched defaults survive the merge
    monkeypatch.setenv("AFKMODE_TALK_SESSIONS_DIR", str(tmp_path / "from-env"))
    monkeypatch.setenv("AFKMODE_TALK_MODEL", "tiny")
    monkeypatch.setenv("AFKMODE_TALK_DEVICE", "cpu")
    cfg = cfgmod.load()
    assert cfg["sessions_dir"] == str((tmp_path / "from-env").resolve())
    assert cfg["transcription"]["model"] == "tiny"
    assert cfg["transcription"]["device"] == "cpu"


def test_projects_come_from_the_registry(profile, tmp_path):
    checkout = tmp_path / "code" / "my-game"
    checkout.mkdir(parents=True)
    profile({"projects": {"my-game": str(checkout)}})
    cfg = cfgmod.load()
    assert cfg["_projects"] == {"my-game": checkout}
    assert cfgmod.resolve_project(cfg, "my-game") == ("my-game", checkout)
    assert cfgmod.resolve_project(cfg, "MY-GAME") == ("my-game", checkout)          # case-insensitive
    assert cfgmod.resolve_project(cfg, str(checkout))[0] == "my-game"                # a path finds its registry name
    assert cfgmod.resolve_project(cfg, "unknown") == ("unknown", None)
    assert cfgmod.resolve_project(cfg, None) == (None, None)


def test_general_never_has_a_checkout(profile, tmp_path):
    profile({"projects": {"General": str(tmp_path)}})
    cfg = cfgmod.load()
    assert cfgmod.resolve_project(cfg, "general") == ("General", None)
    assert cfgmod.is_general("GENERAL") and not cfgmod.is_general("my-game")


def test_project_config_layers_on_top_when_a_project_is_given(profile, project):
    profile({"projects": {"my-game": str(project)}, "talk": {"review": {"model": "profile-model"}}})
    write_project_config(project, {"talk": {"events": {"file": "{project_root}/events.jsonl"},
                                            "review": {"adapter": "docs/review.md"}}})
    plain = cfgmod.load()
    assert plain["events"]["file"] is None
    cfg = cfgmod.load("my-game")
    assert cfg["events"]["file"] == "{project_root}/events.jsonl"
    assert cfg["review"]["adapter"] == "docs/review.md"
    assert cfg["review"]["model"] == "profile-model"
    assert cfg["_resolved"].project_root == project.resolve()


def test_hotkeys_default_general_and_per_project(profile):
    profile({"talk": {"hotkey": "Ctrl+Alt+Shift+R", "general_hotkey": "Ctrl+Alt+Shift+G",
                      "hotkeys": {"my-game": "Ctrl+Alt+Shift+M", "other-app": "ctrl+alt+shift+o",
                                  "duplicate": "Ctrl+Alt+Shift+M"}}})
    cfg = cfgmod.load()
    assert hotkeys.bindings(cfg) == [("Ctrl+Alt+Shift+R", None), ("Ctrl+Alt+Shift+G", "General"),
                                     ("Ctrl+Alt+Shift+M", "my-game"), ("ctrl+alt+shift+o", "other-app")]
    assert hotkeys.bindings(cfg, "Ctrl+Alt+F9")[0] == ("Ctrl+Alt+F9", None)
    assert hotkeys.pause_binding(cfg, hotkeys.bindings(cfg)) == ("Ctrl+Shift+Alt+S", None)
    cfg["pause_hotkey"] = "shift+ctrl+alt+m"            # a recording key keeps its key; the clash is reported
    key, problem = hotkeys.pause_binding(cfg, hotkeys.bindings(cfg))
    assert key is None and "my-game" in problem


def test_hotkey_without_general_has_no_general_binding():
    assert hotkeys.bindings(cfgmod.load()) == [("Ctrl+Alt+Shift+R", None)]


def test_review_accounts_keep_their_order(profile):
    profile({"talk": {"review": {"accounts": [{"name": "first", "config_dir": None},
                                              {"name": "second", "config_dir": "~/agent-second"},
                                              {"name": "third", "config_dir": "~/agent-third"}]}}})
    from afkmode_talk import review
    cfg = cfgmod.load()
    assert [a["name"] for a in review.accounts(cfg)] == ["first", "second", "third"]


def test_no_accounts_means_the_default_login():
    from afkmode_talk import review
    assert review.accounts(cfgmod.load()) == [{"name": "default", "config_dir": None}]


def test_bad_hotkey_text_is_rejected(profile):
    profile({"talk": {"hotkeys": {"my-game": "R"}}})
    with pytest.raises(ValueError):
        hotkeys.bindings(cfgmod.load())
