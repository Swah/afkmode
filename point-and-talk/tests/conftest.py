import os
import shutil
import subprocess
import sys

import pytest
import yaml

from afkmode_core import config as core_config


class _EP:
    def __init__(self, name, path):
        self.name, self._path = name, path

    def load(self):
        return self._path


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    """No profile, registry or environment of the real machine; only this checkout's defaults."""
    for var in ("AFKMODE_PROFILE", "AFKMODE_PROJECT", "AFKMODE_TALK_SESSIONS_DIR", "AFKMODE_TALK_MODEL",
                "AFKMODE_TALK_DEVICE", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"):
        monkeypatch.delenv(var, raising=False)
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("AFKMODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("AFKMODE_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("USERPROFILE", str(home))
    monkeypatch.setenv("APPDATA", str(tmp_path / "appdata"))
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "localappdata"))
    from afkmode_core import DEFAULTS_FILE as core_defaults
    from afkmode_talk import DEFAULTS_FILE as talk_defaults
    monkeypatch.setattr(core_config, "_defaults_entry_points",
                        lambda: [_EP("core", core_defaults), _EP("talk", talk_defaults)])
    from afkmode_talk import platform as plat
    plat.set_backend(None)
    yield
    plat.set_backend(None)


@pytest.fixture
def profile(tmp_path, monkeypatch):
    """Write the per-user profile (a mapping) and return its path."""
    def write(data):
        path = tmp_path / "cfg" / "profile.yml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(yaml.safe_dump(data, sort_keys=False), encoding="utf-8")
        return path
    return write


@pytest.fixture
def project(tmp_path):
    """A project checkout with a git repository and .afkmode/config.yml."""
    root = tmp_path / "my-game"
    (root / ".afkmode").mkdir(parents=True)
    if shutil.which("git"):
        subprocess.run(["git", "init", "-q"], cwd=root, check=False)
    return root


def write_project_config(root, data):
    (root / ".afkmode").mkdir(parents=True, exist_ok=True)
    (root / ".afkmode" / "config.yml").write_text(yaml.safe_dump(data, sort_keys=False), encoding="utf-8")


def ffmpeg_ready() -> bool:
    return bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))


needs_ffmpeg = pytest.mark.skipif(not ffmpeg_ready(), reason="FFmpeg and FFprobe are not on PATH")
needs_windows = pytest.mark.skipif(sys.platform != "win32", reason="needs Windows")


def require_ffmpeg():
    if not ffmpeg_ready():
        pytest.skip("FFmpeg and FFprobe are not on PATH")


@pytest.fixture
def sessions_dir(tmp_path, monkeypatch):
    path = tmp_path / "sessions"
    monkeypatch.setenv("AFKMODE_TALK_SESSIONS_DIR", str(path))
    return path


class FakeShortcuts:
    def __init__(self, folders):
        self._folders = folders
        self.calls = []

    def folders(self):
        return self._folders

    def create(self, path, target, arguments, description):
        self.calls.append(("create", str(path), target, arguments))

    def remove(self, path):
        self.calls.append(("remove", str(path)))

    def launch(self, path):
        self.calls.append(("launch", str(path)))


class FakeHotkeys:
    def __init__(self):
        self.stopped = 0

    def stop_listener(self, timeout=5.0):
        self.stopped += 1
        return True

    def listener_running(self):
        return False

    def run(self, main_hotkey=None):
        return 0


@pytest.fixture
def fake_backend(tmp_path):
    """A supported backend that records what it is asked to do and touches nothing."""
    from afkmode_talk import platform as plat
    from afkmode_talk.platform.unsupported import UnsupportedBackend

    folders = {"programs": tmp_path / "programs", "startup": tmp_path / "programs" / "Startup"}
    backend = UnsupportedBackend("test")
    backend.is_supported = True
    backend.shortcuts = FakeShortcuts(folders)
    backend.hotkeys = FakeHotkeys()
    plat.set_backend(backend)
    return backend
