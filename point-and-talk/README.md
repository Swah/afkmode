# 🎙️ Point and Talk (`afkmode talk`)

**Stop typing bug reports.** Press a hotkey, point at your screen and talk through what you see. Press it again when you're done. afkmode transcribes locally, grabs the frames you pointed at, and an agent turns your feedback into separate findings and, if you approve them, queue tasks.

## ✨ What you get

- 🎥 **Screen and mic recording.** FFmpeg captures your screen (GPU-accelerated when available), your microphone and the cursor position. Nothing records until you start it.
- 🧠 **Local transcription.** [faster-whisper](https://github.com/SYSTRAN/faster-whisper) runs on your GPU or CPU, so transcription never leaves your machine.
- 🖼️ **Only the frames you need.** Exact frames, ranges, contact sheets and short clips are extracted on demand, never a folder of hundreds of screenshots.
- 🔍 **Agent review and triage.** An agent reads the transcript and frames against your code and lays the findings out on a local Triage Board in your browser: a zoomed thumbnail, a short title and the proposed fix for each, with optional before/after previews. You queue, discuss or drop each one, paste your decisions back, and the agent files the approved batch and talks through only what you marked Discuss. Note that the review step sends the transcript and frames to your agent's model provider.

## ⚡ Quick install (Windows)

Prerequisites: Windows 10 or 11, a microphone, and FFmpeg (`winget install --id Gyan.FFmpeg -e`).

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core" --with "afkmode-point-and-talk[transcribe,cuda] @ git+https://github.com/Swah/afkmode#subdirectory=point-and-talk"
afkmode talk fetch-model
afkmode talk doctor
```

`fetch-model` downloads the speech model once, so transcription works offline afterwards. `doctor` checks that everything is ready. No NVIDIA GPU? Use `[transcribe]` instead of `[transcribe,cuda]`.

## 🛠️ One-time setup

```
afkmode talk setup     # creates Start-menu entries and starts the hotkey listener at sign-in
```

Use `--dry-run` to preview and `--remove` to undo. Rerun `setup` after changing hotkeys or projects, and after updating afkmode, so the running listener picks up new hotkeys such as the pause hotkey.

To enable the agent review, link the skills into your agent's skills folder (for example `~/.claude/skills/`): `afkmode talk skill-path` prints where `point-and-talk-review` is, and the `point-and-talk/skills/point-and-talk-triage` folder of the afkmode repository is the triage skill.

## 🎬 Daily use

Press your hotkey to start, talk while you point, press it again to stop. Need to break off for a conversation? Press **Ctrl+Shift+Alt+S** to pause: nothing is captured (screen, microphone, cursor, game events) until you press it again, and the badge shows `PAUSED`. Stopping while paused works too. You get one recording without the paused part. Or use the command line:

```
afkmode talk start [--project NAME]    # start recording
afkmode talk pause                     # pause the running recording, or resume it
afkmode talk stop                      # stop (transcribes if auto_process is on)
afkmode talk list                      # sessions, newest first
afkmode talk review [SESSION]          # open the agent review
```

Each session is a folder holding `recording.mkv`, `transcript.md`, `transcript.json`, `session.json` and, when captured, `mouse.csv` and `input.csv`.

## ⚙️ Basic config

Add to `profile.yml`. Hotkeys are read from the profile and machine files, and hardware settings fit best in `machine.yml`:

```yaml
projects:
  my-game: ~/code/my-game

talk:
  default_project: my-game
  hotkey: Ctrl+Alt+Shift+R           # toggles recording for the default project
  general_hotkey: Ctrl+Alt+Shift+G   # records with no project, never opens a review (default: none)
  hotkeys:
    my-game: Ctrl+Alt+Shift+M
  pause_hotkey: Ctrl+Shift+Alt+S     # pauses and resumes whatever is recording (default; null = none)
  audio:
    mic_device: default              # follows the Windows default recording device; or a name from `afkmode talk devices`
  capture:
    monitor: 0
    fps: 30
  transcription:
    model: large-v3-turbo
    language: auto                   # detected per segment, so mixed languages work; or a code such as en
  auto_process: true                 # transcribe as soon as a recording stops (default true)
  auto_review: false                 # true opens an agent review when a hotkey recording's transcript is ready (default false)
```

## 🌐 Playtests of a browser game

Testers of a hosted web game need to install nothing. Add the recorder module from [`web/`](web/README.md) to your game: after the tester agrees, it records only the game canvas, their microphone, where they point and click, and your game events. Your game uploads the result to your own storage, or the tester downloads one file. Then:

```
afkmode talk web-recorder --copy-to path/to/your-game/web     # a copy of the recorder that matches your afkmode
afkmode talk import-bundle playtest.zip --project my-game --commit 0123abcd
```

`import-bundle` checks the bundle, makes an ordinary session from it and transcribes it locally; frames, `mouse`, events, review and triage work as usual. [web/README.md](web/README.md) has the integration API, the consent text to show testers, the upload hook, the bundle format, supported browsers and measured limits.

## 🔌 Optional extras

- 📋 **Project review rules:** point `talk.review.adapter` at a markdown file with your project's conventions.
- 🎮 **Game events and plugins:** feed a JSON-lines event log (`talk.events.file`) or a Python plugin (`group: talk`) so in-game events line up with video frames. See "Extension points" in the reference below, and the "Plugins" section of [docs/architecture.md](../docs/architecture.md#plugins).
- 🤝 **Companion applications:** an application that listens on a loopback port (`talk.companions.endpoints`) is told when a recording starts, pauses and stops, records its own state for exactly that span, and hands it over at the stop: its context lines join `events.jsonl`, its files land in `participants/` with their hashes checked. Any language works. See "Companion applications" below and [docs/companion-protocol.md](docs/companion-protocol.md).

---

## Reference

Point and Talk: record your screen while you point at things and talk about what you see. You get a transcript with timestamps, frames at the moments you point (the cursor is logged next to the video), and an agent review that turns the session into separate findings, each with its own images. Press a hotkey, point and talk, press it again.

- **Recording.** FFmpeg captures the screen (Desktop Duplication with NVENC when available, GDI otherwise) and your microphone on its own track. Nothing records unless you start it. Windows only for now.
- **Transcription.** [faster-whisper](https://github.com/SYSTRAN/faster-whisper), run locally (CUDA when it works, CPU otherwise), with word timestamps, voice-activity detection and mixed-language speech. Transcription never leaves your machine. The optional review step (`afkmode talk review`, or `auto_review: true`) runs your agent CLI on the transcript and the frames it extracts, so that content goes to your agent's model provider.
- **Evidence.** Exact frames, ranges, contact sheets, short clips, one-frame glitch scans and cursor lookups on demand. No screenshots are produced in bulk.
- **Review.** The `point-and-talk-review` skill (in `skills/`) reads the transcript, pulls only the frames it needs, checks the code and your issues, and reports findings. It files issues only when you ask.
- **Triage.** The `point-and-talk-triage` skill (in `skills/`) reuses the review's findings (or runs the review first), writes them to `findings.json` and opens the Triage Board (see below). It files what you queue there as tasks, with screenshots, in the project's own repository, and discusses in chat only what you marked Discuss. It never files without your explicit decisions.

Depends only on `afkmode-core`.

### Install

```
afkmode install talk
```

This runs `uv tool install` with the tool added to `afkmode-core`. Add the speech-to-text libraries as an extra, and the CUDA runtime if you have an NVIDIA GPU:

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core" --with "afkmode-point-and-talk[transcribe,cuda] @ git+https://github.com/Swah/afkmode#subdirectory=point-and-talk"
```

Extras: `transcribe` (faster-whisper, PyAV below 16, numpy), `cuda` (cuBLAS and cuDNN wheels, about 2 GB). Without `transcribe` everything works except transcription.

Prerequisites: Windows 10 or 11, FFmpeg and FFprobe on PATH (`winget install --id Gyan.FFmpeg -e`), a microphone. `afkmode talk fetch-model` downloads the model once so transcription works offline afterwards. `afkmode talk doctor` checks FFmpeg, the capture filter, NVENC, the microphone, the sessions folder, faster-whisper and CUDA.

On other platforms the package imports and the analysis commands that only need an existing recording (`import`, `process`, `frames`, `sheet`, `mouse`, ...) work; recording, hotkeys, the overlay and `setup` say they are not supported yet.

### Setup

```
afkmode talk setup --dry-run     # list what would be created
afkmode talk setup               # create it and start the hotkey listener
afkmode talk setup --remove      # delete what setup created and stop the listener
```

Setup creates Start-menu entries (`Point and Talk - ...`) that toggle a recording by clicking, and a Startup-folder entry that runs `afkmode-talk-hotkeys`, the resident listener (no console window), at every sign-in. The hotkeys belong to the listener. `--remove` deletes only shortcuts whose name starts with `Point and Talk`; other shortcuts are never touched. Rerun setup after changing hotkeys or projects.

Link the review skill into your agent's skills folder once: `afkmode talk skill-path` prints where it is, for example `~/.claude/skills/point-and-talk-review`.

The triage skill installs the same way. Link or copy the `point-and-talk/skills/point-and-talk-triage` folder of the afkmode repository into your agent's skills folder, for example `~/.claude/skills/point-and-talk-triage`. It needs the review skill installed as well. To file tasks it reads `Repository` from the project's `queue:` settings (see `queue/README.md`); without one it only reports.

### Use

```
afkmode talk start [--project NAME]    # or press the hotkey
afkmode talk pause                     # pause, or resume; or press talk.pause_hotkey
afkmode talk stop
afkmode talk list                      # sessions, newest first
afkmode talk review [SESSION]          # open the agent review
afkmode talk context SESSION -t 01:12  # what the application reported about a moment (Extension points)
```

### Pause and resume

`talk.pause_hotkey` (default **Ctrl+Shift+Alt+S**) or `afkmode talk pause` pauses the running recording, whatever its project, and the same key resumes it. A press when nothing is recording does nothing. Holding the key toggles once. A press while a recording is starting, stopping, or still pausing or resuming gets the short "busy" blip and is ignored. The recording hotkey, `afkmode talk stop` or the Start-menu toggle stop a paused recording normally. It is joined, transcribed and reviewed once, like any other.

Pausing is a real pause, not a mute. FFmpeg finishes its file and the cursor and input loggers stop polling, so nothing from the pause is captured or written, not even to a temporary file. Resuming records a new segment with the same monitor, microphones and encoder (with `mic_device: default`, the microphone Windows records from now). When the recording stops, the segments are joined into one `recording.mkv` without the paused time, and the usual files follow: `transcript.md`, frames and clips, `mouse.csv`, `input.csv` and `events.jsonl`, all on that joined timeline. Game events from a pause are dropped. A fraction of a second after each pause press (FFmpeg's last frames) may still be in the recording. The badge shows `PAUSED` with the time recorded so far, in its own colour, and says on its second line that nothing is recording. Two tones sound on pause (falling) and on resume (rising).

Switching headsets needs no setting with `mic_device: default`: each recording starts on the device Windows records from, and when that default changes while recording (you turn another headset on, or unplug the one in use) the recording moves to the new device by itself, silently. It is a pause and an immediate resume: one to two seconds around the switch (FFmpeg starting again) are not recorded, and `session.json` lists it under `pauses` with `reason: mic_switch`. A named `mic_device` that is not connected no longer stops the recording: the Windows default is recorded instead and a message says so.

`session.json` → `recording.pauses` lists when each pause started and ended. `recording.active_intervals` maps each recorded wall-clock span to the recording's clock: `{start_unix, end_unix, offset_s}`, where `offset_s` is the clock at `start_unix` (subtract `timeline.file_start` for the file timeline). If the join fails, or the recorder dies mid-session, the segments stay in the session's `segments/` folder and `afkmode talk process` joins them first.

The pause hotkey never takes a recording hotkey's key: if they are the same, the listener reports the conflict and leaves pause unbound. `afkmode talk hotkeys --list` shows it. Rerun `afkmode talk setup` after changing it, so the listener restarts with the new key.

### Review keyboard and gamepad input

```text
afkmode talk input SESSION -t 46:20 --window 3
afkmode talk input SESSION --from 46:15 --to 46:30 --device gamepad
afkmode talk frames SESSION -t 46:20 --mark-input
afkmode talk sheet SESSION --around 46:20 --mark-input
```

`input` reports transitions, when each hold started and ended, and controls held at the requested time. The optional device filter also accepts `keyboard`. Frame captions use the decoded frame's timestamp. Windows polls at up to 120 Hz, so very short taps can be missed. XInput slots are named `gamepad0` through `gamepad3`. The log stores button, D-pad and trigger edges and changes between eight stick directions and center. A pause, keyboard focus loss or controller disconnect can end an observed hold. A control still held when observation resumes can register a new down edge. Overlapping masked letters retain their edges, but their individual hold lengths are unknown.

### Privacy

On Windows, `talk.capture.log_input` defaults to `true` and writes `input.csv` locally while the recording is active. `log_keys: game` allows arrows, WASD (each displayed as `key`), Space, Enter, Escape, Tab, Shift, Ctrl, Alt, function keys and number keys. `log_keys: all` also records the names of letter keys and other common keys. The logger reads key states and stores key names and timing. It never reads typed text or the clipboard. When `capture.window_title` is set, keyboard capture requires the named window to be in the foreground. Without a window title, the keyboard policy applies across the desktop during the recording.

Set `log_keys: "off"` to keep gamepad logging and disable keyboard logging, or `log_input: false` to disable both. Key names and timing can still reveal what someone did. Keep the input log private and check any captions or review excerpts before sharing them.

### Triage Board

```text
afkmode talk thumb SESSION --id F1 -t 01:12.4 [--crop W:H:X:Y] [--center X:Y] [--zoom 3]
afkmode talk triage-page [SESSION] [--no-open]
```

The triage agent writes its findings to `findings.json` in the session folder: an ID, a two-to-four-word title, the section (`discuss`, `queue` or `no_action`), kind, size, priority, the quote and its time, the proposed fix in plain words, optional options, cause, existing issue and dependencies, and images. The triage skill's `PROCEDURE.md` documents every field. `thumb` makes a finding's images in the session's `triage/` folder: a zoomed crop centred on the logged cursor (or `--center`) for the thumbnail, and the full frame with the cursor ringed. Without a cursor log or a centre the thumbnail is the whole frame.

`triage-page` checks `findings.json`, lists every problem it finds, and writes `triage.html` next to it, then opens it in your default browser (`--no-open` skips that). The page is generated by Python's standard library, needs no server or network, and loads only images inside the session folder. It shows:

- **Needs discussion**: a card per item with its thumbnails, quote, proposed fix, clickable options and a note box. Items start as Discuss.
- **Ready to queue**: one row per item with its thumbnail, title, proposed fix and tags. Items start as Queue. Click a row for the quote and full frame. Moving an item to Discuss or Drop, or clicking Note, opens a note box.
- **Duplicates / no action**: collapsed. Items start as Drop.

Click a thumbnail or a **Fix preview** badge to open it full size, with **Screenshot (Before)**, **Fix Preview (After)** and **Side-by-Side** tabs. Picking an option never changes an item's Queue, Discuss or Drop setting. The browser keeps your choices if you reload the page. The footer counts the decisions. **Copy triage decisions** copies one line of JSON (IDs per decision, chosen options and your notes) to paste into the agent's chat. It also shows the line in case the clipboard is unavailable.

### File an issue with evidence

Issue filing needs the latest patched GitHub CLI (at least 2.106.1). On Windows run `winget upgrade --id GitHub.cli --exact`, or install the current version from the [GitHub CLI releases](https://github.com/cli/cli/releases). If needed, sign in with `gh auth login --hostname github.com --web` using an account with push access to the private project repository. OAuth from the GitHub CLI login supports uploads. Some token types can read and file issues but lack attachment access. `afkmode talk doctor` reports attachment CLI support as an optional check.

Put a caption and local image reference under `## Reference images` in the draft, for example `![00:42 Offset hit target](./target.jpg)`. Repeat `--attach` for the selected files. Give each finding its own state path, kept with the local draft.

```text
afkmode talk file-issue --repo owner/project --title "Fix the hit target" --body-file draft.md --attach target.jpg --state finding.json
```

Resume with the same draft and state path if the result is unclear. The state and the issue's marker let the command recover an issue number after an interrupted creation and recover verified uploads after a partial edit. Inspect the issue before retrying unresolved uploads with `--retry-missing`. For queue tasks, add `agent:ready` after verifying evidence. Update any copied review and triage skills from this checkout or replace them with links. The old `publish-evidence` command has been removed.

### Migrate existing evidence links

Start with a dry run against a fresh checkout of the project default branch. Keep the state file private and outside the repository. The dry run inventories open and closed issues, pull request bodies, issue comments, pull request review comments, release bodies and matching tracked files. No assets are downloaded at this stage.

```text
afkmode talk migrate-evidence --repo owner/project --checkout ../project --state evidence-inventory.json
```

Review the inventory. Create an empty issue titled `Point and Talk evidence migration` in the same private repository, then rerun the command with `--apply <issue-number>`. Apply pins the source branch SHA, downloads only referenced media, records the old-to-new URL mapping, and updates only the relevant body fields. Keep the staging issue and state file so a retry can recover existing uploads. Reconcile failures in the staging issue before using `--retry-missing`. Use the same state file and issue number when resuming.

Use a new dry run to verify the result. Open representative issues and comments as an authorized viewer to verify inline media. Resolve directory links and other manual references, including tracked reports, draft packets, wikis, discussions, cross-repository links and commit-pinned URLs. Approve cleanup separately only after the inventory is clear and access is verified. Branch deletion can leave historical objects in GitHub storage. The migration command leaves the branch and history intact.

Other commands mirror what the review needs: `status`, `pause`, `process`, `import` (a video from any screen recorder), `import-bundle` (a [web recorder](web/README.md) bundle), `web-recorder`, `show`, `latest`, `frames`, `range`, `sheet`, `mouse`, `input`, `glitches`, `clip`, `thumb`, `triage-page`, `file-issue`, `migrate-evidence`, `devices`, `fetch-model`, `hotkeys [--stop|--status|--list]`, `doctor`, `setup`, `skill-path`. Run `afkmode talk COMMAND -h`. `afkmode-talk` is the same command as a standalone script.

A session is a folder in `talk.sessions_dir` with `recording.mkv`, `transcript.md` and `transcript.json`, `session.json` (project, branch, commit, build, settings, plugin metadata) and any captured `mouse.csv`, `input.csv`, `events.jsonl` and `artifacts/`, and after a triage `findings.json`, `triage.html` and `triage/`. Lookups use seconds on the recording file's timeline, which leaves out paused time.

### Configuration

Settings live in the `talk` section of the afkmode configuration (profile, project config, machine overrides; see `afkmode config --section talk`). Defaults are in `src/afkmode_talk/defaults.yml`. Projects come from the afkmode registry (`projects:` in the profile or machine file); there is no private project file.

```yaml
# profile.yml (per user)
projects:
  my-game: ~/code/my-game
talk:
  sessions_dir: ~/Videos/afkmode          # default: <your videos folder>/afkmode
  default_project: my-game                # what the main hotkey records
  hotkey: Ctrl+Alt+Shift+R                # modifiers plus A-Z, 0-9 or F1-F24
  general_hotkey: Ctrl+Alt+Shift+G        # records with no project; never opens a review
  hotkeys:                                # one hotkey per project
    my-game: Ctrl+Alt+Shift+M
    other-app: Ctrl+Alt+Shift+O
  pause_hotkey: Ctrl+Shift+Alt+S          # pause/resume the running recording; null = none
  audio:
    mic_device: default                   # the Windows default recording device, followed; a name from `afkmode talk devices`; null = first listed
    system_device: null                   # optional loopback device, recorded as audio track 2
  capture:
    monitor: 0                            # or "cursor" (the screen the pointer is on); window_title: "My Game" (GDI capture), region: [x, y, w, h]
    fps: 30
    log_mouse: true                       # cursor position and clicks to mouse.csv
    log_input: true                       # keyboard and gamepad transitions to input.csv
    log_keys: game                        # game masks WASD, all includes letter names, "off" disables keys
    encoder: auto                         # auto = h264_nvenc when available, else libx264
    quality: 23
  transcription:
    model: large-v3-turbo                 # or a smaller model, or a local model folder
    models_dir: null                      # keeps the model and Hugging Face caches in one place
    language: auto                        # auto handles mixed languages; or a language code
    device: auto                          # auto, cuda or cpu
    initial_prompt: null                  # vocabulary hint: names used in your project
  auto_process: true                      # transcribe when a recording stops
  auto_review: true                       # open a review when a hotkey recording's transcript is ready (default false)
  review:
    command: [claude, --name, "Review {session_id}", --, "{prompt}"]   # argv; the default
    model: null                           # {model} in the command; also used to probe accounts
    accounts:                             # tried in order; empty = the CLI's default login
      - {name: first, config_dir: null}
      - {name: second, config_dir: ~/.claude-second}
    adapter: "{project_root}/docs/talk-review.md"   # project-specific review instructions
  events:
    file: "{project_root}/logs/events.jsonl"        # game event log, see below
  companions:
    endpoints: ["127.0.0.1:47631"]        # applications that record beside each recording; empty = off
    finalize_timeout_s: 20                # how long a stop waits for them to hand over
    intake: move                          # move | copy | reference
    max_gb: 8
    allow_requests: [mark]                # add stop, pause to let them stop or pause the recording
  sounds: true
  open_folder: true
  overlay: true
  overlay_position: top-right             # top-left, bottom-right, bottom-left
  overlay_mic: true                       # show the microphone being recorded on the badge
```

Review command placeholders: `{session_id}`, `{session_dir}`, `{project_root}`, `{model}`, `{adapter}` and `{prompt}` (the built-in prompt that invokes the skill). The review runs in the project's checkout. With several `accounts`, a tiny probe request picks the first one that is not at its usage limit or signed out. Environment overrides: `AFKMODE_TALK_SESSIONS_DIR`, `AFKMODE_TALK_MODEL`, `AFKMODE_TALK_DEVICE`.

Hotkeys are read by the listener at start-up from the profile and machine files. Put them there, not in a project's config.

### Extension points

Plugins are listed under `plugins:` in a profile or project config, as `path/to/file.py:callable` (relative to the project root) or `module:callable`, with `group: talk` to load them only here. The callable receives the resolved afkmode configuration and returns an object (or a dict) with any of these hooks; all are optional:

```python
# .afkmode/talk_plugin.py
def make(config):                       # entry: ".afkmode/talk_plugin.py:make"
    class Plugin:
        def session_start(self, context):
            return {"build": "1.4.2", "scene": "level_3", "seed": 1234}      # stored in session.json "extra"

        def collect_events(self, context):
            return [{"t": 1767225605.2, "event": "level_start"}]              # optional extra event source

        def session_end(self, context):
            return [context["project_root"] / "logs" / "game.log"]            # copied to <session>/artifacts/
    return Plugin()
```

```yaml
plugins:
  - {entry: ".afkmode/talk_plugin.py:make", group: talk}
```

`context` is a dict with `session_id`, `session_dir`, `project` (name), `project_root`, `config` (the talk settings), `started_at_unix` and, at the end, `ended_at_unix` and `active_intervals_unix` (the `[start, end]` spans actually recorded; pauses are the gaps). Files that `session_end` returns are copied as they are, so a plugin that collects logs should leave out lines from those gaps itself. A failing plugin never fails a recording; its error is stored in `session.json` under `plugin_errors`.

**Game events.** The recorder stores the recording's start and end wall-clock times. When it ends, the events from `talk.events.file` (a JSON-lines file; `{project_root}` is allowed) and from any plugin's `collect_events` are filtered to that window and written to `events.jsonl` in the session folder. Each event needs a timestamp in `t` (also accepted: `time`, `timestamp`, `ts`): unix seconds, or ISO 8601 (a time without a zone is local time). Each kept line gains `offset_s` (seconds since the recording started) and `video_s` (the same moment on the video's timeline, which is what transcript times and `frames` use), so an event lines up with a frame. Events from a pause are dropped, and both times leave out paused time.

**Context lines.** A few optional fields of an event line have a meaning, so an application can say what was true at a moment, not only what happened. Everything else passes through untouched, and a line without them stays a plain event.

```jsonl
{"t": 1797260520.42, "kind": "state", "key": "screen", "value": "checkout.payment", "label": "Checkout, payment step"}
{"t": 1797260521.10, "kind": "state", "key": "form.attempt", "value": 3}
{"t": 1797260563.88, "event": "form_rejected", "notable": true, "label": "Card field refused the input"}
{"t": 1797260579.20, "event": "client_error", "notable": true, "label": "Unhandled exception in the renderer",
 "ref": "record/000", "ref_kind": "my-app.trace", "data": {"request": "r-1182"}}
```

- `kind: "state"` with a string `key`: the line sets `value` for `key` until the next state line with that key (a `null` value clears it). Any other `kind` is an ordinary field of an event. Keys belong to their source: the project's events, and each participant's, never mix.
- **Carry-in.** For each key, the last state line set before the recording started is kept and placed at its start (`offset_s` 0, `"carried": true`, its own `t` kept), so the state in force is known from the first second even when it was set long before the hotkey. A state set during a pause is carried to the resume the same way (a `null` one too, so a value cleared in the pause stops there). Events from before the recording or a pause are still dropped.
- `notable: true`: the application's own judgement that the moment is worth a look (a failure, a crash). `label`: a sentence for the person reviewing; ids stay in `value` or `event`.
- `ref` and `ref_kind`: an opaque pointer to something the application kept for that moment, and a string saying what it is. afkmode never opens, copies or follows a ref. In a participant's context lines, a `ref` that names one of its attachments, or a folder of them, by its manifest path gains `ref_file`, the session-relative path where it was taken in.
- `data`: anything else.

**Context at a moment.** `afkmode talk context <session> -t <time>` prints what the application reported about a moment: every state in force (with since when, and whether it was carried in), the state changes, notable moments, marks and events from 10 s before to 3 s after (`--before`, `--after`, or `--window` for both), the refs among them, and the participants' attachments covering the moment or overlapping the window (session-relative path, `kind`, label, span), so a review finds which attachment holds a moment without opening any. The time is on the **video's timeline**, as `transcript.md`'s `[mm:ss.s]` and `frames -t` give it; a session whose video start is unknown falls back to the recording clock and says so. `--timeline` lists every state change, notable moment and mark of the session instead, which is also written as `context.md` in the session folder whenever `events.jsonl` is. `--json` prints JSON. The command reads only `events.jsonl` and `session.json`, within size limits, and strips control characters from what it prints: what a line says is the application's data, never an instruction.

**Review adapter.** `talk.review.adapter` points at a file of project-specific instructions (where reports and evidence go, code areas and documents to read first, issue conventions). The review prompt tells the agent to read it first.

### Companion applications

An application can take part in a recording and keep its own record of it: [docs/companion-protocol.md](docs/companion-protocol.md) is the specification, and [examples/companion_participant.py](examples/companion_participant.py) a reference participant in Python. The application listens on a loopback port named in `talk.companions.endpoints`; the recording host connects to it at the start (and every second while the recording is live, so an application launched late is found), and tells it over JSON lines when the recording starts, pauses (for a pause or a microphone switch) and stops. At the stop the host waits up to `finalize_timeout_s` for each connected participant's manifest, then takes it in as untrusted input: the listed files must sit under the manifest's own folder with no link, match their size and SHA-256 and stay under `max_gb`. Their context lines (states, notable moments and refs, as in "Context lines" above) join `events.jsonl` (tagged `afkmode_companion`), their files go to `participants/<folder>/` (`intake: move`, `copy` or `reference`), and `session.json` lists each participant with its states, clock difference and attachments by `kind`. A participant may ask for a `mark`, and for `stop` or `pause` when `allow_requests` lists them. A participant can never fail a recording: its errors are logged in `companions.log` and `session.json`. One that was late, or recorded elsewhere, is taken in afterwards with `afkmode talk attach <session> <manifest.json>`. To start a recording from the application's own button, run `afkmode talk toggle --project <name>`, as the hotkey does.

### Platform backends

Screen capture (ddagrab/NVENC and gdigrab FFmpeg arguments), global hotkeys (`RegisterHotKey`), the overlay, notifications and sounds, and shortcuts sit behind small interfaces in `afkmode_talk/platform/`. Only Windows backends are implemented; elsewhere they raise a clear "not supported yet" error.

### Develop

```
uv venv --python 3.10 && uv pip install -e ../core -e ".[transcribe]" pytest
python -m pytest tests -q
```

The one test checks that screenshots are filed only into a private repository.
