# The companion protocol (`afkmode.talk.companion/1`)

A Point and Talk recording captures the screen, the microphone and the pointer. Some applications can record
much more about themselves: their own state, their logs, whatever they need to replay or inspect a moment later.
The companion protocol lets **any application record its own record for exactly the span of a Point and Talk
recording**, and hands that record to the session when the recording stops.

- The **recorder** is Point and Talk's recording host (the background process behind `afkmode talk start`, the
  hotkey and `afkmode talk toggle`).
- A **participant** is an application that takes part in a recording. It can be written in any language: all it
  needs is a TCP socket on the loopback interface, JSON and SHA-256.

afkmode never reads what a participant recorded. It stores it, checks its integrity, places it beside the
session, and names it to a review by a `kind` string the participant chooses. What the record means is the
application's business.

**A participant can never fail a recording, and a recording never needs a participant.** Every socket error,
timeout, malformed line or bad manifest is caught by the recorder, logged in the session's `companions.log`, and
written in `session.json`; capture, transcription and review go on.

A reference participant in Python is in [`../examples/companion_participant.py`](../examples/companion_participant.py).

## 1. Turning it on

In the project's afkmode config (`.afkmode/config.yml`), or the profile:

```yaml
talk:
  companions:
    endpoints: ["127.0.0.1:47631"]    # where an application of this project listens
    finalize_timeout_s: 20            # how long a stop waits for participants to hand over
    intake: move                      # move | copy | reference
    max_gb: 8                         # the largest hand-over taken from one participant
    allow_requests: [mark]            # requests a participant may make (section 5); add stop, pause
```

With `endpoints` empty (the default) the feature is off: the recorder opens no socket, starts no thread and
writes nothing about participants.

Every endpoint must be a loopback address (`127.0.0.1:PORT`, `localhost:PORT` or `[::1]:PORT`). Any other
address is refused, recorded as an error, and never connected to.

## 2. The connection

- **The application listens; the recorder connects.** An application lives for hours and a recording host only
  for one session, so the host is the side that comes and goes. When a session starts, the recorder connects to
  every endpoint, and while the session is live (`starting`, `recording`, `paused`) it tries again **every
  second**, so an application launched after the recording began is found within about a second. A connection
  that drops while the session is live is tried again the same way.
- **One connection is one participant in one session.** An application that runs twice in one session listens
  on two endpoints (list both, or a small range of ports) and is two participants, each with its own id and
  folder.
- **Two sessions can overlap briefly.** A recorder that is waiting for its participants after a stop no longer
  holds the machine's recording slot, so a new recording may start and connect while the previous connection is
  still open. A participant either accepts a second connection and keeps the two sessions apart, or answers the
  new one with `join`, then `status` `declined`, and closes it (a `status` before a `join` is an unusable
  line). The recorder does not connect again in that session to an endpoint whose participant declined.
- **A participant that reconnects after a drop joins under a new id.** The recorder keeps one record a
  participant id, so a second hand-over under the same id would replace the first; with a new id, what the first
  connection recorded stays, for `talk attach`.
- **Messages are JSON objects, one a line**, UTF-8, ended by `\n`. Every message carries
  `"schema": "afkmode.talk.companion/1"` and a `type`.
- **A line is at most 65 536 bytes**, newline included, in both directions. The recorder throws away a longer
  line (up to the next newline) and counts it; after 50 lines it could not use (oversized, not JSON, not an
  object, wrong `schema`, malformed fields) it closes the connection. Unknown `type`s are ignored, not counted,
  so a later minor version can add messages.
- **Both ends treat every line as untrusted.** Any local process can connect to a loopback port, so nothing in a
  message is ever used as a path to write to, by either side, and requests are gated (section 5).

## 3. Messages

### From the recorder

**`hello`**, the first line of every connection:

```json
{"schema": "afkmode.talk.companion/1", "type": "hello", "recorder": "afkmode-talk", "recorder_version": "0.1.0",
 "session_id": "2026-12-17_141502_my-app", "project": "my-app", "endpoint": "127.0.0.1:47631",
 "allow_requests": ["mark"], "max_line_bytes": 65536, "ping_interval_s": 2.0}
```

**`state`**, sent right after `hello` with the current state (a late participant needs no history) and then on
every change, with a rising `seq`:

```json
{"schema": "afkmode.talk.companion/1", "type": "state", "seq": 4,
 "session_id": "2026-12-17_141502_my-app", "state": "paused", "reason": "user",
 "t0_unix": 1797516902.412, "state_since_unix": 1797516904.900, "sent_unix": 1797516904.901,
 "intervals": [{"start_unix": 1797516902.412, "end_unix": 1797516904.900}],
 "marks": [{"t": 1797516903.2, "label": "here", "participant": "my-app-7f3a"}],
 "finalize_timeout_s": 20, "project": "my-app"}
```

