"""The Desk serves a project's frames and writes its decisions on 127.0.0.1 (CONTRIBUTING.md, "Testing"):

- privacy: a request can never read a file outside the set's frames folder or the desk's own folder (the project's
  other files, the user's), and the set cannot point the frames, preview or decisions outside its own folder;
- security: a web page on another origin, or a request naming another host (DNS rebinding), cannot read the set or
  write a decision, and a write must be JSON (a plain form cannot post one without a preflight).

Both would fail silently (the page keeps working without them), the harm is hard to undo once a file has left, and
the test is offline and quick: the handler is driven in-process, no socket, no timing.
"""

import io
import json
from pathlib import Path

import pytest

from afkmode_desk import desks
from afkmode_desk.contract import PathRefused, SetError, desk_asset, frame_file, grab_name, load_set
from afkmode_desk.server import DeskState, make_handler

PORT = 4321


def write_set(folder: Path, **extra) -> Path:
    (folder / "frames").mkdir()
    (folder / "frames" / "a.png").write_bytes(b"\x89PNG")
    (folder / "secret.txt").write_text("private", encoding="utf-8")
    data = {"schema": "afkmode.desk/1", "id": "s1", "frames": {"dir": "frames"},
            "items": [{"id": "i1", "title": "one", "frames": ["a.png"]}], **extra}
    path = folder / "set.json"
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def request(handler_cls, method: str, path: str, headers: dict, body: bytes = b"") -> tuple[int, bytes]:
    raw = f"{method} {path} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items())
    raw += f"Content-Length: {len(body)}\r\n\r\n"
    out = io.BytesIO()

    class Conn:
        def makefile(self, mode, *a, **k):
            return io.BytesIO(raw.encode() + body) if "r" in mode else out

        def sendall(self, data):
            out.write(data)

    handler_cls(Conn(), ("127.0.0.1", 5000), None)
    text = out.getvalue()
    return int(text.split(b" ", 2)[1]), text.split(b"\r\n\r\n", 1)[-1]


def test_frames_and_desk_files_stay_in_their_folders(tmp_path):
    path = write_set(tmp_path)
    s = load_set(path)
    assert frame_file(s.frames_dir, "a.png").name == "a.png"
    for bad in ("../secret.txt", "..\\secret.txt", "../set.json", "/etc/passwd", "C:/temp/x.png", "C:x.png", ".png",
                "sub/a.png", "..", "a.png/..", "secret.txt", "%2e%2e/a.png"):
        with pytest.raises(PathRefused):
            frame_file(s.frames_dir, bad)
    desk = desks.resolve("classic")
    assert desk_asset(desk.folder, "/").name == "index.html"
    for bad in ("/../__init__.py", "/..", "/../../contract.py", "/.hidden.html", "/C:/temp/x.html", "/a\\..\\b.html",
                "/index.html/../../__init__.py", "/x.py"):
        with pytest.raises(PathRefused):
            desk_asset(desk.folder, bad)
    with pytest.raises(PathRefused):
        grab_name("../{item}-{mm}.jpg", "i1", 1.0)
    for field in ({"frames": {"dir": "../"}}, {"decisions": "../out.json"}, {"recording": {"preview": "/tmp/p.mp4"}},
                  {"recording": {"video": "../../v.mp4"}}, {"frames": {"dir": "frames", "grab_name": "../{item}.jpg"}}):
        other = tmp_path / ("case" + str(abs(hash(json.dumps(field)))))
        other.mkdir()
        with pytest.raises(SetError):
            load_set(write_set(other, **field))


def test_other_origins_and_hosts_cannot_read_or_write(tmp_path):
    state = DeskState(write_set(tmp_path), desks.resolve("classic"), None)
    handler = make_handler(state, {"port": PORT})
    ok = {"Host": f"127.0.0.1:{PORT}"}
    assert request(handler, "GET", "/api/data", ok)[0] == 200
    assert request(handler, "GET", "/frames/../secret.txt", ok)[0] == 404
    assert b"private" not in request(handler, "GET", "/../secret.txt", ok)[1]
    assert request(handler, "GET", "/api/data", {"Host": f"evil.example:{PORT}"})[0] == 403
    assert request(handler, "GET", "/api/data", {**ok, "Origin": "https://evil.example"})[0] == 403
    assert request(handler, "GET", "/api/data", {**ok, "Sec-Fetch-Site": "cross-site"})[0] == 403
    body = json.dumps({"id": "i1", "decision": {"verdict": "accept"}}).encode()
    json_ct = {"Content-Type": "application/json"}
    assert request(handler, "POST", "/api/decision", {**ok, **json_ct, "Origin": "https://evil.example"}, body)[0] == 403
    assert request(handler, "POST", "/api/decision", {**ok, "Content-Type": "text/plain"}, body)[0] == 403
    assert not state.load().decisions_path.exists()
    assert request(handler, "POST", "/api/decision", {**ok, **json_ct, "Origin": f"http://127.0.0.1:{PORT}"}, body)[0] == 200
    assert state.load().decisions_path.exists()
