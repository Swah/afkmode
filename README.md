# 🛋️ afkmode

**Take yourself out of the loop.** Point at your screen and talk to turn feedback into GitHub issues, then let Claude Code and Codex turn them into checked commits while you're away.

https://github.com/user-attachments/assets/1d130b25-316d-44b7-8baa-648155ac19f4

## Philosophy

You shouldn't spend your time typing up detailed prompts or babysitting agents. Just point, talk through what needs to change, and walk away. Set the rules once so agents can make routine calls and recover from mistakes on their own. A minor question shouldn't stop the whole flow. Guardrails protect your work and keep parallel tasks moving, leaving only the real decisions waiting for when you're back.

We build afkmode the same way (see [AGENTS.md](AGENTS.md)).

## ✨ What it fixes

- 🛑 **Agents stop to ask.** The agent makes reasonable choices and keeps going, recording important decisions for later. Only consequential choices outside its existing authorization need your verdict.
- 🧱 **One failure halts the batch.** Each task runs in its own git worktree. A failed task gets a fix round, then is parked with its work and logs while the other tasks keep running.
- ✅ **Broken work reaches main.** Your project's checks run when an agent stops and again before anything is published, fast-forwards included.
- 🔐 **Permission prompts stall the agent.** Permission recovery steers it toward a simpler command instead of waiting for you.
- 🔀 **Juggling several accounts.** The queue tracks each account's usage and picks the one with capacity to spare.
- 🎙️ **Feedback is slow to write up.** With Point and Talk, you point at the screen and talk. afkmode turns the recording into separate findings, each with its own frames.
- 🎚️ **You can't judge a fix from a description.** The Triage Board pictures each proposed fix. When timing, an amount or a gesture matters, it can include a playable preview: adjust the sliders, and your numbers go into the task.
- 👀 **You lose track of what's running.** A Kanban board per repository shows what is queued, being worked on, waiting for you and done, across the queue and the Claude, Codex and Antigravity app threads linked to its cards.

## 👀 See it

These examples come from a game built with afkmode.

**Decide by looking.** The Triage Board shows each finding with pictures of the possible fixes. Queue it, discuss it or drop it.

![The Triage Board: a finding with a picture of the problem, two pictured fixes, a Play preview button and Queue, Discuss and Drop](docs/images/triage-board.png)

**Adjust the fix before it is built.** Play the preview and move the sliders. The numbers you choose go into the task.

![A playable preview: sliders change how long the area picture takes to fly into the Map button, its size and the bounce](docs/images/triage-preview.gif)

**Follow the work.** The Kanban board shows what is queued, in progress, waiting for you and done.

![The Kanban board with its five lanes: Backlog, Queued, Working, Waiting for you and Done](docs/images/kanban-board.png)

## 🧰 Tools

Use any of them on their own. All are in development.

