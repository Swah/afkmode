"""The Windows default recording device, and choosing the DirectShow microphone from ``talk.audio.mic_device``.

``mic_device: default`` follows the device Windows records from (Settings > Sound > Input, the "Default Device"
role): read through Core Audio with ctypes, no extra dependency, in about a millisecond once COM is up. Its friendly
name is the name DirectShow lists for the same endpoint, so it is matched against ``ffmpeg -list_devices`` as is.
"""

from __future__ import annotations

import ctypes
import uuid

DEFAULT = "default"

_CLSID_MMDEVICE_ENUMERATOR = "BCDE0395-E52F-467C-8E3D-C4579291692E"
_IID_IMMDEVICE_ENUMERATOR = "A95664D2-9614-4F35-A746-DE8DB63617E6"
_PKEY_DEVICE_FRIENDLY_NAME = ("A45C254E-DF1C-4EFD-8020-67D146A850E0", 14)
_E_CAPTURE, _E_CONSOLE = 1, 0
_CLSCTX_ALL, _STGM_READ, _VT_LPWSTR = 0x17, 0, 31


class _GUID(ctypes.Structure):
    _fields_ = [("data", ctypes.c_ubyte * 16)]

    @classmethod
    def of(cls, text: str) -> "_GUID":
        guid = cls()
        ctypes.memmove(guid.data, uuid.UUID(text).bytes_le, 16)
        return guid


class _PROPERTYKEY(ctypes.Structure):
    _fields_ = [("fmtid", _GUID), ("pid", ctypes.c_ulong)]


class _PROPVARIANT(ctypes.Structure):
    _fields_ = [("vt", ctypes.c_ushort), ("reserved", ctypes.c_ushort * 3), ("value", ctypes.c_void_p),
                ("extra", ctypes.c_void_p)]


def _method(obj: ctypes.c_void_p, index: int, *argtypes):
    """Slot ``index`` of a COM object's vtable, callable with the object as its first argument."""
    vtable = ctypes.cast(obj, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
    return ctypes.WINFUNCTYPE(ctypes.HRESULT, ctypes.c_void_p, *argtypes)(vtable[index])


def default_capture_name() -> str | None:
    """The friendly name of Windows' default recording device, or None when there is none or Core Audio fails."""
    ole32 = ctypes.OleDLL("ole32")
    try:
        initialized = ole32.CoInitializeEx(None, 0) >= 0
    except OSError:                  # RPC_E_CHANGED_MODE: COM is already up on this thread in another mode
        initialized = False
    objects: list[ctypes.c_void_p] = []
    try:
        enum = ctypes.c_void_p()
        ole32.CoCreateInstance(ctypes.byref(_GUID.of(_CLSID_MMDEVICE_ENUMERATOR)), None, _CLSCTX_ALL,
                               ctypes.byref(_GUID.of(_IID_IMMDEVICE_ENUMERATOR)), ctypes.byref(enum))
        objects.append(enum)
        device = ctypes.c_void_p()      # IMMDeviceEnumerator::GetDefaultAudioEndpoint
        _method(enum, 4, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p))(
            enum, _E_CAPTURE, _E_CONSOLE, ctypes.byref(device))
        objects.append(device)
        store = ctypes.c_void_p()       # IMMDevice::OpenPropertyStore
        _method(device, 4, ctypes.c_ulong, ctypes.POINTER(ctypes.c_void_p))(device, _STGM_READ, ctypes.byref(store))
        objects.append(store)
        key = _PROPERTYKEY(_GUID.of(_PKEY_DEVICE_FRIENDLY_NAME[0]), _PKEY_DEVICE_FRIENDLY_NAME[1])
        value = _PROPVARIANT()          # IPropertyStore::GetValue
        _method(store, 5, ctypes.POINTER(_PROPERTYKEY), ctypes.POINTER(_PROPVARIANT))(
            store, ctypes.byref(key), ctypes.byref(value))
        try:
            return ctypes.wstring_at(value.value) if value.vt == _VT_LPWSTR and value.value else None
        finally:
            ole32.PropVariantClear(ctypes.byref(value))
    except OSError:                  # no recording device at all (E_NOTFOUND), or Core Audio unavailable
        return None
    finally:
        for obj in reversed(objects):
            if obj.value:
                _method(obj, 2)(obj)   # IUnknown::Release
        if initialized:
            ole32.CoUninitialize()


def match(name: str | None, devices: list[str]) -> str | None:
    """``name`` as DirectShow lists it: the same name, else the one listed name that starts with it (DirectShow
    has cut long names at 31 characters on some systems)."""
    if not name:
        return None
    if name in devices:
        return name
    starts = [d for d in devices if name.startswith(d) or d.startswith(name)]
    return starts[0] if len(starts) == 1 else None


def choose(setting: str | None, devices: list[str]) -> tuple[str | None, str, str | None]:
    """The microphone to record for ``talk.audio.mic_device``: (DirectShow name, how it was chosen, warning).

    - ``default``: the Windows default recording device; the first listed microphone if DirectShow lacks it.
    - a name: that microphone; when it is not connected, the Windows default instead, with a warning.
    - empty: the first listed microphone.
    How it was chosen is ``windows-default``, ``named``, ``fallback`` or ``first-listed``."""
    first = devices[0] if devices else None
    wanted = (setting or "").strip()
    if not wanted:
        return first, "first-listed", None
    if wanted.lower() != DEFAULT:
        found = match(wanted, devices)
        if found:
            return found, "named", None
    system = match(default_capture_name(), devices)
    if wanted.lower() == DEFAULT:
        return (system, "windows-default", None) if system else (first, "first-listed", None)
    mic = system or first
    return mic, "fallback", (f"Microphone {wanted!r} is not connected; recording {mic!r} instead." if mic else None)
