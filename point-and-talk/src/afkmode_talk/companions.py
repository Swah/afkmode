"""The recorder's side of the companion protocol (``docs/companion-protocol.md``): applications that record their
own state for exactly the span of a recording, told over a loopback socket.

The recording host makes one ``Manager`` when ``talk.companions.endpoints`` is not empty. It runs a small thread
that connects to each endpoint (and again every second while the session is live), sends ``hello`` and the
current ``state``, pings, answers requests and remembers each participant's join, statuses, clock and
``finalized`` manifest. The host's main thread tells it every state change and, at the stop, waits for the
participants and takes in their manifests (``participants.py``).

Everything here is best effort: no error raised by a socket, a line or a participant ever reaches the host. The
thread never writes ``session.json`` or ``status.json`` (the host's main thread owns them); it logs to
``companions.log`` in the session folder, and the host writes ``report()`` into ``session.json``.
"""

from __future__ import annotations

import ipaddress
import json
import re
import selectors
import socket
import threading
import time
import traceback
from pathlib import Path

from . import __version__

SCHEMA = "afkmode.talk.companion/1"
MAX_LINE_BYTES = 64 * 1024
CONNECT_TIMEOUT_S = 0.3          # a refused loopback connect can otherwise take seconds on Windows
SEND_TIMEOUT_S = 1.0
RETRY_S = 1.0
PING_S = 2.0
MAX_BAD_LINES = 50
CLOCK_WARN_S = 0.5
MAX_HISTORY = 200
MAX_MARKS = 1000
LOG_FILE = "companions.log"

LIVE = ("starting", "recording", "paused")
CLOSED = ("ended", "interrupted", "discarded")
STATES = LIVE + ("stopping",) + CLOSED
PARTICIPANT_STATES = ("joined", "recording", "paused", "finalizing", "failed", "declined")
REQUEST_GATES = {"mark": "mark", "stop": "stop", "pause": "pause", "resume": "pause"}
ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")

DEFAULTS = {"endpoints": [], "finalize_timeout_s": 20.0, "intake": "move", "max_gb": 8.0, "allow_requests": ["mark"]}
INTAKE_MODES = ("move", "copy", "reference")


def settings(cfg: dict) -> dict:
    """``talk.companions`` with defaults filled in and types made safe (a bad value falls back to its default)."""
    raw = cfg.get("companions") if isinstance(cfg, dict) else None
    raw = raw if isinstance(raw, dict) else {}
    out = dict(DEFAULTS)
    eps = raw.get("endpoints")
    if isinstance(eps, str):
        eps = [eps]
    out["endpoints"] = [str(e) for e in eps] if isinstance(eps, list) else []
    for key in ("finalize_timeout_s", "max_gb"):
        try:
            value = float(raw.get(key, DEFAULTS[key]))
            out[key] = value if value >= 0 else DEFAULTS[key]
        except (TypeError, ValueError):
            pass
    intake = str(raw.get("intake") or DEFAULTS["intake"]).strip().lower()
    out["intake"] = intake if intake in INTAKE_MODES else DEFAULTS["intake"]
    allow = raw.get("allow_requests", DEFAULTS["allow_requests"])
    out["allow_requests"] = sorted({str(a).strip().lower() for a in allow} & set(REQUEST_GATES.values())) \
        if isinstance(allow, list) else list(DEFAULTS["allow_requests"])
    return out


def enabled(cfg: dict) -> bool:
    return bool(settings(cfg)["endpoints"])


def parse_endpoint(text: str) -> tuple[str, int]:
    """(host, port) for a loopback endpoint; ValueError for anything else (a routable address is never used)."""
    text = str(text).strip()
    m = re.fullmatch(r"\[([0-9A-Fa-f:]+)\]:(\d{1,5})|([^:\s]+):(\d{1,5})", text)
    if not m:
        raise ValueError(f"endpoint {text!r} is not HOST:PORT")
    host = m.group(1) or m.group(3)
    port = int(m.group(2) or m.group(4))
    if not 0 < port < 65536:
        raise ValueError(f"endpoint {text!r}: port out of range")
    if host.lower() == "localhost":
        host = "127.0.0.1"
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        raise ValueError(f"endpoint {text!r}: only loopback addresses are allowed") from None
    if not ip.is_loopback:
        raise ValueError(f"endpoint {text!r}: only loopback addresses are allowed")
    return str(ip), port


