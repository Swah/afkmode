[CmdletBinding()]
param(
    [string]$Repository = '',
    # GitHub account to act as (default: GitHubUser of the queue settings).
    [string]$GitHubUser = '',
    [ValidateSet('auto', 'claude', 'codex', 'qwen', 'antigravity')][string]$Agent = 'auto',
    # 'auto', an account name from the queue settings, or provider:name.
    [string]$Account = 'auto',
    [string]$Model = '',
    [string]$Thinking = '',
    [ValidateRange(10, 3600)][int]$PollSeconds = 60,
    # Process one task (or none) and exit.
    [switch]$Once,
    # List what the queue would pick and with which account/model; claim nothing, change nothing.
    [switch]$DryRun,
    # Commit locally but do not push (recovery branches stay local too).
    [switch]$NoPublish,
    # Slots working at once, each in its own worktree. 0 = Parallel from the queue settings (5).
    # 1 = one supervised slot; RunBudget.Enabled=false retains the legacy in-checkout path.
    [ValidateRange(0, 16)][int]$Parallel = 0,
    # Spend what is left of every account: no headroom floor, a 1% reserve (DrainReservePercent), the
    # emptiest account first. For accounts about to reset. Passed explicitly to slot children.
    [switch]$Drain,
    [ValidateNotNullOrEmpty()][string]$At,
    [ValidateNotNullOrEmpty()][string]$Until,
    [ValidateNotNullOrEmpty()][string]$For,
    [switch]$KeepAwake,
    # The cmd parser passes raw schedule values without constructing a shell command from them.
    [Parameter(DontShow)][switch]$ScheduleFromLauncher
)

# The shared agent queue. One watcher per checkout:
#   open issue + agent:ready + "[agent-task]" title + owner-authored + queue_schema: 1 (2: an experiment)
#   -> claim (agent:running) -> agent works -> host gates, commit, push -> comment, agent:done, close.
#   An experiment (requires_human_test_after: true) instead stays open with its screenshots and
#   agent:needs-human-validation (AgentQueue.Completion.ps1, README.md "Visual experiments").
# Controls (files in .agent-run/): PAUSE = keep polling but claim nothing; STOP_AFTER_CURRENT = exit
# after the current task; runtime-overrides.json = live settings from /set (AgentQueue.Runtime.ps1).
# Docs: README.md.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($modulePath in @(Get-QueueModulePaths -Profile 'watcher')) { . $modulePath }
if ($ScheduleFromLauncher) {
    if ($At -or $Until -or $For -or $KeepAwake) { throw 'Pass schedule options through one launcher only.' }
    foreach ($option in @{ At = 'AT'; Until = 'UNTIL'; For = 'FOR' }.GetEnumerator()) {
        $raw = [Environment]::GetEnvironmentVariable("AFK_QUEUE_SCHEDULE_$($option.Value)")
        if ($raw) {
            $value = $raw.Substring($raw.IndexOf(':') + 1)
            if (-not $value) { throw "$raw needs a value." }
            Set-Variable -Name $option.Key -Value $value
        }
    }
    $KeepAwake = $env:AFK_QUEUE_SCHEDULE_AWAKE -eq '1'
}
foreach ($name in 'AT', 'UNTIL', 'FOR', 'AWAKE') { Remove-Item -LiteralPath "Env:\AFK_QUEUE_SCHEDULE_$name" -ErrorAction SilentlyContinue }
$schedule = Resolve-QueueSchedule -At $At -Until $Until -Duration $For -KeepAwake:$KeepAwake
$deadlineUtc = [datetime]::MinValue
if ($null -ne $schedule) {
    $deadlineUtc = $schedule.DeadlineUtc
    $startLabel = [TimeZoneInfo]::ConvertTime([DateTimeOffset]$schedule.StartUtc, $schedule.Zone).ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz")
    $deadlineLabel = if ($deadlineUtc -ne [datetime]::MinValue) {
        [TimeZoneInfo]::ConvertTime([DateTimeOffset]$deadlineUtc, $schedule.Zone).ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz")
    } else { $null }
    Write-Host ("Schedule: start {0}; drain deadline {1}; keep awake {2}." -f $startLabel,
        $(if ($deadlineLabel) { $deadlineLabel } else { 'none' }), $(if ($KeepAwake) { 'requested' } else { 'off' }))
}
Write-Host 'Queue publication protocol: remote-fenced-v1 (atomic push; restart every watcher after queue script updates).'

