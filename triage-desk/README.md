# 🗂️ Triage Desk (`afkmode desk`)

Decide a set of items (playtest issues, review findings, bug reports) **one at a time on a local page**: each item
whole, with its frames, the items it may repeat, an agent's suggestion and, when there is one, the recording to find
the exact frame. Your choices are saved on every change to one decisions file an agent then acts on.

The Desk is one server, one stable contract and any number of **desks** (UX variants) you can try side by side. Your
project exports a **triage set** (JSON); the Desk serves it; your project applies the decisions to its own records.
Nothing leaves your machine: the server listens on 127.0.0.1 only.

The Desk is an **alternative you choose**. Point and Talk recordings are triaged on the
[Triage Board](../point-and-talk/README.md#triage-board) by default.

## ⚡ Quick start

```
afkmode install talk desk                                     # name every afkmode tool you use: install replaces the set
afkmode desk check examples/my-game-session/set.json          # check a set against the contract
afkmode desk serve examples/my-game-session/set.json          # serve it on a free port and open the page
afkmode desk report examples/my-game-session/set.json         # your choices, as Markdown for the agent
afkmode desk list                                             # the desks available
```

The example (in [`examples/my-game-session/`](examples/my-game-session/)) is invented: two issues of a game called
`my-game`, placeholder frames, no recording.

## 📋 Commands

| Command | What it does |
|---|---|
| `afkmode desk serve SET [--ui NAME\|FOLDER] [--port N] [--no-open] [--decisions PATH]` | Serves the set with a desk (default `classic`, or `desk.ui` in config). `--port 0` (the default) picks a free port; a port already in use is refused. Prints the set's id, the address, the desk and its process id. |
| `afkmode desk report SET` | The decisions as Markdown, grouped by verdict, with notes, flags, overrides and chosen frames. |
| `afkmode desk check SET` | Every problem with a set, then warnings (missing frames, unknown keys). |
| `afkmode desk list` | The desks shipped, with their version and description. |
| `afkmode desk contract` | The contract a set and its decisions follow ([docs/contract.md](docs/contract.md)). |
| `afkmode desk skill-path` | The folder of the `triage-desk` agent skill. |

## 🧩 How it fits

1. **Your project exports a set**: `set.json` with its items, fields, vocabularies (verdicts, flags, notes), link rules
   and frames, as [docs/contract.md](docs/contract.md) describes. Paths are relative to the set's folder.
2. **The Desk serves it** and writes `decisions.json` beside it (or where the set says) on every change, stamping the
   desk and version that made each change. It reads the set again on every page load, so a re-export shows on reload.
3. **Your project applies it**: reads the decisions file and updates its records, files issues, queues tasks. The
   Desk never does that part.

A recording is optional: a Point and Talk session (found through afkmode-point-and-talk when installed) or any video
file. With FFmpeg on PATH, the page plays a preview made once in the background and grabs full-size frames from the
original into the set's frames folder.

## 🎨 Desks

| Desk | What it is |
|---|---|
| `classic` | One item at a time: a filterable list, the item whole with its frames and recording, a decision panel and keyboard shortcuts (verdict keys from the set, `j k n s`, frame stepping). |

A new UX is a new folder; see [docs/writing-a-desk.md](docs/writing-a-desk.md).

## 🤖 For agents

The [`triage-desk` skill](skills/triage-desk/SKILL.md) prepares a set (or asks the project's tool to), starts the
Desk, hands the owner the address, reads the report and stops the server.

**Triage Desk or `point-and-talk-triage`?** `point-and-talk-triage` is the default for a recording; use the Desk only
when the owner asks for it. The Point and Talk triage skill turns one recording's findings into queue
tasks, with a static Triage Board whose choices are pasted back into chat. The Desk is for any set of items, from any
source, decided on a live page and saved to a file the project applies itself; it files nothing.

## 🔒 Safety

Loopback only; an exclusive port; requests must name this server as their host; other origins cannot read or write;
writes must be JSON; frames, desk files and every path in the set are confined to their folders (only a video may be
outside, and only when the set says `allow_outside`).