| `state` | Meaning | A participant must |
|---|---|---|
| `starting` | A session is claimed; capture is not live yet (1 to 5 s before `t0_unix` is known). `t0_unix` is `null` | Join, and start recording now. `t0_unix` falls inside what it holds once `recording` arrives |
| `recording` | Live. `t0_unix` is the session's clock zero (when capture was launched), not the moment the state was sent: it is usually a second or more in the past | Record |
| `paused` | Nothing is captured. `reason` is `user` (someone pressed pause) or `device` (the recorder is switching microphones: a second or two) | Keep nothing from the pause, whatever the reason |
| `stopping` | Capture ended at `intervals[-1].end_unix` | Finish its files, trim them, write its manifest, send `finalized` |
| `ended` | The session was recorded and closed | Stop. The recorder closes the connection |
| `interrupted` | The session ended on an error; what was captured is kept | Stop, as for `ended` |
| `discarded` | The session kept no recording (capture never went live) | Stop and delete what it recorded for this session |

- `intervals` are the wall-clock spans being captured, `end_unix` `null` on the open one. A participant's record
  covers the intervals and nothing more (section 6).
- The live intervals are accurate to a fraction of a second: each starts when a capture segment was launched and
  ends when it was stopped. The intervals the session finally keeps (`session.json` →
  `recording.active_intervals`) are measured from the recorded files after the stop, and are what the recorder
  uses to place the participant's lines and attachments on the recording's timeline.
- `marks` are every mark accepted so far in the session (section 5). An accepted mark raises `seq` and sends the
  `state` again with the same `state` value: a participant acts on a change of `state` or `intervals`, never on
  the message alone.

**`ping`**, every two seconds:

```json
{"schema": "afkmode.talk.companion/1", "type": "ping", "n": 12, "sent_unix": 1797516950.100}
```

**`answer`**, to each `request` (section 5):

```json
{"schema": "afkmode.talk.companion/1", "type": "answer", "n": 7, "request": "mark", "ok": true, "error": null}
```

### From the participant

**`join`**, once, after `hello`:

```json
{"schema": "afkmode.talk.companion/1", "type": "join", "participant": "my-app-7f3a", "name": "My App",
 "session_id": "2026-12-17_141502_my-app", "build": {"version": "1.4.2", "commit": "0123abcd"}}
```

- `participant` is the participant's id: 1 to 64 characters from `A-Z a-z 0-9 . _ -`, unique per application
  run. It is stored as data; the recorder makes the participant's folder name itself.
- `session_id` is the one from `hello`. A join naming another session is refused.
- `build` is optional, an object of short strings. When the session has no build yet, the first participant's
  build becomes `session.json` → `project.build`.

**`status`**, after every `state` it acted on, and whenever its own state changes:

```json
{"schema": "afkmode.talk.companion/1", "type": "status", "ack_seq": 4, "state": "paused", "detail": null}
```

`state` is one of `joined`, `recording`, `paused`, `finalizing`, `failed`, `declined`. `ack_seq` is the `seq` of
the last `state` it acted on, so the recorder knows it followed a pause or a stop. `failed` and `declined` end its
part in the session: the recorder no longer waits for it.

**`pong`**, to each `ping`, carrying the participant's own wall clock:

```json
{"schema": "afkmode.talk.companion/1", "type": "pong", "n": 12, "t_unix": 1797516950.104}
```

**`request`** (section 5):

```json
{"schema": "afkmode.talk.companion/1", "type": "request", "request": "mark", "label": "the door opened", "n": 7}
```

**`finalized`**, once its record is complete, with the absolute path of its manifest, or an error:

```json
{"schema": "afkmode.talk.companion/1", "type": "finalized",
 "manifest": "/path/to/my-app/takes/take-0003/manifest.json", "error": null}
```

A participant may send `finalized` before the stop (the application was closed first): its manifest is taken in
at the stop like any other. With `error` set and `manifest` `null`, the participant reports that it has nothing
to hand over.

## 4. Clocks and liveness

- **The clocks are measured, not assumed.** Each `pong` carries the participant's wall clock; with the round trip
  the recorder estimates the difference between the two clocks (`participant - recorder`) to a few milliseconds,
  keeping the sample with the shortest round trip. It is written in `session.json` (`participants[].clock`) and
  flagged past half a second (another machine's or container's clock), never applied as a correction.
- **Liveness is the connection.** A stop waits only for participants that are still connected, so a dead
  application never costs the timeout. The pings keep a silent failure from passing for a quiet session.
- **For the participant, a dropped connection is the recorder gone**: it stops, finishes and trims its files to
  the intervals it knows, and keeps its manifest so the record can be taken in later with `afkmode talk attach`
  (section 7).