if (Disable-QueueConsoleQuickEdit) { Write-Host 'Text selection is off in this window, so a click cannot pause the queue.' }

if ($Drain) {
    Write-Host 'DRAIN mode: no headroom floor, 1% reserve, emptiest account first. Quota-refused accounts still cool down.'
}
if (-not $DryRun -and -not (Get-QueueFakeGitHubRoot) -and [string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_PROJECT_ROOT)) { throw 'Start the queue from a project launcher (Launch-AgentQueue.ps1 -Project <checkout>, or the START_AGENT_QUEUE.cmd beside its settings).' }
$repoRoot = Get-QueueRepoRoot
Set-Location $repoRoot
$config = Get-QueueConfig -RepoRoot $repoRoot
$script:QueueGateConcurrency = Get-QueueGateConcurrency -Config $config
$config['Drain'] = [bool]$Drain
$runRoot = Get-QueueRunRoot -RepoRoot $repoRoot
if ($Parallel -le 0) { $Parallel = [int](Get-QueueConfigValue -Config $config -Name 'Parallel' -Default 1) }
$useSlots = $Parallel -gt 1 -or (Get-QueueRunBudgetPolicy -Config $config).Enabled
foreach ($command in @('git', 'gh')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) { throw "Required command is not on PATH: $command" }
}
$traceMonitor = $null
$sleepRequest = $null
$runtime = $null
$lock = $null
$lockPath = Join-Path $runRoot 'queue-host.lock'
$schedulePath = $null
$stopFile = Join-Path $runRoot 'STOP_AFTER_CURRENT'
if (-not $DryRun) {
    # Waiting for a scheduled start reserves the same checkout as an active watcher.
    try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
    catch { throw "Another queue watcher already owns this checkout ($lockPath)." }
}
try {
if (-not $DryRun) {
    # Live settings start from the launch values; /set changes them on this watcher only.
    $runtime = New-QueueRuntimeSettings -StateRoot $runRoot -Parallel $Parallel -Agent $Agent -Account $Account -Drain ([bool]$Drain) -Mode $(if ($useSlots) { 'parallel' } else { 'serial' })
}
if ($null -ne $schedule -and -not $DryRun) {
    Set-QueueEngineMark -Name 'current' -Pending
    if ($KeepAwake) {
        try { $sleepRequest = New-QueueSleepRequest }
        catch { Write-Warning "Could not inhibit Windows idle sleep: $($_.Exception.Message). The schedule will continue." }
    }
    $schedulePath = Join-Path $runRoot 'schedule.json'
    $record = [ordered]@{
        pid = $PID; pid_ticks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($PID)
        state = 'waiting'; start = $startLabel; deadline = $deadlineLabel
        deadline_mode = 'drain'; keep_awake = ($null -ne $sleepRequest)
    }
    Write-QueueJson -Path $schedulePath -Value $record
    while ($true) {
        if (Test-Path -LiteralPath $stopFile) {
            Write-Host 'Stop requested before startup; scheduled run canceled.'
            return
        }
        if (Test-QueueScheduleDeadline $deadlineUtc) {
            Write-Host 'Scheduled deadline passed before startup; exiting without claims.'
            return
        }
        if ([datetime]::UtcNow -ge $schedule.StartUtc) { break }
        Wait-QueueScheduleTick -Seconds 1 -DeadlineUtc $schedule.StartUtc
    }
    $record.state = 'active'
    Write-QueueJson -Path $schedulePath -Value $record
}
# Before anything touches GitHub: the queue's own account, whatever gh account is globally active.
$Repository = Connect-QueueBoundGitHub -Config $config -GitHubUser $GitHubUser -Repository $Repository -RepoRoot $repoRoot -Write -Git -NoPush:$NoPublish
try {   # until the end of the script: its finally puts the caller's environment back
if (-not (Get-QueueFakeGitHubRoot)) { Write-Host "GitHub: $Repository as $env:AGENT_QUEUE_GITHUB_USER (this queue's processes only)." }
$startBranch = [string]$config.DefaultBranch
if (-not $startBranch) { $startBranch = Get-QueueCurrentBranch -RepoRoot $repoRoot }
# The owner's branch allowlist (README.md, "Target branches"): say once which entries are ignored and why.
foreach ($line in @((Get-QueueAllowedTargetBranchList -Config $config).Refused)) { Write-Warning "AllowedTargetBranches entry $line; it is ignored." }
$anySettingWhy = Get-QueueAnyTargetBranchSettingProblem -Config $config
if ($anySettingWhy) { Write-Warning "$anySettingWhy." }
if (Test-QueueAnyTargetBranchEnabled -Config $config) {
    Write-Host ("Target branches: {0} (DefaultBranch), plus any existing branch of {1} (AllowAnyTargetBranch); never one the queue would have to create, a publication lease or another task's live recovery ref." -f $startBranch, $Repository)
}
elseif ((Test-QueueRepoBound -Config $config) -and @((Get-QueueAllowedTargetBranchList -Config $config).Branches).Count) {
    Write-Host ("Target branches: {0} (DefaultBranch), plus AllowedTargetBranches: {1}." -f $startBranch, (@((Get-QueueAllowedTargetBranchList -Config $config).Branches) -join ', '))
}
if ($useSlots) {
    foreach ($modulePath in @(Get-QueueModulePaths -Profile 'watcher-slots')) { . $modulePath }
}

if ($DryRun -and $useSlots) {
    $null = Show-QueueParallelDryRun -Repository $Repository -Config $config -StateRoot $runRoot -Count $Parallel -Agent $Agent -Account $Account -Model $Model -Thinking $Thinking
    return
}
if ($DryRun) {
    Write-Host "Dry run for $Repository (branch $startBranch). Nothing is claimed."
    $pick = Get-NextQueueIssue -Repository $Repository -Config $config -RunnerAgent $Agent -RunnerAccount $Account
    if ($null -eq $pick) { Write-Host 'No eligible agent:ready issue.'; return }
    $body = [string]$pick.Issue.body
    $taskAccount = Get-QueueTaskAccount -Body $body
    $selection = Select-QueueAgentAccount -Config $config -RunRoot $runRoot -RunnerAgent $Agent `
        -TaskAgent (Get-QueueTaskAgent -Body $body) -Difficulty (Get-QueueDifficulty -Body $body) -PinnedAccount $Account -TaskAccount $taskAccount
    Write-Host ("Next: #{0} {1} (priority {2}, difficulty {3}, agent {4}{5})" -f $pick.Number, $pick.Issue.title, $pick.Priority,
        (Get-QueueDifficulty -Body $body), (Get-QueueTaskAgent -Body $body), $(if ($taskAccount -ne 'auto') { ", account pin $taskAccount" } else { '' }))
    foreach ($line in @(Format-QueueAccountSelection -Selection $selection)) { Write-Host $line }
    if ($null -eq $selection.Account) { Write-Host ("No account available: {0}" -f $selection.Reason) }
    else {
        $resolved = Resolve-QueueModel -Config $config -Provider $selection.Account.Provider -Difficulty (Get-QueueDifficulty -Body $body) `
            -ModelOverride $Model -ThinkingOverride $Thinking -AccountEntry $selection.Account
        Write-Host ("Would run on {0} / model {1} / effort {2}; run_tests={3}" -f $selection.Account.Key,
            $(if ($resolved.Model) { $resolved.Model } else { '<cli default>' }), $resolved.Effort, (Test-QueueFlag -Body $body -Name 'run_tests' -Default $false))
    }
    return
}

    $null = Assert-QueueGitLfsReady -RepoRoot $repoRoot
    Register-QueueStateRoot -StateRoot $runRoot -Repository $Repository
    Set-QueueEngineMark -Name 'current'
    if ($useSlots) {
        # Parallel slots: tasks run in worktrees, so this checkout may be dirty; the single-slot
        # stale claim (active-task.json) is still recovered first in case the last run was serial.
        Resolve-QueueStaleClaim -RepoRoot $repoRoot -Repository $Repository
        # Read-only companions, started only after owning the watcher lock, never for dry runs or other
        # watchers. The dashboard (README.md, "Dashboard") starts hidden when no copy runs yet, before the
        # watcher's lifetime job exists, so it outlives this watcher (and so does the browser it opens, once
        # here with Dashboard.OpenOnStart, never per task); a failure is only a warning. Per-slot terminal
        # trace tabs are opt-in (Dashboard.TraceTabs): each new Windows Terminal tab takes the foreground.
        $dashboard = $null
        $previousExit = Get-Variable LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        try {
            $dashboard = Get-QueueDashboardSettings -Section $config
            if ($dashboard.AutoStart -and -not (Get-QueueFakeGitHubRoot)) {
                $global:LASTEXITCODE = 0
                $open = [bool]$dashboard.OpenOnStart
                $null = Invoke-QueueWithoutGitHubCredential { & (Join-Path $PSScriptRoot 'Start-QueueDashboard.ps1') -Port $dashboard.Port -Open:$open -Quiet }
                if ($LASTEXITCODE -eq 0) { Write-Host ("Queue dashboard (read-only): http://127.0.0.1:{0}/{1} - reopen it with START_AGENT_QUEUE.cmd /dashboard" -f $dashboard.Port, $(if ($open) { ' opened in your browser' } else { '' })) }
                else { Write-Host 'The queue runs without the dashboard (see the warning above).' }
            }
        }
        catch { Write-Warning "The queue dashboard could not start: $($_.Exception.Message). The queue runs without it." }
        finally { $global:LASTEXITCODE = $previousExit }
        # The daily account ping (queue.PingAt) is a Windows task of its own; this start brings it up to date.
        if (-not (Get-QueueFakeGitHubRoot)) {
            try { & (Join-Path $PSScriptRoot 'Set-PingSchedule.ps1') -Quiet }
            catch { Write-Warning "The daily account ping could not be scheduled: $($_.Exception.Message)." }
        }
        if ($dashboard -and $dashboard.TraceTabs -and -not (Get-QueueFakeGitHubRoot)) {
            try {
                $traceScript = Join-Path $PSScriptRoot 'Watch-QueueTrace.ps1'
                $psExe = (Get-Command powershell.exe -ErrorAction Stop).Source
                $traceArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
                    '-File', ('"' + $traceScript + '"'), '-All', '-Follow', '-Quiet',
                    '-RepoRoot', ('"' + $repoRoot + '"'), '-ParentProcessId', [string]$PID)
                # Run in the watcher's actual console/Windows Terminal session. A hidden
                # console loses the launching terminal context and can open detached windows
                # instead of adding the per-agent tabs that a manual -All -Follow uses.
                $traceMonitor = Invoke-QueueWithoutGitHubCredential { Start-Process -FilePath $psExe -ArgumentList $traceArgs -NoNewWindow -PassThru }
                Write-Host 'Read-only agent trace monitor started (one tab/window per running slot).'
            }
            catch {
                Write-Warning "Trace monitor could not start: $($_.Exception.Message). Start it manually with Watch-QueueTrace.ps1 -All -Follow."
            }
        }
        Write-Host ("Agent queue watching {0}: {1} parallel slots from {2} (agent: {3}, account: {4}). PAUSE / STOP_AFTER_CURRENT live in {5}" -f
            $Repository, $Parallel, $startBranch, $Agent, $Account, $runRoot)
        Invoke-QueueParallelHost -RepoRoot $repoRoot -Repository $Repository -Config $config -Parallel $Parallel -Agent $Agent -Account $Account `
            -Model $Model -Thinking $Thinking -StartBranch $startBranch -PollSeconds $PollSeconds -Once:$Once -NoPublish:$NoPublish -DeadlineUtc $deadlineUtc -Runtime $runtime
        return
    }
    Resolve-QueueStaleClaim -RepoRoot $repoRoot -Repository $Repository
    # Processes an earlier, crashed or killed watcher's runs left behind in this checkout.
    try { $null = Invoke-QueueProcessSweep -Stale -Checkout $repoRoot -OwnedPrefix $repoRoot -LogPath (Join-Path $runRoot 'process-sweeps.log') -Phase 'watcher start' }
    catch { Write-Warning "Could not check for leftovers of earlier runs: $($_.Exception.Message)" }
    Write-Host ("Agent queue watching {0} on branch {1} (agent: {2}, account: {3}). PAUSE / STOP_AFTER_CURRENT live in {4}" -f
        $Repository, $startBranch, $Agent, $Account, $runRoot)

    $pauseFile = Join-Path $runRoot 'PAUSE'
    $nextBranchCleanup = [DateTime]::MinValue
    $wasIdle = $false
    $pinWaits = @{}
    $wakePath = Get-QueueRuntimeOverridesPath -StateRoot $runRoot
    $switchToSlots = $false
    while ($true) {
        if (Test-Path -LiteralPath $stopFile) { Remove-Item -LiteralPath $stopFile -Force; Write-Host 'Stop requested; exiting.'; break }
        if (Test-QueueScheduleDeadline $deadlineUtc) { Write-Host 'Scheduled drain deadline reached; exiting.'; break }
        # Live settings (/set), between tasks: the agent and account pins and drain apply to the next
        # claim; a parallel limit above 1 moves this watcher to worktree slots (below).
        try {
            foreach ($line in @(Update-QueueRuntimeSettings -Runtime $runtime -Config $config)) { Write-Host $line }
            $Agent = [string]$runtime.Effective.agent
            $Account = [string]$runtime.Effective.account
            $config['Drain'] = [bool]$runtime.Effective.drain
            if ([int]$runtime.Effective.parallel -gt 1) { $switchToSlots = $true; break }
        }
        catch { Write-Warning "Reading the live settings failed (the watcher keeps its current ones): $($_.Exception.Message)" }
        if (Test-Path -LiteralPath $pauseFile) {
            Write-Host 'Paused (delete .agent-run\PAUSE to resume).'
            Wait-QueueScheduleTick -Seconds $PollSeconds -DeadlineUtc $deadlineUtc -WakePath $wakePath
            if ($Once) { break }
            continue
        }

        $sleep = $PollSeconds
        # Hourly usage check, one account per pass.
        if (-not $Once) {
            try {
                $usage = Update-QueueHourlyUsage -Config $config -RunRoot $runRoot -RepoRoot $repoRoot
                if ($null -ne $usage -and $usage.Line) { Write-Host ('{0:HH:mm:ss} {1}' -f (Get-Date), $usage.Line) }
                if ($null -ne $usage -and $usage.Freed) { $pinWaits.Clear() }
            }
            catch { Write-Warning "Usage check failed: $($_.Exception.Message)" }
        }
        try {
            # Also catches tasks closed elsewhere, including while this watcher is idle.
            if ([DateTime]::UtcNow -ge $nextBranchCleanup) {
                if (-not $NoPublish) { Remove-QueueObsoleteRecoveryBranches -RepoRoot $repoRoot -Repository $Repository }
                Remove-QueueStaleRunLogs -RepoRoot $repoRoot -Repository $Repository
                $nextBranchCleanup = [DateTime]::UtcNow.AddHours(1)
            }
            try { Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config }
            catch {
                Write-Warning "New claims paused. $($_.Exception.Message) Retrying in $PollSeconds seconds."
                if ($Once) { break }
                Wait-QueueScheduleTick -Seconds $PollSeconds -DeadlineUtc $deadlineUtc -WakePath $wakePath
                continue
            }
            Invoke-QueueAddonMaintenance -StateRoot $runRoot -Repository $Repository -Config $config -Idle:$wasIdle -NoPublish:$NoPublish
            # What the owner decided on the board about the night shift's work; an accepted change goes first.
            if (-not $Once) { $null = Invoke-QueueNightShiftDecisions -RepoRoot $repoRoot -StateRoot $runRoot -Repository $Repository -Config $config -Target $startBranch -NoPublish:$NoPublish }
            $accepted = @{}
            $number = Get-QueueNightShiftAcceptedNumber -StateRoot $runRoot
            if ($number) {
                $issue = Get-QueueIssue -Repository $Repository -Number $number
                # Publishing it restores a saved result, which needs a worktree of its own here too.
                if ([string]$issue.state -eq 'OPEN' -and (Get-LabelNames -Issue $issue) -contains 'agent:ready') { $accepted = @{ Worktree = $true; MaxFixRounds = [int](Get-QueueConfigValue -Config $config -Name 'MaxFixRounds' -Default 2) } }
            }
            $pick = if ($accepted.Count) { [pscustomobject]@{ Number = $number; Issue = $issue } }
            else { Get-NextQueueIssue -Repository $Repository -Config $config -RunnerAgent $Agent -RunnerAccount $Account -Deferred $pinWaits }
            if (Test-QueueScheduleDeadline $deadlineUtc) { Write-Host 'Scheduled drain deadline reached; exiting.'; break }
            if ($null -ne $pick -and -not $accepted.Count -and (Test-QueueNightShiftIssue -Body ([string]$pick.Issue.body) -IssueNumber $pick.Number -StateRoot $runRoot)) {
                # A night shift task waits while anything of the owner's is ready or running.
                $nightWaits = @{}
                $rows = @(Get-QueueReadyRows -Repository $Repository -Config $config -RunnerAgent $Agent -RunnerAccount $Account)
                $free = @(Select-QueueNightShiftPicks -Candidates @($rows | Where-Object { $_.n -eq $pick.Number }) -Rows $rows -StateRoot $runRoot -Config $config -Deferred $nightWaits -DeadlineUtc $deadlineUtc -Agent $Agent -Account $Account)
                if (-not $free.Count) {
                    Write-Host ("#{0} waits: {1}" -f $pick.Number, $(if ($nightWaits.ContainsKey([string]$pick.Number)) { $nightWaits[[string]$pick.Number].reason } else { 'it is no longer ready' }))
                    $pick = $null
                }
            }
            $wasIdle = $null -eq $pick
            if ($null -eq $pick) {
                Write-Host ('{0:HH:mm:ss} No ready tasks.' -f (Get-Date))
                # The night shift (AgentQueue.NightShift.ps1): off by default, and then this does nothing.
                if (Get-QueueNightShiftPassNeeded -Config $config -RepoRoot $repoRoot -StateRoot $runRoot) {
                    $filed = Invoke-QueueNightShiftPass -RepoRoot $repoRoot -StateRoot $runRoot -Repository $Repository -Config $config -Target $startBranch -Hold $(if ($Once) { 'The watcher runs one pass only.' } else { '' }) `
                        -Rows @(Get-QueueReadyRows -Repository $Repository -Config $config -RunnerAgent $Agent -RunnerAccount $Account) -DeadlineUtc $deadlineUtc -Agent $Agent -Account $Account -NoPublish:$NoPublish
                    if ($filed) { $sleep = 5 }
                }
            }
            else {
                $outcome = Invoke-QueueTask -RepoRoot $repoRoot -Repository $Repository -Config $config -IssueNumber $pick.Number `
                    -RunnerAgent $Agent -AccountPin $Account -ModelOverride $Model -ThinkingOverride $Thinking `
                    -StartBranch $startBranch -NoPublish:$NoPublish -DeadlineUtc $deadlineUtc @accepted
                Complete-QueueCostTask $outcome
                if ($accepted.Count -and [string]$outcome.Outcome -ne 'blocked') { $null = Complete-QueueSlotWorktree -RepoRoot $repoRoot -IssueNumber $pick.Number -Target $startBranch }
                # Only reached when the task returned; after Ctrl+C the claim file stays for the next start.
                Complete-QueueActiveClaim -RepoRoot $repoRoot
                Write-Host ("Task #{0}: {1} - {2}" -f $pick.Number, $outcome.Outcome, $outcome.Reason)
                if ($outcome.Outcome -eq 'withdrawn') { break }
                if ($outcome.Outcome -eq 'wait' -and (Get-QueueTaskAccount -Body ([string]$pick.Issue.body)) -ne 'auto') {
                    # A task waiting for its pinned account is set aside until its retry time; the next
                    # ready task is tried at once (the parallel host keeps the same per-issue waits).
                    # Between 1 and 30 minutes, as the parallel host's waits: a cooldown can end sooner.
                    $until = $(if ($outcome.RetryAt) { [datetime]$outcome.RetryAt } else { (Get-Date).AddMinutes(10) })
                    $until = @(@($until, (Get-Date).AddMinutes(30)) | Sort-Object)[0]
                    $until = @(@($until, (Get-Date).AddMinutes(1)) | Sort-Object -Descending)[0]
                    $pinWaits[[string]$pick.Number] = @{ until = $until; account = (Get-QueueTaskAccount -Body ([string]$pick.Issue.body)) }
                    Write-Host ("Waiting for its pinned account until {0:HH:mm}: {1}" -f $until, $outcome.Reason)
                    $sleep = 5
                }
                elseif ($outcome.Outcome -eq 'wait') {
                    if ($outcome.RetryAt) { $sleep = [int][Math]::Max($PollSeconds, [Math]::Min(300, ([datetime]$outcome.RetryAt - (Get-Date)).TotalSeconds)) }
                    Write-Host ("Waiting: {0}" -f $outcome.Reason)
                }
                else {
                    $sleep = 5
                    $labels = @()
                    try { $labels = Get-LabelNames -Issue (Get-QueueIssue -Repository $Repository -Number $pick.Number) } catch { }
                    if ($labels -contains 'agent:checkpoint-after') {
                        Write-Host 'agent:checkpoint-after was set on that task; stopping.'
                        Set-QueueIssueLabels -Repository $Repository -Number $pick.Number -Remove @('agent:checkpoint-after')
                        break
                    }
                }
            }
        }
        catch {
            # GitHub or network trouble: never crash the watcher, just back off.
            Write-Warning "Queue pass failed: $($_.Exception.Message)"
            $sleep = [Math]::Max($PollSeconds, 120)
        }
        if ($Once) { break }
        Wait-QueueScheduleTick -Seconds $sleep -DeadlineUtc $deadlineUtc -WakePath $wakePath
    }
    if ($switchToSlots) {
        # /set:parallel:<n> on the serial watcher: no task is active (the loop runs between tasks), so it
        # continues as the parallel host, as a start with /parallel:<n> would, without a restart.
        foreach ($modulePath in @(Get-QueueModulePaths -Profile 'watcher-slots')) { . $modulePath }
        $Parallel = [int]$runtime.Effective.parallel
        $runtime.Mode = 'parallel'
        Save-QueueRuntimeSettings -Runtime $runtime
        Write-Host ("Live settings: switching to {0} parallel worktree slots (agent: {1}, account: {2})." -f $Parallel, $Agent, $Account)
        Invoke-QueueParallelHost -RepoRoot $repoRoot -Repository $Repository -Config $config -Parallel $Parallel -Agent $Agent -Account $Account `
            -Model $Model -Thinking $Thinking -StartBranch $startBranch -PollSeconds $PollSeconds -Once:$Once -NoPublish:$NoPublish -DeadlineUtc $deadlineUtc -Runtime $runtime
    }
}
finally { Restore-QueueGitHubAuth }
}
finally {
    # The monitor never controls workers; ending it leaves the read-only trace tabs alone.
    if ($null -ne $traceMonitor) {
        try { if (-not $traceMonitor.HasExited) { $traceMonitor.Kill() } } catch { }
        $traceMonitor.Dispose()
    }
    if ($null -ne $sleepRequest) { [AgentQueueHost.SleepRequest]::Release($sleepRequest) }
    if ($schedulePath) {
        # Stop requests for this scheduled watcher must expire before another watcher can start.
        Remove-Item -LiteralPath @($stopFile, (Join-Path $runRoot 'STOP_NOW'), $schedulePath) -Force -ErrorAction SilentlyContinue
    }
    # Live settings end with this watcher; a later one starts from its own launch values.
    if ($null -ne $runtime) { try { Remove-QueueRuntimeSettings -Runtime $runtime } catch { } }
    if ($null -ne $lock) {
        $lock.Dispose()
        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    }
}
