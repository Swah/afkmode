"""Point and Talk on a Steam Deck: send a Godot game there over the home network, and bring back what it recorded.

Three parts, all in ``point-and-talk/deck`` or here:

- ``point_and_talk.gd`` runs inside the game: it starts and stops a recording, shows it, lets a finger point at things,
  and logs the input and what the game was doing (``afkmode talk deck recorder --copy-to``);
- ``deck_recorder.py`` runs on the Deck as a user service and captures the screen and the microphone while the game asks;
- this module runs on the PC. ``send`` copies the build and installs the service, ``fetch`` packs each new recording as a
  session bundle (``web/README.md``) and imports it.

It uses the ssh, the rsync and the pairing key of Valve's SteamOS Devkit Client. Nothing goes to Steam's servers.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

from . import DECK_DIR, bundle, livestate, media, sessions

SERVICE = "afkmode-talk-recorder"

# Runs on the Deck: keeps deck_recorder.py waiting for the game, also after a restart.
INSTALL = r"""
set -e
export XDG_RUNTIME_DIR=/run/user/$(id -u)
home=~/.local/share/SERVICE
mkdir -p $home ~/.config/systemd/user
cat > $home/deck_recorder.py <<'END_OF_RECORDER'
RECORDER
END_OF_RECORDER
cat > ~/.config/systemd/user/SERVICE.service <<END_OF_UNIT
[Unit]
Description=Records the screen and microphone for Point and Talk when a game asks

[Service]
ExecStart=/usr/bin/python3 $home/deck_recorder.py
Restart=on-failure
KillMode=mixed
TimeoutStopSec=30

[Install]
WantedBy=default.target
END_OF_UNIT
systemctl --user daemon-reload
systemctl --user enable --quiet SERVICE.service
systemctl --user restart SERVICE.service
python3 $home/deck_recorder.py --check
"""

# Runs on the Deck: the recordings of one game. A game that is not from the store gets its app number from
# shortcuts.vdf; Steam names its own recordings <kind>_<app>_<date>_<time>.
LOOK = r"""
import json, pathlib, struct
steam = pathlib.Path.home() / '.local/share/Steam'
apps = set()
for vdf in steam.glob('userdata/*/config/shortcuts.vdf'):
    for entry in vdf.read_bytes().split(b'\x02appid\x00')[1:]:
        if GAME.encode() in entry:
            apps.add(struct.unpack('<I', entry[:4])[0])
talks = [str(capture.parent) for app in apps for capture in (steam / 'steamapps/compatdata' / str(app)).glob(
    'pfx/drive_c/users/*/AppData/Roaming/Godot/app_userdata/*/talk/*/capture.json')]
names = ['_%d_' % n for app in apps for n in (app, app << 32 | 0x02000000)]
videos = []
for mpd in steam.glob('userdata/*/gamerecordings/**/session.mpd'):
    parts = list(mpd.parent.glob('chunk-stream*.m4s'))
    if parts and any(name in str(mpd) for name in names):
        videos.append((max(p.stat().st_mtime for p in parts), str(mpd.parent)))
print(json.dumps({'talks': sorted(talks, key=lambda t: t.rsplit('/', 1)[1]), 'videos': [v for _, v in sorted(videos)]}))
"""


def deck_dir() -> Path:
    """Folder of the game script and the Deck-side recorder: the packaged copy, or the repository's ``deck`` folder."""
    for folder in (DECK_DIR, Path(__file__).resolve().parents[2] / "deck"):
        if (folder / "point_and_talk.gd").is_file():
            return folder
    raise FileNotFoundError("The Steam Deck recorder was not found in this installation.")


def _client() -> Path:
    """The Devkit Client's windows-client folder, in whichever Steam library it was installed."""
    if sys.platform != "win32":
        raise RuntimeError("the Steam Deck commands work from Windows only for now")
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as key:
            steam = Path(winreg.QueryValueEx(key, "SteamPath")[0])
        libraries = (steam / "steamapps/libraryfolders.vdf").read_text(encoding="utf-8")
    except OSError:
        raise RuntimeError("Steam was not found on this PC") from None
    for path in re.findall(r'"path"\s+"([^"]+)"', libraries):
        client = Path(path.replace("\\\\", "\\")) / "steamapps/common/SteamOSDevkitClient/windows-client"
        if (client / "cygroot/bin/rsync.exe").is_file():
            return client
    raise RuntimeError("SteamOS Devkit Client is not installed. Open steam://install/943760")


def _cygwin(path: Path) -> str:
    """A Windows path as the client's rsync and ssh write it."""
    path = Path(path).resolve()
    return f"/cygdrive/{path.drive[0].lower()}/" + "/".join(path.parts[1:])


