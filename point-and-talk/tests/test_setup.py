"""Shortcut planning for `afkmode talk setup`. Nothing here writes shortcuts or touches the real Start menu."""

from __future__ import annotations

import os

import pytest

from afkmode_talk import cli, setup
from afkmode_talk import config as cfgmod

EXE = "afkmode-talk-hotkeys.exe"      # planning never opens it


def tree(path):
    return sorted(str(p.relative_to(path)) for p in path.rglob("*"))


@pytest.fixture
def folders(tmp_path):
    programs = tmp_path / "programs"
    startup = programs / "Startup"
    startup.mkdir(parents=True)
    return {"programs": programs, "startup": startup}


def configured(profile, **talk):
    profile({"talk": talk})
    return cfgmod.load()


def test_plan_has_default_toggle_one_per_project_general_and_listener(profile, folders):
    cfg = configured(profile, general_hotkey="Ctrl+Alt+Shift+G",
                     hotkeys={"my-game": "Ctrl+Alt+Shift+M", "other-app": "Ctrl+Alt+Shift+O"})
    actions = setup.plan_shortcuts(cfg, folders, EXE)
    created = {os.path.basename(a["path"]): a for a in actions if a["op"] == "create"}
    assert sorted(created) == ["Point and Talk - General.lnk", "Point and Talk - my-game.lnk",
                               "Point and Talk - other-app.lnk", "Point and Talk - toggle recording.lnk",
                               "Point and Talk hotkeys.lnk"]
    assert created["Point and Talk - my-game.lnk"]["arguments"] == 'toggle --project "my-game"'
    assert created["Point and Talk - General.lnk"]["arguments"] == 'toggle --project "General"'
    assert created["Point and Talk - toggle recording.lnk"]["arguments"] == "toggle"
    assert created["Point and Talk hotkeys.lnk"]["path"].startswith(str(folders["startup"]))
    assert created["Point and Talk - my-game.lnk"]["path"].startswith(str(folders["programs"]))
    assert all(a["target"] == EXE for a in created.values())
    assert [a for a in actions if a["op"] == "remove"] == []


def test_without_projects_only_the_default_toggle_and_the_listener(profile, folders):
    actions = setup.plan_shortcuts(configured(profile), folders, EXE)
    assert sorted(os.path.basename(a["path"]) for a in actions) == ["Point and Talk - toggle recording.lnk",
                                                                    "Point and Talk hotkeys.lnk"]


def test_planning_and_describing_write_nothing(profile, folders, tmp_path):
    cfg = configured(profile, hotkeys={"my-game": "Ctrl+Alt+Shift+M"})
    before = tree(tmp_path)
    actions = setup.plan_shortcuts(cfg, folders, EXE)
    lines = setup.describe(actions)
    assert tree(tmp_path) == before
    assert any(line.startswith("create") and "my-game" in line for line in lines)


def test_stale_shortcuts_of_ours_are_removed_and_others_left_alone(profile, folders):
    (folders["programs"] / "Point and Talk - old-project.lnk").write_text("x")
    (folders["programs"] / "Point and Talk - my-game.lnk").write_text("x")      # still wanted: kept, recreated
    (folders["programs"] / "Someone Else.lnk").write_text("x")
    (folders["programs"] / "Point and Talk notes.txt").write_text("x")           # prefix but not a shortcut
    (folders["startup"] / "Other Startup Item.lnk").write_text("x")
    cfg = configured(profile, hotkeys={"my-game": "Ctrl+Alt+Shift+M"})
    actions = setup.plan_shortcuts(cfg, folders, EXE)
    removed = [os.path.basename(a["path"]) for a in actions if a["op"] == "remove"]
    assert removed == ["Point and Talk - old-project.lnk"]


def test_remove_plan_deletes_only_what_carries_our_prefix(profile, folders):
    ours = [folders["programs"] / "Point and Talk - toggle recording.lnk",
            folders["programs"] / "Point and Talk - my-game.lnk", folders["startup"] / "Point and Talk hotkeys.lnk"]
    others = [folders["programs"] / "Someone Else.lnk", folders["startup"] / "Other Startup Item.lnk",
              folders["programs"] / "Point and Talk notes.txt"]
    for p in ours + others:
        p.write_text("x")
    actions = setup.plan_shortcuts(configured(profile), folders, EXE, remove=True)
    assert {a["op"] for a in actions} == {"remove"}
    assert sorted(a["path"] for a in actions) == sorted(str(p) for p in ours)
    assert all(p.exists() for p in ours + others)         # planning deleted nothing