| Tool | What it does | Docs |
|---|---|---|
| 🤖 **Task queue** | Turns `[agent-task]` issues into checked commits on your branch: one worktree per task, with account selection, fix rounds and crash recovery. | [queue/README.md](queue/README.md) |
| 📊 **Kanban board** | The queue's local dashboard, one board per repository. Queue or close issues, message a running queue agent, start a thread in the Claude, Codex or Antigravity app, read full logs and check each account's usage. Open it with `START_AGENT_QUEUE.cmd /dashboard`. | [queue/README.md](queue/README.md#dashboard) |
| 🔍 **Project checks** | Runs your project's rules on what an agent changed. Existing problems are debt and don't block; new ones do. | [check/README.md](check/README.md) |
| 🪝 **Session hooks** | Runs those checks when an agent stops, and steers it past permission prompts. Works in Claude Code and Codex. | [hooks/README.md](hooks/README.md) |
| 🎙️ **Point and Talk** | Records your screen while you point, draw and talk, then reviews the session as findings and turns the ones you approve into tasks. | [point-and-talk/README.md](point-and-talk/README.md) |
| 🎚️ **Triage Board** | Where you review a Point and Talk session: queue, discuss or drop each finding, compare pictured options, play with adjustable previews, set the difficulty and dictate notes. It can also be a private claude.ai page, so you can triage from your phone. | [point-and-talk/README.md](point-and-talk/README.md#triage-board) |
| 🗂️ **Triage Desk** | An alternative to the Triage Board: a local page where you decide a set of items one at a time, with their frames, related items, an agent's suggestion and the recording; your choices go to one file your project applies. | [triage-desk/README.md](triage-desk/README.md) |
| 🧭 **Backlog discovery** | An agent skill you invoke now and then: it reads one project's notes, TODOs, agent sessions, issues and commits and suggests forgotten work, ranked, with sources. It never files or queues anything by itself. | [skills/backlog-discovery/README.md](skills/backlog-discovery/README.md) |
| 📌 **Start issue** | A skill for Claude Code and Antigravity: `/start-issue <what you want>` files the issue, shows that thread as working on it on the queue's board, and does the work there. | [skills/start-issue/SKILL.md](skills/start-issue/SKILL.md) |
| 🎮 **Godot pack** | Ready-made checks for Godot projects, such as missing resources and script parse errors, and a code map that lets agents explore without grepping. | [packs/godot/README.md](packs/godot/README.md) |
| 🧩 **Core** | The shared `afkmode` command, layered config and project registry. | [core/README.md](core/README.md) |

## ⚡ Quick install

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"
afkmode install hooks check
```

> 🪟 Windows first: Python 3.10+ for the tools; the queue and recording are Windows only.

## ⚙️ Where settings live

Settings come in layers, and later layers win: the tools' defaults, then your profile, then the project, then this machine. Run `afkmode config --explain` to see which files were read.

| Layer | File | Where | What goes in it |
|---|---|---|---|
| 👤 **Profile** | `profile.yml` | `%APPDATA%\afkmode\`, or the path in `AFKMODE_PROFILE` (a private repo works well) | Your personal settings: `projects:` (name to folder), the queue's accounts, `GitHubUser` and `Engine.Pin`, and Point and Talk hotkeys and default project. |
| 💻 **Machine** | `machine.yml` | `%APPDATA%\afkmode\` | This computer only: `queue.Engine.Checkout` (your clone of this repository), and Point and Talk's microphone, monitor and folders. |
| 📦 **Project** | `.afkmode/config.yml` | Committed in each project | Shared by everyone on the project: `check:` rules, `hooks:`, the `queue:` section (`Repository`, `DefaultBranch`, `Project`, `Gates`, `TrustedAuthors`), `talk.review.adapter` and `plugins:`. See [`examples/`](examples/). |
| 🔧 **Local** | `.afkmode/local.yml` | In the project, git-ignored | This machine's overrides for one project, such as a local engine path. |

Some files are generated or copied rather than written by hand:

- 🪝 **Hooks:** `afkmode hooks install --project <path>` adds afkmode's entries to the project's `.claude/settings.json` and `.codex/hooks.json`, and leaves your other hooks alone.
- 🤖 **Queue launchers:** copy `START_AGENT_QUEUE.cmd`, `STOP_AGENT_QUEUE.cmd` and `Use-QueueEngine.ps1` from [`queue/templates/`](queue/templates/) into the project's `tools/queue/`. Each computer also needs the `afkmode` command and `queue.Engine.Checkout` in `machine.yml` (see [Setting up a machine](queue/README.md#-setting-up-a-machine)). Optionally add `tools/queue/queue.hooks.ps1` (project hooks) and a task prompt file named by `Project.PromptFile`.
- 🎙️ **Point and Talk:** `afkmode talk setup` creates the hotkey listener and Start-menu entries, and `afkmode talk doctor` checks your setup.

## 📚 Learn more

- 🏗️ [Architecture](docs/architecture.md)
- 🤝 [Contributing](CONTRIBUTING.md)
- 🔒 [Security policy](SECURITY.md)
- 📄 [License](LICENSE) (Apache-2.0)
