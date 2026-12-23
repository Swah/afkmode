# The Triage Desk contract (`afkmode.desk/1`)

The Desk is one server, this contract and any number of desks (front-ends). A project exports a **triage set**; the
Desk serves it with a desk; the owner decides; the Desk writes the **decisions file**; the project applies it to its
own records. The Desk never writes the set and never touches the project's records.

Versioning: the set's `schema` is `afkmode.desk/1` and the decisions file's `afkmode.desk.decisions/1`. A change
that an older desk or project could misread gets a new number; adding an optional field does not. Unknown top-level
keys in a set are reported by `afkmode desk check` as warnings and otherwise ignored.

`afkmode desk check <set.json>` checks a set against everything below and lists every problem.

## The triage set

One JSON file (UTF-8). **Every path in it is relative to the set's own folder and must stay inside it** (no absolute
path, no `..` that leaves it, links resolved). The one exception is `recording.video`, which may be absolute only
with `recording.allow_outside: true`.

| Key | Required | What it is |
|---|---|---|
| `schema` | yes | `"afkmode.desk/1"` |
| `id` | yes | The set's id: letters, digits, `.`, `_`, `-`, at most 64. Shown in the title and the report, stamped in the decisions file. |
| `title` | | The page's heading. Default `<id> · triage`. |
| `subtitle` | | One line under it (the session's objective, say). |
| `record` | | Where the items come from, as text (a file path in the project). The report's `- record:` line. |
| `nouns` | | `{"item": "issue", "items": "issues", "set": "session"}`: the words a desk uses. Default item / items / set. |
| `header` | | Ordered `[key, value]` pairs shown with the summary (date, build, tester...). |
| `summary` | | Markdown-ish text: the set as a whole. |
| `suggestion` | | `{"why": "..."}`: the agent's view of the whole set. |
| `report_command` | | The command the owner gives the agent to read the report. Default `afkmode desk report <set>`. |
| `verdicts` | | The choices for each item, in order (below). Default accept, reject, defer. |
| `fields` | | The items' fields a desk shows, filters by or lets the owner change (below). |
| `flags` | | Tags the owner may set on an item (below). |
| `notes` | | The free-text notes the owner may write on an item (below). Default one, `note`. |
| `notes_help` | | One line under the notes: where they go. |
| `links` | | Rules that turn text into links (below). |
| `frames` | | Where the frames are and how grabbed ones are named (below). |
| `recording` | | The video to play and grab frames from (below). |
| `decisions` | | The decisions file, relative to the set. Default `<set name>.decisions.json`. `serve --decisions PATH` overrides it. |
| `items` | yes | The items to decide, in order (below). |
| `pool` | | Other items shown in full when an item links to them (related ones, a duplicate's target): an object, id to item, without frames, related or suggestion. |

### An item

```json
{"id": "S-0003-1", "title": "The jump lands short of the ledge",
 "fields": {"type": "feel", "area": "controls", "severity": "major", "status": "new"},
 "sections": [{"label": "Tester's words", "text": "I keep falling at 01:12...", "quote": true},
              {"label": "Interpretation", "text": "The jump's height dropped; see F1-jump.png and #12."}],
 "frames": [{"file": "F1-jump.png"}, {"file": "F1-landing.png", "aside": "same finding, not named in the text"}],
 "related": [{"id": "G-0007", "why": "similar words (0.41)"}],
 "suggestion": {"verdict": "duplicate", "target": "G-0007", "fields": {"severity": "minor"}, "why": "..."},
 "group": "S-0003", "where": "sessions/S-0003/notes.md"}
```

- `id` (safe characters, unique) and `title` are required.
- `fields`: text values by field id; the item's own values, which the owner may override in the decision.
- `sections`: the text, in parts, each with an optional `label`; `quote: true` marks the person's own words (shown
  apart, and its times are the first moments offered on the recording). `body` (one text) may stand instead.
  Text is plain with `` `code` ``, `**bold**`, `[label](https://...)`, paragraphs on blank lines, and the link rules.
- `frames`: image file names (no folder) in `frames.dir`, in order; `aside` dims one and says why it is shown.
- `related`: ids (in `items` or `pool`) with why each is related.
- `suggestion`: the agent's proposal (never a decision): a verdict id, a `target` for a verdict that takes one,
  field values, and why.
- `group`, `where`: where the item comes from (shown for pool items).

### Verdicts

```json
{"id": "duplicate", "label": "Duplicate", "key": "u", "help": "Link to an earlier issue.", "color": "#c4a5ff",
 "heading": "Duplicates", "note_required": false,
 "target": {"label": "Duplicate of", "placeholder": "G-0007", "report": "duplicate of", "required": true, "upper": true}}
```

`key` is one lower-case letter for a keyboard shortcut; `heading` names the verdict's group in the report (default the
label); `target` makes the verdict ask for an item id (`upper` upper-cases what is typed); `note_required` asks a desk
to want a note with it (a desk may enforce it; the server does not).