def test_apply_plan_goes_through_the_backend_and_refuses_foreign_names(folders, fake_backend):
    actions = [{"op": "create", "path": str(folders["programs"] / "Point and Talk - a.lnk"), "target": EXE,
                "arguments": "toggle", "description": "d"},
               {"op": "remove", "path": str(folders["programs"] / "Someone Else.lnk"), "target": "", "arguments": "",
                "description": ""},
               {"op": "remove", "path": str(folders["programs"] / "Point and Talk - b.lnk"), "target": "",
                "arguments": "", "description": ""}]
    done = setup.apply_plan(actions, fake_backend)
    assert [c[0] for c in fake_backend.shortcuts.calls] == ["create", "remove"]
    assert fake_backend.shortcuts.calls[1][1].endswith("Point and Talk - b.lnk")
    assert len(done) == 2


def test_find_executable_prefers_path_then_the_interpreter_folder(tmp_path, monkeypatch):
    monkeypatch.setattr(setup.shutil, "which", lambda name: "/found/on/path" if name == "afkmode-talk-hotkeys" else None)
    assert setup.find_executable("afkmode-talk-hotkeys") == "/found/on/path"
    monkeypatch.setattr(setup.shutil, "which", lambda name: None)
    scripts = tmp_path / "venv" / "Scripts"
    scripts.mkdir(parents=True)
    (scripts / "afkmode-talk-hotkeys.exe").write_text("")
    monkeypatch.setattr(setup.sys, "executable", str(scripts / "python.exe"))
    assert setup.find_executable("afkmode-talk-hotkeys") == str(scripts / "afkmode-talk-hotkeys.exe")
    monkeypatch.setattr(setup.sys, "executable", str(tmp_path / "elsewhere" / "python.exe"))
    with pytest.raises(FileNotFoundError):
        setup.find_executable("afkmode-talk-hotkeys")


def test_setup_command_dry_run_lists_and_changes_nothing(profile, fake_backend, tmp_path, monkeypatch, capsys):
    profile({"talk": {"hotkeys": {"my-game": "Ctrl+Alt+Shift+M"}}})
    monkeypatch.setattr(setup, "find_executable", lambda name: EXE)
    before = tree(tmp_path)
    rc = cli.main(["setup", "--dry-run"])
    out = capsys.readouterr().out
    assert rc == 0
    assert "Point and Talk - my-game.lnk" in out and "Dry run" in out
    assert fake_backend.shortcuts.calls == [] and fake_backend.hotkeys.stopped == 0
    assert tree(tmp_path) == before


def test_setup_command_creates_then_restarts_the_listener(profile, fake_backend, monkeypatch, capsys):
    profile({"talk": {}})
    monkeypatch.setattr(setup, "find_executable", lambda name: EXE)
    assert cli.main(["setup"]) == 0
    ops = [c[0] for c in fake_backend.shortcuts.calls]
    assert ops == ["create", "create", "launch"]
    assert fake_backend.hotkeys.stopped == 1


def test_setup_remove_command_stops_the_listener(profile, fake_backend, monkeypatch):
    profile({"talk": {}})
    (fake_backend.shortcuts._folders["programs"]).mkdir(parents=True)
    (fake_backend.shortcuts._folders["programs"] / "Point and Talk - toggle recording.lnk").write_text("x")
    (fake_backend.shortcuts._folders["programs"] / "Keep Me.lnk").write_text("x")
    monkeypatch.setattr(setup, "find_executable", lambda name: EXE)
    assert cli.main(["setup", "--remove"]) == 0
    assert [c[0] for c in fake_backend.shortcuts.calls] == ["remove"]
    assert fake_backend.hotkeys.stopped == 1


def test_setup_is_refused_where_unsupported(profile, monkeypatch, capsys):
    from afkmode_talk import platform as plat
    from afkmode_talk.platform.unsupported import UnsupportedBackend
    plat.set_backend(UnsupportedBackend("linux"))
    assert cli.main(["setup", "--dry-run"]) == 2
    assert "not supported yet on linux" in capsys.readouterr().err