class Deck:
    """The paired Deck: runs scripts on it and copies folders either way."""

    def __init__(self, host: str):
        self.client = _client()
        key = Path(os.environ["LOCALAPPDATA"]) / "steamos-devkit/steamos-devkit/devkit_rsa"
        if not key.is_file():
            raise RuntimeError("this PC is not paired with a Deck: open SteamOS Devkit Client and click Register")
        known = livestate.default_path().with_name("deck_known_hosts")
        known.parent.mkdir(parents=True, exist_ok=True)
        self.tools = self.client / "cygroot/bin"
        self.target = f"deck@{host}"
        self.options = ["-i", _cygwin(key), "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                        "-o", f"UserKnownHostsFile={_cygwin(known)}", "-o", "StrictHostKeyChecking=accept-new"]

    def run(self, script: str, shell: str = "bash -s") -> str:
        # The script goes through stdin, so nothing in it needs quoting for Windows.
        result = subprocess.run([str(self.tools / "ssh.exe"), *self.options, self.target, shell],
                                input=script.encode(), stdout=subprocess.PIPE)
        if result.returncode == 255:  # ssh's own failures; anything else comes from the script
            raise RuntimeError("the Deck refused or did not answer. Is it on, awake and paired? "
                               "If its name is not found, pass --host with its IP address")
        if result.returncode:
            raise RuntimeError(f"a command failed on the Deck (exit {result.returncode})")
        return result.stdout.decode().strip()

    def send(self, source: Path, destination: str, *extra: str) -> None:
        self._rsync(_cygwin(source) + "/", f"{self.target}:{destination}/",
                    "--chmod=Du=rwx,Dgo=rx,Fu=rwx,Fog=rx", *extra)

    def fetch(self, source: str, destination: Path) -> None:
        # rsync quotes the path for the other side itself.
        destination.mkdir(parents=True, exist_ok=True)
        self._rsync(f"{self.target}:{source}/", _cygwin(destination) + "/")

    def _rsync(self, source: str, destination: str, *extra: str) -> None:
        ssh = shlex.join([_cygwin(self.tools / "ssh.exe"), *self.options])
        result = subprocess.run([str(self.tools / "rsync.exe"), "-avz", *extra, "-e", ssh, source, destination])
        if result.returncode:
            raise RuntimeError(f"the copy failed (exit {result.returncode}). "
                               "Run it again: it resumes with what is missing")


def send(deck: Deck, folder: Path, game_id: str, exe: str, build: str = "", game_args: str = "", echo=print) -> None:
    """Copy a Windows build to the Deck, install the recorder there and add the game to its library."""
    if not re.fullmatch(r"[A-Za-z0-9_-]+", game_id):
        raise ValueError(f"--id must be letters, digits, - or _, not {game_id!r}")
    program = folder / exe
    if not program.is_file():
        raise FileNotFoundError(f"{program} does not exist")
    deck.send(deck.client / "devkit-utils", "devkit-utils")
    home = json.loads(deck.run(f"python3 ~/devkit-utils/steamos-prepare-upload --gameid {game_id}"))["directory"]
    # --delete only touches the game's own folder; saves live in Proton's.
    deck.send(folder, home, "--delete", "--delete-delay")
    if deck.run(f"sha256sum {shlex.quote(home + '/' + exe)}").split()[0] != _sha256(program):
        raise RuntimeError("the copy on the Deck differs from the local build. Run it again")

    recorder = (deck_dir() / "deck_recorder.py").read_text(encoding="utf-8")
    check = json.loads(deck.run(INSTALL.replace("SERVICE", SERVICE).replace("RECORDER\n", recorder, 1)))

    argv = [exe, "--", *shlex.split(game_args), f"--talk={build}" if build else "--talk"]
    parms = {"gameid": game_id, "directory": home, "argv": argv, "env": {}, "force_appid": "", "lepton_args": "",
             "settings": {"steam_play": "1", "steam_play_debug": "0", "compat_tool": "proton-stable"}}
    answer = json.loads(deck.run("python3 ~/devkit-utils/steam-client-create-shortcut --parms "
                                 + shlex.quote(json.dumps(parms))))
    if "error" in answer:
        raise RuntimeError(f"copied, but Steam on the Deck did not register it: {answer['error']}")
    echo(f'On the Deck: Library > Non-Steam > "Devkit Game: {game_id}".')
    if check["why"]:
        echo(f"Point and Talk cannot record on this Deck: {check['why']}.")
    else:
        echo("Point and Talk: hold both sticks in for 3 seconds to start recording, and again to stop. "
             "While it records, touch the screen to point at things.")


def fetch(deck: Deck, game_id: str, cfg: dict, project: str | None, note: str | None = None, latest: bool = False,
          echo=print) -> list[Path]:
    """Import the recordings of the game that are not sessions yet, or only the newest one. Nothing is deleted on the Deck."""
    root = Path(cfg["sessions_dir"])
    have = {((sessions.read_json(s / "session.json", {}) or {}).get("source") or {}).get("bundle_session_id")
            for s in sessions.all_sessions(root)}
    talks = _look(deck, game_id)["talks"]  # oldest first
    new = [path for path in (talks[-1:] if latest else talks) if path.rsplit("/", 1)[1] not in have]
    made = []
    for path in new:
        name = path.rsplit("/", 1)[1]
        echo(f"Copying {name}...")
        folder = root / "deck" / name
        deck.fetch(path, folder)
        made.append(bundle.import_bundle(pack(folder), cfg, project=project, note=note, echo=echo))
        shutil.rmtree(folder, ignore_errors=True)  # the session has its own copy, the Deck the original
    return made


def fetch_steam_video(deck: Deck, game_id: str, cfg: dict) -> Path:
    """The newest recording that Steam itself made of the game, as one video file."""
    videos = _look(deck, game_id)["videos"]
    if not videos:
        raise RuntimeError(f'Steam has no recording of "Devkit Game: {game_id}". Turn on Steam > Settings > '
                           "Game Recording on the Deck, with the microphone")
    folder = Path(cfg["sessions_dir"]) / "deck" / videos[-1].rsplit("/", 1)[1]
    deck.fetch(videos[-1], folder)
    # Steam keeps picture and sound as DASH pieces: each stream is its header, then its chunks.
    streams = []
    for header in sorted(folder.glob("init-stream*.m4s")):
        number = header.stem.removeprefix("init-stream")
        chunks = sorted(folder.glob(f"chunk-stream{number}-*.m4s"), key=lambda p: int(p.stem.rsplit("-", 1)[1]))
        if chunks:
            streams.append(folder / f"stream{number}.mp4")
            with streams[-1].open("wb") as out:
                for piece in [header, *chunks]:
                    with piece.open("rb") as source:
                        shutil.copyfileobj(source, out)
    if not streams:
        raise RuntimeError(f"no video in {folder}")
    video = folder.with_name(folder.name + ".mp4")
    media.run([media.tool("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y",
               *(part for stream in streams for part in ("-i", str(stream))),
               *(part for index in range(len(streams)) for part in ("-map", str(index))), "-c", "copy", str(video)],
              timeout=600)
    shutil.rmtree(folder, ignore_errors=True)
    return video


def _look(deck: Deck, game_id: str) -> dict:
    return json.loads(deck.run(f"GAME = {game_id!r}\n{LOOK}", "python3 -"))


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as data:
        while block := data.read(1 << 20):
            digest.update(block)
    return digest.hexdigest()


def pack(folder: Path) -> Path:
    """Turn a fetched recording into a session bundle, in place: the manifest and its parts."""
    game = json.loads((folder / "game.json").read_text(encoding="utf-8"))
    capture = json.loads((folder / "capture.json").read_text(encoding="utf-8"))
    # The importer reads Matroska under this name; it copies the streams as they are.
    names = {"video.mkv": ("media", "media/s001-000001.webm"), "pointer.jsonl": ("pointer", "pointer/000001.jsonl"),
             "events.jsonl": ("events", "events/000001.jsonl"), "input.csv": ("input", "input/000001.csv")}
    packed = folder / "bundle"
    parts, tracks = [], {"pointer": [], "events": [], "input": []}
    for name, (kind, path) in names.items():
        source, target = folder / name, packed / path
        if not source.is_file() or not source.stat().st_size:
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        os.replace(source, target)
        parts.append({"path": path, "kind": kind, "bytes": target.stat().st_size, "sha256": _sha256(target)})
        if kind in tracks:
            tracks[kind].append(path)
    began, ended = capture["began"], capture["ended"]
    commit, _, changed = str(game["build"]).partition("+")

    def iso(t: float) -> str:
        return datetime.fromtimestamp(t, timezone.utc).isoformat()

    manifest = {
        "format": bundle.FORMAT, "version": 1, "session_id": game["id"],
        "recorder": {"name": bundle.DECK, "version": "1"},
        "started_at": iso(began), "started_at_unix": began, "ended_at": iso(ended), "ended_at_unix": ended,
        "duration_s": round(ended - began, 3), "interrupted": False,
        # Pressing both sticks in is the player's own choice to record, on their own Deck.
        "consent": {"accepted": True, "input": True},
        "build": {"commit": commit or None, "dirty": bool(changed) if commit else None}, "input": {"key_policy": "game"},
        "media": {"mime_type": "video/webm", "width": game["width"], "height": game["height"], "microphone": True},
        "segments": [{"index": 1, "t0_unix": began, "end_unix": ended, "last_data_unix": ended, "has_audio": True,
                      "parts": ["media/s001-000001.webm"]}],
        "pauses": [], "tracks": tracks, "parts": parts, "errors": [],
    }
    (packed / bundle.MANIFEST).write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    return packed
