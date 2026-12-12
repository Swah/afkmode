"""Backends: importing never fails anywhere, and unsupported platforms say so clearly."""

from __future__ import annotations

import importlib
import pkgutil

import pytest

import afkmode_talk
from afkmode_talk import platform as plat
from afkmode_talk.platform.unsupported import UnsupportedBackend


def test_every_module_imports_on_this_platform():
    for info in pkgutil.walk_packages(afkmode_talk.__path__, "afkmode_talk."):
        importlib.import_module(info.name)


def test_non_windows_gets_the_unsupported_backend(monkeypatch):
    monkeypatch.setattr(plat.sys, "platform", "linux")
    plat.set_backend(None)
    backend = plat.get_backend()
    assert isinstance(backend, UnsupportedBackend) and not backend.is_supported


def test_unsupported_features_raise_a_clear_error():
    backend = UnsupportedBackend("linux")
    for call in (lambda: backend.capture.build_args({}, None, 0.0), backend.capture.list_devices,
                 lambda: backend.hotkeys.run(), lambda: backend.overlay.run(None),
                 backend.shortcuts.folders):
        with pytest.raises(plat.NotSupported) as ctx:
            call()
        assert "not supported yet on linux" in str(ctx.value)
    assert backend.hotkeys.listener_running() is False
    backend.notify.sound("press")            # silent
    backend.notify.open_folder(".")          # nothing


def test_notifier_message_prints_when_there_is_no_desktop(capsys):
    UnsupportedBackend("linux").notify.message("Title", "text")
    assert "Title: text" in capsys.readouterr().out


def test_recording_is_refused_where_unsupported(profile):
    from afkmode_talk import config as cfgmod
    from afkmode_talk import recorder
    plat.set_backend(UnsupportedBackend("linux"))
    with pytest.raises(plat.NotSupported):
        plat.require_supported("Recording")
    cfg = cfgmod.load()
    import shutil
    if shutil.which("ffmpeg"):
        with pytest.raises(plat.NotSupported):
            recorder.start(cfg)


def test_output_at_picks_the_screen_under_the_pointer():
    from afkmode_talk.platform import windows
    outputs = [{"index": 0, "device": "A", "rect": [0, 0, 1920, 1080]},
               {"index": 1, "device": "B", "rect": [-1916, 1080, 1920, 1200]},
               {"index": 2, "device": "C", "rect": [-1920, 0, 1920, 1080]}]
    assert windows.output_at(outputs, (447, 366))["index"] == 0
    assert windows.output_at(outputs, (-10, 5))["index"] == 2
    assert windows.output_at(outputs, (-1000, 1500))["index"] == 1
    assert windows.output_at(outputs, (1920, 0)) is None      # right edge is outside
    assert windows.output_at(outputs, None) is None


def test_monitor_cursor_resolves_to_the_pointer_output(monkeypatch):
    from afkmode_talk.platform import windows
    from afkmode_talk import mouse
    outputs = [{"index": 0, "device": "A", "rect": [0, 0, 1920, 1080]},
               {"index": 1, "device": "B", "rect": [1920, 0, 2560, 1440]}]
    monkeypatch.setattr(windows, "dxgi_outputs", lambda adapter_index=0: outputs)
    monkeypatch.setattr(windows, "cursor_position", lambda: (2000, 100))
    monkeypatch.setattr(mouse, "make_process_dpi_aware", lambda: "per-monitor")
    idx, output, source = windows.resolve_monitor("cursor")
    assert idx == 1 and output["device"] == "B" and "cursor" in source
    monkeypatch.setattr(windows, "cursor_position", lambda: (-5000, 0))
    idx, output, source = windows.resolve_monitor("Cursor")
    assert idx == 0 and output["device"] == "A" and "output 0 used" in source
    idx, output, _ = windows.resolve_monitor(1)
    assert idx == 1 and output["rect"] == [1920, 0, 2560, 1440]
    monkeypatch.setattr(windows, "dxgi_outputs", lambda adapter_index=0: [])
    assert windows.resolve_monitor(2)[:2] == (2, None)


def test_capture_geometry_uses_the_dxgi_rect_when_known(monkeypatch):
    from afkmode_talk import mouse
    monkeypatch.setattr(mouse, "monitors", lambda: [{"device": "A", "rect": [0, 0, 1920, 1080], "primary": True}])
    monkeypatch.setattr(mouse, "_virtual_screen", lambda: [0, 0, 4480, 1440])
    geo = mouse.capture_geometry({"backend": "ddagrab", "monitor": 1, "monitor_rect": [1920, 0, 2560, 1440],
                                  "monitor_device": "B", "monitor_source": "cursor at [2000, 100] on DXGI output 1"})
    assert geo["origin"] == [1920, 0] and geo["capture_size"] == [2560, 1440] and geo["monitor_device"] == "B"
    assert "DXGI" in geo["origin_source"]
