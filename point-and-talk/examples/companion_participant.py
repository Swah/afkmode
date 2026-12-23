"""A reference participant of the companion protocol (``docs/companion-protocol.md``), standard library only.

It listens on a loopback port for the life of the "application", follows each session the recorder tells it
about, records context lines (``note``) and one opaque attachment for the session's span, trims them to the
recorded intervals, and hands them over with a manifest. Point and Talk's tests use it as their fake participant.

Try it beside a real recording:

    python companion_participant.py --port 47631 --folder ./takes

with ``talk.companions.endpoints: ["127.0.0.1:47631"]`` in the project's afkmode config, then start a recording.
It writes a note every second while recording.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import threading
import time
from pathlib import Path

SCHEMA = "afkmode.talk.companion/1"
MAX_LINE = 64 * 1024


def _send(sock: socket.socket, kind: str, **fields) -> bool:
    try:
        sock.sendall((json.dumps({"schema": SCHEMA, "type": kind, **fields}) + "\n").encode("utf-8"))
        return True
    except OSError:
        return False


def _inside(t: float, intervals: list[dict]) -> bool:
    return any(iv["start_unix"] <= t <= (iv["end_unix"] if iv["end_unix"] is not None else float("inf"))
               for iv in intervals)


class Take:
    """One connection: one session, recorded into a folder this application chose."""

    def __init__(self, app: "Participant", sock: socket.socket, folder: Path):
        self.app, self.sock, self.folder = app, sock, folder
        self.lock = threading.Lock()
        self.session_id = None
        self.state = "connected"
        self.seq = None
        self.intervals: list[dict] = []
        self.lines: list[dict] = []                 # what this application recorded, with wall-clock times
        self.answers: dict[int, dict] = {}
        self.manifest: Path | None = None
        self.finished = threading.Event()
        self.closed = False

    def note(self, **fields) -> None:
        with self.lock:
            if self.state in ("starting", "recording"):
                self.lines.append({"t": round(time.time(), 3), **fields})

    def run(self) -> None:
        buf = b""
        try:
            while True:
                data = self.sock.recv(65536)
                if not data:
                    break
                buf += data
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    self._on_line(line)
                if len(buf) > MAX_LINE:              # never trust a line: cap it
                    buf = b""
        except OSError:
            pass
        finally:
            self.closed = True
            if self.state not in ("ended", "interrupted", "discarded", "finalized", "dropped"):
                self.finalize(send=False)            # the recorder is gone: keep the manifest for `talk attach`
            self.finished.set()

    def _on_line(self, line: bytes) -> None:
        try:
            msg = json.loads(line)
        except ValueError:
            return
        if not isinstance(msg, dict) or msg.get("schema") != SCHEMA:
            return
        kind = msg.get("type")
        if kind == "hello":
            self.session_id = msg.get("session_id")
            _send(self.sock, "join", participant=self.app.participant_id, name=self.app.name,
                  session_id=self.session_id, build=self.app.build)
        elif kind == "ping":
            _send(self.sock, "pong", n=msg.get("n"), t_unix=round(time.time() + self.app.clock_skew_s, 3))
        elif kind == "answer":
            self.answers[msg.get("n")] = msg
        elif kind == "state":
            self._on_state(msg)

    def _on_state(self, msg: dict) -> None:
        state, self.seq = msg.get("state"), msg.get("seq")
        with self.lock:
            self.intervals = [iv for iv in msg.get("intervals") or [] if isinstance(iv, dict)]
            previous, self.state = self.state, state if state != "stopping" else self.state
        if state in ("starting", "recording", "paused"):
            if previous == "connected":
                _send(self.sock, "status", ack_seq=self.seq, state="joined")
            _send(self.sock, "status", ack_seq=self.seq, state="paused" if state == "paused" else "recording")
        elif state == "stopping":
            if self.app.finalize_on_stop:
                _send(self.sock, "status", ack_seq=self.seq, state="finalizing")
                self.finalize(send=True)
        elif state == "discarded":
            self.state = "discarded"
            shutil.rmtree(self.folder, ignore_errors=True)
        elif state in ("ended", "interrupted"):
            self.state = state

    def finalize(self, send: bool) -> Path:
        """Trim to the intervals, write the files and the manifest, and send ``finalized``."""
        with self.lock:
            if self.manifest is None:
                kept = [ln for ln in self.lines if _inside(ln["t"], self.intervals)]
                self.folder.mkdir(parents=True, exist_ok=True)
                (self.folder / "context").mkdir(exist_ok=True)
                context = self.folder / "context" / "000001.jsonl"
                context.write_text("".join(json.dumps(ln) + "\n" for ln in kept), encoding="utf-8")
                (self.folder / "record").mkdir(exist_ok=True)
                record = self.folder / "record" / "samples.bin"   # stands for whatever the application records
                data = json.dumps(kept).encode("utf-8")
                record.write_bytes(data)
                manifest = {"schema": SCHEMA, "participant": self.app.participant_id, "session_id": self.session_id,
                            "context": ["context/000001.jsonl"],
                            "attachments": [{"path": "record/samples.bin", "bytes": len(data),
                                             "sha256": hashlib.sha256(data).hexdigest(), "kind": "example.samples",
                                             "t0_unix": kept[0]["t"] if kept else None,
                                             "t1_unix": kept[-1]["t"] if kept else None, "label": "Samples"}],
                            "complete": send, "notes": [] if send else ["the recorder went away first"]}
                self.manifest = self.folder / "manifest.json"
                self.manifest.write_text(json.dumps(manifest, indent=1), encoding="utf-8")
            self.state = "finalized"
        if send:
            _send(self.sock, "finalized", manifest=str(self.manifest.resolve()), error=None)
        return self.manifest

    def request(self, name: str, n: int, timeout: float = 5.0, **fields) -> dict | None:
        _send(self.sock, "request", request=name, n=n, **fields)
        deadline = time.time() + timeout
        while time.time() < deadline:
            if n in self.answers:
                return self.answers.pop(n)
            time.sleep(0.02)
        return None

    def drop(self) -> None:
        """Close the connection as a crashing application would: no manifest is sent."""
        self.state = "dropped"
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()


class Participant:
    """An application listening for recordings on ``127.0.0.1:port`` (0 picks a free port)."""

    def __init__(self, folder, port: int = 0, participant_id: str | None = None, name: str = "Example application",
                 build: dict | None = None, finalize_on_stop: bool = True, clock_skew_s: float = 0.0):
        self.root = Path(folder)
        self.participant_id = participant_id or f"example-{os.getpid()}"
        self.name, self.build = name, build or {"version": "0.0.1"}
        self.finalize_on_stop, self.clock_skew_s = finalize_on_stop, clock_skew_s
        self.takes: list[Take] = []
        self.server = socket.create_server(("127.0.0.1", port))
        self.port = self.server.getsockname()[1]
        self._count = 0
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self) -> None:
        while True:
            try:
                sock, _ = self.server.accept()
            except OSError:
                return
            self._count += 1
            folder = self.root / f"take-{self._count:04d}"   # our own name, never one from a message
            take = Take(self, sock, folder)
            self.takes.append(take)
            threading.Thread(target=take.run, daemon=True).start()

    def note(self, **fields) -> None:
        for take in list(self.takes):
            take.note(**fields)

    def close(self) -> None:
        self.server.close()
        for take in self.takes:
            try:
                take.sock.close()
            except OSError:
                pass


def main() -> None:
    ap = argparse.ArgumentParser(description="A reference participant of Point and Talk's companion protocol")
    ap.add_argument("--port", type=int, default=47631)
    ap.add_argument("--folder", default="takes", help="where this application writes its records")
    a = ap.parse_args()
    app = Participant(a.folder, a.port)
    print(f"listening on 127.0.0.1:{app.port}; records go to {Path(a.folder).resolve()}")
    n = 0
    while True:
        time.sleep(1.0)
        n += 1
        app.note(kind="heartbeat", n=n)
        for take in app.takes:
            if take.manifest and not getattr(take, "_told", False):
                take._told = True
                print(f"{take.session_id}: {take.state}, manifest {take.manifest}")


if __name__ == "__main__":
    main()
