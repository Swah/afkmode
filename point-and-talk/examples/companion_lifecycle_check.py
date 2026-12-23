"""The companion protocol's life cycle against the reference participant (examples/companion_participant.py), over
real loopback sockets. The recording host is played by the test: it tells the manager each state as the host
does, then takes in the manifests the way the host does at a stop. No capture runs.

Kept beside the example rather than in tests/: it uses real sockets and timing, which the repository's tests do not
(CONTRIBUTING.md, "Testing"). Run it by hand: python -m pytest examples/companion_lifecycle_check.py"""

import json
import selectors
import sys
import time
from pathlib import Path

import pytest

from afkmode_talk import companions, participants, recorder

sys.path.insert(0, str(Path(__file__).resolve().parent))
from companion_participant import Participant  # noqa: E402

TIMEOUT = 10.0


def wait_for(cond, timeout=TIMEOUT):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if cond():
            return True
        time.sleep(0.02)
    raise AssertionError("timed out waiting")


class Host:
    """The parts of recorder._record a participant sees."""

    def __init__(self, tmp_path: Path, endpoints, **settings):
        self.session = tmp_path / "sessions" / "2026-01-01_120000_example"
        self.session.mkdir(parents=True)
        self.cfg = {"companions": {"endpoints": endpoints, "finalize_timeout_s": 3, **settings}}
        self.meta = {"schema": 1, "session_id": self.session.name, "project": {"name": "example"}}
        self.write()
        self.manager = companions.Manager(self.session, self.cfg, "example").start()
        self.live = []

    def write(self):
        (self.session / "session.json").write_text(json.dumps(self.meta))

    def record(self):
        self.t0 = time.time()
        self.live = [{"start_unix": round(self.t0, 3), "end_unix": None}]
        self.manager.set_state("recording", t0=self.t0, intervals=self.live)

    def pause(self, reason="user"):
        self.live[-1]["end_unix"] = round(time.time(), 3)
        self.manager.set_state("paused", reason, intervals=self.live)

    def resume(self):
        self.live.append({"start_unix": round(time.time(), 3), "end_unix": None})
        self.manager.set_state("recording", intervals=self.live)

    def stop(self):
        self.ended = time.time()
        if self.live and self.live[-1]["end_unix"] is None:
            self.live[-1]["end_unix"] = round(self.ended, 3)
        self.manager.set_state("stopping", intervals=self.live)
        clock = 0.0
        active = []
        for iv in self.live:
            active.append({"start_unix": iv["start_unix"], "end_unix": iv["end_unix"], "offset_s": round(clock, 6)})
            clock += iv["end_unix"] - iv["start_unix"]
        self.meta["recording"] = {"started_at_unix": round(self.t0, 3), "ended_at_unix": round(self.ended, 3),
                                  "active_intervals": active, "timeline": {"file_start": 0.0}}
        self.write()
        recorder._take_in_participants(self.session, self.cfg, self.manager, self.ended)
        recorder._merge_participant_context(self.session, self.manager)
        self.manager.close("ended")
        return json.loads((self.session / "session.json").read_text())

    def events(self):
        path = self.session / "events.jsonl"
        return [json.loads(x) for x in path.read_text().splitlines()] if path.exists() else []


@pytest.fixture
def app(tmp_path):
    a = Participant(tmp_path / "app", participant_id="app-1", build={"version": "1.2.3"})
    yield a
    a.close()


def test_whole_life_cycle_with_pauses(tmp_path, app):
    host = Host(tmp_path, [f"127.0.0.1:{app.port}"])
    wait_for(lambda: app.takes and app.takes[0].state == "starting")
    host.record()
    wait_for(lambda: app.takes[0].state == "recording")
    app.note(what="first")
    host.pause("user")
    wait_for(lambda: app.takes[0].state == "paused")
    paused_at = host.live[-1]["end_unix"]
    app.takes[0].lines.append({"t": paused_at + 0.02, "what": "in a pause"})   # the participant trims it
    time.sleep(0.1)
    host.resume()
    wait_for(lambda: app.takes[0].state == "recording")
    assert app.takes[0].request("mark", n=1, label="here")["ok"] is True
    app.note(what="second")
    meta = host.stop()
    entry = meta["participants"][0]
    assert entry["result"] == "taken_in" and entry["participant"] == "app-1"
    assert entry["attachments"]["by_kind"]["example.samples"]["count"] == 1
    assert (host.session / entry["files"][0]["file"]).is_file()
    assert "video_s" in entry["files"][0]
    assert meta["project"]["build"]["version"] == "1.2.3"
    assert [s["state"] for s in entry["statuses"]][:2] == ["joined", "recording"]
    whats = [e.get("what") or e.get("type") for e in host.events()]
    assert whats == ["first", "mark", "second"]
    assert all(e["afkmode_companion"] == entry["folder"] for e in host.events())
    wait_for(lambda: app.takes[0].state == "ended")


