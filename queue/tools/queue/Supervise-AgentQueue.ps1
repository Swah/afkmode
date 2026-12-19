[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('ready', 'status', 'inspect', 'events', 'pause', 'resume', 'stop', 'stop-now', 'stop-issue', 'resume-issue', 'nudge', 'park', 'cleanup', 'set')][string]$Command,
    [int]$Issue = 0,
    # stop-issue: delete that run's work instead of keeping it (owner-rejected work).
    [switch]$Discard,
    # stop-now: hand every stopped task to an agent of another runtime to finish (else they park).
    [switch]$Complete,
    # nudge: the message for the running worker (delivered at its next tool call).
    [string]$Message = '',
    # park: the label a task without a live slot goes back to.
    [ValidateSet('', 'ready', 'blocked', 'infra-blocked')][string]$State = '',
    [string]$Note = '',
    # set: live settings of the running watcher (README.md, "Live settings"); an empty value is left as it is.
    # Parallel 1-16; Account provider:name, a configured name or auto; Agent auto|claude|codex|qwen|antigravity;
    # Drain on|off; -Reset drops every live change (back to the launch values) before applying the others.
    [string]$Parallel = '',
    [string]$Account = '',
    [string]$Agent = '',
    [string]$Drain = '',
    [switch]$Reset,
    [string]$Repository = '',
    # GitHub account to act as (default: GitHubUser of the queue settings).
    [string]$GitHubUser = ''
)