## 5. Requests, and starting a recording

A participant may ask the recorder for something with `request`, numbered by `n` (any integer it chooses, echoed
in the `answer`). Every request is answered, refusals too.

| `request` | Gated by | Does |
|---|---|---|
| `mark` | `mark` | While recording, records a mark at the moment the recorder receives it, with an optional `label` (at most 200 characters). Marks appear in every following `state` and, after the stop, in `events.jsonl` |
| `stop` | `stop` | Stops the recording, as `afkmode talk stop` does |
| `pause` | `pause` | Pauses a recording that is recording |
| `resume` | `pause` | Resumes a paused recording |

A request is allowed only when its gate is in `talk.companions.allow_requests` (`[mark]` by default; a project
may add `stop` and `pause`), and only from a participant that has joined. A request not allowed, unknown, or not
possible in the current state is answered with `"ok": false` and an `error` saying why. `ok: true` means the
request was accepted; the change itself arrives as a `state`.

**Starting is not a message.** Before a session no recorder is connected. An application that wants its own
button to start (or stop) a recording runs the command afkmode already has, as the hotkey does:

```text
afkmode talk toggle --project <name>
```

The session then reaches the application over its socket like any other. One press starts both records, and the
next one stops both. Where the command lives is the application's own setting.

## 6. What a participant hands over

**A participant writes in a folder of its own choosing**, never one named in a message, and gives the path of
the manifest in `finalized`. The paths a manifest lists are relative to the manifest's own folder. Two families:

- **Context lines** (`context`): JSON-lines files, one object a line, each with a timestamp in `t` (unix seconds,
  or ISO 8601; `time`, `timestamp` and `ts` are accepted too), like `talk.events.file`. They are merged into the
  session's `events.jsonl` on the recording clock. A few fields have a meaning (section 6.1): `kind: "state"`
  with `key` and `value` for what is true from that moment on, `notable`, `label`, `ref` and `ref_kind`.
- **Attachments** (`attachments`): files afkmode never opens. Each is listed with its size, its SHA-256, a `kind`
  that tells a review what it is, the wall-clock span it covers and an optional label. A folder is handed over as
  the files in it, each listed.

```json
{"schema": "afkmode.talk.companion/1", "participant": "my-app-7f3a",
 "session_id": "2026-12-17_141502_my-app",
 "context": ["context/000001.jsonl"],
 "attachments": [
   {"path": "record/000/chunk-0003.bin", "bytes": 18234112, "sha256": "<64 hex digits>",
    "kind": "my-app.state", "t0_unix": 1797516962.4, "t1_unix": 1797516992.4, "label": "Application state"}],
 "complete": true, "notes": []}
```

- `session_id` and `participant` must be the session's and the participant's own.
- A path is at most 8 parts joined by `/`, each part 1 to 128 characters from `A-Z a-z 0-9 . _ -`, not starting
  with `.` or `-`, not ending with `.`, and not a reserved device name (`CON`, `NUL`, `COM1`...). So no `..`, no
  absolute path, no drive letter, no backslash. Two paths may not differ only in case.
- `kind` is 1 to 100 characters from `A-Z a-z 0-9 . _ : -`. Prefixing it with the application's name keeps kinds
  apart.
- `t0_unix` and `t1_unix` are optional numbers, the span the attachment covers on the participant's clock.
- `complete` is `false` when the participant knows the record has holes (it crashed and rebuilt its manifest);
  `notes` are short strings for the person reviewing.

**A participant trims itself** to the intervals: what it recorded before `t0_unix`, in a pause, or after the last
`end_unix` is dropped before it finalizes. The recorder drops context lines outside the intervals too, but never
opens an attachment. **One exception: state lines.** For each state key, the participant keeps its last state
line from before `t0_unix`, and from each pause (or writes every state it holds again at `t0_unix` and at each
resume); the recorder carries them in (section 6.1).

### 6.1 The context track

Context lines are events, and a few optional fields tell a review more than what happened:

```jsonl
{"t": 1797516901.0, "kind": "state", "key": "screen", "value": "checkout.payment", "label": "Checkout, payment step"}
{"t": 1797516904.2, "kind": "state", "key": "form.attempt", "value": 3}
{"t": 1797516943.9, "event": "form_rejected", "notable": true, "label": "Card field refused the input",
 "ref": "record/000", "ref_kind": "my-app.state"}
```

- **A state** (`"kind": "state"` with a string `key`) holds `value` for `key` until the participant's next state
  line with that key; a `null` value clears it. Keys are the participant's own: two participants, or a participant
  and the project's events file, never overwrite each other's. Any other `kind` is an event's own field.