def test_device_pause_and_discard(tmp_path, app):
    host = Host(tmp_path, [f"127.0.0.1:{app.port}"])
    wait_for(lambda: app.takes and app.takes[0].state == "starting")
    host.record()
    host.pause("device")
    wait_for(lambda: app.takes[0].state == "paused")
    host.resume()
    wait_for(lambda: app.takes[0].state == "recording")
    app.takes[0].folder.mkdir(parents=True)
    host.manager.close("discarded", "capture did not start")
    wait_for(lambda: app.takes[0].state == "discarded")
    assert not app.takes[0].folder.exists()


def test_a_participant_launched_late_is_found(tmp_path):
    from socket import socket
    probe = socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    host = Host(tmp_path, [f"127.0.0.1:{port}"])
    host.record()
    time.sleep(1.2)                                 # nobody listens yet
    late = Participant(tmp_path / "late", port=port, participant_id="late-1")
    try:
        wait_for(lambda: late.takes and late.takes[0].state == "recording", timeout=5)
        late.note(what="late")
        meta = host.stop()
        assert meta["participants"][0]["result"] == "taken_in"
        assert [e["what"] for e in host.events()] == ["late"]
    finally:
        late.close()


def test_one_that_never_finalizes_is_late_and_attached_after(tmp_path):
    app = Participant(tmp_path / "app", participant_id="slow-1", finalize_on_stop=False)
    try:
        host = Host(tmp_path, [f"127.0.0.1:{app.port}"], finalize_timeout_s=0.5)
        wait_for(lambda: app.takes and app.takes[0].state == "starting")
        host.record()
        wait_for(lambda: app.takes[0].state == "recording")
        app.note(what="kept")
        started = time.time()
        meta = host.stop()
        assert time.time() - started < 3
        assert meta["participants"][0]["result"] == "late"
        manifest = app.takes[0].finalize(send=False)
        settings = companions.settings(host.cfg)
        entry = participants.attach(host.session, manifest, settings, mode="copy")
        assert entry["result"] == "taken_in" and entry["result_at_stop"] == "late"
        again = participants.attach(host.session, manifest, settings, mode="copy")   # twice changes nothing
        assert again["folder"] == entry["folder"] and not again["refused"]
        assert [e["what"] for e in host.events()] == ["kept"]
        for _ in range(2):                          # the default, move, run twice: the second finds them moved
            moved = participants.attach(host.session, manifest, settings)
            assert moved["attachments"]["count"] == 1 and not moved["refused"]
        assert not (manifest.parent / "record" / "samples.bin").exists()
        assert [e["what"] for e in host.events()] == ["kept"]
        assert len(json.loads((host.session / "session.json").read_text())["participants"]) == 1
    finally:
        app.close()


def test_one_that_drops_mid_session_costs_no_wait(tmp_path, app):
    host = Host(tmp_path, [f"127.0.0.1:{app.port}"], finalize_timeout_s=8)
    wait_for(lambda: app.takes and app.takes[0].state == "starting")
    host.record()
    wait_for(lambda: app.takes[0].state == "recording")
    app.takes[0].drop()
    app.server.close()                              # and does not come back
    wait_for(lambda: not host.manager.records["app-1"]["_connected"])
    started = time.time()
    meta = host.stop()
    assert time.time() - started < 2
    assert meta["participants"][0]["result"] == "dropped"


def test_the_participant_keeps_its_record_when_the_host_dies(tmp_path, app):
    host = Host(tmp_path, [f"127.0.0.1:{app.port}"])
    wait_for(lambda: app.takes and app.takes[0].state == "starting")
    host.record()
    wait_for(lambda: app.takes[0].state == "recording")
    app.note(what="before the crash")
    with host.manager.lock:                         # the host process vanishes: its sockets close, nothing is sent
        host.manager._closed = True
        for conn in list(host.manager.conns.values()):
            conn.sock.close()
    host.manager._quit.set()
    wait_for(lambda: app.takes[0].finished.is_set())
    manifest = app.takes[0].manifest
    assert manifest is not None and manifest.is_file()
    data = json.loads(manifest.read_text())
    assert data["complete"] is False and data["attachments"][0]["kind"] == "example.samples"


def test_garbage_and_oversized_lines_are_counted_then_cut_off(tmp_path):
    host = Host(tmp_path, [])
    import socket as s
    ours, theirs = s.socketpair()
    conn = companions._Conn("127.0.0.1:1", ours, 0.0)
    m = host.manager
    with m.lock:
        m.conns[conn.endpoint] = conn
        m.sel.register(ours, selectors.EVENT_READ, conn)
        m._feed(conn, b"not json\n[1,2]\n" + json.dumps({"schema": "other", "type": "join"}).encode() + b"\n")
        m._feed(conn, b"x" * (companions.MAX_LINE_BYTES + 10))
        m._feed(conn, b"tail of the long line\n")
        m._feed(conn, (json.dumps({"schema": companions.SCHEMA, "type": "some-later-type"}) + "\n").encode())
    assert conn.bad_lines == 4 and conn.oversized == 1 and conn.endpoint in m.conns
    with m.lock:
        m._feed(conn, b"bad\n" * (companions.MAX_BAD_LINES + 1))
    assert conn.endpoint not in m.conns
    theirs.close()
    m.close("ended")
