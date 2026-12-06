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
