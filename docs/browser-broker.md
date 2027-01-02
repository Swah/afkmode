# Headless browser broker for queue workers

Protocol **`afkmode.browser/1`** (interface version 1). Engine files: `queue/tools/queue/AgentQueue.Browser.ps1` (host lifecycle), `browser-broker.js` (the broker), `browser-delivery.js` (its path checks and worktree writes), `browser-client.js` (the worker's client). It is opt-in and off by default: a project that does not enable it runs exactly as before.

The broker lets a sandboxed queue worker check a project's local web export in a real headless browser: load a page, take screenshots, and send bounded pointer, keyboard, touch and resize input. The queue host starts it and it serves only that export. The worker gets a small set of typed operations and no browser of its own.

## Why a broker: the diagnosis

On 2026-12-12 one diagnostic script ran twice on Windows 11 as the same Windows user: once from ordinary PowerShell and once under `codex sandbox` (codex-cli 0.177.1, the unelevated restricted-token sandbox the queue's Codex workers use). The script itself is not part of the repository.

| Probe | Ordinary host | Codex sandbox |
|---|---|---|
| Write a file in the worktree | ok | ok |
| Write `%TEMP%`, `%LOCALAPPDATA%` | ok | **access denied** |
| Create a named pipe (default ACL) | ok | ok |
| Open the pipe it just created | ok | **access denied** |
| Loopback listen and self-connect; connect to a host listener | ok | ok |
| `chrome.exe --headless --user-data-dir=<worktree folder> --screenshot` | exit 0, PNG written | exit `0xFFFF7001`, no PNG, profile folder written |

Chrome's stderr under the sandbox shows `crashpad registration_protocol_win.cc: CreateFile: Access is denied. (0x5)` and then `FATAL: mojo platform_channel.cc: Check failed: Access is denied. (0x5)`. An earlier attempt reproduced this with a real sandboxed Codex worker and the same result came back with `--disable-crash-reporter`, `--no-sandbox`, `--single-process` and with Microsoft Edge. The `--no-sandbox` and `--single-process` runs only tested whether the failure depended on Chromium's own sandbox; the broker never uses those flags.

**What the evidence shows:** the browser has a usable profile folder and loopback is open. It still dies at its first IPC step: it creates a named pipe for its Mojo channel and cannot open it, the same access-denied error the probe gets when it opens its own pipe. Chromium's renderer sandbox is not the cause, because the failure stays the same without it. **Not established:** which ACE of the restricted token's default DACL causes the denial. No owner-side setting was changed to find out. Node's `child_process` with piped stdio fails in the sandbox for the same reason, while file-backed stdio works. PowerShell runs in ConstrainedLanguage there.

Claude workers on Windows run without an OS sandbox, so `chrome --headless` works directly (exit 0 from a Claude queue worker on the same machine). Antigravity's terminal sandbox refuses any read outside the workspace (`agy` 1.5.30: EPERM), so it gets its answers inside the worktree; see "Delivery modes" and "Compatibility".

So the browser runs on the host side. Nothing about the worker's sandbox changes: no elevation, no `danger-full-access`, no extra writable or readable root and no new listener reachable from other machines.

## Security boundary

- **Host-owned code and settings.** The host starts `browser-broker.js` from its pinned engine copy (`.agent-run/engine/<sha>/`), never from the worker's checkout, with a settings file in the host's own state folder. The browser is an absolute path from `machine.yml`. It must be `chrome.exe`, `msedge.exe` or `chrome-headless-shell.exe`, outside the project checkout and every worktree, and it can optionally be pinned by SHA-256 (checked again at every launch). The broker refuses to start if the export or the requests folder is outside the worktree, or if the state folder or the browser is inside it.
- **Scrubbed environment.** The broker and browser get an allow-list of Windows variables, a private `TEMP`, the run marker and the session token. No GitHub token, API key or account home reaches them.
- **Bound to one run.** Each run gets a fresh random 256-bit session token, which is in the worker's environment only. A request must carry the run id and that token (compared in constant time). It must be issued after this broker started and at most two minutes ago, and its `id` must equal its file name. Anything else is refused. Parallel runs have separate worktrees, tokens, state folders, profiles and ports. The worker's sandbox can write only its own worktree, so it cannot place a request in another run's folder.
- **Closed protocol.** Only the operations below are accepted. Unknown operations, fields or arguments are refused, so there is no script evaluation, raw DevTools access, navigation outside the export, file path, download, command-line option or external URL. Pages are relative paths of the export with an optional plain query string. Screenshot names match `[A-Za-z0-9][A-Za-z0-9_-]{0,63}`. Every number has a range.
- **Filesystem.** Requests are read from `<worktree>/.agent-run/browser/requests`. They must be plain files of at most 16 KiB, and every path component from the worktree down must be a plain folder: a junction or symbolic link is refused. Responses, screenshots, the browser profile and the log are written to the host's state folder. That copy is the record for evidence and logs. Only in worktree delivery (below) does the broker also write where the worker can, and only under the same rules as requests, checked right before each write: every folder from the worktree root to `.agent-run/browser/responses` or `screenshots` must be a plain folder that resolves to exactly that place (no junction, symbolic link or other redirection); each file is created new under a temporary name, written, and given its final name with a hard link in the same folder, which fails rather than replace any existing name (a file, a link or a junction); a response is at most 256 KiB and a screenshot 64 MiB. A refused write is logged and leaves nothing outside the worktree. `Test-AgentQueue.ps1` checks this with junctions planted at each place. Served files are resolved the same way: canonical, inside the export, with no link on the way, no hidden, `..`, stream or device segment, only known web file types, and a size cap.
- **Web content.** The worker's page is untrusted. Three independent layers keep it local:
  1. The broker's loopback origin (`127.0.0.1:<random port>`) is also the browser's only proxy (`--proxy-bypass-list=<-loopback>`). It serves exactly that origin, checks the `Host` header against DNS rebinding, and refuses other hosts, other loopback ports, `CONNECT` tunnels, WebSocket upgrades and anything other than `GET`/`HEAD`.
  2. DevTools request interception on the page fails every request that leaves the origin.
  3. A strict Content-Security-Policy limits loads and connections to `'self'`.

  Name resolution is disabled (`MAP * ~NOTFOUND`), WebRTC cannot send UDP around the proxy, and pop-ups and new windows are closed. Chromium's own sandbox stays on.
- **No owner data.** Each browser launch gets a fresh profile inside the host state folder, which is deleted when the browser closes. The owner's browser profile and credentials are never used.
- **DevTools over a pipe.** The broker drives the browser with `--remote-debugging-pipe`, so no debugging port is open to anything else on the machine.

The only code the broker runs in the page is its own fixed WebGL2 probe. It runs in an isolated world, never runs worker input, and reports whether WebGL2 is available and on which renderer. It runs once per page load and releases its context, because Chrome keeps only 16 per page and then drops the oldest, the page's own.

## Owner-side behaviour

No visible window, focus change, OS-level input or sound: the browser is `--headless` with `--mute-audio`, input goes to the page through DevTools, and processes start with `CreateNoWindow`/`windowsHide`. A foreground-window check before and after a sandboxed end-to-end run found the foreground window unchanged. Native Godot rendering is not involved.

## Lifecycle and limits

- **Start.** When the project opts in, the host starts one broker per task in a worktree, after the claim and before the first worker round. Fix rounds in that task use the same broker. A run that only resumes a deferred review gets none. It waits up to 20 s for `ready.json`. An enabled broker that cannot start is a host error (`agent:infra-blocked`). The issue comment names the reason without local paths, and the full diagnostic goes to the host console, the run's `processes.log` and `browser/<issue>-<run>/broker.log` in the queue state folder. The browser itself starts only on the worker's `start` request. If it fails, the worker gets `browser_start_failed` with the exit code (hex) and the last stderr lines.
- **Stop.** When the task ends, whatever the outcome (done, blocked, failed, released, Ctrl+C), the host writes a stop file. The broker then stops a running export, closes the browser, deletes the profile and the requests folder, and exits. The host then removes all of `<worktree>/.agent-run/browser` without following links. Anything still carrying exactly the broker's run marker is then stopped, the profile and temp folders are removed, and the `AGENT_QUEUE_BROWSER_*` variables are cleared. Only processes with that marker are touched. The owner's browsers have no marker and are never stopped.
- **Host crash.** The broker checks every second that the host process is alive. When the host was killed hard in a test, the broker exited 1.2 s later, its browser exited, and no browser process or profile remained. A leftover from a crash also carries the run marker, so the next task's stale sweep stops it.
- **Limits** (broker defaults; `queue.BrowserBroker` can tune the first five):

| Limit | Default |
|---|---|
| Browser idle close (`IdleMinutes`) | 15 min without a request; `start` reopens it |
| Broker lifetime (`LifetimeMinutes`) | 360 min |
| Browser start (`StartSeconds`) | 45 s |
| Screenshots per run (`MaxScreenshots`) | 400 |
| Served file size (`MaxFileMegabytes`) | 512 MB |
| One DevTools step | 20 s |
| Requests per run | 5000 |
| Request size, age | 16 KiB, 2 min |
| Viewport | 320..3840 × 240..2160 |
| Host export (`ExportTimeoutMinutes`) | 10 min, 1..120 |

## Enabling it for a project (owner steps)

1. In the project's `.afkmode/config.yml` (committed by the owner; a task that edits `.afkmode/` is parked for review):

   ```yaml
   queue:
     BrowserBroker:
       Enabled: true
       ExportRoot: build/web        # project-relative; each task serves this folder of its own worktree
   ```

2. In this machine's `machine.yml`, set the approved browser (single quotes for a Windows path):

   ```yaml
   queue:
     BrowserBroker:
       Browser: 'C:\Program Files\Google\Chrome\Application\chrome.exe'
       BrowserSha256: ''            # optional pin: (Get-FileHash -Algorithm SHA256 <path>).Hash
   ```

   A pin must be updated whenever the browser updates, or the broker refuses to start. A separately installed `chrome-headless-shell.exe` (Chrome for Testing) does not auto-update.

   Optionally, in the project's `config.yml`, name the export the host runs for the worker (see "Host-side export"):

   ```yaml
   queue:
     BrowserBroker:
       ExportCommand: 'tools\export_web.ps1'   # project-relative file, or a program on PATH
       ExportArguments: []
       ExportTimeoutMinutes: 10
   ```

   A Godot project can name its engine directly, with `--headless` and `--export-release Web build/web/index.html` in `ExportArguments`.

3. Restart the watcher. Settings are read when it starts.

Node.js on `PATH` is already a queue requirement.

## Worker interface

The task packet gets a "Headless browser (host broker)" section and the worker's environment gets these variables:

| Variable | Meaning |
|---|---|
| `AGENT_QUEUE_BROWSER_CLIENT` | absolute path of `browser-client.js`: the engine copy, or in worktree delivery `<worktree>\.agent-run\browser\browser-client.js` |
| `AGENT_QUEUE_BROWSER_REQUESTS` | `<worktree>\.agent-run\browser\requests` |
| `AGENT_QUEUE_BROWSER_RESPONSES` | where answers appear: the host-only responses folder (readable, not writable, by the worker), or in worktree delivery `<worktree>\.agent-run\browser\responses` |
| `AGENT_QUEUE_BROWSER_RUN` | the run id |
| `AGENT_QUEUE_BROWSER_SESSION` | the run's session token |
| `AGENT_QUEUE_BROWSER_PROTOCOL` | `afkmode.browser/1` |
| `AGENT_QUEUE_BROWSER_DELIVERY` | `host` or `worktree` |
| `AGENT_QUEUE_BROWSER_EXPORT_MINUTES` | set only when the project configures a host-side export: its time limit |

If `AGENT_QUEUE_BROWSER_CLIENT` is not set, the run has no broker. A project's tooling should check for it and report that the browser route is unavailable rather than try to launch a browser itself.

### The client

```text
node "%AGENT_QUEUE_BROWSER_CLIENT%" <operation> [--name value ...]
```

It prints one JSON response. Exit code: `0` the operation succeeded, `1` the broker refused or failed it, `2` no broker (`not_enabled`) or no answer in time (`no_answer`, 120 s for `start`, 60 s otherwise; `--timeout <s>` overrides). `screenshot --evidence` also copies the PNG into `AGENT_QUEUE_EVIDENCE_DIR` as `<name>.png`. `export` waits for the configured limit plus a minute. The client is plain Node with no dependencies. Run it as a child process with stdio inherited or redirected to files: in the Codex sandbox, piped stdio from Node's `child_process` fails (see the diagnosis).

### Operations

| Operation | Arguments | Result |
|---|---|---|
| `start` | `page` (default `index.html`, may carry `?query`), `width` 1280, `height` 720, `touch` false | `helper: "ready"`, `browser_pid`, `url`, `load_event`, `webgl: { webgl2, vendor, renderer }`. Opens the browser if needed and (re)loads the page. |
| `status` | none | broker and browser state, `url`, `title`, last 30 console lines and exceptions, `dialogs` (the last 10 message boxes the page opened since `start`; the broker closes each at once, because an open one stops the page), refused requests, `webgl` (asked once per page load), limits, `last_browser_exit` |
| `screenshot` | `name` | `path` (the PNG the worker can read: in the host state folder, or in worktree delivery `.agent-run/browser/screenshots/<name>.png`, numbered `<name>-2.png` and so on when the name repeats, with the host copy in `host_path`), `bytes`, `width`, `height`, `sha256` |
| `pointer` | `action` `click`/`double_click`/`down`/`up`/`move`/`drag`/`wheel`, `x`, `y`, `to_x`, `to_y`, `steps` 1..60, `button` `left`/`right`/`middle`, `delta_x`/`delta_y` ±5000, `modifiers` | the action |
| `key` | `key` (letter, digit, `- = , . / ; ' [ ]`, `Enter`, `Escape`, `Tab`, `Backspace`, `Delete`, `Space`, arrows, `Home`, `End`, `PageUp`, `PageDown`, `Shift`, `Control`, `Alt`, `F1`..`F12`), `action` `press`/`down`/`up`, `hold_ms` ≤5000, `modifiers` | the key |
| `text` | `text`, 1..256 printable characters | the character count |
| `touch` | `action` `tap`/`start`/`move`/`end`/`swipe`, `x`, `y`, `to_x`, `to_y`, `steps` (needs `start` with `touch`) | the action |
| `resize` | `width`, `height` | the new viewport |
| `wait` | `ms` ≤10000 | the time waited |
| `close` | none | the browser closed (the broker stays up for another `start`) |
| `export` | none | the host ran the project's export: `exported`, `seconds`, `exit_code`, `log_tail` (last 20 lines). A failure is `export_failed` with the same fields and `timed_out` in `details`; a project without an export gets `not_configured` |

Coordinates are CSS pixels in the viewport. `modifiers` is a list of `Shift`, `Control`, `Alt` (client: `--modifiers Shift,Control`).

**Readiness is not rendering.** `helper: "ready"` only means the broker and browser run. `webgl.webgl2: true` only means the browser offers a WebGL2 context, with the renderer named (on this machine `ANGLE (NVIDIA ... Direct3D11)`, a hardware path; a software one shows `SwiftShader`). Whether the page actually draws is shown by a screenshot and by the page's console in `status`.

### Delivery modes

- **Host** (Codex, Claude, Qwen): the broker writes answers and screenshots only into its state folder, and the worker reads them there. Codex's sandbox can read outside the worktree, though it cannot write there.
- **Worktree** (Antigravity): `agy`'s terminal sandbox cannot read outside the workspace, so the broker also writes each answer and screenshot into `<worktree>/.agent-run/browser/responses` and `screenshots`, under the rules in "Security boundary". The host puts a copy of the client in `.agent-run/browser/` with a `channel.json` holding the same values as the variables, which the client reads when a terminal does not pass them through. The worker may change these copies, but they only ever act for its own run. No host folder is added to the sandbox: no `--add-dir`, and `allowNonWorkspaceAccess` stays false. `--evidence` cannot reach the evidence folder from that sandbox, so the packet tells the worker to copy screenshots into `.agent-scratch/<task>/` and list them under `evidence`.

The host picks the mode from the task's runtime: worktree for Antigravity, host for the others. `.agent-run/` is git-ignored, so none of this is published.

### Host-side export

A project whose export needs a native engine that writes outside the worktree (Godot writes `%APPDATA%`) cannot export from inside a sandbox. With `ExportCommand` set, the worker calls `export` and the broker runs that command in the worktree, on the host, outside the sandbox:

- The command and arguments come only from the owner's configuration. The host resolves them like a gate (a project-relative file, or a program on PATH; a `.ps1` runs through Windows PowerShell; `.cmd` and `.bat` are refused) and applies the gates' checks before the broker starts: the project's refused gate commands, and Godot only with `--headless` and no display-driver override.
- It gets the broker's scrubbed environment (allow-listed Windows variables, a private `TEMP`, no GitHub token, key or account variable, and no session token), plus the project's `GateEnvironment` and `AGENT_QUEUE_AGENT=1`, as gates do. It carries the broker's run marker, so the task-end sweep stops anything it leaves.
- On timeout (`ExportTimeoutMinutes`) or broker shutdown its whole process tree is stopped. The answer has only success, duration, exit code and the last 20 log lines; the full log is `export.log` in the state folder.

As with gates, the export runs the worktree's own files (the project's export scripts and settings) with the owner's rights, so it runs only what the owner configured, at the worker's request.

**Why an operation and not a host step before each round.** Both are about as small to build. A step before a round builds only what the worker had before that round, so a worker could not see the change it just made until a fix round. The operation reuses the broker's existing channel, environment scrubbing, lifecycle and cleanup, adds no new hook to the round loop, and lets the worker rebuild after each edit. It does not take a gate slot (`GateConcurrency`).

### The file protocol (for tools that do not use the client)

A request is a JSON file `<id>.json` in `AGENT_QUEUE_BROWSER_REQUESTS`. `id` matches `[A-Za-z0-9_-]{1,64}`. Write it to a temporary name first and then rename it, as the client does. The request is exactly:

```json
{ "protocol": "afkmode.browser/1", "id": "<id>", "run": "<AGENT_QUEUE_BROWSER_RUN>",
  "session": "<AGENT_QUEUE_BROWSER_SESSION>", "issued": 1765569600000, "op": "start", "args": { "width": 1280 } }
```

`issued` is milliseconds since the Unix epoch. The response appears as `<id>.json` in `AGENT_QUEUE_BROWSER_RESPONSES`:

```json
{ "protocol": "afkmode.browser/1", "id": "<id>", "ok": true, "op": "start", "result": { } }
{ "protocol": "afkmode.browser/1", "id": "<id>", "ok": false, "op": "pointer", "error": { "code": "invalid_arguments", "message": "x must be an integer 0..1279" } }
```

Requests run one at a time in file-name order. Error codes: `unauthorized`, `wrong_run`, `stale_request`, `unsupported_protocol`, `invalid_request`, `unknown_operation`, `invalid_arguments`, `invalid_page`, `invalid_name`, `invalid_key`, `not_started`, `touch_disabled`, `limit_reached`, `navigation_failed`, `browser_start_failed`, `screenshot_failed`, `not_configured`, `export_failed`, `failed`. The client adds `not_enabled`, `no_answer` and `usage`. A later protocol version changes the `protocol` string, and the broker refuses versions it does not know.

### Serving a Godot web export

Files are served with `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp`, so a threaded Godot 4 export gets `SharedArrayBuffer`. `.wasm`, `.pck`, `.js`, `.html` and the usual image, audio and font types are served. Hidden files and unknown extensions are not. Export into `ExportRoot` before calling `start`, or call `export` when the project configures a host-side export.

## Compatibility

| Provider | Direct browser in the worker | Through the broker |
|---|---|---|
| **Codex** (unelevated Windows sandbox, `workspace-write`) | fails (see the diagnosis) | **verified**: with a real sandboxed Codex worker in an earlier attempt, and again under `codex sandbox` against the current code: `start` (WebGL2 on the GPU), click, key, touch, resize, screenshot, `status`, `close` |
| **Claude** (no OS sandbox on Windows) | works | works: the client was driven from a Claude queue worker's shell |
| **Antigravity** (`agy` terminal sandbox) | not probed | **verified with worktree delivery** (2026-12-13, `agy` 1.5.30, `gemini-4-hydrogen-medium`, `--sandbox`, the queue's worker settings): from the sandboxed terminal, `node .agent-run/browser/browser-client.js` ran `export` (on the host), `start`, a `pointer` click and `screenshot`, all `ok`, with the screenshot read from the worktree. With host delivery every call would end in `no_answer`, because the sandbox cannot read the state folder |
| Qwen | not probed | not verified |

The Codex `--evidence` copy works in queue runs, which add the evidence folder as a writable root. Plain `codex sandbox` does not add it, so there the copy reports `evidence_error`. So does Antigravity's sandbox.

## Known limitations

- One page target per run, driven one request at a time. There are no multiple tabs, no file uploads and no clipboard.
- The page's own console is visible only through `status` (last 30 entries, each clipped to 500 characters).
- Request interception covers the page target. Dedicated or service workers rely on the proxy and CSP layers, which already refuse every other destination.
- Chromium's own background requests (component updates, Google endpoints) are refused by the proxy and show up in `status.recent_refusals`. They do not affect the page.
