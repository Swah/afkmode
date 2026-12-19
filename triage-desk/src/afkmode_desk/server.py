"""The Desk's local server: one set, one desk (the page), the API in docs/contract.md.

It listens on 127.0.0.1 only and refuses a port already taken (an exclusive bind: on Windows a plain bind would share
it silently with an older server, which then keeps answering). A request must name this server as its Host, a
browser request from another origin is refused, and a write must be JSON, so a web page elsewhere cannot read the
set or drive the decisions. Every file served or written goes through the confinement in ``contract``.
"""
from __future__ import annotations

import json
import os
import re
import socket
import threading
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from . import __version__
from . import decisions as dec
from .contract import (ASSET_TYPES, IMAGE_EXTS, PathRefused, SetError, desk_asset, frame_file, load_set,
                       with_grabbed_frames)
from .desks import Desk
from .recording import Recording
from .report import report

MAX_BODY = 1 << 20


class ExclusiveServer(ThreadingHTTPServer):
    """A port is ours alone: no SO_REUSEADDR, and SO_EXCLUSIVEADDRUSE on Windows."""
    allow_reuse_address = False
    daemon_threads = True

    def server_bind(self) -> None:
        if os.name == "nt":
            self.socket.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_EXCLUSIVEADDRUSE", -5), 1)
        super().server_bind()


class DeskState:
    """What the handler needs: the set's path (read again on each data request), the desk, the recording."""

    def __init__(self, set_path: Path, desk: Desk, decisions_path: Path | None):
        self.set_path = set_path
        self.desk = desk
        self.decisions_override = decisions_path
        self.lock = threading.Lock()
        self.recording = Recording(self.load(), start=False)

    def start_recording(self) -> None:
        """Find the video and start the preview: only once the port is ours, so a refused Desk starts nothing."""
        self.recording = Recording(self.load())

    def load(self):
        s = load_set(self.set_path)
        if self.decisions_override:
            s.decisions_path = self.decisions_override
        return s


