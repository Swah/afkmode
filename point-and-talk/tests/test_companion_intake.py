"""Security (CONTRIBUTING.md, "Testing"): any local process can connect to a companion endpoint and name a manifest,
so a manifest can never make the recorder read or move a file outside the participant's own folder, a file whose
content does not match its hash, or more than the cap; a participant cannot steer the recording with a request
the project did not allow; and the recorder never connects to a routable address. Each of these would fail
silently: recordings keep working while files are taken from elsewhere or the recording is stopped by a stranger.
Offline, no timing: the manager's message handling is driven directly over a socket pair."""

import hashlib
import json
import os
import socket
from pathlib import Path

import pytest

from afkmode_talk import companions, participants, recorder

SID = "2026-01-01_120000_example"


def _session(tmp_path: Path) -> Path:
    session = tmp_path / "sessions" / SID
    session.mkdir(parents=True)
    (session / "session.json").write_text(json.dumps({"schema": 1, "session_id": SID, "project": {}}))
    return session


def _manifest(folder: Path, attachments: list[dict], context=()) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "manifest.json"
    path.write_text(json.dumps({"schema": companions.SCHEMA, "participant": "app-1", "session_id": SID,
                                "context": list(context), "attachments": attachments}))
    return path


def _file(folder: Path, rel: str, data: bytes) -> dict:
    p = folder.joinpath(*rel.split("/"))
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)
    return {"path": rel, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(), "kind": "app.data"}


SETTINGS = {"intake": "move", "max_gb": 1.0}


def test_listed_paths_stay_inside_the_manifest_folder(tmp_path):
    for name in ("../x", "a/../b", "/abs/x", "C:/x/y", "C:x", "a\\b", "", ".hidden", "-x", "a/b.", "con",
                 "NUL.txt", "a//b", "/".join(["a"] * 9), None, 7):
        with pytest.raises(participants.ManifestError):
            participants.check_path(name)

    session = _session(tmp_path)
    outside = tmp_path / "secret.txt"
    outside.write_bytes(b"secret")
    folder = tmp_path / "take"
    good = _file(folder, "record/ok.bin", b"ok")
    for bad in ("../secret.txt", str(outside).replace("\\", "/")):
        entry = dict(good, path=bad, bytes=6, sha256=hashlib.sha256(b"secret").hexdigest())
        manifest = _manifest(folder, [good, entry])
        with pytest.raises(participants.ManifestError):
            participants.take_in(session, manifest, SETTINGS, participant="app-1")
        assert outside.read_bytes() == b"secret" and (folder / "record" / "ok.bin").exists()
    assert not (session / participants.DIR).exists()


def test_a_link_in_the_manifest_folder_is_refused(tmp_path):
    session = _session(tmp_path)
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    outside = elsewhere / "secret.txt"
    outside.write_bytes(b"secret")
    folder = tmp_path / "take"
    folder.mkdir()
    made = []
    try:
        os.symlink(outside, folder / "link.bin")
        made.append("link.bin")
    except (OSError, NotImplementedError):
        pass
    if os.name == "nt":                     # a junction needs no privilege on Windows
        import _winapi
        _winapi.CreateJunction(str(elsewhere), str(folder / "junction"))
        made.append("junction/secret.txt")
    if not made:
        pytest.skip("this account cannot make links")
    for path in made:
        entry = {"path": path, "bytes": 6, "sha256": hashlib.sha256(b"secret").hexdigest(), "kind": "app.data"}
        with pytest.raises(participants.ManifestError):
            participants.take_in(session, _manifest(folder, [entry]), SETTINGS, participant="app-1")
    assert outside.read_bytes() == b"secret"


def test_a_wrong_hash_or_too_many_bytes_is_not_taken(tmp_path):
    session = _session(tmp_path)
    folder = tmp_path / "take"
    good = _file(folder, "a.bin", b"good")
    bad = dict(_file(folder, "b.bin", b"tampered"), sha256=hashlib.sha256(b"original").hexdigest())
    entry = participants.take_in(session, _manifest(folder, [good, bad]), SETTINGS, participant="app-1")
    assert [f["path"] for f in entry["files"]] == ["a.bin"]
    assert [r["path"] for r in entry["refused"]] == ["b.bin"]
    assert not (session / participants.DIR / entry["folder"] / "files" / "b.bin").exists()

    big = _file(tmp_path / "take2", "big.bin", b"x" * 2000)
    with pytest.raises(participants.ManifestError):
        participants.take_in(session, _manifest(tmp_path / "take2", [big]), {"intake": "move", "max_gb": 1e-6},
                             participant="app-1")
    assert (tmp_path / "take2" / "big.bin").exists()

    other = _manifest(tmp_path / "take3", [_file(tmp_path / "take3", "c.bin", b"c")])
    with pytest.raises(participants.ManifestError):
        participants.take_in(session, other, SETTINGS, participant="someone-else")


def _conn(manager):
    ours, theirs = socket.socketpair()
    ours.settimeout(1.0)
    conn = companions._Conn("127.0.0.1:1", ours, 0.0)
    manager.conns[conn.endpoint] = conn
    return conn, theirs


def _feed(manager, conn, **msg):
    with manager.lock:
        manager._feed(conn, (json.dumps({"schema": companions.SCHEMA, **msg}) + "\n").encode())


def test_a_request_the_project_did_not_allow_is_refused(tmp_path):
    session = _session(tmp_path)
    manager = companions.Manager(session, {"companions": {"endpoints": ["127.0.0.1:1"], "allow_requests": ["mark"]}})
    manager.set_state("recording", t0=1.0, intervals=[{"start_unix": 1.0, "end_unix": None}])
    conn, theirs = _conn(manager)
    _feed(manager, conn, type="join", participant="app-1", session_id=SID)
    for n, name in enumerate(("stop", "pause", "resume", "shutdown")):
        _feed(manager, conn, type="request", request=name, n=n)
        answer = json.loads(theirs.makefile().readline())
        assert answer["type"] == "answer" and answer["n"] == n and answer["ok"] is False
    assert not (session / recorder.STOP_REQUEST).exists() and not (session / recorder.PAUSE_REQUEST).exists()


def test_only_loopback_endpoints_are_used(tmp_path):
    for text in ("192.168.0.2:47631", "0.0.0.0:47631", "example.com:47631", "[2001:db8::1]:47631"):
        with pytest.raises(ValueError):
            companions.parse_endpoint(text)
    assert companions.parse_endpoint("localhost:47631") == ("127.0.0.1", 47631)
    manager = companions.Manager(_session(tmp_path), {"companions": {"endpoints": ["10.0.0.5:47631"]}})
    assert manager.endpoints == [] and manager.errors
