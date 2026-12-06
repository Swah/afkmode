import pytest

from afkmode_core import config


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    home = tmp_path / "home"
    cfg = tmp_path / "cfg"
    home.mkdir()
    cfg.mkdir()
    for var in ("AFKMODE_PROFILE", "AFKMODE_PROJECT", "AFKMODE_STATE_DIR", "AFKMODE_CACHE_DIR",
                "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.setenv("AFKMODE_CONFIG_DIR", str(cfg))
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("USERPROFILE", str(home))
    monkeypatch.setenv("APPDATA", str(tmp_path / "appdata"))
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "localappdata"))
    # Only the defaults file of this checkout is used, regardless of what else is installed.
    from afkmode_core import DEFAULTS_FILE

    class EP:
        name = "core"
        def load(self):
            return DEFAULTS_FILE

    monkeypatch.setattr(config, "_defaults_entry_points", lambda: [EP()])
    return tmp_path


@pytest.fixture
def cfgdir(tmp_path):
    return tmp_path / "cfg"