- **Carry-in.** For each key, the last state line before `t0_unix` is placed at the recording's start
  (`offset_s` 0) with `"carried": true` and its own `t`. A state line from a pause is placed at the resume the same
  way, a `null` one too. That is what answers "which step was this" when the step began before the hotkey.
- **`notable: true`** is the participant's own judgement that the moment is worth a look. **`label`** is a
  sentence for the person reviewing; ids stay in `value` or `event`.
- **`ref`** and **`ref_kind`** are opaque: afkmode never opens, copies or follows a ref. A `ref` that is the
  manifest path of one of the participant's attachments, or of a folder of them, gains `ref_file`: the
  session-relative path where it was taken in. A ref is compared as text with the checked manifest paths, never used
  as a path itself.
- **`data`**: anything else, passed through.

A participant whose own clock is not wall time (a frame counter, a position in a media file) reports it as a state
or in `data`, so its own tools can map a moment back; afkmode does not read it.

`afkmode talk context <session> -t <time>` reads the track back for a moment of the video: the states in force,
the events and notable moments around it, the marks, and the attachments covering it, by their spans (step 5
below). `--timeline` lists every state change, notable moment and mark, as `context.md` in the session folder.

### Intake

At a stop the recorder sends `stopping` and waits up to `finalize_timeout_s` for every joined, connected
participant to send `finalized` (or `status` `failed` or `declined`). One that does not is recorded as `late`;
the recording goes on to transcription either way. Then, after the recorded segments are joined and before the
project's end hooks run, it takes in every manifest it was given:

1. **The manifest is untrusted input**, as a web recorder bundle is. It must be a regular file (not a link) of
   at most 8 MiB. Only the files it lists are read. Each must be a regular file under the manifest's folder,
   reached through no link or junction. Every path is checked before any file is touched, and a manifest that
   breaks a rule, names another session or participant, or adds up to more than `max_gb` is refused whole.
2. **Each attachment's size and SHA-256 are checked.** One that does not match, or cannot be read or written (a
   file the application still holds open, a full disk), is refused alone (`refused` in its entry), and the others
   are kept. A listed file that is gone from the manifest's folder but already sits in the participant's folder
   with the right size and hash (an earlier `move` of the same manifest) counts as taken, so an intake can be run
   again.
3. **`intake: move`** (the default) moves the files into `<session>/participants/<folder>/files/<path>` (a rename
   on the same volume, a checked copy then a delete across volumes). **`copy`** leaves the application's own
   files in place. **`reference`** only checks them and records where they are. Context files are always copied
   to `<session>/participants/<folder>/context/`, and the manifest beside them.
4. The context lines are filtered to the intervals (state lines carried in, section 6.1), given `offset_s` and `video_s` like any event, tagged with
   `"afkmode_companion": "<folder>"`, and merged into `events.jsonl`. Accepted marks are added as events too
   (`"type": "mark"`).
5. Each attachment gets `offset_s` and `video_s` for its `t0_unix` (and `offset_end_s`, `video_end_s` for its
   `t1_unix`), clamped to the recorded intervals, so a review finds the attachment covering a moment without
   opening any (`afkmode talk context`).

`session.json` → `participants` then lists each participant: its id and folder, name, build, endpoint, the
statuses it sent, the last `ack_seq`, the clock difference, its requests, the result (`taken_in`, `refused`,
`late`, `dropped`, `failed`, `declined`, `no_manifest`), any errors, its context line counts, and its attachments
with their counts and bytes by `kind`. `session.json` → `companions` holds the endpoints, the recorder's own
errors and the marks.

## 7. Taking in a record afterwards

```text
afkmode talk attach <session> <manifest.json>
```

takes in a participant that was `late` or `dropped`, or one that recorded on another machine and was copied
here, after the session ended. Same checks, same layout; the participant's entry in `session.json` is replaced,
and `events.jsonl` is merged again, so running it twice changes nothing. It does not run while the session is
still recording. `--intake copy|move|reference` overrides `talk.companions.intake`.

## 8. Writing a participant

A participant, in order:

1. Listens on its loopback port for the life of the application (in development builds only, if it is a
   product), accepting a connection at any time.
2. On `hello`, sends `join`. On each `state`, acts on it and answers with `status` and its `ack_seq`. On `ping`,
   sends `pong` with its wall clock.
3. Records from `starting`, so that `t0_unix` falls inside what it holds, and keeps the wall-clock time of
   everything it records.
4. On `stopping`, or when the connection drops, trims its record to the intervals (keeping, per state key, the
   last state line before each interval: section 6.1), writes its files and the
   manifest with their sizes and SHA-256 in a folder it chose (named from its own counter or clock, never from
   the `session_id`), and sends `finalized` if it is still connected.
5. On `discarded`, deletes what it recorded for that session.

It never trusts a line: it caps the line length, ignores what it does not understand, and never takes a path
from a message.
