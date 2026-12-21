"""``live_state.json``: a small local file a game can poll to freeze itself while the narrator draws.

The recorder is the only writer and a game only ever reads it: no socket, no engine dependency. The file is replaced
atomically, so a reader never sees half of it. While ``pause_requested`` is true, ``updated_unix`` is refreshed about
twice a second. A game must treat a missing file, or a timestamp older than ``STALE_S``, as ``pause_requested: false``:
that is what unfreezes it when the recorder is killed and cannot write a last "false".
"""

from __future__ import annotations

import atexit
import json
import os
import threading
import time
from pathlib import Path

SCHEMA = 1
BEAT_S = 0.5
STALE_S = 2.0   # the documented contract; only the readers apply it


def default_path() -> Path:
    base = os.environ.get("LOCALAPPDATA") or os.path.join(os.path.expanduser("~"), "AppData", "Local")
    return Path(base) / "afkmode" / "talk" / "live_state.json"


class LiveState:
    """Writes the file. A failed write never raises: it is kept in ``error`` and retried by ``beat``."""

    def __init__(self, path: Path | str):
        self.path = Path(path)
        self.error: str | None = None
        self._flags = {"recording": False, "pause_requested": False, "drawing": False}
        self._lock = threading.Lock()
        self._dirty = self._closed = False
        self._written = 0.0
        try:                                     # keep counting, so a poller never sees seq go backwards
            self._seq = int(json.loads(self.path.read_text(encoding="utf-8"))["seq"])
        except (OSError, ValueError, KeyError, TypeError):
            self._seq = 0
        atexit.register(self.close)

    def _write(self, attempts: int = 3) -> None:
        now = time.time()
        text = json.dumps({"schema": SCHEMA, **self._flags, "seq": self._seq, "pid": os.getpid(),
                           "updated_unix": round(now, 3)}) + "\n"
        tmp = self.path.with_name(f"{self.path.name}.{os.getpid()}.tmp")
        for attempt in range(attempts):
            try:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                tmp.write_text(text, encoding="utf-8")
                os.replace(tmp, self.path)
            except OSError as exc:               # Windows refuses the replace while a game has the file open
                self.error = f"{type(exc).__name__}: {exc}"
                if attempt + 1 < attempts:
                    time.sleep(0.005)
                continue
            self._dirty, self._written, self.error = False, now, None
            return
        self._dirty = True

    def set(self, **flags: bool) -> None:
        with self._lock:
            changed = {k: v for k, v in flags.items() if self._flags[k] != v}
            if changed and not self._closed:
                self._flags.update(changed)
                self._seq += 1
                self._write()

    @property
    def dirty(self) -> bool:
        return self._dirty

    def beat(self) -> None:
        """Call often: refreshes the timestamp while a pause is requested, and retries a write that failed."""
        with self._lock:
            due = self._flags["pause_requested"] and time.time() - self._written >= BEAT_S
            if (due or self._dirty) and not self._closed:
                self._write(attempts=1)

    def close(self) -> None:
        """Recording over: every flag false. Also runs at interpreter exit."""
        with self._lock:
            if self._closed:
                return
            self._closed = True
            if any(self._flags.values()) or self._dirty:
                self._flags = dict.fromkeys(self._flags, False)
                self._seq += 1
                self._write(attempts=200)        # up to about a second against a reader that holds the file open
        atexit.unregister(self.close)