def make_handler(state: DeskState, port_holder: dict):
    class Handler(BaseHTTPRequestHandler):
        server_version = "afkmode-desk"
        sys_version = ""

        def log_message(self, *args) -> None:
            pass

        # --- guards ---------------------------------------------------------------------------------------
        def refused(self, api: bool, write: bool = False) -> str:
            port = port_holder["port"]
            if self.headers.get("Host", "") not in (f"127.0.0.1:{port}", f"localhost:{port}"):
                return "unknown host"
            origin = self.headers.get("Origin")
            if origin is not None and origin not in (f"http://127.0.0.1:{port}", f"http://localhost:{port}"):
                return "cross-origin request"
            site = self.headers.get("Sec-Fetch-Site")
            if api and site and site not in ("same-origin", "none"):
                return "cross-site request"
            if write and not (self.headers.get("Content-Type", "").split(";")[0].strip() == "application/json"):
                return "a write must be application/json"
            return ""

        # --- answers --------------------------------------------------------------------------------------
        def send(self, code: int, body: bytes, kind: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(body)

        def send_json(self, value, code: int = 200) -> None:
            self.send(code, json.dumps(value, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8")

        def send_error_json(self, code: int, message: str, **extra) -> None:
            self.send_json({"ok": False, "error": message, **extra}, code)

        def send_video(self, file: Path) -> None:
            """With byte ranges, which the browser needs to seek in it; streamed, never read whole."""
            size = file.stat().st_size
            start, end = 0, size - 1
            wanted = re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("Range", "").strip())
            if wanted and (wanted.group(1) or wanted.group(2)):
                if wanted.group(1):
                    start = int(wanted.group(1))
                    end = min(int(wanted.group(2)), size - 1) if wanted.group(2) else end
                else:
                    start = max(0, size - int(wanted.group(2)))
                if start > end:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.end_headers()
                    return
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            else:
                self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end - start + 1))
            self.end_headers()
            try:
                with file.open("rb") as fh:
                    fh.seek(start)
                    left = end - start + 1
                    while left > 0:
                        piece = fh.read(min(1 << 20, left))
                        if not piece:
                            break
                        self.wfile.write(piece)
                        left -= len(piece)
            except (ConnectionError, OSError):
                pass     # the browser dropped the request to seek elsewhere

        def current_set(self):
            try:
                return state.load()
            except SetError as exc:
                self.send_error_json(500, "the set no longer follows the contract", problems=exc.problems)
                return None

        # --- GET ------------------------------------------------------------------------------------------
        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0].split("#", 1)[0]
            api = path.startswith(("/api/", "/frames/", "/media/"))
            why = self.refused(api)
            if why:
                self.send(403, why.encode(), "text/plain; charset=utf-8")
                return
            if path == "/api/data":
                s = self.current_set()
                if s is None:
                    return
                try:
                    data = dec.load(s.decisions_path, s.id)
                except (ValueError, OSError) as exc:
                    self.send_error_json(500, str(exc))
                    return
                self.send_json({"set": with_grabbed_frames(s), "decisions": data,
                                "desk": {"name": state.desk.name, "version": state.desk.version},
                                "tool": __version__, "recording": state.recording.status()})
            elif path == "/api/recording":
                self.send_json(state.recording.status())
            elif path == "/api/report":
                s = self.current_set()
                if s is None:
                    return
                self.send(200, report(s, dec.load(s.decisions_path, s.id)).encode("utf-8"),
                          "text/markdown; charset=utf-8")
            elif path == "/api/frames":
                s = self.current_set()
                if s is None:
                    return
                self.send_json({i["id"]: i["frames"] for i in with_grabbed_frames(s)["items"]})
            elif path.startswith("/frames/"):
                s = self.current_set()
                if s is None:
                    return
                try:
                    file = frame_file(s.frames_dir, path[len("/frames/"):])
                except PathRefused:
                    self.send(404, b"not found", "text/plain")
                    return
                if not file.is_file():
                    self.send(404, b"not found", "text/plain")
                    return
                self.send(200, file.read_bytes(), IMAGE_EXTS[file.suffix.lower()])
            elif path == "/media/preview.mp4" and state.recording.state == "ready":
                self.send_video(state.recording.preview)
            elif not api:
                try:
                    file = desk_asset(state.desk.folder, path)
                except PathRefused:
                    self.send(404, b"not found", "text/plain")
                    return
                self.send(200, file.read_bytes(), ASSET_TYPES[file.suffix.lower()])
            else:
                self.send(404, b"not found", "text/plain")

        # --- POST -----------------------------------------------------------------------------------------
        def do_POST(self) -> None:
            path = self.path.split("?", 1)[0]
            why = self.refused(True, write=True)
            if why:
                self.send(403, why.encode(), "text/plain; charset=utf-8")
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                length = -1
            if length < 0 or length > MAX_BODY:
                self.send_error_json(413, "body too large")
                return
            try:
                body = json.loads(self.rfile.read(length) or b"{}")
            except (json.JSONDecodeError, UnicodeDecodeError):
                self.send_error_json(400, "bad json")
                return
            if not isinstance(body, dict):
                self.send_error_json(400, "bad json")
                return
            s = self.current_set()
            if s is None:
                return
            desk = {"name": state.desk.name, "version": state.desk.version}
            if path == "/api/grab":
                iid, t = body.get("id"), body.get("t")
                if iid not in s.item_ids() or isinstance(t, bool) or not isinstance(t, (int, float)):
                    self.send_error_json(400, "bad id or time")
                    return
                try:
                    self.send_json({"ok": True, "file": state.recording.grab(s.data["frames"]["grab_name"], iid,
                                                                             float(t))})
                except Exception as exc:
                    self.send_error_json(500, str(exc))
                return
            with state.lock:
                try:
                    data = dec.load(s.decisions_path, s.id)
                except (ValueError, OSError) as exc:
                    self.send_error_json(500, str(exc))
                    return
                if path == "/api/decision":
                    iid = body.get("id")
                    if iid not in s.item_ids():
                        self.send_error_json(400, "bad id")
                        return
                    try:
                        decision = dec.clean(s, body.get("decision") or {})
                    except ValueError as exc:
                        self.send_error_json(400, str(exc))
                        return
                    dec.set_decision(data, iid, decision, desk)
                elif path == "/api/done":
                    data["done"] = bool(body.get("done"))
                    if "general" in body:
                        data["general"] = str(body.get("general") or "")
                    dec.record_change(data, desk)
                elif path == "/api/general":
                    data["general"] = str(body.get("general") or "")
                    dec.record_change(data, desk)
                else:
                    self.send_error_json(404, "not found")
                    return
                dec.save(s.decisions_path, data)
            self.send_json({"ok": True, "updated": data["updated"]})

    return Handler


class PortTaken(OSError):
    pass


def serve(set_path: Path, desk: Desk, port: int = 0, open_page: bool = True,
          decisions_path: Path | None = None, out=print) -> int:
    state = DeskState(set_path.resolve(), desk, decisions_path)
    holder = {"port": port}
    try:
        server = ExclusiveServer(("127.0.0.1", port), make_handler(state, holder))
    except OSError as exc:
        raise PortTaken(f"port {port} on 127.0.0.1 is taken ({exc.strerror or exc}): another Triage Desk or program "
                        "holds it. Stop that one, or use --port 0 for a free port.") from exc
    holder["port"] = server.server_port
    state.start_recording()
    url = f"http://127.0.0.1:{server.server_port}/"
    first = state.load()
    out(f"Triage Desk: set {first.id} at {url} (desk {desk.name} {desk.version}, pid {os.getpid()}; "
        f"decisions to {first.decisions_path}; Ctrl+C to stop)", flush=True)
    if open_page:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0
