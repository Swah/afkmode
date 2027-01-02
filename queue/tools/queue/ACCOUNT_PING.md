# Ping every subscription account

Double-click `tools\queue\PING_ALL_ACCOUNTS.cmd` from a Windows checkout, or run:

```powershell
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1
```

The launcher requires PowerShell 7 (`pwsh.exe`). Running the `.ps1` directly from
Windows PowerShell 5.1 automatically relaunches it under `pwsh.exe` when available.

This starts untouched Codex quota windows only when needed and makes one inexpensive
model request per saved Claude subscription and each requested Antigravity model pool.
It reports ping results, quota usage and reset dates, and a separate banked reset summary
with the available count and next expiry. This is not the agent queue: no task is claimed,
no issue is changed, no game tests run, and the ping never adds Antigravity to `AutoOrder`.
It needs no game project.

The account list is the `Accounts` of the queue settings (read through `afkmode config`), **plus**
`PingAccounts` (logins worth keeping warm that the queue never uses, with the same entry shape) and
Antigravity's two current quota groups (backed by one official `agy` CLI installation):

- Codex and Claude: every `Accounts` and `PingAccounts` entry of those providers, as `codex:<name>` and `claude:<name>`
- Antigravity (one `agy` CLI login, two quota groups):
  - `antigravity:gemini` - Gemini Hydrogen/Neon/Carbon (shared pool)
  - `antigravity:claude-gpt` - Claude Sonnet/Opus (shared pool; historical key retained)

An entry may set `PingModels` (models to try, first usable wins) and `ExpectedPlan` (a warning is printed when the
login reports another plan).

The local Qwen model is deliberately excluded (no subscription quota window). Profiles
are isolated by `CODEX_HOME` or `CLAUDE_CONFIG_DIR`; the launcher does **not**
rely on your PowerShell profile's `claude`/other convenience functions. Ambient API-key
and Google Cloud/Vertex billing variables are removed from each child process so a ping
does not accidentally use API billing or paid credits. The tool never logs tokens or
copies credentials to the repository.

## From the board, and every day

The board's **Usage** window has a **Ping all** button. It runs this tool without sign-in prompts, for the accounts of
the project shown, and then shows each account's fresh usage and any failed ping.

**Refresh usage**, beside it, only reads each account's current usage (`Update-AccountUsage.ps1`, about ten seconds). It
sends no message, starts no window, and ends a quota cooldown that the new reading contradicts.

To ping every day, set a local time in one project's `.afkmode/local.yml` (the accounts are shared by all projects):

```yaml
queue:
  PingAt: '05:00'
```

The next watcher start creates a Windows scheduled task for it, and changes or removes the task when the setting
changes. To apply it at once: `START_AGENT_QUEUE.cmd /tool:Set-PingSchedule`. The task runs hidden when the computer is
on and you are signed in (a locked screen is fine), whether or not a queue runs. It does not wake a sleeping computer,
and a missed ping is skipped rather than sent late.

## Options

```powershell
# Never open a sign-in (scripts, scheduled tasks); print the command to run instead:
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -NonInteractive

# Read current quota windows / inspect setup only; never send a model request:
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -NoPing

# Explicitly request a ping even if Codex windows are active:
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -ForcePing

# Ping or inspect just one account or Antigravity pool:
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account claude:main
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account codex:alpha -NoPing
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account antigravity:gemini -NoPing
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account antigravity:claude-gpt
```

Positive usage or a fixed reset anchor means an active window; a sliding anchor means
an untouched window. The default probe interval is 3 seconds (`-ProbeDelaySeconds`).
If weekly telemetry is unavailable, a successful ping records a non-secret, identity-bound
assumed weekly reset in the existing `.agentqueue-weekly-quota.json` inside that profile's
`CODEX_HOME`. Both dashboards recognize the record; changing the login invalidates it.
An untouched 5-hour window can still start while the weekly record is active. Monthly-only
windows are reported separately rather than mislabeled as weekly or 5-hour usage.
The Codex login email and plan are shown locally, with a warning if a Business profile
reports a different plan. Non-ChatGPT Codex accounts are not pinged.

`-NoHello` and `-ForceHello` are aliases for `-NoPing` and `-ForcePing`, respectively.
Use `-NoPing` for passive inspection: no model turns or starter-state writes. The flags
are mutually exclusive. Claude and Antigravity retain the prior one-ping-per-profile/pool behavior in normal mode;
use `-NoPing` to inspect without starting a turn.

Codex pings use a low-effort Luna request, with an older Luna fallback only if the
model itself is unsupported; a profile's `PingModels` are tried first. Codex runs with user config
ignored to avoid hooks interfering with the ping. Claude pings use a minimal Haiku
request with the account default as a model-compatibility fallback. Every ping is isolated in a disposable
`.agent-scratch/` working directory, with a timeout and no filesystem write
permissions in Codex.

