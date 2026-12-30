"""Records the Steam Deck's screen and microphone when the game asks (runs on the Deck).

`afkmode talk deck send` installs it there as a user service. It waits for a game with
point_and_talk.gd, which asks through `user://talk/request.json`; what this does is told back in
`helper.json`. A recording is `talk/<id>/video.mkv` with `capture.json` (when it began and ended).
It captures nothing unless the game asks, and stops when the game goes away.

python3 deck_recorder.py            # wait for the game
python3 deck_recorder.py --check    # say what it would record with
"""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import time

# Where a Godot game's `user://talk` is under Proton.
TALKS = '.local/share/Steam/steamapps/compatdata/*/pfx/drive_c/users/*/AppData/Roaming/Godot/app_userdata/*/talk'
TICK = 0.25
LOOK_EVERY = 5.0
# The game renews its request twice a second.
GAME_GONE = 5.0
# While it records, it may freeze for longer (loading a shader took 6 s) without ending the recording.
GAME_FROZEN = 20.0
STOP_SECONDS = 20
# SteamOS's GStreamer can read the screen but has no hardware encoder; its ffmpeg has the encoder
# but cannot read the screen. So one passes picture and voice, on one clock, to the other, and the
# game keeps its CPU.
SCREEN = 'pipewiresrc target-object=gamescope do-timestamp=true'
MICROPHONE = 'pulsesrc'
GRAB = ('gst-launch-1.0 -q matroskamux name=mux streamable=true ! fdsink fd=1 '
        '{screen} ! queue ! videorate ! videoconvert ! video/x-raw,format=I420,framerate=30/1 ! queue ! mux. '
        '{microphone} ! queue ! audioconvert ! audioresample ! audio/x-raw,format=S16LE,rate=48000,channels=1 ! queue ! mux.')
ENCODE = ('ffmpeg -hide_banner -nostats -y -vaapi_device /dev/dri/renderD128 -f matroska -i pipe:0 '
          '-map 0:v -map 0:a -vf format=nv12,hwupload -c:v h264_vaapi -b:v 6M -maxrate 8M -g 60 '
          '-c:a libopus -b:a 96k -flush_packets 1 -cluster_time_limit 1000 -f matroska OUT')
TRY = ('ffmpeg -hide_banner -loglevel error -vaapi_device /dev/dri/renderD128 -f lavfi -i testsrc=size=1280x800 '
       '-frames:v 1 -vf format=nv12,hwupload -c:v h264_vaapi -f null -')


def commands(screen=SCREEN, microphone=MICROPHONE):
    return GRAB.format(screen=screen, microphone=microphone).split(), ENCODE.split()


def problem():
    """Why this Deck cannot record, or None."""
    try:
        for element in ('pipewiresrc', 'pulsesrc', 'videorate', 'videoconvert', 'matroskamux'):
            if subprocess.run(['gst-inspect-1.0', '--exists', element], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
                return f'GStreamer has no {element}'
        tried = subprocess.run(TRY.split(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
    except FileNotFoundError as error:
        return f'{error.filename} is not on this Deck'
    return f'the video encoder does not work: {tried.stdout.strip()[-300:]}' if tried.returncode else None


class Capture:
    """One running recording."""

    def __init__(self, folder, grab, encode):
        self.folder = folder
        self.video = folder / 'video.mkv'
        self.lines = []
        self.began = None
        self.grab = subprocess.Popen(grab, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.process = subprocess.Popen([part.replace('OUT', str(self.video)) for part in encode], stdin=self.grab.stdout,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.grab.stdout.close()  # the encoder's now
        for pipe in (self.grab.stderr, self.process.stdout):
            threading.Thread(target=self._read, args=(pipe,), daemon=True).start()

    def _read(self, pipe):
        for line in pipe:
            line = line.decode(errors='replace').rstrip()
            self.lines.append(line)
            # Both picture and voice have arrived.
            if self.began is None and line.startswith('Output #0'):
                self.began = time.time()

    def running(self):
        return self.process.poll() is None and self.grab.poll() is None

    def recording(self):
        return self.began is not None and self.running() and self.video.is_file() and self.video.stat().st_size > 0

    def why(self):
        return next((l for l in self.lines if 'error' in l.lower()), 'the capture stopped by itself')

    def stop(self):
        """Ends the file properly and notes its times. None, or what went wrong."""
        ended = time.time()
        # The encoder ends the file by itself once nothing more comes. SteamOS's ffmpeg does not
        # stop when it is asked to by a signal.
        if self.grab.poll() is None:
            self.grab.kill()
        self.grab.wait()
        try:
            self.process.wait(STOP_SECONDS)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        (self.folder / 'capture.log').write_text('\n'.join(self.lines), encoding='utf-8')
        if self.began is None or not self.video.is_file() or not self.video.stat().st_size:
            return self.why()
        write(self.folder / 'capture.json', {'began': self.began, 'ended': ended})
        return None


def write(path, data):
    fresh = path.with_name(path.name + '.part')
    fresh.write_text(json.dumps(data), encoding='utf-8')
    os.replace(fresh, path)


def read(path):
    try:
        return json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return {}


def talk_folders():
    return [p for p in Path.home().glob(TALKS) if p.is_dir()]


def serve(why):
    folders, looked, asked = [], 0.0, {}
    capture, home, state, message, name, told = None, None, 'ready', '', '', 0.0
    kept = False

    def leave(*_):
        # Told to quit (a new version, the Deck shutting down): keep what was recorded.
        if capture is not None:
            capture.stop()
        sys.exit(0)
    signal.signal(signal.SIGTERM, leave)
    while True:
        now = time.time()
        if capture is None and now - looked > LOOK_EVERY:
            looked, folders = now, talk_folders()
        # The file is missing for an instant each time the game replaces it: its last words still count.
        asked = {f: read(f / 'request.json') or asked.get(f, {}) for f in folders}
        # The game that is alive now, if any.
        asks = {f: r for f, r in asked.items()
                if now - float(r.get('t', 0)) < (GAME_FROZEN if capture is not None and f == home else GAME_GONE)}
        if capture is not None:
            ask = asks.get(home, {})
            if not (ask.get('record') and ask.get('id') == name) or not capture.running():
                failed = not capture.running()
                message = capture.stop() or ''
                kept = not message
                state = 'error' if message or failed else 'saved'
                message = message or ('' if not failed else capture.why())
                capture, told = None, 0.0
            elif state == 'starting' and capture.recording():
                state, told = 'recording', 0.0
        elif asks:
            home, ask = max(asks.items(), key=lambda item: item[1]['t'])
            wanted = str(ask.get('id', ''))
            # A name the game made up itself: never a path to somewhere else.
            if ask.get('record') and wanted != name and re.fullmatch(r'[0-9A-Za-z-]{1,64}', wanted) and (home / wanted).is_dir():
                name, told, kept = wanted, 0.0, False
                if why:
                    state, message = 'error', why
                else:
                    state, message, capture = 'starting', '', Capture(home / wanted, *commands())
        if home in asks and now - told >= 1.0:
            told = now
            write(home / 'helper.json', {'t': now, 'state': state, 'id': name, 'message': message, 'kept': kept})
        time.sleep(TICK)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--check', action='store_true', help='only say what it would record with')
    args = parser.parse_args()
    why = problem()
    if args.check:
        print(json.dumps({'why': why}))
        return
    serve(why)


if __name__ == '__main__':
    main()