### Fields

```json
{"id": "severity", "label": "Severity", "values": ["major", "minor"], "edit": true, "filter": true,
 "filter_sort": false, "list": 2, "chip": "bare", "links": false, "strong": ["major"]}
```

`values` is the vocabulary; `edit` lets the owner change it (only fields with values); `filter` offers it as a filter
(`filter_sort` sorts the options); `list` shows it on the item's row in the list, ordered by the number; `chip`
shows it with the item: `bare` (the value alone), `labelled` (`label · value`, only when set), `card` (a card of its
own, for a longer text); `links` applies the link rules to it; `strong` values are highlighted.

### Flags and notes

```json
"flags": [{"id": "agent work", "label": "Agent work", "help": "Leave unchecked to direct this yourself.", "primary": true},
          {"id": "quick win"}],
"notes": [{"id": "note", "label": "For the record", "placeholder": "...", "report": "note (into the record)"}]
```

A `primary` flag is shown large and marked on the list. A note's `report` is its label in the report.

### Links

```json
"links": [{"pattern": "(?<![\\w/])G-\\d{4}", "item": true},
          {"pattern": "(?<![\\w/])#(\\d+)\\b", "url": "https://example.com/my-game/issues/$1"}]
```

A regular expression in the common subset of Python and JavaScript, applied to the raw text (before escaping).
`item: true` links to the item of that id (in the set or the pool); `url` is an `http(s)` address where `$1`...`$9`
are the groups, URL-encoded. The first match wins where two overlap.

### Frames

```json
"frames": {"dir": "frames", "grab_name": "{item}-{mm}-{ss}.jpg", "pick": "Keep", "pick_help": "...",
           "report": "frames", "caption_placeholder": "Caption"}
```

`dir` holds every frame (default `frames`) and receives the grabbed ones. `grab_name` names a grabbed frame from the
tokens `{item}`, `{mm}` (minutes, two digits), `{ss}` (seconds, `05.2f`) and `{t}` (seconds, three decimals); only
these are replaced and the result must be a plain `.jpg`, `.jpeg`, `.png`, `.webp` or `.gif` name. Frames grabbed
since the set was written are listed with their item (matched by the same template). `pick` labels the box that
keeps a frame in the decision, `report` names the kept frames in the report.

### Recording

```json
"recording": {"talk_session": "2026-01-05_101500_my-game", "crop": "auto", "preview": "preview.mp4"}
"recording": {"video": "capture.mp4", "crop": "1280:720:0:0"}
```

`talk_session` is a Point and Talk session id, found through afkmode-point-and-talk when it is installed (its
configured sessions folder); `video` is a video file (`.mkv`, `.mp4`, `.mov`, `.webm`, `.avi`) relative to the set, or
absolute with `allow_outside: true`. `crop` is FFmpeg's `W:H:X:Y`, or `auto` / empty: the crop the session's review
used most (none for a plain video). `preview` is where the seekable preview is written once (default `preview.mp4`
beside the set); an existing one is reused. Times in the text (`mm:ss.s`) are on the video's clock. Without FFmpeg,
the video or Point and Talk, the desk has no player and the rest works.

## The decisions file (`afkmode.desk.decisions/1`)

Written by the Desk alone, atomically (a temporary file, then a rename), after every change.

