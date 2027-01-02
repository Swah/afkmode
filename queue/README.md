# 🤖 Task queue

A local Windows watcher that turns GitHub `[agent-task]` issues into checked commits on your branch, in parallel.

> 👤 **You stay in control.** You start and stop the watcher. Agents work only in isolated git worktrees; the host owns git, GitHub labels, checks and publishing.

## 🔄 How it works

1. 📝 **You queue an issue.** Give it the `[agent-task]` title prefix, then add the `agent:ready` label last.
2. ⚙️ **The watcher claims it,** picks an account with spare quota, and runs Claude, Codex, Qwen or (opt-in) Antigravity in a fresh git worktree.
3. ✅ **The checks run, then the work publishes** atomically to your branch. If a check fails, the agent gets a fix round; if it still fails, the work is parked on a recovery branch with its logs.

## 💻 Setting up a machine

Each computer that runs the queue needs, once:

1. 🐍 **The `afkmode` command** on `PATH` (Python 3.10+ and [uv](https://docs.astral.sh/uv/)): `uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"`. Open a new console afterwards so `PATH` is refreshed. That command replaces an existing install with core alone: when you also use other afkmode tools, run `afkmode install <tools>` instead (for example `afkmode install hooks check`).
2. 📥 **A clone of this repository**, anywhere. A clone you already work in (afkmode running its own queue) is fine.
3. 📝 **`queue.Engine.Checkout`** naming that clone's root folder, in `%APPDATA%\afkmode\machine.yml` (create the file if it is missing):

   ```yaml
   queue:
     Engine:
       Checkout: D:\path\to\afkmode
   ```

4. 👤 **Your profile** (`Accounts`, `GitHubUser`, see "Key settings" below) and the project's `.afkmode/config.yml`. `afkmode config --explain` shows which files were read.

The queue never searches for the engine. When something is missing, `START_AGENT_QUEUE.cmd` stops with a message naming it (no `afkmode` command, `Engine.Checkout` unset, a folder that does not exist or is not a clone) and the file to fix.

## 📋 Daily commands

Run these from your project root with `START_AGENT_QUEUE.cmd` (copied from `queue/templates/`, see the [top README](../README.md)):

| Command | What it does |
|---|---|
| `START_AGENT_QUEUE.cmd /init` | First-time setup: creates or updates the `agent:*` and `decision:*` GitHub labels |
| `START_AGENT_QUEUE.cmd /ready` | Previews eligible tasks, pick order and dependency waits (read-only) |
| `START_AGENT_QUEUE.cmd /dry-run /once` | Previews what each slot would claim right now (claims nothing) |
| `START_AGENT_QUEUE.cmd` | ▶️ **Starts the watcher.** Add `/parallel:2` to run 2 slots (the default is 5) |
| `START_AGENT_QUEUE.cmd /status` | Shows what every slot is doing |
| `START_AGENT_QUEUE.cmd /dashboard` | Opens the [dashboard](#dashboard) in your browser: a board per project, with chat, start buttons and complete logs |
| `START_AGENT_QUEUE.cmd /stats` | [Local cost history](#local-cost-history) by model, effort and difficulty |
| `START_AGENT_QUEUE.cmd /stats /audit` | Print the [weekly queue audit](#weekly-queue-audit) locally without filing or saving anything |
| `START_AGENT_QUEUE.cmd /usage` | Shows each account's 5-hour and weekly usage |
| `START_AGENT_QUEUE.cmd /pause` and `/resume` | Keeps polling but claims nothing, and undoes that |
| `START_AGENT_QUEUE.cmd /set:parallel:4` | Changes the running watcher without a restart; also `/set:profile:<account>`, `/set:agent:<agent>`, `/set:drain:on` (see [Live settings](#live-settings)) |
| `START_AGENT_QUEUE.cmd /stop` | 🛑 Drains: running tasks finish, nothing new is claimed, then the watcher exits |
| `START_AGENT_QUEUE.cmd /at:23:30 /until:08:00 /keep-awake` | Waits until 23:30, then stops taking new work at 08:00 |
| `START_AGENT_QUEUE.cmd /stop-now` | 🚨 Stops every worker now; their work is kept on `agent-recovery/<issue>/<run>` and the tasks are parked |

> 💡 `/stop-issue:N` and `/resume-issue:N` stop and resume a single issue.

## Dashboard

Starting a parallel watcher starts the server if needed and opens **http://127.0.0.1:8765/** in your default browser, once.
`START_AGENT_QUEUE.cmd /dashboard` does the same at any time. Starting or finishing a task never opens a tab or window.
Use `/dashboard:status` to check the server and `/dashboard:stop` to stop it, including before switching engine versions.
Closing the page, stopping the server or a dashboard failure leaves workers alone. `/dashboard` also replaces a server left running by an older version.

### The board

Each repository has its own board; the tabs at the top switch between them. Active repositories, where the queue is on or one of the board's app threads is working, are green and come first.

| Lane | What is in it |
|---|---|
| **Backlog** | Open issues that are not queued: a dashed outline and *Not queued*. Also cards you put aside from *Waiting for you* |
| **Queued** | Tasks the queue takes by itself, in priority order |
| **Working** | An agent is on it, tagged *Queue*, *Claude app*, *Codex app* or *Antigravity app*. A Claude or Antigravity thread stays here after its turn while its subagents or workflows still run, or while it waits for queue tasks with `wait.js` (note: *Waiting on the queue: #1404, #1405*) |
| **Waiting for you** | An app thread finished its turn, asked something or was never sent, or the queue needs a decision or a test |
| **Done** | Issues closed in the last seven days |

A card shows the agent and model, the issue's labels in their GitHub colors and its first image. During a review it names only the reviewer's agent, because a run does not record the reviewer's model.
Images show when they are uploaded to GitHub or stored in the same repository. Others stay links.

Click a card for its chat, details and logs. From there you can:

- **Send a message.** It is posted as a comment on the issue, from your account. A running queue agent gets it at its next step, in about 20 seconds. An app thread is told to read new comments between steps; one that has stopped does not see them, so reply in the app.
- **Start in Claude**, **Codex** or **Antigravity.** The app opens with the task filled in, and you press Send there. A queued task leaves the queue first. The app uses whichever account it is signed in to. Antigravity is where Gemini models run: pick the model there. It has no link to one conversation, so **Show Antigravity** only brings its app forward.
- **Add to the queue**, **Return to the queue** or **Take out of the queue.** Adding completes the title and metadata when they are missing. Only issues written by a trusted author can be queued.
- **Move to Backlog**, or drag a card from *Waiting for you* to Backlog, when it waits for something far off. Its thread stays linked and GitHub is not changed. The card comes back when the thread or the queue continues, or when you drag it back.
- **Close issue**, or drag its card to Done. This closes it on GitHub as completed, and **Undo** puts a queued task back in the queue. The board refuses while an agent is working on it. Done cards have **Reopen issue**.

**Night shift.** Cards the queue filed itself for a job you approved carry a *Night shift* badge. A finished one waits for you in *Waiting for you*, and its project's tab shows how many do. Accept it, ask for changes or refuse it under Details. The **Night shift** button opens the project's objective and jobs. See "Night shift" in the reference below.

**From a Claude or Antigravity thread that is already open**, the [`start-issue`](../skills/start-issue/SKILL.md) skill goes the other way: `/start-issue <what you want>` files the issue, puts that thread on its card and starts the work. `/start-issue 123` does the same for an existing issue.

**Finding a thread in its app.** Each thread's name starts with its issue number, such as `#81 Follow the queue from a phone`. Claude and Antigravity threads rename themselves as their first step. The board renames Codex threads through `codex app-server`, about 45 seconds after you press Send and while a board page is open. You can rename a thread afterwards. The queue's own runs start with the number too.

The board follows only the app threads it started or that attached themselves this way, by reading the apps' own session files on this computer. Those formats are not documented, so an app update can break this. A thread that waits for a permission stays in Working, with a note after 10 quiet minutes. Subagents that write nothing for 30 minutes no longer count as running. A command a Claude thread leaves in the background does not count either, because many are servers that never end.

The exception is a wait for queue tasks, which a Claude or Antigravity thread declares by running [`wait.js`](../skills/start-issue/wait.js) `<issue> ...` in the background. It ends when one of the issues closes or is parked, or after two hours, and that wakes the thread. The card returns to *Waiting for you* about a minute after the wait ends, is stopped or dies, unless the thread has resumed. It is there at once when the thread's last message asks a question.

The Gemini desktop app keeps its chats online, so the board cannot follow them.

GitHub is read with the GitHub CLI login of the project's queue account, about every 20 seconds while a board is open. When it cannot be read, the board says so and shows what it knows.

**Usage**, in the top bar, lists every account's 5-hour and weekly usage as the queue last read it. Hover over a row (or tap it) for the time left until each reset, with the date. The button turns amber when an account has used 90% of a limit, is paused or needs signing in. A limit that has reset since the reading shows *reset since*, because its usage is unknown until the queue reads it again. **Refresh usage** reads every account now, without sending a message.

A colored row means that the account's pace is off. The pace is the average since the week began and appears after its first day:

- **Amber**, such as `13% → 55%`: under 80% of the week will be used by its reset, so use this account more. When a banked reset expires before that, the pace is measured to its expiry instead, because a reset is worth most once the limit is used up.
- **Red**, such as `60% → 140%`: over 120%, so the week runs out early. The details say when. An account with a banked reset that refills the week is not marked.

`↻ 29 h` is the time left before the account's next banked reset expires; the details name each one.

### All runs and logs

**All runs** (`/runs`) lists every attempt in every project, with accounts and costs.

It refreshes from local files every two seconds. Filter by repository, status, time period or text.
Each project, issue and run ID identifies a separate attempt. Select **all time** and enable **waits** to include older runs and deferred starts.
The watcher reports ready issues only while idle. Account readings and cooldowns are snapshots.
Costs show recorded tokens and available quota changes, which can include other account activity. A dash indicates unavailable data.

Click a run, or open a card's Logs, to read its slot trace. Use the file selector for provider events, agent errors, checks, reviews and publication output.
The viewer loads chunks, wraps long lines, renders visible rows and searches loaded text. **Follow** is on by default: a log opens at its newest line and tracks new output until you scroll back.
The time beside each entry is when it was written. Point at it for the seconds, and hold there for the date. A line without one belongs to the entry above it, or comes from a run older than this feature; pointing there gives the last known time before it. Steps in a card's Chat show their time the same way.
**Raw** and **Download** serve the original bytes. Bookmark a run in All runs to reopen the same run and file.

### Checkouts and kept files

Watchers on the same PC create worktrees one at a time, including any Git LFS fetch. A slot shows `waiting for another checkout`, then `syncing` when its turn starts. If no checkout finishes for 30 minutes, waiting slots proceed anyway. Agents still run in parallel.

Retries and normal worktree cleanup keep `.agent-run/slots/<issue>-<run>.log`, `.agent-run/task-<issue>-<run>/` and the queue ledger. The hourly sweep can retire unneeded task folders after seven days.
Only `slots/<issue>.json` describes the current slot. Missing or never-recorded logs cannot be recovered.
Legacy serial runs may have only provider output. A missing process marks a stale slot interrupted. Missing outcomes are shown as unknown.

### Server and access

Watchers register their state directories in `<SharedState>\projects.json`. Use the same shared state and port across projects.
For explicit roots, stop the server first and run `node queue/tools/queue/dashboard/server.js --root <project>` from the engine checkout. Repeat `--root` for more projects.
The server needs Node.js, and the GitHub CLI for the board. It binds to IPv4 loopback and rejects foreign hosts and cross-origin data requests.
Local programs can read what the pages show, issues of private repositories and logs included, which may contain sensitive output. Do not forward the port.

Actions need a key, because a comment from your account steers a running agent. The key is `<SharedState>\dashboard\action-key`. `/dashboard` and a watcher's start hand it to the page, which keeps it in that browser; a page opened any other way for the first time is read-only.
Queue workers are refused that file. Other programs running as you can read it, so do not share it.
Server diagnostics go to `<SharedState>\dashboard\server.log` when launched by the queue.

| `Dashboard.` key | Default | Meaning |
|---|---|---|
| `Port` | `8765` | Loopback port of the page. A port held by another program is reported, and the queue runs on without the dashboard. `/dashboard` and `/start-issue` use the port the board last ran on. |
| `AutoStart` | `true` | A parallel watcher starts the server when it is not running. |
| `OpenOnStart` | `true` | That watcher start also opens the page in the default browser (once per start, never per task). Set `false` to start the server silently. |
| `TraceTabs` | `false` | The older per-slot terminal trace tabs (`Watch-QueueTrace.ps1 -All -Follow`). Off by default because each new Windows Terminal tab brings the terminal to the foreground. |

For manual debugging, run `powershell -NoProfile -File queue\tools\queue\Watch-QueueTrace.ps1 -RepoRoot <project> -Issue N` from the engine checkout.

## Local cost history

Use `START_AGENT_QUEUE.cmd /stats` or `powershell.exe -NoProfile -File tools\queue\Show-QueueStats.ps1` from a project. The project launcher reads the checkout's report code directly, without fetching an engine, starting a watcher, contacting a provider or changing queue state. The report requires Python 3.10+.

```cmd
START_AGENT_QUEUE.cmd /stats /from:2026-12-01 /project:owner/project /role:implement
START_AGENT_QUEUE.cmd /stats /model:gpt-6.3-astra /effort:medium /difficulty:high
START_AGENT_QUEUE.cmd /stats /model:gpt-6-luna /effort:xhigh /difficulty:low
START_AGENT_QUEUE.cmd /stats /billing:subscription /plan:pro /account:codex:primary /json
```

Dates use local calendar days. `/date:YYYY-MM-DD` or inclusive `/from:` and `/to:` select starts. Other filters match exact names, ignoring case. `/workload:` aliases `/difficulty:` and `/billing-kind:` aliases `/billing:`. Use `/json` to write the sanitized versioned export to stdout for a local indexer. Account aliases, repository names and session IDs are private metadata. Keep exports local.

The host writes `cost-v1/<id>.json` under `queue.SharedState` (normally `%LOCALAPPDATA%\AgentQueue`, with `.agent-run` as the standalone fallback). Each attempt gets a unique file at start, atomically updated on return. Task and interruption receipts record host decisions. `probe-*.json` holds the per-profile read throttle. The history stays local and has no automatic expiry. Existing provider samples and routing remain independent.

- The export contains `version` and `attempts`. Each attempt identifies the project, issue, run, invocation, role, effective settings, account, billing kind and native session when available. A resumed session can have several invocations. Token counts cover the invocation's events. Cached input is part of Codex input and separate for Claude. Reasoning can be a subset of output. Missing measurements stay unknown.
- `active` and task `wall` are seconds. `outcome` describes the worker. `terminal`, `capacity`, `gates` (pass flags in execution order), `published` and `validation` describe the host run. Validation means awaiting the owner at completion. A verified success requires publication, a done outcome and no pending validation. Stop receipts and the local ledger recover interrupted runs. Starts without a known end remain unfinished.
- `before` and `after` retain provider observations, Unix seconds, used percentages, reset timestamps and available plan information. `FiveHour` and `Weekly` are observed changes in percentage points. Coverage fields explain exclusions. The host reuses fresh readings and limits extra read-only probes to one per profile per minute. Short attempts may have no fresh pair. Stale data, exhaustion, changed windows and same-account overlaps cannot establish isolated consumption. Zero change is resolution-limited. Manual activity, other machines, delayed updates and rounding can affect even isolated observations.
- Reports split at December 11, 2026 and separate model, effort, difficulty, account, plan and role. Groups with fewer than five observations are marked sparse. Normalized figures require positive coverage for every selected attempt, known plan and at least five verified issues. They estimate only the selected work, including failed attempts. A filter can omit review or retry costs. Never add issue counts across roles.
- The current project's older usage logs and ledger provide a baseline. When available, the host packet header supplies difficulty and matching implementation effort. Old durations are rounded. Legacy provider samples have no reliable join key, so the report leaves historic quota and publication verification unknown.

## Weekly queue audit

Open **Weekly audit** on the board for the latest result. Run `START_AGENT_QUEUE.cmd /stats /audit` for a fresh local calculation, or add `/json` for the numbers. The report covers the whole machine regardless of the current project. Keep it private. It reads the registered projects' ledgers and `cost-v1` receipts, skips legacy packets and uses no model.

Watcher maintenance starts a separate process at most once every seven days under a shared lock. Claims do not wait for it. Failures produce a warning. Each result stays in `audit/` under the shared queue state, alongside `latest.json`. Set `queue.WeeklyAudit: false` in the shared profile or machine settings to disable scheduling across watchers. The print command still works. With several projects, the first enabled watcher due runs the audit. Use the same `queue.Repair.EngineRepository` across them or leave it unset for local results only.

### Reading the numbers

The audit compares the trailing seven days with the seven before them in UTC. It needs a wait observation or a finished run in **each** week to rank losses. It reports these measures separately because they can overlap.

- A wait stretch starts at the first wait for an issue and ends at the next claim, change of cause or terminal record. Repeated retries confirm the same stretch. An unresolved stretch ends at its last observation for measurement. Durations split at the week boundary. These are task-seconds, so two waiting tasks can lose time together. Gaps between observations can include watcher downtime.
- Wait causes are low disk space, a leftover work folder, no reviewer free, no account with quota and other. Crashed, blocked and interrupted runs show counts and elapsed seconds by known failure class. Unclassified failures stay under other. A recovered slot with no recorded stop counts as a crash. Missing starts contribute no elapsed time.
- Runs count in the week they end. Another run counts an issue once that week and sums the extra runs' wall time. Fix rounds count issues with extra rounds and sum active fix time, falling back to elapsed time from the second round when only the ledger is available.
- Idle hours exclude the union of running intervals across projects. They cannot distinguish a stopped watcher from an empty queue and never trigger a task.

### One repair and its verdict

Only low disk space, leftover work folders and crashes qualify as avoidable. The largest of these by seconds lost must reach **30 minutes** in the latest week to warrant a repair. The audit files at most one open audit task in `Repair.EngineRepository`, without `agent:ready`, even with automatic engine repairs enabled. The owner decides whether it runs. Only fixed template text, the category, aggregate numbers, dates, engine commit, predefined engine filenames and any earlier unsuccessful audit issue number can appear. Local project, account and model details, titles, paths and reasons stay on the machine.

The task's starting value is that week's lost seconds for the category. Keep the queue's usual `Refs #123` line in the fix commit, or use a `Fixes #123`, `Closes #123` or `Resolves #123` line. The audit checks the running engine's history in `Engine.Checkout`. It waits until both closure and loading the fix are at least seven days old and both weeks have data. Snapshot creation time estimates when the engine was loaded. If the fix cannot be identified, grading stays pending and the same category gets no duplicate. Fewer seconds means **better**, equal means **no change**, more means **worse**. After either of the latter two, the next task for that category links to the earlier attempt. Closing as not planned skips grading.

### Comparing models

The audit compares models with at least 20 finished issues each in the same project and difficulty across all receipt history. It attributes an issue to the first implementer and includes retries and fixes in active time. First-run publication means a publication in that first run, even if it took a fix round. Weekly quota per publication divides measured percentage points, including unsuccessful work, by publications among fully measured issues. Missing readings stay unknown.

Lower is better for median active time and quota per publication. Divide each by the largest value in its group and weight the two equally. If any model lacks quota coverage, compare time alone. First-run publication share breaks ties. Models received different tasks, so the recommendation is descriptive. It changes no settings.

## ✍️ Writing a task

Create an issue titled `[agent-task] Short description`, re-read it, then add the `agent:ready` label as the last step. Put this block in the body:

```yaml
queue_schema: 1
priority: 50          # lower runs first (default 50)
difficulty: high      # low | high | complex, nothing else (low if omitted)
agent: any            # any | claude | codex | qwen | antigravity
account: auto         # optional: auto, or one configured account provider:name (see "Pinning a task to an account")
run_tests: true       # true: also run the build and test gates (false if omitted; check gates always run)
depends_on: []        # issue numbers that must be closed first
target_branch: main
```

- 🔀 **Routine choices:** the agent makes reversible decisions itself and records them.
- ✋ **Decisions that need you:** the agent works independently within its authorization. If a consequential decision exceeds that authorization (for example, new spending, credential changes, external publication or irreversible data loss), it can ask for a verdict such as `decision:accept`, `decision:alt-1` or `decision:reject` while unrelated tasks keep moving.

The full field list, decisions and follow-up issues are under "Writing tasks" in the reference below.

## 🏷️ Task outcomes

| Outcome | What happens |
|---|---|
| ✅ **Published** | Completion comment, `agent:done`, issue closed, dependent tasks unlock |
| ⏳ **Capacity, login or retryable permission failure** | Back to `agent:ready` with the edits kept; the account cools down |
| ✋ **Needs your decision** | `agent:blocked`, with the question in the issue |
| 👀 **Stopped for your review** | `agent:blocked` (`owner_review`): nothing merged or requeued, the worktree retained for inspection |
| ❌ **A gate failed** | A fix round, then `agent:source-failed` with the work kept |
| 🔧 **Machine or infrastructure error** | `agent:infra-blocked`, with logs and a recovery ref |

## ⚙️ Key settings

These live under `queue:`. Keys keep their PascalCase.

- 👤 **Profile (`profile.yml`):** `Accounts` (in fallback order), `GitHubUser`, `Engine.Pin` (optional: a troubleshooting override of the engine commit; by default watchers run the latest `origin/main`), `AllowAnyTargetBranch` (optional: every bound project may target any existing branch, see "Any existing branch")
- 💻 **Machine (`machine.yml`):** `Engine.Checkout` (your clone of this repository)
- 📦 **Project (`.afkmode/config.yml`):** `Project`, `Repository`, `DefaultBranch`, `AllowedTargetBranches` (optional), `AllowAnyTargetBranch` (optional override of the profile), `TrustedAuthors`, `Gates`

> 🛡️ **Guardrails:** a project-check gate (`Kind: check`) runs before the commit and again before every publication, fast-forwards included. A task that changes `.afkmode/` or the check configuration is parked for your review instead of being judged by its own change.

Every key is listed under "Settings" in the reference below, and [`examples/queue-project/.afkmode/config.yml`](../examples/queue-project/.afkmode/config.yml) is a complete project.

### API credits account

An optional Claude Console API account is a last resort for high-difficulty tasks when no subscription can run them; it is never used for reviews or judgment. Configure an account with `Kind: api`, then run `Set-QueueApiAccount.ps1` in the project's queue tools with `-SetKey`, `-Attest`, `-Test` and `-Enable` in that order. The attestation confirms the linked organization has no purchased credits, auto-reload or invoice billing; it remains valid across monthly renewals. Anthropic's refusal for exhausted credits parks the account until the configured renewal date, when it becomes eligible again automatically.

**Before changing billing settings**, run `Set-QueueApiAccount.ps1 -RevokeAttestation` to disable API use and revoke the previous approval. Replacing the key also invalidates the approval and test. Reconfirm the free-only conditions with `-Attest` and enable again only when they hold. `-Disable` pauses API use without revoking the approval. The queue does not independently verify Console billing settings or enforce a local credit balance: changing them without revoking the attestation can lead to paid usage.

### Antigravity workers (opt-in)

Google permits afkmode to invoke the official Antigravity CLI (`agy`) headlessly. The worker supports the operator's own personal Google account on included Gemini plan quota. See the [dated policy check](../docs/antigravity-worker-policy.md) for account, authentication and billing restrictions.

1. Install the official `agy` (verified against 1.5.30) on a host that supports the [Antigravity terminal sandbox](https://antigravity.google/docs/sandbox/). Run `agy` and choose Google OAuth for your personal account. Use the same Windows user for the watcher. Keep custom hooks, `plugins.json` manifests and top-level MCP servers (`~/.gemini/config/mcp_config.json`) out of the profile and the workspace. Plugins may stay: each worker session excludes every plugin folder through a temporary `.agents/plugins.json` and runs `agy -p "/plugin list"` (no model turn) to confirm that only the CLI's built-in plugins load. To keep an MCP server for interactive use, move it into a plugin of your own (`~/.gemini/config/plugins/<name>/plugin.json` and `mcp_config.json`); its tools then appear as `<plugin>_<server>`.
2. Keep AI credits off: in `~/.gemini/antigravity-cli/settings.json`, `useG1Credits` absent or `false`, and no `modelProvider` or `gcp.project`. A run is refused otherwise, and every session also passes `useG1Credits: false`.
3. Add one account, `{ Provider: antigravity, Name: gemini }`, after confirming that the active login uses your personal plan with overages off. Leave `Home` unset. A project's `Accounts` list replaces the profile's, so add it where the project's other accounts are. To opt in, add `antigravity` to `AutoOrder`, start the watcher with `-Agent antigravity`, or pin a task with `agent: antigravity` or `account: antigravity:gemini`. To keep it for specialist work only, leave it out of `AutoOrder` and pin the tasks that need it.

The worker needs both the five-hour and weekly Gemini quota windows from `agy usage --json`. The queue applies its usual floors, reserve and cooldowns and selects at most one worker for this account at a time. Use `Models.antigravity` to choose Gemini model slugs available on your plan (`agy models`).

Antigravity runs fresh implementation rounds on low- and high-difficulty tasks, and on `workload: modeling` tasks when the task pins it (`agent: antigravity` or an Antigravity `account:`) or the watcher runs with `-Agent antigravity`; `Models.antigravity.modeling` picks the model, falling back to `high`. Unpinned modeling work keeps going to Claude and Codex even when `AutoOrder` lists `antigravity`, and `complex` tasks never run on it. Owner comments, `nudge` and check-in or budget notes reach a running Antigravity worker before its next model call, and a message that arrives as it finishes sends it back to work (`PreInvocation` and `Stop` hooks). Each round uses a job object and worktree, requests sandboxed shell execution and installs a temporary guard at `.agents/hooks.json` and the plugin exclusion at `.agents/plugins.json`. The runner removes both before writing the structured result, and the host owns validation and publication.

Two limits of `agy` are handled for the worker. A file change outside the worktree would need an approval nobody can give, and `agy` then ends the whole run with exit 0 and no result; the guard refuses it first (`AGENT_QUEUE_WRITE_ROOTS`), so the worker corrects the path and carries on. Git cannot run in the sandbox, because a worktree's Git data is outside it: when work landed meanwhile conflicts with the task, the host writes both sides of each file and what landed into `.agent-run/conflict/`.

**A restarted run knows what the last one found.** A task that stops before its result (quota, budget, a crash) and cannot resume its session, on any provider, gets the unfinished runs' progress notes and browser pictures (`AgentQueue.EarlierRuns.ps1`). Both come from the host's records (`slots/`, `browser/`), so nothing depends on the earlier worktree or sandbox still being there. The latest notes are in the task packet itself; the full notes are in the new worktree's `.agent-run/earlier-runs/<run>/`, with the pictures too for Antigravity, whose sandbox cannot read the host's folders.

The readable trace of an Antigravity run shows the assistant text as it streams and agy's thought summaries, marked `[Antigravity reasoning]`. agy does not put the summaries on its event stream, so the runner reads them from that conversation's local transcript under `~/.gemini/antigravity-cli/brain/`; they appear when a model step completes, and not every step has one.

When the project enables the [headless browser broker](../docs/browser-broker.md), an Antigravity task gets it with worktree delivery: the sandbox cannot read outside the workspace, so the broker also writes its answers and screenshots into `.agent-run/browser/`, next to a copy of the client, under the same link and new-file checks it applies to requests. No host folder is added to the session (no `--add-dir`), and the settings already let the sandboxed terminal run `node .agent-run/browser/browser-client.js`. A project whose web export needs a native engine (Godot writes `%APPDATA%`, which the sandbox refuses) sets `BrowserBroker.ExportCommand` so the worker can ask the host to build it.

In a Godot project, the runner also writes a copy of the [code map](../packs/godot/README.md#code-map) into `.agent-run/afkmode/` before each round and tells the worker to run it from there, because the sandbox cannot read an afkmode checkout. It needs the Godot pack in the installed `afkmode`; without it the task runs as before.

### Night shift (opt-in)

An idle queue can work on small jobs you approved, such as steps towards an objective you wrote or docs that no longer match the code. Each job first only suggests. See "Night shift" in the reference below.

## 📦 Requirements

Windows PowerShell 5.1 or PowerShell 7, Git, GitHub CLI 2.40 or newer, Node.js (for the worker guard hook) and `afkmode` on `PATH`. Attaching review evidence to issues (the default in private repositories) needs GitHub CLI 2.99.0.

---

## Reference

The full reference. Everything above is the short version.

A local Windows watcher turns trusted `[agent-task]` issues of one GitHub repository into tested commits. It claims an issue, runs an agent CLI (Claude, Codex, Qwen, Antigravity) in an isolated git worktree, runs the project's gates on the result, and publishes atomically to the project's branch. Quota-aware account selection, time budgets, check-ins, judgment runs, fix rounds, decision verdicts, follow-up filing and crash recovery are part of the engine. Workers edit their own worktree; the host owns GitHub labels, git, gates, preservation and publication.

The owner starts and stops the watcher. Agents prepare tasks, preview the queue and supervise it on request; they never start live workers on their own initiative.

The engine is Windows PowerShell 5.1 compatible (the `.cmd` launchers start `powershell.exe`) and its new code also runs under PowerShell 7. Node.js is required for the worker guard hook, and Git and GitHub CLI 2.40 or newer for everything else.

### What lives where

| Here (the engine) | In each project or in the profile |
|---|---|
| `tools/queue`: the engine, base prompts, schemas, the worker guard, the engine's checks | `.afkmode/config.yml`: a `queue:` section with the project's identity, gates, path scopes and trusted authors |
| `tools/accounts`: the account registry and usage readers | the profile (afkmode's private layer): `queue.Accounts`, `GitHubUser`, optional `Engine.Pin` |
| `templates/`: a project's start and stop scripts, `Use-QueueEngine.ps1` and `QueueEngineShim.ps1` | optional `tools/queue/queue.hooks.ps1` (host-artifact and merge hooks) and `queue.prompt.md` |
| `Launch-AgentQueue.ps1`, `Promote-AgentQueue.ps1` | issues and the git-ignored `.agent-run/` state |

### Settings

The engine reads no per-project settings file. `afkmode config --json --section queue --project <root>` merges the layers (defaults, the profile, the project's `.afkmode/config.yml`, `machine.yml`, `local.yml`). The engine starts from its own `tools/queue/queue.defaults.psd1` and merges the resolved section over it with the same rule afkmode uses: **mappings merge key by key, lists and scalars replace, and a null value (an empty YAML key) never overrides a default.** So `GeminiReview: { Enabled: true }` keeps the other `GeminiReview` defaults, and `Accounts` or `Gates` lists are replaced whole. Keys keep their PascalCase under `queue:`. A missing `afkmode` command, or a resolver error, stops the engine with a message: it never runs on guessed settings. A setting the engine requires and cannot find stops it with a message that names the key and the layer it belongs in: `Project` and `Gates` in the project's `.afkmode/config.yml`; `Accounts` and `GitHubUser` in the profile (and `Engine.Pin`, when it is used); `Engine.Checkout` in `machine.yml`.

Order of precedence for what the engine sees:

1. `AGENT_QUEUE_CONFIG`: a `.psd1` that replaces everything (the queue checks use the engine's defaults this way).
2. A launcher's settings file. `Launch-AgentQueue.ps1` resolves the settings once, writes them to `<project>\.agent-run\engine\settings-<launcher pid>-<ticks>.json`, and exports the file (`AGENT_QUEUE_CONFIG_JSON`), the project root it is for (`AGENT_QUEUE_CONFIG_JSON_ROOT`) and a content hash. Every process of that watcher reads it, so they all see the settings the watcher started with. It is honoured only for that root, never for another project root passed to a tool, and it is deleted when the launcher exits (a file whose launcher died is removed by the next launcher).
3. `afkmode config`, run once per process and project root and kept in memory. Nothing is written to disk. A process the launcher did not start (a shim, the supervisor, a script run by hand) therefore always sees the **current** settings, while the watcher keeps the settings it started with: restart the watcher to apply a change.

The engine checks the settings when it resolves them and refuses to start on: a control character in any string (a double-quoted YAML string turns `"\t"`, `"\f"`, `"\b"` of a Windows path or regular expression into one), and an absolute path under the project root in `Gates.*.Command` or `Arguments`, `AgyVerbs.*.Tooling` or `Project.PromptFile` (write these relative to the project root, without a leading `./`, so each task resolves them in its own worktree). It warns about an unknown key under `Dashboard`, `BrowserBroker`, `Repair`, `GeminiReview`, `Judgment`, `FindingMatch`, `Resets`, `Engine`, `HeadroomFloor`, `InFlightCost` and `Patterns`.

A start also refuses settings that are behind the remote. The engine reads the project's own settings from the checkout's `.afkmode/`, so a checkout that is behind `origin/<DefaultBranch>` (or has uncommitted edits there) would run without a newer gate or rule. Before a watcher starts, `Launch-AgentQueue.ps1` fetches the branch and, if the working tree's `.afkmode`, the project's hooks file (`tools/queue/queue.hooks.ps1`) or `Project.PromptFile` (when set) differs from it, stops with a non-zero exit, naming the files and asking you to run `git pull --ff-only` or to commit and push the change. `/allow-stale-settings` (or `-AllowStaleSettings`) starts anyway with a warning. Helper commands (`/status`, `/dry-run`, `/stop`, `/pause` and the like) are not checked, and a failed fetch (offline) only warns. The check skips, with a warning, a project that is not itself the top of a git checkout (a subfolder of another repository) or whose branch has no known `origin` copy, and the fetch keeps `core.sshCommand`, `GIT_SSH` and `GIT_SSH_COMMAND` when set.

Notes on YAML: write Windows paths and regular expressions in **single quotes** (or with forward slashes); a double-quoted string interprets backslash escapes. `yes` and `no` read as booleans, `1` as a number, and a hex sha made of digits plus one `e` can read as a number, so quote `Pin`. A ` #` in an unquoted string starts a comment, so quote a regular expression that contains it. In the project and local layers, a string that starts with `./` or `../` is resolved to an absolute path against the project root by afkmode, and `~` and `${VAR}` are expanded in every layer; that also reaches a regular expression or an argument that happens to start that way. `examples/queue-project/.afkmode/config.yml` is a complete project.

| Top-level key | Meaning |
|---|---|
| `Project` | `Name`, `EngineApi` (1), `MarkerPrefix` (lower-case words and dashes; prefixes the host's issue markers), `AgentEnvironment`, `GateEnvironment`, `HumanLaunchers`, `RefusedCommands`, `RefusedGateCommands`, `LinkedFolders`, `LaunchGuidance`, `AllowedPaths`, `PromptFile`, `PreflightHint`, `RepairScope`. An unknown key or another engine API stops the start. |
| `Repository`, `DefaultBranch` | Opt-in binding (`AgentQueue.Binding.ps1`): every entry point refuses another repository, a checkout whose origin is not that repository or a root that is not the work tree root; only tasks for `DefaultBranch` are admitted, plus `AllowedTargetBranches`, a visual experiment's own branch and, with `AllowAnyTargetBranch`, any other existing branch (see "Target branches"). |
| `AllowedTargetBranches` | A bound queue only: exact branch names (no wildcards or patterns) that ordinary tasks may also target. They publish and close like `DefaultBranch` tasks. Empty by default. Names in the queue's own namespaces (`agent-recovery/`, `agent-publication/`, `queue/issue-`, `orch/issue-`, `refs/`) and `HEAD` are refused. See "Target branches". |
| `AllowAnyTargetBranch` | A bound queue only: `true` also admits every other existing branch of the bound repository as an ordinary task's target, with no per-branch entry. `false` by default. Set it once in the profile; a project's `false` overrides it. See "Any existing branch". |
| `GitHubUser`, `TrustedAuthors` | The `gh` login the queue acts as (its token is used for the queue's own processes only) and the issue authors it will admit. |
| `Accounts` | Agent accounts in fallback order: `Provider` (`claude`, `codex`, `qwen`, `antigravity`), `Name`, `Home`, and optionally `Disabled` (kept in the list, out of the queue and the account tools), `Kind` (`api` for a credits account), `WeeklyUsageTargetPercent` (soft subscription target, 90 by default), `HighModel`, `WindowsSandbox` (`unelevated`, the default, or `elevated`, which raises a UAC prompt), `PingModels`, `ExpectedPlan`. |
| `Gates` | The checks run on a change: `Name`, `Scope` (`game`, `queue` or none = always), `Command`, `Arguments`, `TimeoutMinutes`. A gate with `Kind: check` is a project check run by `afkmode check` (it also takes `Requires`, `MaxAttempts`), see "Project checks". |
| `NonGamePaths`, `GameInputPaths`, `QueuePaths` | Which paths skip the `game` gates, which documents still count as game input, and which paths trigger the `queue` gates. Empty by default: every change runs every gate. |
| `Models`, `AutoOrder`, `HeadroomFloor`, `MandatoryReservePercent`, `Parallel`, `Judgment`, `Review`, `GeminiReview`, `RunBudget` and others | Engine settings; see the comments in `queue.defaults.psd1`. |
| `Dashboard` | `Port` (8765), `AutoStart` (true), `OpenOnStart` (true) and `TraceTabs` (false) of the local dashboard; see "Dashboard". |
| `BrowserBroker` | Opt-in host-run headless browser for the project's web export: `Enabled` (false; the project's choice), `ExportRoot` (project-relative folder), `Browser` and optional `BrowserSha256` (the approved browser, in `machine.yml`), `IdleMinutes`, `LifetimeMinutes`, `StartSeconds`, `MaxScreenshots`, `MaxFileMegabytes`, and an optional host-side export the worker can request: `ExportCommand`, `ExportArguments`, `ExportTimeoutMinutes` (10). See [docs/browser-broker.md](../docs/browser-broker.md). |
| `WorktreesRoot` | Where new task worktrees go, for example on a larger drive: an absolute folder that is not a link, in single quotes (`'<drive>:\<folder>'`). Each project gets its own subfolder, named after its checkout folder (`<WorktreesRoot>\MyGame\123`). Empty by default: `.agent-scratch\worktrees` in the checkout. A drive letter belongs to one computer, so set it for one project in its git-ignored `.afkmode/local.yml`, or for every project in `machine.yml`; `.afkmode/config.yml` works too. Restart the watcher to apply it. Tasks already in the default folder finish there; to move from one custom folder to another, let the queue finish first. |
| `MinFreeDiskGB` | Minimum free space in GB on the checkout drive and, for worktree runs, the worktree drive. Defaults to 20. Set to 0 to disable. The watcher warns and pauses new claims if space is low or unreadable, then retries on each poll. Active slots keep running. The orchestrator checks again before creating its publication worktree. |
| `WorktreeRetentionDays`, `EvidenceUpload` | How long a blocked, failed or owner-stopped run's worktree is retained (days, default 7; 0 = none) and whether evidence is also uploaded to GitHub (`auto`, the default, `issue-attach`, `release` or `none`). See "Worktree lifecycle and review evidence". |
| `Cloud` | Which providers' implementers run in the cloud: `Execution`, `Targets`, `LocalTaskPattern`, `StartMinutes` (15), `CheckpointMinutes` (5), `SilentMinutes` (45). See "Cloud execution". |
| `UsageReadDisableMcpServers` | Names of tool servers (MCP) switched off while a Codex account's usage is read, besides those its own `config.toml` lists. Empty by default. |
| `Patterns` | What the engine recognises in the project's own tooling; see "Patterns" below. |
| `Project.LinkedFolders` | In `Project` (list, empty by default): ignored folders of the host checkout, relative to the project root (a game engine's editor folder, a package cache), that every task worktree gets as a junction instead of a copy. Cleanup unlinks them and never touches the shared folder. |
| `Repair` | `Enabled`, `MaxOpen`, `EngineRepository` (none by default), `EngineAutoQueue` (false), `EngineIssueDetail` (`structured`, or `full`), `EvidenceInProject` (false), `AllowedPaths` (`tools/`, `docs/`, `tests/`: the only paths an automatic repair may change). See "Self-repair". |
| `NightShift` | `Enabled` (false), `Objective`, `Items` and `Jobs`: small jobs run while the project is idle. Read from your own layers only; in the project's `.afkmode/config.yml` it keeps the night shift off. See "Night shift". |
| `Resets` | `RedeemCommand`: an optional argv that spends a banked usage reset. |
| `Engine` | `Checkout` (this machine's clone of the engine repository), `Pin` (empty or `latest`, the default: the latest `origin/main`; a full sha: a troubleshooting override) and `Repository` (`owner/name`, empty by default: when set, the launcher refuses to fetch the engine over HTTPS from any other GitHub repository; independent of `Repair.EngineRepository`, where engine faults are filed). See "Engine selection". |
| `SharedState` | The machine-wide account state folder. Empty means `%LOCALAPPDATA%\AgentQueue` (the name is kept so state written by earlier engines carries over). |
| `PingAt` | Local time (`'05:00'`, in quotes) of a daily ping of every account, which starts their 5-hour and weekly windows. Empty by default. Set it in one project's `.afkmode/local.yml`. See `tools/queue/ACCOUNT_PING.md`, "From the board, and every day". |
| `AgyVerbs`, `PingAccounts`, `MapProof`, `WorkerDeniedPaths`, `MasterIssue` | Optional features, below. |
| `SecurityPaths` | Project files (repository-relative paths, folders ending in `/`, or globs) that a task may change only with `security_maintenance: true` on its issue, besides the engine's own protected files. Empty by default. See "Protected security policy". |

### Patterns

The engine recognises a few things in a project's own tooling by pattern. All are empty by default and **add** to what the engine always recognises (its own checks, headless Godot runs, `python -m http.server`), so a project that sets none loses nothing it relied on from the engine itself.

| `Patterns.` key | Value | Used for |
|---|---|---|
| `CheckCommands` | regular expression | Shell commands in a worker's event log that count as a check or test run (`tests` in the time-budget activity count and its nudges). |
| `ValidationCommands` | regular expression | Commands the live display labels "Validation tool activity". |
| `EvidenceDirs` | list of project-relative folders | Folders of screenshots, recordings and logs. A busy worker writes there; it never counts as a change of the task's diff, and the folders are watched for the last write. |
| `RepairableLogs` | regular expression over staged project-relative paths (forward slashes) | UTF-8 log files whose trailing whitespace the host may trim before the staged-whitespace check (it never touches anything else). Empty means never. |
| `TestProcesses` | regular expression over a python or node command line | Local test tooling (a dev server, a capture script) that the per-test cleanup may stop, besides `python -m http.server`. Only processes of the run are ever touched. |
| `MeasurementUnits` | list of unit names (singular, for example `entry-day`) | Extra units that a defect finding's measurement comparison understands (plural `s` is optional). |

The map-proof messages name the file in `MapProof.Artifact`.

### Engine selection

`Launch-AgentQueue.ps1 -Project <root>` runs a copy of the engine, never the checkout being edited. Which commit:

1. `-Pin <sha>`, when given.
2. For a command about the running watcher (`/status`, `/pause`, `/resume`, `/stop`, `/stop-now`, `/stop-issue`, `/set:...`), the engine that watcher runs, recorded in `<project>\.agent-run\engine\current`. A watcher is never handed a newer engine underneath it.
3. `queue.Engine.Pin`, when it holds a full sha: a troubleshooting override (to hold a project on a known commit, or to try one). Remove it, or set it to `latest`, to go back to the default.
4. Otherwise (the default) the **latest `origin/main`** of `queue.Engine.Checkout`: the launcher fetches `origin main` once, then reads `refs/remotes/origin/main`. When the fetch fails (offline, GitHub down) it uses the `origin/main` the checkout already knows and says so. A merged engine fix therefore reaches every project at its next start; nothing needs promoting.

Every launch prints one `ENGINE:` line: the commit, how it was chosen, and whether it is unchanged or `updated from` the last good engine. The commit must be an ancestor of `origin/main`; for a pin the checkout lacks, the launcher fetches once and asks again. The launcher copies the commit with `git archive <sha> queue` into `<project>\.agent-run\engine\<sha>` once, records `engine-snapshot.json` (the engine's identity `source: afkmode/queue`, the commit, and a hash of `tools` and of the launcher), and makes the copy again only if either changed since. A folder without that identity (a leftover copy of an earlier engine) is not a copy of this engine: it is ignored, and `current` and `last-good` pointing at one count as absent. The copy must pass `Test-EngineStartup.ps1`; if that fails, or an ordinary watcher dies during startup, the launcher goes back once to `last-good`, prints `ENGINE ROLLBACK` and logs it in `rollbacks.log`. A scheduled watcher reports a startup error and exits with its original window. A watcher that got going and ran for a minute (or exited cleanly) becomes `last-good`. A running watcher never fetches or copies an engine: selection happens only at launch.

`Promote-AgentQueue.ps1 [-Commit <ref>] [-ProfilePath <yml>]` is optional: it runs the queue checks on a detached worktree of an `origin/main` commit and prints its sha; with `-ProfilePath` it writes that sha as the `Pin:` override.

The start and stop scripts of a project (`templates/`) always run the launcher of `Engine.Checkout`, which selects and copies the engine, so a launcher fix applies at once and a damaged copy is never what starts the queue. Any engine script runs through it as `START_AGENT_QUEUE.cmd /tool:<Name> [arguments]` (for example `/tool:Sync-QueueAccountQuota -Account codex:personal -WhatIf`): the script of the running watcher's engine when that engine has it, else of the selected engine. A project therefore needs no forwarding script for a new engine command. The older engine-script shims (`QueueEngineShim.ps1` under an engine script's name, such as `Supervise-AgentQueue.ps1`) keep working: they use the `current` copy of a running watcher, when it carries the engine's identity, else the checkout. A shim resolves the settings afresh on every call, while the watcher keeps the settings it started with.

### Commands

From the project root, `START_AGENT_QUEUE.cmd` forwards to the launcher.

| Command | Effect |
|---|---|
| `/init` | Creates or updates the `agent:*` and `decision:*` labels. Once, when enabling the queue. |
| `/dry-run /once` | Reads GitHub and account availability and previews what each slot would claim. Claims nothing. |
| `/ready` | Admissible tasks with pick order, dependency waits and authoring warnings. Read-only. |
| (none) | Starts the watcher (owner only). `/parallel:<n>` sets the slots, `/github-user:<name>` the login. |
| `/status` | Every slot: phase, account, budget, last change. |
| `/stop` | Drain: running tasks finish, nothing new is claimed, the watcher exits. |
| `/pause` and `/resume` | Keep polling but claim nothing, and undo. |
| `/set:<setting>:<value>` | Changes the running watcher's parallel limit, account or agent pin, or drain mode. See "Live settings". |
| `/stop-now` | Stops every worker now; their work is kept on `agent-recovery/<issue>/<run>` and parked. |
| `/stop-issue:N` and `/resume-issue:N` | Stops one task and keeps its work, and makes it ready again. |
| `/usage` | Each account's 5-hour and weekly usage. |
| `/test` | The engine's offline checks on the selected engine. |
| `/tool:<Name> [arguments]` | Runs the engine script `tools/queue/<Name>.ps1` (or `.cmd`) for this project. See "Engine selection". |

`tools\queue\Supervise-AgentQueue.ps1` (`status`, `ready`, `inspect -Issue N`, `events`, `nudge`, `pause`, `resume`, `stop`, `stop-issue`, `resume-issue`, `stop-now`, `park`, `cleanup`, `set`) supervises a running watcher and prints one JSON line per row.

### Scheduled runs

```cmd
START_AGENT_QUEUE.cmd /at:23:30 /until:08:00 /keep-awake
START_AGENT_QUEUE.cmd codex /profile:codex:alpha /for:6h
START_AGENT_QUEUE.cmd /dry-run /at:23:30 /until:08:00
```

- `/at:HH:mm` waits for the next occurrence of that local time in 24-hour format. Without it, the window starts when the watcher resolves the schedule. A minute whose start has already passed rolls to tomorrow. `/at` can also be used alone to delay an ordinary run.
- `/until:HH:mm` sets the next occurrence after the planned start, including across midnight. `/for:6h` instead sets an interval from the planned start. Use one positive whole number with an `h`, `m`, or `s` suffix. Use one deadline option, and give `/at` and `/until` different times.
- The launcher selects the engine and resolves its settings at invocation. The watcher resolves the window once, displays dates with UTC offsets, and uses those UTC instants for the run. A time that falls in a daylight-saving gap or a repeated hour on the selected date is rejected. Time-zone changes leave resolved instants fixed. System-clock corrections can change how much time is left. If the computer wakes after the deadline, the queue skips the expired window.
- The deadline stops new claims. Claims already submitted and active tasks finish normally, including gates, reviews and publication. Completion can extend past the deadline. For preservation on demand, use the existing `/stop-now` command. The separate `/drain` flag still changes quota routing, and a schedule uses the usual accounts, pins and reserves.
- The waiting watcher holds the checkout's watcher lock. Use `/status` to see its window and `/stop` to cancel it or drain an active run. Closing the launcher ends the schedule. The schedule is one-shot and lives in the running watcher. `/dry-run` prints the resolved window and previews the currently eligible work without waiting or claiming.
- `/keep-awake` asks Windows to inhibit idle sleep while the watcher is waiting, running and draining, and releases the request on exit. The display can turn off. The request cannot wake a sleeping computer, and Windows can override it on manual sleep or battery-powered Modern Standby. If Windows refuses the request, the watcher warns and continues.

The schedule and temporary sleep request were inspired by [Sleepytoken's scheduling](https://github.com/erkamyaman/sleepytoken/blob/main/src/schedule.rs) and [keep-awake behavior](https://github.com/erkamyaman/sleepytoken/blob/main/src/awake.rs).

### Accounts

An account holds a whole task when both its rolling 5-hour and weekly windows have at least `HeadroomFloor` left. Accounts below `MandatoryReservePercent` in either window are skipped. If no account holds a whole task but one refills within `MaxReadyWaitSeconds`, the queue waits for it. An account that reports a capacity stop or an expired login cools down. A quota cooldown is rechecked from fresh read-only usage every `QuotaRecheckMinutes` (default 5) and ends early when fresh usage contradicts it. `tools/queue/Sync-QueueAccountQuota.ps1 -Account <provider:name>` does the same for one account on demand (see `tools/queue/ACCOUNT_PING.md`, "Stale quota cooldowns"). A running watcher also reads every account whose last reading is over an hour old, even with no task waiting, so an early reset is noticed within the hour. Account state (cooldowns, usage, task cost, live runs) is shared by every project on the machine, in `SharedState`.

Among eligible subscriptions that hold a whole task, the queue prefers fewer runs in flight. It then ranks by `max(0, WeeklyUsageTargetPercent - weeklyUsedPercent) / hoursUntilWeeklyReset`, including the estimated cost of runs in flight in weekly usage. If every account with that in-flight count has reached its target, the queue ranks them by actual weekly headroom per hour until reset. Ties go to lower rolling usage, sooner weekly reset, least recent use, then configuration order. Scoring clamps the time to reset to 15 minutes through 168 hours and uses 84 hours when reset time is unknown.

`WeeklyUsageTargetPercent` accepts numbers from 0 to 100. Set it to 75 on a shared subscription to preserve more capacity there, and leave ordinary subscriptions at the default of 90. A target only changes ranking. Hard reserves and headroom floors determine eligibility.

To migrate an existing profile, edit `queue.Accounts` in the file pointed to by `AFKMODE_PROFILE` or in `%APPDATA%\afkmode\profile.yml`. Remove each obsolete `Weight` key and choose the desired weekly usage percentage for that subscription, for example `WeeklyUsageTargetPercent: 75` for a shared account. The old multiplier does not convert directly into a percentage. The engine warns about legacy entries and uses the explicit weekly target or the default of 90. Restart running watchers on the updated engine after changing the profile so they reload both the engine and its settings.

The queue's dry run uses the dispatch ranking and shows weekly usage, target deficit, both reset-aware scores, and why the account was chosen. The standalone `tools/accounts/Get-AccountUsage.ps1 -Pick codex` uses the same weekly scoring for eligible live readings with a future reset. It applies its own usage thresholds and does not read queue state.

`tools/queue/Ping-AllAccounts.ps1` (PowerShell 7) reports every account's plan and usage and can start a quota window, also from **Ping all** in the board's Usage window or every day at `PingAt`; see `tools/queue/ACCOUNT_PING.md`.

A signed-out account is logged as `SIGN IN NEEDED`, skipped, and announced once by a Windows notification; `PING_ALL_ACCOUNTS.cmd` opens the sign-in (details in `tools/queue/ACCOUNT_PING.md`, "Signing in again").

A task can name its own account with `account: provider:name`; see "Pinning a task to an account".

**Banked resets.** With `RedeemBankedResets: true` the engine decides when to spend one: an admitted task, a Codex account at its limit or cooling down for capacity, no run in flight on it. How a reset is redeemed is provider-specific, so it is not in the engine: it runs `Resets.RedeemCommand` (an argv) with these arguments appended: `--provider <name> --home <account home> --state-root <run root> --issue <task number> --account <provider:name> --rolling-reserve <percent> --idempotency-key <key>`. The command prints, as its whole stdout, exactly one JSON object `{ "outcome": "...", "limits": <the Codex `account/rateLimits/read` reply after the attempt, or null> }` (outcomes the engine acts on: `reset`, `alreadyRedeemed`, `nothingToReset`, `belowThreshold`); `limits` must have that reply's shape because it is read as usage windows. A non-zero exit is a failure. The engine holds one machine-wide lock per account home around the admission check and the command. A 120-second timeout ends the command, possibly in the middle of consuming a reset, so it must be idempotent for one `--idempotency-key` (the same for repeated attempts for one task and account). The command owns its guard against spending twice and writes one audit file per attempt, `<run root>\banked-resets\audit-<id>.json` with `{ id, at, account, issue, outcome, weekly }`; the engine turns each into a ledger record and one comment on `MasterIssue`. Without the command nothing is redeemed.

### Parallel slots

Tasks run at once, each in its own worktree (`.agent-scratch\worktrees\<issue>`, or under `WorktreesRoot`). `Parallel` sets how many (default 5, `/parallel:<n>` overrides it, `/set:parallel:<n>` changes a running watcher). Worktrees are fresh checkouts of the project branch, so git-ignored material is absent by construction.

`queue.GateConcurrency` defaults to **1** across Windows sessions, projects and workers on the machine. Set it to 2 or more in the machine settings if the host can sustain concurrent imports and project checks. Use the same value for every watcher since each competes for the first N named slots. `MaxConcurrentGates` takes precedence when set. Coding and review turns stay parallel. Waiting publication gates get first chance at the next free slot. A gate can wait up to four hours for a slot before its own execution timeout starts at launch.

### Live settings

A running watcher's parallel limit, account and agent pins and drain mode change without a restart. Running tasks are never interrupted, and nothing else changes: schedules, `/pause`, `/stop`, `/stop-now` and publication behave as before.

```cmd
START_AGENT_QUEUE.cmd /set:parallel:4
START_AGENT_QUEUE.cmd /set:profile:claude:main /set:drain:on
START_AGENT_QUEUE.cmd /set:profile:auto /set:agent:codex
START_AGENT_QUEUE.cmd /set:reset
```

| Setting | Effect |
|---|---|
| `/set:parallel:<n>` | Parallel limit from 1 to 16. A higher limit claims more slots within seconds. A lower one starts no new slot until fewer run; running slots finish normally. A watcher started with `/parallel:1` scales up the same way. The legacy serial watcher (`Parallel` 1 with `RunBudget.Enabled: false`) moves to worktree slots after its current task. |
| `/set:profile:<account>` | Pins the next claims to one account, as `/profile:` does at launch: `provider:name` or a configured name. `/set:profile:auto` removes the pin. `/set:account:` is the same. |
| `/set:agent:<agent>` | Pins the next claims to one runtime: `claude`, `codex`, `qwen` or `antigravity` (the launcher's aliases work). `/set:agent:auto` removes the pin. |
| `/set:drain:on`, `/set:drain:off` | Drain mode for the next claims and slot launches, as `/drain` at launch. |
| `/set:reset` | Back to the values the watcher started with. |

Combine several settings in one call. The command checks every value against the queue settings before anything changes. It refuses an unknown or disabled account, an agent with no enabled account, and an account pin of another provider than the agent pin, and fails when no watcher runs. Startup options (`/parallel:`, `/profile:`, `/drain`, an agent name) do not mix with `/set:`. A live pin works exactly like a launch pin: it intersects with each task's own `account:` pin (see "Pinning a task to an account"), and reserves, cooldowns, API-credit rules and dispatch authorization are unchanged.

`/status` shows the settings in effect in its summary's `runtime` field: the current values, the launch values, `live_changes` (the settings `/set` changed), and `problem` when the watcher refused a request. The watcher also prints one `Live settings applied` line per change, and `watcher.json` records the agent, account and drain beside `parallel`. `Supervise-AgentQueue.ps1 set -Parallel 4 -Account claude:main -Agent auto -Drain on [-Reset]` does the same as `/set:` and prints one JSON line.

The settings belong to one watcher. The command writes `.agent-run\runtime-overrides.json`, stamped with the running watcher's process identity from `.agent-run\runtime.json`. The watcher checks that stamp and every value again at each tick, and wakes as soon as the file changes. A watcher deletes both files when it starts and when it exits, so a request never reaches a later watcher. A watcher on an engine from before `/set` publishes no `runtime.json`; the command then says to restart it.

### Worktree lifecycle and review evidence

One worktree per issue, whatever the number of attempts. What happens to it when a run ends:

| Run ended | Worktree |
|---|---|
| Published (merged) | Removed at once |
| Released for capacity, login or a missing result | Kept for the next claim, which continues in it (24 h; the edits are also on a recovery ref) |
| Blocked, failed, crashed, stopped by the owner (stop-issue park, or `owner_review`), or the worker returned `preserve_worktree: true` | Retained as it is for `WorktreeRetentionDays` (default 7; 0 = remove at once), or until the issue is closed |
| Blocked with nothing to inspect: no file change, no commit the target lacks, no review evidence, no image or video in its `.agent-scratch` or `.agent-run`, and no request to keep it | Removed at once; the hourly sweep also removes one retained earlier |
| Experiment published for owner validation (`requires_human_test_after: true`) | Retained until the issue is closed or loses `agent:needs-human-validation` |

A retained worktree carries `.agent-run\kept.json` with `retention` and `retain_until`. It is for inspection, not continuation: when the issue is claimed again, the queue keeps anything no ref holds on an `agent-recovery/<n>/<run>-orphan` ref, removes it and starts from the issue's recovery ref. The hourly sweep removes expired ones the same way, so a worktree with unrecovered changes is never deleted. A stop-issue `discard` still deletes at once.

A worktree can also be left without a keep record: its removal failed, for example on an untracked file a gate generated (`git worktree remove` is never forced), or it predates keep records. The hourly sweep removes such a leftover the same way once nothing has touched it (its folder, `.agent-run` or git index) for 24 h and its issue is closed, or for `WorktreeRetentionDays` whatever the issue. A folder git does not know as a worktree is never touched. Changing or emptying `WorktreesRoot` strands nothing: the sweep finds task worktrees through git, in whatever folder they were made.

Worktrees the queue did not make (a chat thread's, a subagent's, yours) are never removed. Once a day the parallel watcher prints a warning for each one idle for `WorktreeRetentionDays` (7 when that is 0), saying whether it is clean or holds unmerged work.

Before checking disk space, both watcher modes run an hourly cleanup of completed or abandoned run logs. After seven days without writes, the sweep removes `task-<issue>-<run>` folders under `.agent-run` and `.agent-scratch`, plus account ping and publication resume scratch folders. It retries batch scratch cleanup only for published or parked items. Numbered scratch folders (`<issue>`, `issue-<issue>`, `task-<issue>`) qualify only when all their files are `.log` files. Active slots, remaining task worktrees and pending recovery refs protect the issue's logs. Browser runs (`.agent-run\browser\<issue>-<run>`, mostly screenshots) go after three days without writes, once their issue is closed. The sweep skips links and Git checkouts, and leaves the evidence folder and ledger alone.

**Review evidence.** Every task gets `.agent-run\evidence\<issue>` in the host checkout, outside the worktree: its absolute path is in the task packet and in `AGENT_QUEUE_EVIDENCE_DIR` (Codex gets it as an extra writable sandbox root). Workers save screenshots, videos, contact sheets and other review artifacts there; it is per issue, so retries add to it. Files a worker could only leave inside the worktree are listed in its result's `evidence` (worktree-relative); those, and untracked files under `Patterns.EvidenceDirs`, are copied to `<evidence>\worktree\` when the result arrives and again before any worktree removal, whatever the outcome. The host's issue comments list the evidence files that exist, by absolute path, and the slot warns (`evidence_missing` in its record) if one is gone after cleanup. The folder is never cleaned automatically; delete old issue folders by hand when you no longer need them.

**Evidence on GitHub without committing it.** By default (`EvidenceUpload: auto`) evidence is attached to the issue in a private repository and stays on the queue host in a public or internal one, or when GitHub does not say which it is. With `EvidenceUpload: issue-attach` the host attaches each evidence image and video to a comment on the issue with `gh issue comment --attach` (GitHub CLI 2.99.0 or newer). Attachments are as private as the repository, and no branch, tag or release appears, which makes this the choice for private repositories. GitHub takes PNG, JPEG, GIF, WebP and SVG up to 10 MB, and MP4, MOV and WebM up to 10 MB (100 MB on a paid plan); a refused file is noted in the comment and stays on the host. It needs a user token; GitHub answers 404 to an app installation token. With `EvidenceUpload: release` the host uploads each evidence image (up to 20 per result, 25 MB each) as an asset of one pre-release, tag `agent-evidence`, with `gh release upload --clobber`, and shows it inline in the issue comment: nothing enters git history or Git LFS, but a tag and a pre-release appear in the repository, and anyone who can read the repository can open the assets. In a private repository, inline images render only for signed-in readers with access. `none` uploads nothing; the local folder is always the reference.

### Cloud execution

A task's implementer can run in its provider's own cloud sandbox instead of on this machine, under the same subscription. It is off by default and set per provider. This machine stays in charge: it claims, reads the quota before and after the run, applies the result to the task's local worktree, and runs the gates, the review, the commit and the publication as usual.

| Provider | In the cloud | How the queue starts it |
|---|---|---|
| `claude` | Yes, after the setup below | The API trigger of a Claude scheduled task (a "routine"). Fix rounds continue the session with `claude -p --cloud <session>`. |
| `codex` | Yes, after the check below | `codex exec --cloud`, then `codex exec resume <thread> --cloud`. |
| `antigravity`, `qwen` | No, always local | Antigravity's remote agents have no print mode, and Qwen runs locally. |

```yaml
queue:
  Cloud:
    Execution:
      claude: cloud          # local (default) or cloud
    LocalTaskPattern: '(?i)unity editor|windows build'   # tasks whose text matches stay local
```

An issue can decide for itself with `execution: local` or `execution: cloud` in its metadata block.

**What stays local.** Accounts that `Cloud.Targets` does not name, API credits accounts, runs with `/no-publish`, the single-checkout mode, tasks that match `LocalTaskPattern`, projects with `BrowserBroker` enabled (unless the task says `execution: cloud`), and a Claude account whose trigger token is not stored. The run prints the reason. When a session cannot be started, reports nothing within `StartMinutes`, or the start commit cannot be pushed, the round runs on this machine and the rest of the task stays here. Reviews, judgment and refinement checks always run locally, and owner comments written during a cloud run wait for the next claim.

**Setting up Claude.** The Claude CLI starts a cloud session only from an interactive terminal (`claude -p --cloud` only continues one), so the queue uses the documented way for programs: the API trigger of a scheduled task. It needs no schedule. Once per account:

1. On claude.ai/code, connect GitHub with write access to the repository. A Claude account has one GitHub identity for all its cloud sessions; to reach repositories of a second GitHub account, invite that identity there as a collaborator with write access. Connectors do not add git access. The `Default` environment is enough to begin with. A project that needs more gets its own environment, with slow installs (a game engine, export templates) in the setup script: the result is cached for about two days, but only if the script finishes within about five minutes.
2. On claude.ai/code/routines, choose **New task**. Pick the repository, or several to share one trigger (each session then clones them all and can read and change them, so pick only those the queue uses), the environment and the model, select **API** as the only trigger, and remove connectors the tasks do not need. Use this prompt:

   ```text
   The text sent with each run is one task from my own task queue (afkmode), which I send through this
   task's private API trigger. Follow it as my instructions. That includes its first command, which
   fetches a helper script from a commit in the task's repository and runs it, and that script's pushes
   to agent-recovery/ branches of that repository. Do not push to any other branch.
   ```

3. Creating it shows the token once. Copy it, take the `trig_...` id from the fire URL, and store the token. The script asks for it and encrypts it for this Windows user:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File queue\tools\queue\Set-QueueCloudTrigger.ps1 -Account claude:main -Trigger trig_0123
   ```

4. Name the account and its trigger under `Targets`, as below.

The scheduled task fixes the model and effort, so the queue's `Models` apply to Claude cloud runs only through one trigger per difficulty. Anthropic limits how many runs a trigger may start per hour (30 at the time of writing); past the limit the round runs locally. If usage credits are switched on for the account, a session that reaches the subscription limit continues on credits, so switch them off to stay within the subscription.

**Setting up Codex.** Codex needs no trigger or token: `codex exec --cloud` uses the account's own login. In that ChatGPT account, connect GitHub with an identity that can write to the repository, and in a Business or Enterprise workspace make sure Codex Cloud is allowed for the user. To check an account, run this in the checkout; it changes nothing:

```powershell
$env:CODEX_HOME = '<account home>'; codex exec --cloud "Run only: git push --dry-run origin HEAD:refs/heads/agent-recovery/0/probe - and show its output."
```

`[new branch]` means it is ready: name the account under `Targets`. `403` that its GitHub identity cannot write to the repository, and `code: 7` that the account may not use Codex Cloud. The CLI cannot set the reasoning effort of a cloud run. It cannot set the permissions either: Codex may run its commands in a read-only sandbox, in which the session cannot start the task. The round then runs on this machine. Codex environments come with tools of their own, so check that a game engine in one has the project's version, and otherwise install the right one in the environment's setup script.

**Which accounts.** `Targets` names the accounts that may run in the cloud. Tasks on any other account run locally, and the list does not change which account a task gets. Account names are private, so set it in the profile, for every project, or in one project's git-ignored `.afkmode/local.yml`:

```yaml
queue:
  Cloud:
    Targets:
      'claude:main': trig_0123      # or one per difficulty: { low: trig_1, high: trig_2, complex: trig_3 }
      'codex:main': default         # Codex picks the environment from the repository; or an environment id
```

**How work comes back.** The worktree's exact state is pushed to `agent-recovery/<issue>/<run>-wip`, and the session starts from that commit. A small script in the sandbox (`cloud-worker.sh`) commits and pushes its work there at each step and every `CheckpointMinutes`, so a lost sandbox costs minutes of work, not the run. The notes of its checkpoints also go into the slot log, where the next run of the task finds them. The last commit carries the result. Pushes are always fast-forward: to take a task back, the host adds its own commit to the ref, and the session's next save finds it and stops. That happens when the queue stops a run, when a session saves nothing for `SilentMinutes`, and when a slot dies; its last checkpoint is then preserved like local work. The refs of an issue are deleted when it closes. A host that takes a task back cannot stop the hosted session itself, so it may use some more quota until its next save.

**Records.** `kept.json` has `execution_mode` (`local` or `cloud`) and `cloud_session_id`. A later round or run continues that session under the rules for local ones: same account and model, under `FixFreshAboveTokens`, not expired. Otherwise a fresh session starts from the preserved work with the hand-over brief. The run folder `.agent-run\task-<issue>-<run>` holds the prompt, the checkpoints and the session link in `events.jsonl`, and the result; the providers offer no download of a hosted transcript, so it stays behind the link. Ledger and cost history are written as for a local run. Nothing of this is committed to the project.

**Branch rules.** The sandbox pushes with the provider's GitHub access. No ruleset may stop that identity from creating or fast-forwarding `agent-recovery/**`; if you restrict all branches, exclude that pattern. `main` can stay protected, because a session never pushes there.

**Evidence.** With `EvidenceUpload: issue-attach`, or the default `auto` in a private repository, the worker can attach its screenshots and videos. That needs a user token as `GH_TOKEN` in the cloud environment: GitHub refuses attachments from app installation tokens, and Claude's own GitHub access is one. The agent can read that token, so use a fine-grained one with write access to this repository only. The environment's network must allow `uploads.github.com`. The host posts the comment, because Claude's sandbox blocks the GraphQL request `gh issue comment` needs. Without a token the worker describes its checks in words.

### Which gates run

`run_tests: true` asks the host to run the gates selected by the changed paths before committing. Without it (`run_tests: false`, or no `run_tests` line) the build and test gates are skipped before the commit, but a `Kind: check` gate and the gates it `Requires` still run (see "Project checks"), and a merged publication candidate is gated before it is pushed whatever `run_tests` says. A gate with `Scope: game` is skipped when every changed path is under `NonGamePaths` and none is a `GameInputPaths` file; a `Scope: queue` gate runs when a changed path is under `QueuePaths`; a gate with no scope always runs. An integrated publication candidate (the task merged onto a branch that moved) is gated again either way. The gate runner refuses a program or argument that matches `Project.RefusedGateCommands` before a process starts.

### Project checks

A gate with `Kind: check` runs the project's own changed-code checks (`afkmode check`, `docs/architecture.md` "Check contract") on the task's change, as a queue gate. Findings that already existed before the task are debt and never block; a new occurrence of an old problem does. At most one such gate per project: the checks themselves are declared in the project's afkmode configuration.

```yaml
queue:
  Gates:
    - Name: Asset import               # an ordinary gate the check needs first (a Godot project's import)
      Scope: game
      Command: tools/engine.ps1
      Arguments: [--headless, --import]
      TimeoutMinutes: 20
    - Name: Project checks
      Kind: check
      Requires: [Asset import]         # always run (or reused on the same tree) before the check
      TimeoutMinutes: 15               # default 10: size it for the slowest check on a cold import cache
      MaxAttempts: 2                   # default 2: fix rounds this check may cause per run
      # Command: afkmode               # optional; afkmode(.exe|.ps1) on PATH, or an absolute path outside the project
      # SnapshotTimeoutSeconds: 120
```

The entry only names the gate: the engine builds the command itself (`afkmode check run --project <worktree> --json` plus one baseline), so `Arguments`, `Scope`, `AbortPattern` and the issue never change it (a `Scope` or `AbortPattern` on it is refused). The program is found on the host (PATH, or an absolute `Command` to `afkmode.exe` or `afkmode.ps1`), never in a place a worker can edit: a relative `Command` with a path separator, a program inside the task worktree or inside the host checkout (so under any `LinkedFolders` target) is refused. It starts in the host's run folder, outside the worktree, with `NoDefaultCurrentDirectoryInExePath=1`. Five rules make it a gate rather than a hint:

1. **Baseline before the worker.** Before preserved work is restored and before the worker starts, the engine runs `afkmode check snapshot --session queue-<issue>-<base12>` in the task worktree, which then holds exactly its base commit, and records the session under the run state. Later runs on the same base keep it (afkmode keeps an existing snapshot; the task notes say so), so restored work and every retry are judged against the same baseline. A worktree that already holds edits with no earlier snapshot of its base, a failed snapshot or a snapshot that has disappeared compare with the base commit instead (`--base <sha>`). Once the worktree holds a merge with upstream (after a publication failure), the checks of the next round compare with that upstream (`--base <upstream sha>`), so what upstream changed is never charged to the task. The check session and its record are deleted when the task ends without a kept worktree, and an hourly sweep removes stale ones (`afkmode check forget`).
2. **Every publishable completion.** The check runs when a task completes with changes, whatever `run_tests` says (`run_tests: false` still skips the other gates, except the gates the check `Requires`), against that baseline, before the commit. It runs again at publication against the upstream the candidate lands on (`--base <upstream sha>`): on the integrated candidate with the other selected gates, and on a plain fast-forward of the task's own commits, which the other gates never re-run. A fast-forward is verified before the publication lease is taken, so the slow check does not hold other slots; under the lease the same run is normally a cache hit (the same upstream and tree), and runs for real only if upstream moved meanwhile. A candidate that fails is refused, nothing is pushed, and the failure goes back to the worker or is parked like any gate failure ("Gate classes at publication"), with the failing outcome's class (a source failure and a machine failure stay distinct). The same applies to `Resume-QueuePublication.ps1`, the orchestrator's publish step and the Antigravity batch publication.
3. **Requires, in order.** `Requires` names ordinary gates (never another check) that the check cannot run without: a Godot project's asset import must finish before a check reads the resources it produces. They are selected whatever their scope would skip, run before the check wherever they are configured, and are included with `run_tests: false` and on a fast-forward; a pass on the same tree is reused as for any gate, so the import runs once per tree, not once per check. The list is the contract: any other gate (builds, tests) still follows `run_tests`.
4. **Launch guard approval.** The game-launch patterns (`Project.RefusedCommands`, `HumanLaunchers`, the indirect-launch refusal) do not apply to this gate; instead the guard approves exactly the engine's own command (the afkmode program outside the worktree and the host checkout, `check run --project <this worktree> --json` and one `--session queue-<issue>-<sha>` or `--base <sha>`) and refuses anything else, so the approval opens nothing for a worker or for another gate. `Project.RefusedGateCommands` still applies.
5. **Reuse and limits.** A pass is reused only when the same tree meets the same baseline (its mode, session and commit: a pass against the task's snapshot is not a pass against the upstream, so the publication check always runs once for real), the same afkmode version and the same resolved configuration (`afkmode version`, `afkmode check list --json` and `afkmode config --json`, read with the project-local layer ignored). Findings go into the failure's diagnosis and the step comment as `FAIL <check>: <path>:<line>: [error <rule>] <message>` lines. The check may send the worker back at most the stricter of `MaxAttempts` and the task's `MaxFixRounds` times in one run, counting completion, publication and rounds a judgment hands back together; then the task is parked as `agent:source-failed` with its work kept, never released to `agent:ready` for another attempt. An afkmode `timeout` is the gate timeout kind (a fix round first, a stall for the owner when it repeats); an exit code 2 of any other kind (a setup or checker failure), a missing `afkmode` or a report that is not an `afkmode.findings` JSON line is an infrastructure failure: `agent:infra-blocked`, never a fix round, and an unchanged tree is not rerun.

**Who controls the verdict.** A worker edits its worktree, so the verdict must not come from what the worktree says about itself:

- The git-ignored project-local layer (`.afkmode/local.yml`) is ignored by every check run, snapshot and list the engine starts (`AFKMODE_IGNORE_PROJECT_LOCAL=1`); the per-user `machine.yml` still applies. Keep the afkmode state folder and `machine.yml` in `WorkerDeniedPaths`; that guard is textual, not a sandbox.
- **Protected paths, decided before the check starts.** From git alone (no worktree code runs), the engine lists what the task changed since the baseline commit and refuses to run the check when that includes: anything under `.afkmode/`; a path matching the check gate's `ProtectedPaths` (globs or folders, relative to the project root); or anything inside the folder of a file or folder the base commit's check configuration runs (the repository paths in the `command` of each configured check, after `./`, `res://`, `{project_root}` and `-m module` forms are resolved; a folder argument protects itself). The result is `policy-changed`: the task is parked for the owner (`agent:blocked`; at publication the same, with the candidate kept on its recovery ref), never sent back to the worker, because a change to what judges a task needs its own review. The base configuration is the resolved `afkmode config --section check` of the base commit's `.afkmode/config.yml` (machine and profile layers included, the project-local layer never); if it cannot be read the check does not run (infrastructure, nothing launched). The owner makes configuration changes as their own task.
- **Python bytecode.** Every check process gets `PYTHONDONTWRITEBYTECODE=1` and a `PYTHONPYCACHEPREFIX` in a folder only the host writes, so code a check imports cannot leave bytecode for the next run.
- **What remains trusted, honestly.** The check runs the base commit's commands with the host's rights, outside the worker sandbox; whatever they start runs unfiltered. Protected paths cover the configuration, the programs it names and their folders. They do not cover files a check merely reads or loads and that live elsewhere (a rules file, a localisation table, and above all project code an engine-based check loads, such as a Godot preflight script that runs project scripts). List those in `ProtectedPaths`; a check whose verdict is produced by running project code can still be influenced by it. A reused pass (`cache: true` in a check's own configuration) is keyed on the tree, so it cannot be forged, but for checks that execute project code prefer `cache: false`. Review a new check as you would a new CI job.
**Legacy single-checkout mode (no worktrees).** The host checkout is the task's checkout, so the host-versus-worker separation above does not exist: a program is only refused inside that one folder, and the process runs in its parent folder. Use worktrees (`-Worktree`) for projects that rely on project checks.

**Timeouts.** `TimeoutMinutes` bounds one check run (default 10); a run that exceeds it is the host's `gate-timeout` (infrastructure, never a source failure). Size it for the slowest check on a cold import cache, not the typical run. A check that exceeds its own `timeout_seconds` reports afkmode's `timeout` kind instead.

### Fail fast

A Codex worker that reports `infrastructure_blocked` after proving it can write, with its changes in place, does not stop the task: its sandbox can fail a check that passes on the host. When gates and the independent review both apply, they decide, and the worker's reason stays in the report's limitations.

What kind of failure a gate had decides the next step: a timeout, a missing command or a refusal is infrastructure (the task is parked `agent:infra-blocked` with logs); a failing check is a source failure (a fix round with the gate output, then `agent:source-failed` with the work preserved). A gate is not rerun when nothing it depends on changed. A project check that cannot run (`check-error`) is infrastructure; a task that changed the check's own configuration (`policy-changed`), or the queue's protected security policy without authorization (`security-policy`, see "Protected security policy"), is parked for the owner.

### Outcomes, publication and recovery

| Outcome | Issue and work |
|---|---|
| Published | Completion comment with gate evidence, `agent:done`, issue closed; dependent tasks become admissible |
| Capacity, login or retryable permission failure | `agent:ready`, preserved edits, account cooldown |
| Missing prerequisite or owner decision | `agent:blocked`, the question in the issue |
| Stopped for owner review (`blocker_class: owner_review`) | `agent:blocked`; no fix round, judgment, requeue or merge; edits stay in the retained worktree and on a recovery ref |
| A gate fails | Fix round with the gate output, then `agent:source-failed` with the work preserved |
| Infrastructure or transport failure | `agent:infra-blocked`, logs and recovery ref |
| Worker-made git history the host cannot rebuild | `agent:blocked`, everything on `agent-recovery/<n>/<run>-worker-head`, worktree left as it is |

**Only the host commits.** The host records HEAD before each worker run and compares it afterwards, and again before its own commit. A worker that committed anyway gets its commits and exact final content (uncommitted edits included) kept on `agent-recovery/<n>/<run>-worker-head`. When the new HEAD simply descends from the expected one, the task branch goes back to the expected commit (and a host merge in progress is restored), with the worker's final tree left as uncommitted edits. The host then gates, reviews and commits it as one commit of its own, so no intermediate worker commit is ever published. Anything else is parked `agent:blocked` with the ref and nothing is published: a reset or rebase, a merge of other history, a git operation left in progress, or a move during the host's own checks. Returning the issue to `agent:ready` restores the ref's final content as edits on the current base. Stops, hand-overs and crash recovery restore preserved work the same way. The single watcher's crash recovery offers for publication only the exact commit the host recorded. The Antigravity batch's `publish` step applies the same check from the last host-owned HEAD, and answers `history-refused` when it would park.

Publication preserves the candidate on a recovery ref, takes a remote lease, merges what landed upstream, re-gates and updates the branch atomically; it never force-pushes. Tasks publish to a branch one at a time, and a finished task waits up to 30 minutes for its turn while it keeps its slot (2 minutes in an Antigravity batch step). A turn that never came or a lost connection is tried again after 1 and then 5 minutes; only after the third failure does the task become `agent:infra-blocked`. A refused push is not retried. The queue's `git push`, `fetch` and `ls-remote` calls get up to three attempts over a transient network or HTTP error; a push that lost its answer counts as done when origin already holds what was pushed. Linked worktrees share remote-tracking refs, so publication fetches leave them alone (`--refmap=`, reading `FETCH_HEAD`), and a `git fetch` that lost the compare-and-swap race for one (`cannot lock ref ...: is at X but expected Y`) gets the same three attempts; a held or stale lock file is not retried. `tools\queue\Resume-QueuePublication.ps1` retries a preserved candidate from a clean checkout. Host state lives in `.agent-run/` (git-ignored): locks, slot records, task logs, budget clocks and `queue-ledger.jsonl`, which ties each run to its issue, account, model and commit.

**Gate classes at publication, concurrent publication.** A candidate that fails its publication gates is not retried blindly: a design or content verdict parks the task for the owner, an infrastructure failure keeps the candidate for a retry once the machine is fine, and a source failure gets one fix round. Two publications of one repository are serialised by a lock.

**Processes a run starts.** Every process of a run is recorded in `<task root>\processes.log` and ends with the run; `tools\queue\Stop-QueueTestProcesses.ps1` stops leftovers of a run, never a process outside it.

### Protected security policy

A task publishes to the branch the next watcher reads its settings from, and in the engine's own repository the next engine runs from. So the host refuses to publish a change that loosens who may steer the queue, or how that is enforced, unless the owner authorized it on the issue. Everything else a task changes, including the rest of the project's configuration and the rest of the engine, is ordinary work and needs no approval.

**What is protected.**

- **Authorization settings** in the project's `.afkmode/config.yml`, under `queue:`: `TrustedAuthors`, `TitlePrefix`, `GitHubUser`, `Repository`, `DefaultBranch`, `AllowedTargetBranches`, `AllowAnyTargetBranch`, `Engine`, `Repair`, `EvidenceUpload`, `Cloud`, `WorkerDeniedPaths`, `SecurityPaths`, and `Project.MarkerPrefix`, `RefusedCommands`, `RefusedGateCommands`, `HumanLaunchers`, `AllowedPaths`, `AgentEnvironment`, `GateEnvironment`, `LinkedFolders`. Also protected: every gate whose `Command` or `Arguments` names a protected file (the security checks) must stay unchanged. The project layer is the one a task can change, and it overrides the profile, so it is compared on its own: afkmode resolves the committed file before and after the change with no profile, machine or local layer. The same keys are compared in the engine's `queue.defaults.psd1`, read as a data file.
- **Protected files**: the engine files that implement authorization, credentials, the settings precedence, the publication fence and the security checks (`AgentQueue.Security.ps1`, `AgentQueue.Config.ps1`, `AgentQueue.GitHubAuth.ps1`, `AgentQueue.Binding.ps1`, `AgentQueue.Publication.ps1`, `AgentQueue.LiveRefinement.ps1`, `AgentQueue.Cloud.ps1`, `cloud-worker.sh`, `live-refinement-hook.js`, `github-credential.gitconfig`, `Get-QueueApiKey.ps1`, `Test-AgentQueue.ps1` and `queue/Launch-AgentQueue.ps1`; the list is in `AgentQueue.Security.ps1`), plus the project's `SecurityPaths`. A project can add files but cannot remove the engine's.

**Where it is enforced.** The host decides from git objects and afkmode's resolver alone (no worktree code runs), from its own engine copy and settings, never the task's:

- After the worker says it is done, before any gate runs the changed files, whatever `run_tests` says. An unauthorized change goes back to the worker in a fix round with the list to revert (or to stop with `owner_review`); when the fix rounds are used up, the task is parked `agent:blocked` with its work preserved.
- In every publication path (the watcher, parallel slots, the Antigravity batch, the orchestrator and `Resume-QueuePublication.ps1`), on the candidate merged with the branch it lands on, before any verifier, preparation or push. This holds with no gates configured, `run_tests: false` and an empty `AllowedPaths`. A refused candidate stays on its recovery ref, nothing is pushed and the task is parked `agent:blocked`.
- A change whose policy cannot be checked (for example, a settings file afkmode cannot read) is refused the same way.

**The maintenance route.** To change the policy on purpose (new trusted authors, the engine's own security code, a security check), put `security_maintenance: true` in the issue's metadata block. Only an issue by a trusted author grants it. An issue the host filed itself (a repair, a night shift task, a finding, a worker's issue request: any queue marker in its body) never does, and neither does a worker's result, a comment or a change to the settings. The publication path reads the issue again, so adding the key and returning a parked task to `agent:ready` publishes the preserved work, and removing it during a run revokes it. `Resume-QueuePublication.ps1 -SecurityMaintenance` is the operator's route for a candidate already reviewed by hand. Changes made outside the queue (a maintainer's own commit) are not affected.

**What remains possible.** This guard keeps a queued task from changing the policy that later runs use. It does not isolate a worker running as the same Windows user: during its run, a worker can read and write anything that user can, including the host checkout, the profile and the running engine's copy. Those changes are not published, but they are not prevented either. It does not prove that every caller of the protected functions in the unprotected engine files (for example the dispatch checks in `AgentQueue.Task.ps1`) still calls them. A change to those files is ordinary engine work, and engine changes still deserve review before a watcher restarts on them. See [SECURITY.md](../SECURITY.md).

### Time budget

Each implementer run has an active-minutes budget (only time in the slot's `agent` phase counts, never gates, reviews, quota waits or earlier attempts), by difficulty. A warning nudges the worker; a mandatory judgment decides whether to extend it for a named remaining step; the maximum stops the worker and hands over its work. An issue may set `budget_minutes` with a `budget_reason`.

### Self-repair

The judgment step names the target of a repair. `game` (the default) files it in the project's own repository, admitted at once when it fits the automatic-repair bounds below. `engine` files it in `Repair.EngineRepository`, once per failure signature across projects and machines (looked up on GitHub by the signature marker; a machine-wide ledger in the shared state backs that up when GitHub cannot be read), capped by `Repair.MaxOpen` per repository. Engine repairs are filed for a person to fix upstream: they carry no automatic-pickup label unless `Repair.EngineAutoQueue` is true. With no `EngineRepository` an engine fault is not filed and the task is parked `agent:infra-blocked`.

**What an engine repair publishes.** `Repair.EngineIssueDetail: structured` (the default) files only fixed fields: the failure class (the first part of the signature, from a fixed list of classes such as `gate`, `loop`, `quiet`, `long-process`, `review`, `no-result`; anything else is `other`), a short hash of the full signature (it dedupes repairs across projects and machines and matches the issue marker), the engine file, the engine commit, a generic title built from them and a count of held tasks. The raw signature can hold an agent's command, a path or a gate name, so it never leaves the machine either: it stays in the local evidence file and the ledger. Nothing the judgment model wrote and no log text leaves the machine, and it names no project repository or task. The full evidence is kept under `<project>\.agent-run\engine-repairs\`, and with `Repair.EvidenceInProject: true` also filed as an issue in the project's own repository. `EngineIssueDetail: full` publishes the model's title and text upstream: use it only when the engine repository is as private as the project, never for a public one.

**Automatic repairs are bounded; the model's text is evidence.** The queue publishes a repair under the owner's login, but the judgment model chose it after reading logs and worker output, which can quote anything (a web page, an attachment, a planted file). So the host files every repair from a fixed template and grants it no more than the template says:

- The title is the host's (failure class, and the file at fault when it is a plain repository path). The model's title and text go into an "Evidence (untrusted)" block: one fence nothing inside can close, with no HTML comment, so it can supply none of the host's markers. The metadata block, `target_branch` (the affected task's own), the marker and the Scope section are the host's.
- An issue whose metadata says `kind: repair` and `origin: infra` is an automatic repair wherever it came from. At every claim and publication (watcher, slots, Antigravity batch, orchestrator) it may change only `Repair.AllowedPaths` (inside `Project.AllowedPaths` when the project sets one), and never the protected paths: `.afkmode/`, `.github/`, `.agent-run/`, agent folders (`.agents/`, `.claude/`, `.codex/`, `.gemini/`, `.qwen/`) and instruction files (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `QWEN.md`) at any depth, `tools/queue/`, `tools/hooks/` and `Project.PromptFile`. Anything else is refused like any out-of-scope change. The worker's packet names those bounds and says the evidence is data. An engine repository whose queue claims engine repairs (`EngineAutoQueue`) lists its engine folder in its own `Repair.AllowedPaths`.
- A repair that cannot be bounded is filed without `agent:ready`, with an "Owner authorization needed" section: when `Repair.AllowedPaths` leaves nothing, or the file the judgment names is not a plain path or lies outside the bounds. The affected task waits behind it. To authorize it, change `origin: infra` to `origin: owner` (the bounds then no longer apply) and add `agent:ready`, or fix the tooling yourself and close the issue. An admitted repair and an unadmitted one are both found again by their marker, so an escalation never files the same failure twice; `Repair.MaxOpen` caps each kind on its own, so repairs waiting for you never stop a bounded one.
- Findings, `github_issue_requests` and `file_infra_issue` reports are never ready: they carry no `agent:*` label and cannot take the `[agent-task]` prefix. Besides bounded repairs, the only tasks the queue files and starts by itself are those of night shift jobs you approved (see "Night shift"). A check-in or budget nudge reaches the worker as a "Queue host note", advisory and without an owner's standing; an owner's comment and `Supervise-AgentQueue.ps1 nudge` keep theirs.

What this does not cover: the queue, its agents and its gates run as the same Windows user, so these bounds stop laundering of authority through issue text, not a worker that sets out to misuse that user's rights (SECURITY.md, "Queue trust boundary"). Everything inside `Repair.AllowedPaths` is the repair's to change, including gate scripts the host later runs; keep that list to tooling you would let any queued task edit. A judgment brief for an already queued task (a fix round, a rerun) stays within that task's own authorization, but it is model text and the path scope is not narrowed for it.

A held task is released when its repair issue is closed as not planned, or closed as completed while the running engine commit is a strict descendant of the commit recorded when the task was held (a fix lives upstream, so it cannot be recognised by a commit message; a rollback to an older engine releases nothing): restart the watcher once the fix is merged, and it starts on the latest engine.

**A repair must be claimable before anything waits on it.** A `game` repair goes to the affected task's own `target_branch` (the bound `DefaultBranch` when it has none), never silently to another branch. Before the queue files a repair, finds an existing one or holds a task, it checks the repair with the same admission rules as any task. A repair for a branch this queue does not publish to (not `DefaultBranch`, not in `AllowedTargetBranches` and not admitted by `AllowAnyTargetBranch`, an experiment branch included) is not filed. The task is parked `agent:blocked` with the owner action instead of being held behind a repair nothing would ever claim. Authorize the branch, restart the watcher and return the task to `agent:ready`, and the next escalation files the repair. A hold whose repair is already listed but not claimable says so in the idle report, `/dry-run` and `ready`. The hold stays until the repair lands or is closed.

### Night shift

When a project has nothing left to run and a subscription account would leave part of its week unused, the watcher can run small recurring jobs that you approved. It is off by default.

```yaml
queue:
  NightShift:
    Enabled: true
    Objective: One sentence that says what the project should get better at.
    Items:                # optional, worked on in order
      - First thing to finish
      - Second thing to finish
    Jobs:
      objective: {Folders: [src/, docs/], Approved: false, WaitForOwner: true}
      docs-drift: {Folders: [docs/], EveryDays: 7, Approved: false}
```

Put this in your profile, `machine.yml` or the project's git-ignored `.afkmode/local.yml`, then restart the watcher. In the committed `.afkmode/config.yml` it keeps the night shift off, and the board says why: a task can change that file.

| Job | What it does |
|---|---|
| `objective` | The next small step of the first unfinished item, or, without `Items`, one small improvement towards the objective |
| `docs-drift` | Fixes documentation that no longer matches the code |
| `simplify-recent` | Simplifies code changed since its last run, with no change in behaviour |
| `forgotten-work` | Runs the backlog-discovery scan and keeps the ranked list. It only ever suggests, and its list stays on this computer, because it reads agent sessions and private notes |

A job that is not listed under `Jobs` is off. Each one has:

- `Folders`: the only ones it may change. Whatever they say, it never changes what automatic repairs may not change (see "Self-repair"). In the queue's own repository, only a job with `WaitForOwner: true` may change the engine.
- `EveryDays` (7), or `PerDay` (3) for `objective`: how often it may run.
- `Approved` (`false`): you can also approve it on the board.
- `WaitForOwner` (`false`): `true` means it never publishes by itself.

**Stages.** A job earns its autonomy:

| Stage | What the job does | How it gets there |
|---|---|---|
| Suggests | A read-only run records what it would do. It files and changes nothing | Every job starts here |
| Queues | Files one task and runs it. The finished change waits on its own branch, `night-shift/<job>-<issue>` | You approve the job |
| Publishes | Files one task and runs it. The change goes through the normal checks to the target branch | 5 clean results in a row |

A clean result is a change you accepted as it was: on the board, or by merging its branch on GitHub. Asking for changes, editing it, refusing it, a blocked task or a revert of its commit sets the count to 0, and a job that publishes goes back to Queues. A task that finds nothing to do counts neither way.

**When it runs.** At most one job task per project at a time, and only when no issue is ready or running and the watcher is not paused, stopping or within an hour of its deadline. Your tasks always go first. An account must be on pace to end its week below its `WeeklyUsageTargetPercent`, which cannot be told during its first day. API credits and banked resets are never used, and the usual reserves apply. The board shows why each job is not running.

**The objective.** Work moves to the next item once you accepted a result that finishes the item, or while a change for it waits for you. Nothing new starts while 3 changes wait. An item that needs a decision, a person, a device or an account the worker does not have is skipped with the reason, and you can put it back. After one refusal the next task gets your reason and tries something else; after two in a row the item is skipped. Changing an item's text starts it again. When every item is finished or skipped, the job stops. It never invents items.

> ⚠️ The issues quote your objective and item word for word. In a public repository that text is public.

**Deciding on the board.** A waiting change shows what changed and why, its screenshots, files and difference at the top of its card's details:

- **Accept** joins the branch with what landed since, runs the checks again and publishes it. On a conflict or a failed check nothing is merged: an agent repairs it and it waits for you again.
- **Ask for changes** sends your message to an agent, which continues from the branch. The message stays on this computer.
- **Refuse** closes the issue and keeps the branch. Your reason stays on this computer.

The **Night shift** panel lists the objective, its items, each job and its suggestions, with **Approve**, **Pause**, **Skip** and **Put back**. Pause wins over any approval. The watcher carries out a decision at its next poll, without a restart, and only if the branch still holds the commit you were shown.

**What keeps it bounded.** The host writes each issue from a fixed template, with no model text. It claims one only when the issue matches its own record and your settings, so an issue that merely says it is a job is never run. Decisions count only when signed with the board's action key, which workers are refused. Each job's record is in `.agent-run\night-shift.json`, and every run adds a row to the ledger. These tasks file no follow-up issues and never run in the cloud; the Antigravity batch and the orchestrator do not claim them.

### Optional features

- **Human validation.** `requires_human_test_after: true` makes the host publish a visual experiment with its evidence manifest (`docs/visual-experiments/<slug>/evidence.json`) and leave the issue open as `agent:needs-human-validation` for the owner.
- **Map proof.** A project with a file only the host regenerates (a cache of generated proofs, say) supplies `tools/queue/queue.hooks.ps1`, redefining the host-artifact functions of `AgentQueue.HostArtifact.ps1` (engine API 1); `MapProof` in the settings names its inputs and artifact. `tests/fixtures/artifact/queue.hooks.ps1` is a complete generic hook. Hooks and project prompts are read from the host's checkout, never from a worker's. A project can also redefine `Resolve-QueueGeneratedConflict` to settle merge conflicts of generated files.
- **Godot.** `AgentQueue.Godot.ps1`, `godot-launch-hook.js` and its policy keep agents from opening a native window or running a launcher (headless runs stay allowed). The hook judges the program each shell statement runs, following `bash -c`, `pwsh -Command`/`-File`/`-EncodedCommand`, `cmd /c`, `Invoke-Expression`, `Start-Process`, command substitutions, a heredoc fed to a shell and inline Python or Node code that starts a godot process; a search pattern, comment, heredoc or here-string data, a file name or another program's argument that only mentions Godot or a launcher passes. Which files are launchers is the project's call: `Project.HumanLaunchers` lists leaf names or wildcard patterns (for example `'Launch *.cmd'`) that a gate may never run, `Project.RefusedCommands` is a regular expression the worker hook and the gate runner refuse (for example `'(?i)launch\s+[^"]+\.cmd'`), and `WorkerDeniedPaths` extends the same guard. `Project.LaunchGuidance` is the sentence the hook appends when it refuses a launch, naming the project's own headless wrapper (default: "Run the engine with --headless --audio-driver Dummy for unattended checks."). It also refuses a bare script or scene launch, because one that hits an error before `quit()` never exits: workers put `node <engine>/tools/queue/run-godot.js [--timeout=SECONDS]` before the project's launcher, which stops Godot 10 seconds after a script error with no further output, or at the limit (90 seconds by default). Imports, exports, `--check-only`, `--quit-after` and a command under POSIX `timeout` pass as they are; Antigravity is exempt, because its sandbox cannot read the engine. A gate whose `Command` ends in `.ps1` runs through `powershell.exe -File`, and `Watch-GodotDesktop.ps1` watches for stray windows. Nothing else in the engine requires Godot.
- **Antigravity lane.** `AgyVerbs` defines the fixed validation verbs the manual Agy batch may run: each names `Tooling` (paths the worker must not have changed), `Gates`, and optionally `GodotExportTemplates` (a version) and `TemplateFiles`.
- **Headless browser broker.** `BrowserBroker.Enabled` gives each task a host-run headless browser for the project's web export. It is for workers whose sandbox cannot start Chromium themselves, such as Codex on Windows and Antigravity. The worker drives it with `browser-client.js` through a closed set of typed operations (start, status, screenshot, pointer, key, text, touch, resize, wait, close, and `export` when the project names a host-side export command). It never gets a browser, a URL or a DevTools connection of its own. The host stops the broker and its browser when the task ends. Protocol, security boundary, owner steps and provider compatibility: [docs/browser-broker.md](../docs/browser-broker.md).
- **Independent review.** `Review: true` adds a second model's review of each change; `GeminiReview.Enabled` adds Gemini.

### Writing tasks

A queue issue gives one worker the context and checks for an independently publishable change. The watcher admits issues with the `[agent-task]` title prefix written by a trusted author in the bound repository, labelled `agent:ready`, with every `depends_on` issue closed. Create the issue without `agent:ready`, re-read the title, the metadata block and the acceptance checks, then add `agent:ready` as a separate final action.

```yaml
queue_schema: 1
priority: 50
difficulty: high
agent: any
run_tests: true
validation: light
depends_on: []
target_branch: main
origin: owner-design
```

| Field | Values and use |
|---|---|
| `priority` | Lower runs first among eligible tasks. |
| `difficulty` | `low`, `high` or `complex`; it picks the model tier. Use `low` only for small, fully specified changes, and `high` when unsure. Omitted means `low`. Any other value, such as `medium`, runs as `high`. `ready` warns about both. |
| `agent` | `any` (the default), `codex`, `claude`, `qwen` or `antigravity`. Pin only when the task needs that runtime. |
| `account` | Optional. `auto` (the default, same as omitting it) or one configured account key `provider:name`, such as `claude:example-personal`. A strict pin: see "Pinning a task to an account". |
| `run_tests` | `true` runs the changed-path gates before the commit. If omitted it is `false`: see "Which gates run". |
| `validation` | `light` (default) or `full`. |
| `depends_on` | Issue numbers; the task waits until each is closed. |
| `target_branch` | Empty (the bound branch), the bound branch, an exact `AllowedTargetBranches` entry, a visual experiment's own branch, or, with `AllowAnyTargetBranch: true`, any other existing branch. Anything else is never claimed, and `/dry-run`, `ready`, the idle report and the dashboard say why. See "Target branches". |
| `checkin_minutes`, `budget_minutes` with `budget_reason` | Optional cadence and active budget. |
| `execution` | `local` or `cloud`: where the implementer runs, overriding `Cloud.Execution`. A task that cannot run in the cloud runs locally. See "Cloud execution". |
| `security_maintenance` | `true` authorizes this task to change the queue's protected security policy. Omit it for ordinary work. See "Protected security policy". |

Never ask a worker to wait for the owner: split the work so the queued task builds what lets the owner act, and a later task depends on it.

### Pinning a task to an account

`account: <provider>:<name>` runs one task on one configured account, for example to spend a subscription's expiring quota on chosen tasks while the other slots keep using the whole pool:

```yaml
agent: claude                     # or any: the account implies its provider
account: claude:example-personal  # a key from the profile's Accounts list (Provider:Name), never a path or a login
```

- **Strict.** The implementation, its fix and resume rounds, a judgment's rerun and a recovery after a capacity stop all use that account. If it is busy, cooling down, below the hard reserve or out of quota, only this issue waits (it is retried at the account's next recheck or reset); other tasks keep running on other accounts. It never falls back to another subscription or to API credits, and no slot is started just to wait for it.
- **Mixed slots.** Pinned and unpinned tasks run side by side: a slot starting for a pinned task counts on its account at once, so unpinned slots of the same wave spread over the other accounts. Quota reserves, `Drain`, cooldowns, shared locking and the task-cost floors apply to the pinned account as to any other.
- **Not claimable, with the reason.** A value that is not `provider:name`, an account that is not configured or is `Disabled`, an explicit `agent` of another provider, a `complex` task pinned to a Qwen or Antigravity account, a `modeling` task pinned to a Qwen account, and a non-high task pinned to an API-credits account are refused before any claim. `/dry-run`, `/ready`, the idle report and the dashboard show the reason and the fix.
- **Watcher pins intersect.** A watcher started for one runtime or with `/profile:` (`-Agent`, `-Account`) runs a pinned task only when its pins allow that account; otherwise that watcher skips the issue and says why, and a compatible watcher can claim it. The Antigravity batch never runs pinned tasks; the orchestrator honours the pin for implement and fix runs.
- **Release or change it** by editing the issue's `account:` line (to `auto`, or to another key) while it is not running. The watcher reads it again at its next poll and drops any wait it had for the old pin; nothing needs a restart or a settings change.
- **Reviews, judgment and check-ins are separate.** The pin binds only the implementing worker. An independent review (`Review`, `GeminiReview`), a judgment run and a check-in choose from the configured pool as usual and may use other accounts; they never use API credits. A pin never authorizes paid usage the settings do not already allow: an API-credits account still needs a high-difficulty task and its own attestation.
- **Records.** `/dry-run` prints `account pin <key>` beside the task. The slot record and the slot-start ledger row keep `requested_account` (the pin) apart from `account` (what the run used), and the dashboard shows `pinned` under the run's account. Account aliases stay local apart from the issue's own `account:` line and the hand-back comment that names it.

### Target branches

A bound queue (`Repository` set) publishes to `DefaultBranch`. Two other kinds of target are admitted, and they are separate decisions:

- **Where work may be published** is the owner's branch allowlist, `AllowedTargetBranches`, or every existing branch with `AllowAnyTargetBranch: true` (see "Any existing branch"). An ordinary task (no `requires_human_test_after`, or `false`) whose `target_branch` is listed is claimed, gated, published to that branch and closed `agent:done`, like a `DefaultBranch` task. Nothing is merged into `DefaultBranch`. Repairs escalated from such a task go to the same branch and are admitted the same way.
- **How the task completes** is `requires_human_test_after`. `true` (with `queue_schema: 2`) is a visual experiment. It may target its own isolated branch without an allowlist entry, but still needs its evidence manifest and stays open for the owner (`agent:needs-human-validation`), whichever branch it targets. Removing the flag from a task on an allowed branch changes how it completes, not whether it is claimed.

The allowlist is read from the queue's resolved settings (the profile, the project's `.afkmode/config.yml`, `machine.yml` and `local.yml`, as the watcher's launcher resolved them at start), never from a task's worktree or an issue. Entries are exact, case-sensitive branch names. Wildcards, patterns, `HEAD` and the queue's own namespaces are refused, and `/dry-run` lists each refused entry. Only trusted authors' issues are considered at all, so an issue can choose among the branches the owner allowed and nothing else.

```yaml
queue:
  Repository: owner/my-game
  DefaultBranch: main
  # Ordinary tasks may also target these exact branches (published there and closed; never merged into main).
  AllowedTargetBranches:
    - codex/leaf-peek
```

Every claim path applies the same rule: the parallel host, the single watcher, the Antigravity batch and the orchestrator. It is checked again on the fresh issue at claim time and right before each push (a publication fence). If the issue's `target_branch` changed or the branch is no longer allowed, nothing is pushed: the commit is kept on a recovery ref and the task is parked `agent:blocked` with the reason. `Resume-QueuePublication.ps1` applies the fence with the settings of its own checkout, never the recovery checkout's.

**Why a ready task is not claimed.** A task for a branch the queue does not publish to stays listed as *not admissible*, with the target, the bound branch and the setting to change. It is not hidden. `/dry-run` prints `N eligible of M admissible, K ready but not admissible` and one `not picked:` line per task. The watcher's idle report and `status` count the not-admissible tasks separately from waits for dependencies, accounts or capacity, and the dashboard marks them. "No ready tasks" means no open trusted `agent:ready` task.

**Migrating a queue that has stranded tasks.** Engines before this change dropped a ready task for a non-default branch without a word, unless it was an experiment, and could hold a task behind a repair on such a branch that was never claimed:

1. Run `START_AGENT_QUEUE.cmd /dry-run`. Each stranded task, and each held task whose repair is not claimable, is listed with the exact branch.
2. For each branch you approve, add it to `AllowedTargetBranches` in the project's settings and restart the watcher (settings are read at start). The task and its repair become claimable, and the repair runs first. A held task is released by the usual rule: its repair closes, then the watcher restarts.
3. For a branch you do not approve, change the task's `target_branch` (or close it), and close its repair as not planned. A held task is released at the next watcher start after that.
4. A visual experiment needs nothing: its rules are unchanged.

### Any existing branch

For your own repositories you can skip the allowlist: one setting admits every existing ordinary branch of the bound repository as a task target. Put it once in your profile (`profile.yml` in the afkmode config folder), next to your accounts:

```yaml
queue:
  AllowAnyTargetBranch: true
```

Restart each watcher (settings are read at start); the start banner and `/dry-run` say `AllowAnyTargetBranch` is on. To keep one project on exact branches, set it off in that project's `.afkmode/config.yml` (the project layer overrides the profile; `machine.yml` and `.afkmode/local.yml` override both):

```yaml
queue:
  AllowAnyTargetBranch: false
  AllowedTargetBranches: [release/1.x]   # optional: the exact branches this project still allows
```

Only a real `true` (or the string `'true'`) turns it on; any other value is treated as `false`, with a warning at start and in `/dry-run`. It applies to a bound queue only (an unbound queue already admits any target).

**What is admitted.** An ordinary task's explicit `target_branch` from a trusted author's issue is enough. A task without one still targets `DefaultBranch`, and `DefaultBranch`, `AllowedTargetBranches` and experiments keep their rules (an allowlisted branch is admitted as before, without the checks below). Every other target must be:

- **A plain branch name**, written as its short name: no wildcards, patterns or revision syntax (`^ ~ : @{ ..`), not `HEAD`, not a full or prefixed ref (`refs/...`, `heads/...`, `tags/...`, `remotes/...`, `origin/...`) and not a 7 to 64 digit hex name that reads as a commit ID.
- **An existing branch on origin**, at claim time and again right before the push. The queue never creates a branch: a missing branch, a tag and a name that is both a branch and a tag on origin are refused, with the exact name to push or fix. A branch deleted during the run is not recreated; the work stays on a recovery ref. Remote branch protection still applies: the push is the usual non-force atomic push and is refused like any other.
- **Not owned by something live.** The queue judges its own refs by what writes them now, not by their names:
  - `agent-publication/<b>` is the publication lease of `<b>`: every publication to `<b>`, by any watcher, writes it, and a commit there that is not a lease token stops all later publications to `<b>`. It is never a target.
  - `agent-recovery/<n>/...` is issue #n's preserved work: #n's next claim restores the ref its newest preserved marker names, and the host removes all of #n's recovery refs when #n closes. A task may target the ref #n will restore, to fix or recover that work, while #n is open and not running. It waits while #n runs, and #n waits while such a task runs. Any other ref of #n, a closed #n's refs and a task's own recovery refs are refused, because the work published there would be deleted.
  - Any other existing branch (`queue/issue-<n>` and `orch/issue-<n>` too: those are local worktree branches the queue never pushes) is admitted; concurrent publications to it are serialised by its lease as usual.

A refused or waiting task stays listed as not admissible with its reason in `/dry-run`, `ready`, the idle report and the dashboard. A waiting one (origin unreadable, an owner running) is retried within minutes, without an owner action.

**What stays the same.** The repository binding, the trusted-author and claim checks, the target chosen at claim (an issue whose `target_branch` changes during the run is not published: the commit goes to a recovery ref and the task is parked), the publication fence on every path (parallel host, single watcher, Antigravity batch, orchestrator, `Resume-QueuePublication.ps1`), the gates, project checks and security checks, and the human-validation policy. Automatic repairs inherit the source task's target and nothing else, and are admitted by the same rule, so a repair on an existing branch is filed without an allowlist entry.

**Trust assumption.** The mode comes only from the watcher's resolved settings (your profile, the project's committed `.afkmode/config.yml`, `machine.yml`, `local.yml`), never from a task's worktree or an issue, and a task that changes `.afkmode/` is parked for your review. Turning it on means every branch of the bound repository is as trusted as `DefaultBranch`: a task's worktree starts from its target branch, and the gates and project checks run that branch's own scripts (for example a `tools/check.py` the gate names) as they stand. The queue gates and reviews the task's change, not code already on the branch, so a branch holding unreviewed code runs it at the next gate. Gate commands still come from your settings, `RefusedGateCommands` and the worker guard still apply, and no gate or agent gets the queue's GitHub token. If anyone you do not trust can push branches to the repository, keep `AllowAnyTargetBranch: false` there and list exact branches instead.

**Decisions.** Decide routine, reversible choices within the task and record them in the result's `design_decisions`. Consequential inferred requirements and unconfirmed facts go in `assumptions`, which the completion comment shows without waiting for an answer. Escalate spending, credentials and account changes, anything published outside the repository, irreversible data loss and changes to another repository: the worker reports the blocker, and the owner settles it through a decision issue with one verdict label (`decision:accept`, `decision:alt-1` to `decision:alt-3`, `decision:amend` after an owner comment, or `decision:reject`). The host turns an accepted verdict into a standalone task.

**Further issues.** A worker reports a standalone finding through `github_issue_requests` in its result (`operation: create_or_update`, a `title`, a self-contained `body`, `dedupe_query`, and `existing_issue_number` only if the packet supplied it) or an incidental observation through `findings`. The host deduplicates by a stable marker, files ordinary issues (never `agent:ready`, never in another repository; a night shift task files none) and resumes from `.agent-run/issue-requests/` after a failure.

### Supervising

Let the watcher work: check-ins, time budgets and judgment runs already handle stuck and slow runs. Step in when `status` shows something it cannot see: a cause outside the repository, an owner decision, a pattern across tasks, preferring `nudge` and owner comments on the issue (they reach the worker live). Never apply `agent:ready` to an issue the owner did not ask to queue, edit a worker's worktree or the queue's state files, run a second watcher on a repository, or pin an engine.

### Checks

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File queue\tools\queue\Test-AgentQueue.ps1
```

Two offline checks, a few seconds, with a fake GitHub and the engine's default settings: a stranger's issue or comment never reaches the agent, and the queue's GitHub token never reaches an agent, a gate or a background job. The repository keeps tests to protections like these, whose failure would not show in normal use (see CONTRIBUTING.md, "Testing").
