import pytest

from afkmode_talk import hotkeys


def test_hotkey_parsing():
    assert hotkeys.parse_hotkey("Ctrl+Alt+Shift+R") == (0x2 | 0x1 | 0x4, ord("R"))
    assert hotkeys.parse_hotkey("ctrl + alt + f9") == (0x3, 0x78)
    assert hotkeys.parse_hotkey("Win+Shift+7") == (0x8 | 0x4, ord("7"))


@pytest.mark.parametrize("bad", ["R", "Ctrl+Meta+R", "Ctrl+Alt+Space", "Ctrl+Alt+F25", ""])
def test_bad_hotkeys(bad):
    with pytest.raises(ValueError):
        hotkeys.parse_hotkey(bad)


def test_busy_press_is_ignored(tmp_path):
    """A press while a start or stop is still running only blips; no second toggle starts."""
    from afkmode_talk import platform as plat
    from afkmode_talk.platform.unsupported import UnsupportedBackend

    sounds = []
    backend = UnsupportedBackend("test")
    backend.notify.sound = lambda kind, enabled=True: sounds.append(kind)
    plat.set_backend(backend)
    toggler = hotkeys.Toggler(reload_config=lambda: {"sounds": True, "sessions_dir": str(tmp_path)})
    toggler.lock.acquire()
    toggler.press("my-game")
    assert sounds == ["busy"]
    assert "ignored" in (tmp_path / "point-and-talk.log").read_text(encoding="utf-8")