```json
{"schema": "afkmode.desk.decisions/1", "set": "S-0003", "done": false, "general": "", "updated": "2026-01-05T10:31:02",
 "decisions": {
   "S-0003-1": {"verdict": "duplicate", "target": "G-0007", "fields": {"severity": "minor"},
                "notes": {"note": "...", "agent": "..."}, "flags": ["agent work"],
                "frames": [{"file": "F1-jump.png", "caption": "01:12 the landing"}],
                "by": {"desk": "classic", "version": "1"}, "at": "2026-01-05T10:30:55"}},
 "writers": {"classic@1": {"first": "2026-01-05T10:20:00", "last": "2026-01-05T10:31:02", "changes": 14}}}
```

- A decision holds only what the owner set; empty values are dropped and an empty decision is removed. `fields`
  holds only overrides of the item's own values (a desk sends an override only when it differs).
- `by` is the desk and its version that last changed the decision, `at` when; `writers` counts every change by
  desk, so UX variants tried side by side can be compared from the file. Both are stamped by the server from the
  desk it serves, never taken from the page.
- `done` is the owner saying the triage is finished; `general` a note on the whole set.
- A file whose `set` is another id is refused.

## The server API

`afkmode desk serve <set.json> [--ui NAME|FOLDER] [--port N] [--no-open] [--decisions PATH]` listens on `127.0.0.1`
only, on port `N` (0, the default, picks a free one). A port already in use is refused with an error (an exclusive
bind; on Windows `SO_EXCLUSIVEADDRUSE`). It prints one line: the set's id, the address actually served, the desk, its
process id and the decisions file.

Every request must carry `Host: 127.0.0.1:<port>` or `localhost:<port>`; a request with an `Origin` other than the
server's, or (for the API, frames and media) a `Sec-Fetch-Site` other than `same-origin` or `none`, is refused (403).
A POST must be `Content-Type: application/json` and at most 1 MiB. No CORS headers are ever sent.

| Method, path | Payload | Answer |
|---|---|---|
| `GET /`, `GET /<file>` | | The desk's `index.html` and its own files (`.html .css .js .mjs .json .svg .png .jpg .webp .ico .woff2`), inside the desk's folder only. |
| `GET /api/data` | | `{"set": <the set, checked and normalised, grabbed frames added>, "decisions": <the decisions file>, "desk": {"name", "version"}, "tool": <Desk version>, "recording": <as /api/recording>}`. The set is read again on every request, so a project re-exporting it (a reworked item) shows on reload. A set that no longer checks gives 500 with `problems`. |
| `GET /api/recording` | | `{"state": "none|building|ready|failed", "error", "note" (a warning that does not stop the player), "progress" (0–1), "duration" (s), "session", "crop", "url"}` |
| `GET /media/preview.mp4` | | The preview, with byte ranges, once `ready`. |
| `GET /frames/<name>` | | A frame from `frames.dir`: a plain image file name only. |
| `GET /api/frames` | | `{item id: [frames]}`, grabbed frames included. |
| `GET /api/report` | | The report, `text/markdown` (as `afkmode desk report`). |
| `POST /api/decision` | `{"id": <item id>, "decision": {verdict, target, fields, notes, flags, frames}}` | Replaces the item's decision, checked against the set's vocabularies (400 with `error` otherwise); an empty one removes it. `{"ok": true, "updated"}` |
| `POST /api/general` | `{"general": "..."}` | `{"ok": true, "updated"}` |
| `POST /api/done` | `{"done": true, "general"?: "..."}` | `{"ok": true, "updated"}` |
| `POST /api/grab` | `{"id": <item id>, "t": <seconds on the video's clock>}` | Grabs the frame from the original video (full size, 1920 wide, cropped like the preview) into `frames.dir` as `grab_name`; `{"ok": true, "file"}` or `{"ok": false, "error"}`. It does not add it to the decision: the desk does. |

## The report

`afkmode desk report <set.json>` (and `GET /api/report`): Markdown for the agent that acts on the decisions.

```
# Triage of <id>

- record: <record>                       (when the set has one)
- saved: <updated or never>; marked done | NOT marked done
- decided: <n> of <items>

## General notes                          (when written)

## <verdict heading> (<count>)            (per verdict, in the set's order, then "Not decided")

- **<id>** <title>
  - <target.report> <target>
  - <field>: <item's value> -> <override>
  - <note.report>: <text>
  - <frames.report>: <file> | <caption>; ...
  - flags: <flag>, ...
```

## What the Desk does not do

It does not write the set, apply decisions to the project's records, file anything or talk to any service. The
project reads the decisions file and applies it its own way.