## Quota telemetry is independent from ping success

- **Codex:** uses the queue's existing read-only app-server quota reader. It reports
  `rateLimitResetCredits` when exposed, and a free account's monthly window separately.
- **Claude:** reads the saved OAuth access token from that profile's
  `.credentials.json` and calls Anthropic's **undocumented, read-only**
  `GET /api/oauth/usage?cedar_ember=1&skip_spend=1` endpoint once. It reads `five_hour` and `seven_day`;
  it does **not** call `claude -p /usage`, which on newer clients returns a local
  zero-token cost summary instead of subscription limits. The endpoint can return
  401/429, change format or be unavailable; **quota cells then say unavailable**
  (with the reason) even if the model ping succeeded. The queue's account selection
  uses the same reader (`Get-ClaudeOAuthUsageWindows` in `AgentQueue.Quota.ps1`), so
  the ping and the queue no longer disagree about a Claude account's usage. The same reply reports
  Claude's banked resets without redeeming one; an unreadable grant never hides ordinary usage.
  `none` means no available credits were reported; `unavailable` means the provider did not
  expose a usable grant response. Neither provider's reset credits are redeemed by this tool.

- **Antigravity (`antigravity:gemini`, `antigravity:claude-gpt`):**
  verifies `agy.exe` is installed and that `~/.gemini/antigravity-cli/settings.json`
  has `useG1Credits` off and no `modelProvider` or `gcp.project` configured, then
  discovers locally supported exact model slugs via `agy models` (zero model turns).
  As of 2026-11-30, pings prefer Gemini 4 Hydrogen (Low), then Neon (Low)
  or Carbon (Low), and Claude Sonnet 5.5 (Low), then Opus (Low). Retired
  Flash, standalone Argon and GPT-OSS are ignored even if a stale catalog lists them.
  Carbon shares the Gemini quota, so a separate Argon ping is no longer sent.
  See [Google's model documentation](https://antigravity.google/docs/models).
  In normal ping mode, it sends at most one minimal, bounded, zero-tool turn per
  requested pool (`--settings` with `useG1Credits: false` and all tools denied) and
  validates the structured `stream-json` result, `ERROR` `step_update` events, and
  `denied_actions` (never trusting exit 0 alone). Quota comes from `agy usage --json` (no model
  turn), read once for both pools: the Gemini group for `antigravity:gemini`, the Claude and GPT
  group for `antigravity:claude-gpt`. `-NoPing` sends zero model requests.

The dedicated **Banked resets (read-only)** section prints each Codex and Claude profile's
available reset count and next banked reset expiry on its own line, so a narrow terminal
cannot hide the date in a wide table. A future grant issuance date is not the same as an
expiry; neither provider response examined here establishes a future issuance schedule,
so the dashboard does not infer one. No reset is redeemed.

The summary shows why a check failed, with a short reason: `LOGIN REQUIRED`,
`MODEL/PLAN UNAVAILABLE`, `QUOTA EXHAUSTED`, `NETWORK ERROR`, `CHECK SETTINGS`, `CLI MISSING`
or `FAILED` (anything else). A
quota-read failure alone does not mark a successful model request as failed. Quota
reads still run when a ping fails, so failure diagnosis never hides an available
usage window. Exit code
is 0 if every requested model ping succeeded or was deliberately skipped, 1 if at least one failed or the login could not be verified
(after any sign-in and recheck). In `-NoPing`
mode, the exit code still indicates missing/unusable saved account credentials.

## Signing in again

Run this script on the computer where the profiles are logged in. After every requested
account is checked, a confirmed authentication failure (missing profile credentials, signed
out, or an expired or revoked login the CLI could not refresh) opens the provider's official
sign-in at once, with no extra question:

| Provider | Command | Profile |
| --- | --- | --- |
| Codex | `codex login` | the failed profile's `CODEX_HOME` |
| Claude | `claude auth login --claudeai` | the failed profile's `CLAUDE_CONFIG_DIR` |
| Antigravity | `agy login` (once for both pools) | the Windows user's agy account |

The sign-in runs without ambient API-key or cloud billing variables. Finish it in the browser,
or cancel it with Ctrl+C: only the sign-in ends and the tool moves on. Each login is tried
once. After a successful one only its profile (or the affected Antigravity pools) is checked
again with the same ping rules; otherwise the failure stays in the summary.

The output ends with a `SIGN IN NEEDED` list of every account still signed out, each with its
command.

The queue watcher checks too. When it cannot read an account's usage, it asks the CLI
(`claude auth status`, `codex login status`, `agy login --status`; no model turn). A signed-out
account is logged as `SIGN IN NEEDED` and skipped, and Windows shows one notification per
sign-out. A new sign-in also ends the cooldown of a Codex or Claude account whose run failed on
its login.

No sign-in opens for quota, model or plan, network, CLI or billing-setting problems, or for
unavailable quota cells of a signed-in account. Nor does one open with `-NoPing`, with `-NonInteractive`, when
input or output is redirected, or inside a queued run: the command to run locally is printed
instead. `-NonInteractive` also stops the launcher waiting for a key.

Owner smoke check, in a normal console window:

```powershell
# Sign one profile out first (codex logout with its CODEX_HOME set), then:
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account codex:alpha
# Expect the browser sign-in, then OK for that profile only. Sign out again and press Ctrl+C
# during the sign-in: the summary should still appear, with LOGIN REQUIRED and exit code 1.
agy logout
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1
# Expect one Antigravity sign-in and both antigravity rows rechecked.
# A Codex account on a free plan should read "other quota window (free, 30d)" and open nothing.
```

## Stale quota cooldowns

`-NoPing` is passive: it reads usage and changes nothing, not even a queue cooldown.
To refresh one queue account and end a quota cooldown that fresh usage contradicts, run:

```powershell
# Report only: what the fresh reading says and whether the cooldown would end.
pwsh -NoProfile -File tools/queue/Sync-QueueAccountQuota.ps1 -Account claude:work -ReportOnly
# Refresh and clear an eligible stale cooldown of that one account.
pwsh -NoProfile -File tools/queue/Sync-QueueAccountQuota.ps1 -Account claude:work
```

From a project, run it through the project's launcher, with no forwarding script:
`tools\queue\START_AGENT_QUEUE.cmd /tool:Sync-QueueAccountQuota -Account <provider:name> [-WhatIf]`. The command touches only the named account's entry in the machine-wide `SharedState`,
needs no watcher restart, sends no model request, redeems no banked reset and never uses API
credits. Watchers apply the same rules on their own:

- A cooldown whose reason is `quota window exhausted` (the queue's own reading), `capacity stop`
  or `spent (seen live ...)` (an agent or provider said the account is spent) is rechecked with a
  fresh read-only usage probe at most every `QuotaRecheckMinutes` (default 5) per account. The probe
  is shared by every watcher on the machine (`quota-recheck.json`, claimed under the state lock) and
  backs off up to an hour while telemetry fails. A task waiting for an account is retried at the next
  recheck rather than at the window's reset.
- The cooldown ends only when the fresh reading has both windows and no window at 100%, including
  model-only windows such as `seven_day_opus`. A provider refusal also needs structured telemetry
  (OAuth or the Codex app-server, never CLI text), every window below the hard reserve's edge, and
  to be at least 15 minutes old. Unavailable or contradictory telemetry never ends a cooldown.
- Once an hour, a running watcher also reads each account whose last reading is over an hour old, with or
  without a cooldown or a waiting task, so a reset the provider gave early reaches the board and the
  waiting tasks. It is the same read-only probe with the same shared claim and backoff, one account at a
  time, and it skips Antigravity while a run is in flight on it. The log names an account only when its
  usage fell, its cooldown ended or it could not be read.
- Provider throttles (`capacity`), login, model and permission cooldowns are never rechecked. The
  hard reserve, in-flight charges and recovery refs are unchanged, and an account with a run in
  flight is not rechecked.
- Logs say `persisted cooldown until <date time zone> (<reason>, set <time>)` with the recheck
  outcome and the next recheck, `quota exhausted now (<source> reading <age>: 5h ..., weekly ...)`
  for a fresh exhaustion, and `QUEUE_QUOTA_COOLDOWN_CLEARED` when a recheck ends a cooldown.

Owner smoke check (read-only; no model request, no state change):

```powershell
pwsh -NoProfile -File tools/queue/Ping-AllAccounts.ps1 -Account claude:work -NoPing
pwsh -NoProfile -File tools/queue/Sync-QueueAccountQuota.ps1 -Account claude:work -ReportOnly
```

The two readings should agree. The second line reports the cooldown and `would clear` or `kept: <why>`.

Remaining limits: the OAuth usage endpoint is undocumented and may change or rate-limit reads.
The queue then falls back to `claude -p /usage` text, and failing that ranks the account blind.
A reading is bound to the profile folder's saved login. Shared state is keyed by account name, so
cached readings are matched to the profile folder as well. The queue does not confirm the
account's email against the provider. A Claude access token that expired since the CLI last ran
reads as unavailable until the CLI refreshes it.
