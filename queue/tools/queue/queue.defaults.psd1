@{
    # Non-secret queue settings. Credentials stay inside each account's own home directory.

    # Engine defaults. The settings of a project, the user and this machine come from `afkmode config`
    # (the `queue:` section of the profile, the project's .afkmode/config.yml, machine.yml and local.yml);
    # it is merged over this file: mappings merge key by key, lists and scalars replace, and a null never overrides a default. See README.md, "Settings".

    TrustedAuthors = @()

    # Project files a task may change only with the owner's `security_maintenance: true` on its issue, besides
    # the engine's own protected files and the authorization settings (README.md, "Protected security policy"):
    # repository-relative paths, folders ending in '/', or globs. A list in the project replaces this one.
    SecurityPaths  = @()

    # Issue title prefix and the label that admits an issue. Only issues authored by the repository
    # owner (or a login in TrustedAuthors) are ever claimed.
    TitlePrefix    = '[agent-task]'

    # GitHub account the queue acts as, for gh and git alike, whichever account `gh auth switch` made
    # active. Its login must be stored in GitHub CLI (gh auth login). Set it in the profile or the
    # machine layer, or with /github-user:<name>. Name only: the token stays in GitHub CLI.
    GitHubUser     = ''

    # Branch the queue commits to when an issue does not set target_branch. Empty = the branch
    # that is checked out when the watcher starts.
    DefaultBranch  = ''

    # A bound queue (Repository set) only: exact branch names that ordinary tasks may also target besides
    # DefaultBranch. They publish there and close like any task; a visual experiment needs no entry for its own
    # branch. No wildcards; the queue's own namespaces and HEAD are refused. README.md, "Target branches".
    AllowedTargetBranches = @()

    # A bound queue only: $true admits every other existing branch of the bound repository as an ordinary task's
    # target_branch, with no per-branch entry (one opt-in, usually in the profile; a project sets $false to keep
    # exact AllowedTargetBranches only). Never a branch the queue would have to create, a tag, HEAD, a commit ID, a
    # publication lease or a recovery ref another issue still owns. README.md, "Any existing branch".
    AllowAnyTargetBranch = $false

    # Agent accounts, in fallback order. Eligible subscriptions with the fewest runs in flight are
    # ranked by their weekly target deficit per hour until reset, or actual headroom per hour if all
    # have reached their targets. None by default: list them in the profile (queue.Accounts).
    #   Provider: claude | codex | qwen | antigravity        Home: the account's config directory (~ = user profile)
    # claude -> CLAUDE_CONFIG_DIR, codex -> CODEX_HOME, qwen -> local Ollama (no home needed),
    # antigravity -> the machine's one agy login, Gemini quota group (no home; opt-in, README "Antigravity workers").
    # Other keys: Name, Kind ('api' for a credits account), WeeklyUsageTargetPercent (0-100, default 90;
    # e.g. 75 for a shared subscription, ranking only), HighModel (replaces the `high` model for that account),
    # WindowsSandbox ('unelevated' by default, or 'elevated', which raises a UAC prompt), PingModels and
    # ExpectedPlan (account ping only).
    Accounts = @()
    # Tool servers (MCP) to switch off, besides those an account's own config.toml lists, while a Codex
    # account's usage is read (Get-AccountUsage.ps1, the account ping). None by default.
    UsageReadDisableMcpServers = @()
    # Logins the account ping (Ping-AllAccounts.ps1) should also check but the queue never uses.
    PingAccounts = @()
    # Ping every account once a day at this local time ('05:00', 24-hour), so that the 5-hour and weekly windows
    # start then. A Windows scheduled task does it when the computer is on and you are signed in, whether or not a
    # watcher runs; a watcher's start creates, changes or removes the task (Set-PingSchedule.ps1). Empty: no daily ping.
    # The accounts are shared by every project of the machine: set it in one project's .afkmode/local.yml.
    PingAt = ''

    # Quota-aware ranking (README.md, "Accounts"). Claude and Codex accounts report their
    # rolling 5-hour and weekly usage; an account holds "a whole task" when both windows have at least
    # this much headroom left. Below MandatoryReservePercent in either window an account is skipped
    # entirely. If no account holds a whole task but one refills within MaxReadyWaitSeconds the queue
    # waits for it; past that the least-short account runs rather than idling for hours.
    HeadroomFloor           = @{ FiveHour = 40.0; Weekly = 15.0 }
    RedeemBankedResets      = $false   # opt-in per machine; needs Resets.RedeemCommand
    MandatoryReservePercent = 10.0
    MaxReadyWaitSeconds     = 1800

    # Which provider a task runs on when the watcher is started with -Agent auto. A task can ask
    # for one runtime with `agent: claude|codex` in its metadata. Antigravity is opt-in: add it here
    # (with an antigravity account) or pin it, never by default.
    AutoOrder = @('claude', 'codex')

    # Model and effort per provider and difficulty (`difficulty: low|high|complex` in the issue metadata).
    # An empty model lets the CLI use its own default. An account entry may set HighModel to replace
    # the `high` model for that account only, but verify that model is supported by the
    # account first; unsupported models fail
    # immediately with HTTP 400 model_not_found. `-Model` also accepts short aliases: codex luna|terra|sol|astra,
    # claude opus|sonnet|fable (resolved in AgentQueue.Accounts.ps1).
    Models = @{
        claude = @{ low = @{ Model = 'claude-sonnet-5-6'; Effort = 'medium' }; high = @{ Model = 'claude-opus-5-6'; Effort = 'high' }; complex = @{ Model = 'claude-opus-5-6'; Effort = 'high' } }
        codex  = @{ low = @{ Model = 'gpt-6-luna'; Effort = 'xhigh' };         high = @{ Model = 'gpt-6.3-astra'; Effort = 'medium' }; complex = @{ Model = 'gpt-6.3-astra'; Effort = 'medium' } }
        qwen   = @{ low = @{ Model = 'qwen3-coder-next:q4_K_M'; Effort = 'none' }; high = @{ Model = 'qwen3-coder-next:q4_K_M'; Effort = 'none' } }
        # Gemini slugs only (`agy models`); the slug carries the thinking level.
        antigravity = @{ low = @{ Model = 'gemini-4-hydrogen-medium'; Effort = 'none' }; high = @{ Model = 'gemini-4-neon-high'; Effort = 'none' } }
    }

    # When a provider says the account is out of quota, skip that account for this long.
    CapacityCooldownMinutes = 60
    # A quota cooldown (quota window exhausted, capacity stop, spent) is rechecked from fresh read-only usage
    # telemetry at most this often per account, shared by every watcher; one that fresh usage contradicts
    # ends early. Provider throttles, login and model cooldowns are never rechecked.
    QuotaRecheckMinutes = 5

    # ---- Parallel slots (README.md, "Parallel slots") ------------------------------
    # Tasks at once, each in its own worktree (WorktreesRoot). START_AGENT_QUEUE.cmd /parallel:<n>
    # overrides it; 1 is one supervised worktree slot when RunBudget is enabled (the default).
    # With RunBudget.Enabled=false, 1 retains the legacy in-checkout serial path.
    Parallel       = 5
    # Where new task worktrees go: an absolute folder, for example on a larger drive. Each project gets its own
    # subfolder there, named after its checkout folder. Empty: .agent-scratch\worktrees in the checkout.
    WorktreesRoot  = ''
    # Pause new claims below this much free space on either drive. Zero disables the guard.
    MinFreeDiskGB = 20
    # Host gate runs at once on this machine, across all slots, whatever Parallel is (four parallel
    # suites once took 45 minutes each).
    GateConcurrency = 1
    # The local dashboard (README.md, "Dashboard"): a board per project, and every run's complete logs, at
    # http://127.0.0.1:<Port>/. AutoStart: a parallel watcher starts it hidden when it is not running.
    # OpenOnStart: that watcher start also opens the page in the default browser, once (never per task);
    # START_AGENT_QUEUE.cmd /dashboard opens it at any time. TraceTabs: the older per-slot terminal tabs
    # (Watch-QueueTrace.ps1 -All -Follow), off because each new Windows Terminal tab takes the foreground.
    Dashboard = @{ Port = 8765; AutoStart = $true; OpenOnStart = $true; TraceTabs = $false }
    # Opt-in host-run headless browser for a project's web export (docs/browser-broker.md). Enabled: the
    # project's choice (.afkmode/config.yml). Browser: the absolute path of the approved chrome.exe, msedge.exe
    # or chrome-headless-shell.exe (machine.yml), outside every checkout; BrowserSha256 optionally pins it.
    # ExportRoot: the project-relative export folder each task worktree serves (for example build/web).
    BrowserBroker = @{ Enabled = $false; Browser = ''; BrowserSha256 = ''; ExportRoot = ''; IdleMinutes = 15; LifetimeMinutes = 360
        StartSeconds = 45; MaxScreenshots = 400; MaxFileMegabytes = 512
        # Optional host-side export the worker can request (operation export); empty: none.
        ExportCommand = ''; ExportArguments = @(); ExportTimeoutMinutes = 10 }
    # Worktree retention (README.md, "Worktree lifecycle and review evidence"). A published success
    # removes its worktree; a blocked, failed or owner-stopped run, or one whose worker asked
    # (preserve_worktree, owner_review), keeps it this many days (0 = remove at once). An experiment
    # awaiting owner validation keeps it until the issue is closed or loses the validation label.
    WorktreeRetentionDays = 7
    # Review evidence (screenshots, videos) always stays in .agent-run\evidence\<issue> on this machine.
    # 'issue-attach' also uploads its images and videos as attachments of an issue comment (GitHub CLI 2.99.0 or
    # newer), as private as the repository; 'release' attaches the images to a pre-release `agent-evidence` of
    # the repository instead. Neither commits anything or uses Git LFS. 'none' uploads nothing. 'auto' (default)
    # is 'issue-attach' in a private repository and 'none' in any other.
    EvidenceUpload = 'auto'
    # Cloud execution (README.md, "Cloud execution"): the implementer runs in the provider's own cloud sandbox,
    # under the same subscription; quota, gates, review and publication stay on this machine. Off by default.
    # An issue's `execution: local` or `execution: cloud` overrides it for that task. Whatever cannot run in
    # the cloud runs here.
    Cloud = @{
        # Per provider: local or cloud. Only claude and codex have cloud sessions the queue can start.
        Execution = @{ claude = 'local'; codex = 'local' }
        # The accounts that may run in the cloud (`claude:main`, `codex:main`); tasks on any other account run
        # locally. Claude: the scheduled task (trig_...) whose API trigger starts the sessions, or one per
        # difficulty (@{ low; high; complex }), because the task fixes the model. Codex: `default`, or the id of
        # a saved environment. Account names are private: set this in the profile, for every project, or in a
        # project's .afkmode/local.yml.
        Targets = @{}
        # A regular expression on the issue body: a task that matches needs this machine's tools and stays local.
        LocalTaskPattern = ''
        # How long a session may take to check out the task, how often it saves its work, and how long it may
        # save nothing (an unchanged session still reports about every 15 minutes) before the queue takes it back.
        StartMinutes = 15; CheckpointMinutes = 5; SilentMinutes = 45
    }
    # Each run already in flight on an account is charged this much of its windows before ranking.
    InFlightCost   = @{ FiveHour = 15.0; Weekly = 3.0 }
    # Default: no independent code review. Keep model capacity for implementation.
    # Switch Review on for a requested independent audit.
    Review         = $false
    GeminiReview   = @{ Enabled = $false; TimeoutSeconds = 180; CooldownMinutes = 60 }
    MaxFixRounds   = 2
    # A fix round starts a fresh session (task notes + diff + brief) instead of resuming once the
    # implementer's context passed this many tokens.
    FixFreshAboveTokens = 150000
    # Short read-only Claude runs that decide when coded recovery is not enough, and check in on
    # running tasks. Caps stop judgment loops; past them the coded outcome (a label) applies.
    Judgment = @{ Enabled = $true; Provider = 'claude'; Model = 'claude-sonnet-5-6'; Effort = 'medium'
        MaxPerIssue = 4; MaxPerIncident = 2; MaxCheckinsPerIssue = 8; MaxMinutes = 20 }
    # Time budget per implementer run in parallel slots (README.md, "Time budget"),
    # in ACTIVE minutes: only time in the slot's 'agent' phase counts, never gates, reviews,
    # quota waits or earlier attempts. Background judgment does not pause a worker's clock.
    # Distinct from check-ins (a cadence) and from gate
    # timeouts. Warn: a coded nudge. Decide: a mandatory budget judgment, outside
    # MaxCheckinsPerIssue, at most MaxJudgmentsPerRun per run, coded nudge as the fallback; it may
    # grant MaxExtensions extension(s) of at most ExtensionMinutes for a named remaining step. Max:
    # a controlled stop and hand-over that keeps the work (a running tool command gets
    # FinishGraceMinutes first). An issue may set `budget_minutes` WITH a `budget_reason` (capped at
    # OverrideCeilingMinutes; warn and decide at 3/8 and 3/4 of it).
    RunBudget = @{ Enabled = $true
        low  = @{ WarnMinutes = 45;  DecideMinutes = 90;  MaxMinutes = 120 }
        high = @{ WarnMinutes = 120; DecideMinutes = 240; MaxMinutes = 300 }
        ExtensionMinutes = 45; MaxExtensions = 1; FinishGraceMinutes = 15; MaxJudgmentsPerRun = 2; OverrideCeilingMinutes = 600 }
    WeeklyAudit = $true
    # Repair tasks the judgment step may file for shared tooling (kind: repair, admitted at once).
    # MaxOpen counts per repository.
    # Repair: engine faults are filed in EngineRepository (none by default: a fault is then parked) for a
    # person to fix upstream; they get no automatic-pickup label unless EngineAutoQueue is $true.
    # AllowedPaths: the only paths an automatic repair may change (prefixes ending in '/', or files). The queue's
    # configuration, agent instructions and host-loaded tooling stay protected whatever it lists; a repair whose
    # named file lies outside, or a list that leaves nothing, is filed for the owner without agent:ready.
    Repair = @{ Enabled = $true; MaxOpen = 2; EngineRepository = $null; EngineAutoQueue = $false; EngineIssueDetail = 'structured'; EvidenceInProject = $false
        AllowedPaths = @('tools/', 'docs/', 'tests/') }
    # Resets: RedeemCommand is an optional argv (program and arguments) the queue runs to spend a banked
    # usage reset on an account, with the account's provider, name and home as the last three arguments.
    # It stays out of the engine because it is provider-specific. Used only with RedeemBankedResets.
    Resets = @{ RedeemCommand = @() }
    # NightShift (README.md, "Night shift"): small recurring jobs the owner approved, run while the project is idle
    # and an account would leave part of its week unused. Set it in your profile, machine.yml or .afkmode/local.yml:
    # in the project's committed .afkmode/config.yml it keeps the night shift off, because a task can change that file.
    # Jobs lists the jobs that are on: docs-drift, simplify-recent, forgotten-work and objective. Each has Folders
    # (the only ones it may change) and Approved (false: it only suggests), and EveryDays (7), or PerDay (3) for
    # objective. Objective and Items say what the objective job works on; they are quoted in its GitHub issues.
    NightShift = @{ Enabled = $false; Objective = ''; Items = @(); Jobs = @{} }
    # Engine: Checkout is this machine's clone of the engine repository. Each start runs the latest origin/main
    # (fetched then; copied to <project>\.agent-run\engine\<sha>). Pin, a full sha, is a troubleshooting override
    # that runs that commit instead; empty or 'latest' is the default. See README.md, "Engine selection".
    # Repository (owner/name), when set, is the only GitHub origin the launcher fetches the engine from over HTTPS.
    Engine = @{ Checkout = ''; Pin = ''; Repository = '' }
    # Machine-wide account state (cooldowns, usage, in-flight runs). Empty = %LOCALAPPDATA%\AgentQueue.
    SharedState = ''
    # Patterns: what the engine recognises in a project's own tooling. Every value is empty by default; the
    # engine's built-in recognition (its own checks, headless Godot, `python -m http.server`) always applies and
    # these add to it. README.md, "Patterns".
    #   CheckCommands      regex: shell commands that count as a check or test run (the run time budget's
    #                      activity count).
    #   ValidationCommands regex: shell commands the live display labels "Validation tool activity".
    #   EvidenceDirs       project-relative folders of evidence (screenshots, recordings, logs): written by a
    #                      busy worker, never part of its diff; also watched for the last write.
    #   RepairableLogs     regex over staged project-relative paths (forward slashes): UTF-8 log files whose
    #                      trailing whitespace the host may trim before the whitespace check. Empty = never.
    #   TestProcesses      regex over a python/node command line: processes a per-test cleanup may stop.
    #   MeasurementUnits   extra units (for example entry-day) a finding's measurement comparison understands.
    Patterns = @{ CheckCommands = ''; ValidationCommands = ''; EvidenceDirs = @(); RepairableLogs = ''; TestProcesses = ''; MeasurementUnits = @() }
    # One text-only subscription Haiku call for an ambiguous defect finding.
    FindingMatch = @{ Enabled = $true; TimeoutSeconds = 60 }
}