def message(kind: str, **fields) -> bytes:
    return (json.dumps({"schema": SCHEMA, "type": kind, **fields}, ensure_ascii=False, separators=(",", ":"))
            + "\n").encode("utf-8")


def _short(value, limit: int = 200) -> str | None:
    if value is None:
        return None
    text = str(value)
    return text if len(text) <= limit else text[: limit - 1] + "…"


def _build(value) -> dict | None:
    if not isinstance(value, dict):
        return None
    out = {}
    for k, v in list(value.items())[:16]:
        if isinstance(v, (str, int, float, bool)) or v is None:
            out[_short(k, 64)] = _short(v, 200) if isinstance(v, str) else v
    return out or None


class _Conn:
    """One connection to one endpoint; at most one participant."""

    def __init__(self, endpoint: str, sock: socket.socket, now: float):
        self.endpoint = endpoint
        self.sock = sock
        self.buf = bytearray()
        self.discarding = False
        self.bad_lines = 0
        self.oversized = 0
        self.sent_seq = 0
        self.last_ping = 0.0
        self.pings: dict[int, float] = {}
        self.record: dict | None = None
        self.connected_at = now


class Manager:
    """Connections to the participants of one session. Every public method is safe to call from the host thread."""

    def __init__(self, session: Path, cfg: dict, project: str | None = None, clock=time.time):
        self.session = Path(session)
        self.s = settings(cfg)
        self.project = project
        self.clock = clock
        self.lock = threading.RLock()
        self.changed = threading.Condition(self.lock)
        self.seq = 0
        self.state = "starting"
        self.reason: str | None = None
        self.t0: float | None = None
        self.state_since = clock()
        self.intervals: list[dict] = []
        self.marks: list[dict] = []
        self.errors: list[str] = []
        self.records: dict[str, dict] = {}       # participant id -> record (survives a reconnect)
        self.folders: set[str] = set()
        self.conns: dict[str, _Conn] = {}
        self.next_try: dict[str, float] = {}
        self.declined: set[str] = set()          # endpoints whose participant declined: not tried again
        self.endpoints: list[tuple[str, tuple[str, int]]] = []
        for text in self.s["endpoints"]:
            try:
                self.endpoints.append((text, parse_endpoint(text)))
            except ValueError as exc:
                self._error(str(exc))
        self.ping_n = 0
        self._quit = threading.Event()
        self._closed = False
        self.sel = selectors.DefaultSelector()
        self.thread = threading.Thread(target=self._run, name="talk-companions", daemon=True)
        with self.lock:
            self._bump("starting")

    # --- the host's side ---------------------------------------------------------------------------------------

    def start(self) -> "Manager":
        self.log(f"start: endpoints {[e for e, _ in self.endpoints]}, allow_requests {self.s['allow_requests']}")
        self.thread.start()
        return self

    def set_state(self, state: str, reason: str | None = None, t0: float | None = None,
                  intervals: list[dict] | None = None) -> None:
        try:
            with self.lock:
                if self._closed or self.state in CLOSED:
                    return
                if t0 is not None:
                    self.t0 = round(float(t0), 3)
                if intervals is not None:
                    self.intervals = [dict(iv) for iv in intervals]
                self._bump(state, reason)
        except Exception:
            self._error("set_state: " + traceback.format_exc(limit=2))

    def wait_finalized(self, deadline_unix: float) -> None:
        """Block until every joined, connected participant has finalized, failed or declined, or the deadline."""
        try:
            with self.lock:
                while not self._all_done():
                    left = deadline_unix - self.clock()
                    if left <= 0:
                        break
                    self.changed.wait(min(left, 0.2))
        except Exception:
            self._error("wait_finalized: " + traceback.format_exc(limit=2))

    def close(self, state: str = "interrupted", reason: str | None = None) -> None:
        """Send the closing state (once), give it a moment to go out, then close every connection. Idempotent."""
        try:
            with self.lock:
                if self._closed:
                    return
                if self.state not in CLOSED:
                    self._bump(state, reason)
                deadline = self.clock() + 1.0
                while self.thread.is_alive() and any(c.sent_seq < self.seq for c in self.conns.values()) \
                        and self.clock() < deadline:
                    self.changed.wait(0.05)
                self._closed = True
            self._quit.set()
            if self.thread.is_alive():
                self.thread.join(timeout=3)
            with self.lock:
                for conn in list(self.conns.values()):
                    self._drop(conn, "the session closed", log=False)
            self.sel.close()
            self.log(f"closed: {self.state}")
        except Exception:
            self._error("close: " + traceback.format_exc(limit=2))

    def report(self) -> tuple[list[dict], dict]:
        """(``session.json`` → ``participants``, ``session.json`` → ``companions``), as plain data."""
        with self.lock:
            out = []
            for rec in self.records.values():
                entry = {k: v for k, v in rec.items() if not k.startswith("_")}
                entry["result"] = self._result(rec)
                clock = rec.get("_clock")
                if clock:
                    entry["clock"] = {"offset_s": round(clock["offset"], 4), "rtt_s": round(clock["rtt"], 4),
                                      "samples": clock["samples"],
                                      "meaning": "participant wall clock minus the recorder's, best round trip"}
                    if abs(clock["offset"]) > CLOCK_WARN_S:
                        entry["clock"]["warning"] = (f"the participant's clock differs by {clock['offset']:+.3f} s; "
                                                     "times are not corrected")
                out.append(entry)
            summary = {"schema": SCHEMA, "endpoints": [e for e, _ in self.endpoints] or self.s["endpoints"],
                       "allow_requests": self.s["allow_requests"], "intake": self.s["intake"],
                       "finalize_timeout_s": self.s["finalize_timeout_s"], "state_at_report": self.state,
                       "marks": list(self.marks), "errors": list(self.errors)}
            return out, summary

    # --- state ---------------------------------------------------------------------------------------------------

    def _bump(self, state: str, reason: str | None = None) -> None:
        self.seq += 1
        self.state, self.reason = state, reason
        self.state_since = round(self.clock(), 3)
        self.changed.notify_all()

    def _state_message(self) -> bytes:
        return message("state", seq=self.seq, session_id=self.session.name, state=self.state, reason=self.reason,
                       t0_unix=self.t0, state_since_unix=self.state_since, sent_unix=round(self.clock(), 3),
                       intervals=self.intervals, marks=self.marks, finalize_timeout_s=self.s["finalize_timeout_s"],
                       project=self.project)

    def _done(self, rec: dict) -> bool:
        return rec["finalized"] or not rec["_connected"] or (rec.get("state") in ("failed", "declined"))

    def _all_done(self) -> bool:
        return all(self._done(r) for r in self.records.values())

    def _result(self, rec: dict) -> str:
        if rec["finalized"]:
            return "finalized" if rec.get("manifest") else "no_manifest"
        if rec.get("state") in ("failed", "declined"):
            return rec["state"]
        return "late" if rec["_connected"] else "dropped"

    # --- the thread ----------------------------------------------------------------------------------------------

    def _run(self) -> None:
        while not self._quit.is_set():
            try:
                self._step()
            except Exception:
                self._error("loop: " + traceback.format_exc(limit=3))
                self._quit.wait(0.2)

    def _step(self) -> None:
        now = self.clock()
        with self.lock:
            live = self.state in LIVE
        if live:
            for text, addr in self.endpoints:
                if text not in self.conns and text not in self.declined and now >= self.next_try.get(text, 0.0):
                    self.next_try[text] = now + RETRY_S
                    self._connect(text, addr)
        with self.lock:
            for conn in list(self.conns.values()):
                if conn.sent_seq < self.seq:
                    if self._send(conn, self._state_message()):
                        conn.sent_seq = self.seq
                        self.changed.notify_all()
                if conn.endpoint in self.conns and now - conn.last_ping >= PING_S:
                    self.ping_n += 1
                    conn.pings[self.ping_n] = now
                    if len(conn.pings) > 16:
                        conn.pings.pop(min(conn.pings))
                    conn.last_ping = now
                    self._send(conn, message("ping", n=self.ping_n, sent_unix=round(now, 3)))
            has_conns = bool(self.sel.get_map())
        if not has_conns:
            self._quit.wait(0.1)
            return
        for key, _ in self.sel.select(timeout=0.1):
            conn = key.data
            try:
                data = conn.sock.recv(65536)
            except (BlockingIOError, InterruptedError, socket.timeout):
                continue
            except OSError as exc:
                with self.lock:
                    self._drop(conn, f"read failed: {exc}")
                continue
            with self.lock:
                if not data:
                    self._drop(conn, "the participant closed the connection")
                else:
                    self._feed(conn, data)

    def _connect(self, text: str, addr: tuple[str, int]) -> None:
        try:
            sock = socket.create_connection(addr, timeout=CONNECT_TIMEOUT_S)
        except OSError:
            return                                       # nobody listening: try again in a second
        try:
            sock.settimeout(SEND_TIMEOUT_S)
            conn = _Conn(text, sock, self.clock())
            with self.lock:
                self.conns[text] = conn
                self.sel.register(sock, selectors.EVENT_READ, conn)
                hello = message("hello", recorder="afkmode-talk", recorder_version=__version__,
                                session_id=self.session.name, project=self.project, endpoint=text,
                                allow_requests=self.s["allow_requests"], max_line_bytes=MAX_LINE_BYTES,
                                ping_interval_s=PING_S)
                if self._send(conn, hello) and self._send(conn, self._state_message()):
                    conn.sent_seq = self.seq
                self.log(f"connected to {text}")
        except Exception as exc:
            self._error(f"connect {text}: {exc}")
            try:
                sock.close()
            except OSError:
                pass

    def _send(self, conn: _Conn, data: bytes) -> bool:
        try:
            conn.sock.sendall(data)
            return True
        except OSError as exc:
            self._drop(conn, f"send failed: {exc}")
            return False

    def _drop(self, conn: _Conn, why: str, log: bool = True) -> None:
        if self.conns.get(conn.endpoint) is conn:
            del self.conns[conn.endpoint]
        try:
            self.sel.unregister(conn.sock)
        except (KeyError, ValueError, OSError):
            pass
        try:
            conn.sock.close()
        except OSError:
            pass
        rec = conn.record
        if rec is not None and rec.get("_conn") is conn:
            rec["_connected"] = False
            rec["_conn"] = None
            rec["left_at_unix"] = round(self.clock(), 3)
            if not rec["finalized"] and self.state not in CLOSED:
                rec.setdefault("errors", []).append(_short(f"connection lost before finalized: {why}", 300))
        if conn.bad_lines and rec is not None:
            rec["bad_lines"] = rec.get("bad_lines", 0) + conn.bad_lines
            rec["oversized_lines"] = rec.get("oversized_lines", 0) + conn.oversized
        if log:
            self.log(f"{conn.endpoint}: {why}")
        self.next_try[conn.endpoint] = self.clock() + RETRY_S
        self.changed.notify_all()

    # --- reading lines ---------------------------------------------------------------------------------------

    def _feed(self, conn: _Conn, data: bytes) -> None:
        conn.buf += data
        while True:
            i = conn.buf.find(b"\n")
            if i < 0:
                if len(conn.buf) >= MAX_LINE_BYTES:
                    conn.buf.clear()
                    if not conn.discarding:
                        conn.discarding = True
                        self._bad(conn, "a line longer than the limit", oversized=True)
                return
            line = bytes(conn.buf[:i])
            del conn.buf[: i + 1]
            if conn.discarding:
                conn.discarding = False                  # the rest of an oversized line
                continue
            if len(line) + 1 > MAX_LINE_BYTES:
                self._bad(conn, "a line longer than the limit", oversized=True)
                continue
            if line.strip():
                self._line(conn, line)
            if conn.endpoint not in self.conns:
                return                                   # dropped while handling the line

    def _bad(self, conn: _Conn, why: str, oversized: bool = False) -> None:
        conn.bad_lines += 1
        conn.oversized += 1 if oversized else 0
        if conn.bad_lines <= 5:
            self.log(f"{conn.endpoint}: unusable line ({why})")
        if conn.bad_lines > MAX_BAD_LINES:
            self._drop(conn, f"more than {MAX_BAD_LINES} unusable lines")

    def _line(self, conn: _Conn, line: bytes) -> None:
        try:
            msg = json.loads(line.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            self._bad(conn, "not JSON")
            return
        if not isinstance(msg, dict) or msg.get("schema") != SCHEMA or not isinstance(msg.get("type"), str):
            self._bad(conn, "not a companion message")
            return
        handler = getattr(self, "_on_" + msg["type"], None) if msg["type"] in (
            "join", "status", "pong", "request", "finalized") else None
        if handler is None:
            return                                       # unknown types are ignored
        try:
            handler(conn, msg)
        except _Bad as exc:
            self._bad(conn, str(exc))

    def _on_join(self, conn: _Conn, msg: dict) -> None:
        if conn.record is not None:
            return
        pid = msg.get("participant")
        if not isinstance(pid, str) or not ID_RE.fullmatch(pid):
            raise _Bad("join without a valid participant id")
        sid = msg.get("session_id")
        if sid is not None and sid != self.session.name:
            raise _Bad("a join for another session")
        rec = self.records.get(pid)
        if rec is not None and rec["_connected"]:
            raise _Bad("a participant with this id is already connected")
        now = round(self.clock(), 3)
        if rec is None:
            rec = {"participant": pid, "folder": self._folder(pid), "name": _short(msg.get("name"), 100),
                   "build": _build(msg.get("build")), "endpoint": conn.endpoint, "joined_at_unix": now,
                   "left_at_unix": None, "joins": 0, "state": "joined", "statuses": [], "ack_seq": None,
                   "finalized": False, "manifest": None, "finalize_error": None,
                   "requests": {"accepted": 0, "refused": 0}, "_connected": False, "_conn": None, "_clock": None}
            self.records[pid] = rec
        rec["joins"] += 1
        rec["_connected"], rec["_conn"], rec["endpoint"] = True, conn, conn.endpoint
        rec["left_at_unix"] = None
        conn.record = rec
        self.log(f"{conn.endpoint}: joined as {pid} (folder {rec['folder']})")
        self.changed.notify_all()

    def _folder(self, pid: str) -> str:
        base = re.sub(r"[^A-Za-z0-9_-]+", "-", pid).strip("-")[:40] or "participant"
        name, n = base, 2
        while name.lower() in self.folders:
            name, n = f"{base}-{n}", n + 1
        self.folders.add(name.lower())
        return name

    def _joined(self, conn: _Conn) -> dict:
        if conn.record is None:
            raise _Bad("a message before join")
        return conn.record

    def _on_status(self, conn: _Conn, msg: dict) -> None:
        rec = self._joined(conn)
        state = msg.get("state")
        if state not in PARTICIPANT_STATES:
            raise _Bad("status with an unknown state")
        ack = msg.get("ack_seq")
        if ack is not None and (isinstance(ack, bool) or not isinstance(ack, int)):
            raise _Bad("status with a malformed ack_seq")
        rec["state"] = state
        if state == "declined":
            self.declined.add(conn.endpoint)
        if ack is not None:
            rec["ack_seq"] = ack
        if len(rec["statuses"]) < MAX_HISTORY:
            rec["statuses"].append({"state": state, "ack_seq": ack, "at_unix": round(self.clock(), 3),
                                    "detail": _short(msg.get("detail"))})
        self.changed.notify_all()

    def _on_pong(self, conn: _Conn, msg: dict) -> None:
        now = self.clock()
        n, theirs = msg.get("n"), msg.get("t_unix")
        sent = conn.pings.pop(n, None) if isinstance(n, int) and not isinstance(n, bool) else None
        if sent is None or isinstance(theirs, bool) or not isinstance(theirs, (int, float)) or conn.record is None:
            return
        rtt = now - sent
        offset = float(theirs) - (sent + now) / 2
        clock = conn.record.get("_clock")
        if clock is None:
            conn.record["_clock"] = {"offset": offset, "rtt": rtt, "samples": 1}
        else:
            clock["samples"] += 1
            if rtt < clock["rtt"]:
                clock.update(offset=offset, rtt=rtt)

    def _on_request(self, conn: _Conn, msg: dict) -> None:
        n = msg.get("n")
        n = n if isinstance(n, int) and not isinstance(n, bool) else None
        name = msg.get("request")
        name = name if isinstance(name, str) else None
        rec = conn.record
        ok, error = False, None
        if rec is None:
            error = "join first"
        elif name not in REQUEST_GATES:
            error = "unknown request"
        elif REQUEST_GATES[name] not in self.s["allow_requests"]:
            error = f"{name} is not allowed by this project (talk.companions.allow_requests)"
        else:
            ok, error = self._do_request(rec, name, msg)
        if rec is not None:
            rec["requests"]["accepted" if ok else "refused"] += 1
        self.log(f"{conn.endpoint}: request {_short(name, 40)!r} {'accepted' if ok else 'refused: ' + str(error)}")
        self._send(conn, message("answer", n=n, request=_short(name, 40), ok=ok, error=error))

    def _do_request(self, rec: dict, name: str, msg: dict) -> tuple[bool, str | None]:
        if name == "mark":
            if self.state != "recording":
                return False, f"marks are taken while recording, and the session is {self.state}"
            if len(self.marks) >= MAX_MARKS:
                return False, "too many marks in this session"
            label = msg.get("label")
            self.marks.append({"t": round(self.clock(), 3), "label": _short(label) if isinstance(label, str) else None,
                               "participant": rec["participant"], "folder": rec["folder"]})
            self.seq += 1                                    # every participant learns of the mark
            self.changed.notify_all()
            return True, None
        from .recorder import PAUSE_REQUEST, STOP_REQUEST
        if name == "stop":
            if self.state not in LIVE:
                return False, f"nothing to stop ({self.state})"
            (self.session / STOP_REQUEST).write_text(f"companion {rec['participant']}", encoding="utf-8")
            return True, None
        want, need = ("pause", "recording") if name == "pause" else ("resume", "paused")
        if self.state != need:
            return False, f"the recording is {self.state}, not {need}"
        try:
            with open(self.session / PAUSE_REQUEST, "x", encoding="utf-8") as fh:
                fh.write(want)
        except FileExistsError:
            return False, "a pause or resume is already in progress"
        return True, None

    def _on_finalized(self, conn: _Conn, msg: dict) -> None:
        rec = self._joined(conn)
        manifest, error = msg.get("manifest"), msg.get("error")
        if manifest is not None and (not isinstance(manifest, str) or not manifest or len(manifest) > 4096):
            raise _Bad("finalized with a malformed manifest path")
        rec["finalized"] = True
        rec["manifest"] = manifest
        rec["finalize_error"] = _short(error, 500) if error is not None else None
        rec["finalized_at_unix"] = round(self.clock(), 3)
        self.log(f"{conn.endpoint}: finalized" + (f" with an error: {rec['finalize_error']}" if error else ""))
        self.changed.notify_all()

    # --- logging ---------------------------------------------------------------------------------------------

    def _error(self, text: str) -> None:
        with self.lock:
            if len(self.errors) < 100:
                self.errors.append(_short(text.strip(), 500))
        self.log("error: " + text.strip())

    def log(self, text: str) -> None:
        try:
            stamp = time.strftime("%H:%M:%S")
            with open(self.session / LOG_FILE, "a", encoding="utf-8") as fh:
                fh.write(f"{stamp} {text}\n")
        except OSError:
            pass


class _Bad(ValueError):
    """A message the participant sent malformed; counted as an unusable line."""