# Supervision commands for the parallel queue host (README.md, "Parallel slots"). An
# interactive session (the queue-orchestrator skill) watches and steers the host with these; it is
# never the host itself. Every command prints one JSON line per row, so a session's context stays
# small. Nothing here claims, runs, gates or publishes: the watcher does that.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($modulePath in @(Get-QueueModulePaths -Profile 'supervise')) { . $modulePath }
$repoRoot = Get-QueueRepoRoot
$config = Get-QueueConfig -RepoRoot $repoRoot
$stateRoot = Get-QueueRunRoot -RepoRoot $repoRoot
# Only the commands that read or write GitHub log in and resolve the repository: status,
# inspect, events and the flag commands answer from local state alone.
if ($Command -in @('ready', 'resume-issue', 'park')) {
    $Repository = Connect-QueueBoundGitHub -Config $config -GitHubUser $GitHubUser -Repository $Repository -RepoRoot $repoRoot -Write:($Command -ne 'ready')
}
try {   # until the end of the script
function Out-Line { param($Value) $Value | ConvertTo-Json -Compress -Depth 8 }
function Assert-Issue { if ($Issue -le 0) { throw "$Command needs -Issue <number>." } }

switch ($Command) {
    'ready' {
        $rows = @(Get-QueueReadyRows -Repository $Repository -Config $config)
        $busy = @(Get-QueueSlotRecords -StateRoot $stateRoot | ForEach-Object { [int]$_.issue })
        $holds = Get-QueueHolds -StateRoot $stateRoot
        # The watcher's waits after 'no account' and the like (watcher.json), so 'next' and 'why' match it.
        $deferred = Read-QueueWatcherDeferred -StateRoot $stateRoot
        $order = @(Select-QueueSlotPicks -Rows $rows -Count 99 -Busy $busy -Holds $holds -Deferred $deferred | ForEach-Object { $_.n })
        $why = @{}
        foreach ($d in @(Get-QueueReadyDiagnosis -Rows $rows -Busy $busy -Holds $holds -Deferred $deferred -Repository $Repository -DescribeIssue { param($i) Get-QueueIssue -Repository $Repository -Number $i })) { $why[[int]$d.n] = @($d.why) }
        foreach ($r in $rows) {
            Out-Line ([ordered]@{ n = $r.n; state = $r.state; next = [Array]::IndexOf([int[]]$order, [int]$r.n) + 1
                    why_not = $(if ($why.ContainsKey([int]$r.n)) { $why[[int]$r.n] } else { @() }); admissible = (-not [string]$r.problem); priority = $r.priority; difficulty = $r.difficulty
                    agent = $r.agent; account = $r.account; unblocks = $r.unblocks; open_deps = $r.open_deps; held = $holds.ContainsKey([string]$r.n); repair = $r.repair; title = $r.title
                    validation = (Get-QueueValidationTier -Body ([string]$r.Issue.body)); budget_min = (Get-QueueRunBudgetPolicy -Config $config -Difficulty $r.difficulty -OverrideMinutes $r.budget_minutes -OverrideReason $r.budget_reason).MaxMinutes
                    authoring_warnings = @($r.authoring_warnings) })
        }
    }
    'status' {
        # Bounded: one row per slot (with its current host step and what it reused), then the
        # watcher: running or not, its state, why nothing is claimed when it is idle. No GitHub call.
        $report = Get-QueueStatusReport -StateRoot $stateRoot -Config $config
        $schedule = Get-QueueScheduleStatus -StateRoot $stateRoot
        if ($null -ne $schedule) {
            $report.Summary['schedule'] = $schedule
            $watcher = Read-QueueJson -Path (Get-QueueWatcherStatePath -StateRoot $stateRoot)
            if ($schedule.state -ne 'active' -or $null -eq $watcher -or
                -not $watcher.PSObject.Properties['pid'] -or $watcher.pid -ne $schedule.pid) {
                $report.Summary['watcher'] = "running: scheduled $($schedule.state)"
                $report.Summary['watcher_updated_min'] = $null
                $report.Summary['idle'] = $null
            }
            if ($schedule.state -eq 'deadline reached (no new claims)') { $report.Summary['stopping'] = $true }
        }
        # What the watcher runs with now (launch values and live /set changes).
        $runtime = Get-QueueRuntimeStatus -StateRoot $stateRoot
        if ($null -ne $runtime) { $report.Summary['runtime'] = $runtime }
        foreach ($row in @($report.Rows)) { Out-Line $row }
        Out-Line $report.Summary
    }
    'inspect' {
        Assert-Issue
        $record = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $Issue
        $budget = if ($null -ne $record) { Get-QueueRunBudgetStatus -Record $record -Policy (Get-QueueRunBudgetPolicyForRecord -Config $config -Record $record) } else { $null }
        Out-Line ([ordered]@{ slot = $record; budget = $budget; notes_path = (Get-QueueTaskNotesPath -StateRoot $stateRoot -IssueNumber $Issue)
                notes_tail = @((Get-QueueTaskNotes -StateRoot $stateRoot -IssueNumber $Issue) -split "`n" | Where-Object { $_ } | Select-Object -Last 12)
                usage = @(Format-QueueUsageSummary -StateRoot $stateRoot -IssueNumber $Issue)
                last_calls = $(if ($null -ne $record) { @(Get-QueueRecentToolCalls -EventsPath ([string]$record.events) -Count 10) } else { @() }) })
    }
    'events' {
        foreach ($e in @(Get-QueueEvents -StateRoot $stateRoot | Select-Object -Last 20)) {
            Out-Line ([ordered]@{ id = $e.id; type = $e.type; issues = $e.issues; state = $e.state; signature = $e.signature
                    action = $(if ($null -ne $e.decision) { $e.decision.action } else { '' }); outcome = $e.outcome })
        }
    }
    'pause' { New-Item -ItemType File -Force -Path (Join-Path $stateRoot 'PAUSE') | Out-Null; Out-Line @{ paused = $true } }
    'resume' { Remove-Item -LiteralPath (Join-Path $stateRoot 'PAUSE') -Force -ErrorAction SilentlyContinue; Out-Line @{ paused = $false } }
    'stop' { New-Item -ItemType File -Force -Path (Join-Path $stateRoot 'STOP_AFTER_CURRENT') | Out-Null; Out-Line @{ stopping = $true; note = 'no new slots; the watcher exits when the running ones finish' } }
    'stop-now' {
        $request = Request-QueueStopNow -StateRoot $stateRoot -Complete:$Complete
        Out-Line ([ordered]@{ stop_now = $true; complete = $request.complete; note = 'the watcher stops every worker at its next tick, commits and pushes the kept work to a recovery branch, then parks it or hands it to another runtime' })
    }
    'stop-issue' {
        # One slot only: no global stop flag; every other slot keeps running.
        Assert-Issue
        $request = Request-QueueIssueStop -StateRoot $stateRoot -IssueNumber $Issue -Mode $(if ($Discard) { 'discard' } else { 'park' }) -Reason $Note
        Out-Line ([ordered]@{ issue = $Issue; run = $request.run_id; mode = $request.mode; queued = $true
                note = $(if ($Discard) { 'queued for the watcher (next tick, within a minute): it stops this slot only and DELETES its work (worktree and task branch); the issue is parked agent:blocked' }
                    else { 'queued for the watcher (next tick, within a minute): it stops this slot only, keeps its work on agent-recovery/<n>/<run>-stopped and parks the issue agent:blocked; requeue with resume-issue' }) })
    }
    'resume-issue' {
        Assert-Issue
        $record = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $Issue
        if ($null -ne $record -and (Test-QueueSlotRunning -Record $record)) { throw "#$Issue is running in a slot; nothing to resume." }
        $text = "**Requeued by the owner (resume-issue).** $Note`nThe next attempt restores the work kept by the last stop, if any."
        Add-QueueIssueComment -Repository $Repository -Number $Issue -Body $text
        Set-QueueIssueLabels -Repository $Repository -Number $Issue -Add @('agent:ready') -Remove @('agent:running', 'agent:blocked', 'agent:infra-blocked', 'agent:source-failed')
        Out-Line ([ordered]@{ issue = $Issue; state = 'ready' })
    }
    'nudge' {
        Assert-Issue
        if (-not $Message) { throw 'nudge needs -Message.' }
        $record = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $Issue
        if ($null -eq $record -or -not (Test-QueueSlotAlive -Record $record)) { throw "#$Issue has no live slot; comment on the issue instead." }
        $sent = Add-QueueHostRefinement -StatePath (Get-QueueRefinementStatePath -RunRoot $stateRoot -RunId ([string]$record.run_id)) -Text $Message -Standing owner
        Add-QueueTaskNote -StateRoot $stateRoot -IssueNumber $Issue -Text "supervisor nudge ($(if ($sent) { 'queued' } else { 'not delivered' })): $Message"
        Out-Line ([ordered]@{ issue = $Issue; delivered_at_next_tool_call = $sent })
    }
    'park' {
        Assert-Issue
        if (-not $State) { throw 'park needs -State ready|blocked|infra-blocked.' }
        $record = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $Issue
        if ($null -ne $record -and (Test-QueueSlotAlive -Record $record)) { throw "#$Issue is running in a slot; stop the watcher (stop) or wait for it." }
        Add-QueueIssueComment -Repository $Repository -Number $Issue -Body ("**Set to ``agent:$State`` by the queue supervisor.** $Note")
        Set-QueueIssueLabels -Repository $Repository -Number $Issue -Add @("agent:$State") -Remove @(@('agent:ready', 'agent:running', 'agent:blocked', 'agent:infra-blocked', 'agent:source-failed') | Where-Object { $_ -ne "agent:$State" })
        Out-Line ([ordered]@{ issue = $Issue; state = $State })
    }
    'set' {
        # A refusal is one plain line for the owner (and exit code 1), not a script stack.
        try { $result = Set-QueueRuntimeOverrides -StateRoot $stateRoot -Config $config -Parallel $Parallel -Agent $Agent -Account $Account -Drain $Drain -Reset:$Reset }
        catch { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red; $global:LASTEXITCODE = 1; exit 1 }
        Out-Line $result
    }
    'cleanup' {
        Assert-Issue
        $record = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $Issue
        if ($null -ne $record -and (Test-QueueSlotAlive -Record $record)) { throw "#$Issue is running in a slot." }
        Out-Line (Remove-QueueTaskWorktree -RepoRoot $repoRoot -IssueNumber $Issue -Target 'main')
    }
}
}
finally { Restore-QueueGitHubAuth }
