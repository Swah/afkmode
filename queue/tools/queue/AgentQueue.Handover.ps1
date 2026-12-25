Set-StrictMode -Version Latest

# Stop and hand over. `START_AGENT_QUEUE.cmd /stop-now` (or `/stop-now:complete`)
# writes .agent-run\STOP_NOW; the parallel watcher then stops every running worker without losing or
# shipping unchecked work. Per slot: stop the slot child and the run's processes, then a hand-over
# child (Invoke-QueueSlot.ps1 -Handover) in the same worktree commits the work to
# agent-recovery/<issue>/<run> (pushed, preserved marker on the issue), syncs with the target, runs
# the gates and a cross-family review on what is there, and writes a brief. The issue goes back to
# agent:ready. With `complete`, the watcher then hands each task to an agent of another runtime: a
# fresh session gets the packet, the restored diff, the stopped worker's notes and last messages and
# the review findings through the brief, and goes through gates, review and publication as usual.

function Get-QueueStopNowPath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'STOP_NOW' }

function Request-QueueStopNow {
    <# Writes the control file the parallel watcher acts on at its next tick. #>
    param([Parameter(Mandatory)][string]$StateRoot, [switch]$Complete)
    $value = [ordered]@{ complete = [bool]$Complete; requested = (Get-Date).ToString('o') }
    Write-QueueJson -Path (Get-QueueStopNowPath -StateRoot $StateRoot) -Value $value
    return [pscustomobject]$value
}

function Get-QueueStopNowRequest {
    <# The pending stop-now request (complete = hand the work to another runtime), or $null. #>
    param([Parameter(Mandatory)][string]$StateRoot)
    $path = Get-QueueStopNowPath -StateRoot $StateRoot
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $raw = Read-QueueJson -Path $path
    $complete = ($null -ne $raw -and $raw.PSObject.Properties.Name -contains 'complete' -and [bool]$raw.complete)
    return [pscustomobject]@{ Complete = $complete }
}

function Get-QueueHandoverRuntime {
    <# Who finishes a stopped task: the watcher's own agent when the owner named one, the task's pin
       when it has one (`agent:` metadata), else the other model family. #>
    param([string]$StoppedProvider = '', [string]$WatcherAgent = 'auto', [string]$TaskAgent = 'any')
    if ($WatcherAgent -and $WatcherAgent -ne 'auto') { return $WatcherAgent }
    if ($TaskAgent -in @('claude', 'codex', 'qwen', 'antigravity')) { return 'auto' }
    switch ($StoppedProvider) { 'claude' { return 'codex' } 'codex' { return 'claude' } default { return 'claude' } }
}

function Get-QueueRecentAgentMessages {
    <# The worker's last prose messages (Claude assistant text, Codex agent_message), newest last. #>
    param([string]$EventsPath, [int]$Count = 5, [int]$MaxChars = 600)
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return @() }
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($line in @(Read-QueueEventsTail -Path $EventsPath -Tail 600)) {
        if ($line -notmatch '"assistant"|agent_message') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        $names = @($e.PSObject.Properties.Name)
        $text = ''
        if ($names -contains 'type' -and [string]$e.type -eq 'assistant' -and $names -contains 'message' -and $null -ne $e.message -and $e.message.PSObject.Properties.Name -contains 'content') {
            $text = (@($e.message.content) | Where-Object { $null -ne $_ -and [string]$_.type -eq 'text' } | ForEach-Object { [string]$_.text }) -join "`n"
        }
        elseif ($names -contains 'item' -and $null -ne $e.item -and [string]$e.item.type -eq 'agent_message' -and $e.item.PSObject.Properties.Name -contains 'text') { $text = [string]$e.item.text }
        $text = $text.Trim()
        if (-not $text) { continue }
        if ($text.Length -gt $MaxChars) { $text = $text.Substring(0, $MaxChars) + '...' }
        $messages.Add($text)
    }
    return @($messages.ToArray() | Select-Object -Last $Count)
}

# The owner's stop-now never interrupts these (the time budget interrupts phase 'agent' only).
$script:QueueStopNowProtectedPhases = @('result', 'commit', 'publish', 'preserve', 'finished', 'stopping')

function Stop-QueueSlotForHandover {
    <# Stops one running slot: its child process (identity checked by creation time), then every
       process carrying the run's marker inside its worktree. Records what it stopped. First it
       claims the run in the slot record (Request-QueueSlotStop, atomic with the child's phase
       changes): the time budget only in phase 'agent', the owner's stop-now in any phase but a
       commit, publication or preservation. Returns Stopped = $false with the reason when the claim
       is refused; nothing is stopped then. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)]$Record, [string]$Mode = 'park',
        # Who stopped it: 'stop-now' (the owner) or 'budget' (the run's time budget, AgentQueue.Budget.ps1).
        [ValidateSet('stop-now', 'budget', 'stop-issue')][string]$Cause = 'stop-now',
        # More fields written with the claim (the budget's hand-over reason and numbers).
        [hashtable]$Fields = @{}, [switch]$ResumeClaim)
    $n = [int]$Record.issue
    $names = @($Record.PSObject.Properties.Name)
    $runId = [string]$Record.run_id
    $claim = @{ handover = $Mode; handover_reason = $Cause }
    foreach ($k in $Fields.Keys) { $claim[$k] = $Fields[$k] }
    $refusal = if ($ResumeClaim) {
        $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
        if ($null -eq $fresh -or [string]$fresh.run_id -ne $runId -or [string]$fresh.phase -ne 'stopping' -or
            $fresh.PSObject.Properties.Name -notcontains 'stop_claim' -or [string]$fresh.stop_claim -ne $runId) { 'not stopped: no matching pending stop claim' }
        else { '' }
    }
    elseif ($Cause -eq 'budget') { Request-QueueSlotStop -StateRoot $StateRoot -IssueNumber $n -RunId $runId -Fields $claim -OnlyPhases @('agent') }
    else { Request-QueueSlotStop -StateRoot $StateRoot -IssueNumber $n -RunId $runId -Fields $claim -NotPhases $script:QueueStopNowProtectedPhases }
    if ($refusal) { return [pscustomobject]@{ Issue = $n; Run = $runId; Phase = ''; Stopped = $false; Detail = $refusal } }
    $claimed = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
    $phase = if ($null -ne $claimed -and $claimed.PSObject.Properties.Name -contains 'stopped_phase') { [string]$claimed.stopped_phase } else { '' }
    $log = Join-Path $StateRoot 'process-sweeps.log'
    $snapshot = @()
    $snapshot = @(Get-QueueProcessSnapshot)
    foreach ($key in 'pid', 'launcher_pid') {
        if ($names -notcontains $key -or [int]$Record.$key -le 0) { continue }
        $ticksKey = if ($key -eq 'pid') { 'pid_ticks' } else { 'launcher_ticks' }
        $ticks = if ($names -contains $ticksKey) { [long]$Record.$ticksKey } else { 0 }
        if ($ticks -le 0) { throw "Cannot safely stop #$n`: $key has no creation-time identity" }
        if (-not (Test-QueueProcessAlive -ProcessId ([int]$Record.$key) -CreatedTicks $ticks)) { continue }
        $proc = @($snapshot | Where-Object { [int]$_.Id -eq [int]$Record.$key }) | Select-Object -First 1
        if ($null -eq $proc) { continue }
        $records = @(Stop-QueueOwnedProcesses -Items @(($proc | Select-Object *, @{ Name = 'Provenance'; Expression = { "$Cause #$n" } })))
        Write-QueueProcessLog -Path $log -Phase "$Cause #$n slot" -Records $records
        if (Test-QueueProcessAlive -ProcessId ([int]$Record.$key) -CreatedTicks $ticks) { throw "Cannot hand over #$n`: its $key process is still alive" }
    }
    $worktree = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n
    $sweep = @(Invoke-QueueProcessSweep -RunId $runId -OwnedPrefix $worktree -LogPath $log -Phase "$Cause #$n" -Quiet)
    if (@($sweep | Where-Object { $_.Disposition -like 'FAILED*' }).Count) { throw "Cannot hand over #$n`: run process cleanup failed (see $log)" }
    $kind = switch ($Cause) { 'budget' { 'budget-handover' } 'stop-issue' { 'stop-issue-claim' } default { 'stop-now' } }
    Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = $kind; issue = $n; run = $runId; phase = $phase; mode = $Mode })
    $who = switch ($Cause) { 'budget' { 'its time budget' } 'stop-issue' { "the owner's stop-issue" } default { "the owner's stop-now" } }
    Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text ("stopped by $who during '$phase' (run $runId); " + $(if ($Cause -eq 'stop-issue') { 'no hand-over' } else { "hand-over: $Mode" }))
    return [pscustomobject]@{ Issue = $n; Run = $runId; Phase = $phase; Stopped = $true; Detail = '' }
}

function Invoke-QueueHandover {
    <# The hand-over child's work for one stopped slot (see the file header). Returns the slot
       outcome: 'handover' with Reason, Mode and Lines. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$StateRoot,
        [ValidateSet('complete', 'park')][string]$Mode = 'park', [switch]$NoPublish, [scriptblock]$OnPhase = $null)
    $n = $IssueNumber
    $phase = { param($name) if ($null -ne $OnPhase) { try { & $OnPhase $name @{} } catch { } } }
    $record = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
    $get = { param($k) if ($null -ne $record -and $record.PSObject.Properties.Name -contains $k) { [string]$record.$k } else { '' } }
    $stoppedRun = & $get 'stopped_run'
    if (-not $stoppedRun) { $stoppedRun = $RunId }
    $stoppedPhase = & $get 'stopped_phase'
    $base = & $get 'base_sha'
    $target = & $get 'target'
    if (-not $target) { $target = 'main' }
    $stoppedAccount = & $get 'account'
    $provider = ($stoppedAccount -split ':')[0]
    $events = & $get 'events'
    $work = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n
    $taskRoot = Join-Path $StateRoot ("task-{0}-{1}" -f $n, $RunId)
    New-Item -ItemType Directory -Force -Path $taskRoot | Out-Null
    $issue = Get-QueueIssue -Repository $Repository -Number $n
    $body = [string]$issue.body
    $lines = @()
    # Who stopped the worker: the owner's stop-now, or the run's time budget (AgentQueue.Budget.ps1).
    $budget = (& $get 'handover_reason') -eq 'budget'
    $label = 'agent:ready'
    $stoppedBy = "**Stopped by the owner (stop-now)**"
    $budgetText = ''
    if ($budget) {
        $stoppedBy = "**Stopped by the queue: over its time budget**"
        $budgetText = ("{0} (active implementer minutes {1} of {2})." -f (& $get 'handover_detail'), (& $get 'handover_active_min'), (& $get 'handover_deadline_min'))
        # One budget stop goes back to the queue with a brief; a second one needs the owner (split the
        # task, set budget_minutes with a budget_reason, or requeue it by hand): no endless retries.
        $earlier = @(@($issue.comments) | Where-Object { [string]$_.body -match "$script:QueueMarkerPrefix-budget-stop run=" -and [string]$_.body -notmatch "budget-stop run=$([regex]::Escape($stoppedRun))\b" }).Count
        $label = if (& $get 'handover_label') { & $get 'handover_label' } elseif ($earlier -gt 0) { 'agent:blocked' } else { 'agent:ready' }
        if ($label -eq 'agent:blocked') {
            $question = & $get 'handover_question'
            $budgetText += $(if ($question) { " Owner decision needed: $question" }
                else { " This issue has now been stopped by its time budget $($earlier + 1) times. Owner decision needed: split it, give it ``budget_minutes`` with a ``budget_reason``, or requeue it as it is." })
        }
    }
    $handBack = {
        param($text)
        $fresh = Get-QueueIssue -Repository $Repository -Number $n
        if ([string]$fresh.state -eq 'OPEN') {
            Add-QueueIssueComment -Repository $Repository -Number $n -Body $text
            Set-QueueIssueLabels -Repository $Repository -Number $n -Add @($label) -Remove @('agent:running')
        }
    }
    $budgetMarker = if ($budget) { "<!-- $script:QueueMarkerPrefix-budget-stop run=$stoppedRun -->`n" } else { '' }

    if (-not (Test-Path -LiteralPath $work) -or -not (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $work)) {
        & $handBack "$budgetMarker<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$stoppedRun -->`n$stoppedBy during '$stoppedPhase', before the task had a worktree; nothing to keep. $budgetText It is back in the queue ($label)."
        return [pscustomobject]@{ Outcome = 'handover'; Reason = 'stopped before it had a worktree'; Mode = $Mode; Lines = @(); Provider = $provider }
    }

    # ---- 1. Keep everything on a recovery branch (pushed), with the preserved marker.
    & $phase 'handover-preserve'
    # The stopped runner's finally never ran: its Antigravity guard hook and plugin manifest are still in the
    # worktree. Committed, they would make every later attempt refuse the restored workspace.
    Remove-QueueAgyWorkerHook -Worktree $work
    Restore-QueueCloudProgress -Worktree $work
    if ((Invoke-QueueGit -RepoRoot $work -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0) {
        # An unfinished conflict round stays as it is, markers and all.
        $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('add', '-A')
        $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('commit', '--no-verify', '-q', '--no-edit')
    }
    $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('add', '-A')
    if ((Invoke-QueueGit -RepoRoot $work -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0) {
        $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('commit', '--no-verify', '-q', '-m', "WIP preserved for issue #$n ($stoppedRun, stopped by $(if ($budget) { 'its time budget' } else { 'stop-now' }))")
    }
    $ahead = if ($base) { ([string](Invoke-QueueGit -RepoRoot $work -Arguments @('rev-list', '--count', "$base..HEAD")).Output).Trim() } else { '1' }
    $recovery = ''
    if ($ahead -ne '0') {
        $headSha = (Invoke-QueueGitChecked -RepoRoot $work -Arguments @('rev-parse', 'HEAD')).Trim()
        $recovery = Get-QueueFreeBranchName -RepoRoot $work -Name "agent-recovery/$n/$stoppedRun" -SameAs $headSha
        $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('branch', '-f', $recovery, 'HEAD')
        if (-not $NoPublish) {
            $push = Invoke-QueueGit -RepoRoot $work -Arguments @('push', 'origin', $recovery)
            if ($push.ExitCode -ne 0) { Write-Warning "Could not push $recovery (kept locally): $($push.Output)"; $lines += "recovery: ``$recovery`` (push failed; kept locally)" }
            else { $lines += "recovery: ``$recovery`` (pushed)" }
        }
        else { $lines += "recovery: ``$recovery`` (local only, /no-publish)" }
        Add-QueueIssueComment -Repository $Repository -Number $n -Body ("<!-- $script:QueueMarkerPrefix-preserved branch=$recovery -->`n" +
            "$stoppedBy during '$stoppedPhase' (run ``$stoppedRun`` on ``$stoppedAccount``). $budgetText Its work is kept on ``$recovery``. No gates or review run on a hand-over; the next attempt does that.")
    }
    else { $lines += 'recovery: nothing to keep (no change since the base)' }

    # A hand-over only keeps the work and hands the issue back: no sync, no host gates and no review
    # (the attempt that resumes it merges, gates and reviews as usual).
    $reviewText = ''

    # ---- 2. The brief for whoever takes the task next.
    $calls = @(Get-QueueRecentToolCalls -EventsPath $events -Count 15)
    $messages = @(Get-QueueRecentAgentMessages -EventsPath $events -Count 4)
    $notesTail = @((Get-QueueTaskNotes -StateRoot $StateRoot -IssueNumber $n) -split "`n" | Where-Object { $_ } | Select-Object -Last 12)
    $brief = @(
        "A $(if ($provider) { $provider } else { 'queue' }) worker ($stoppedAccount, run $stoppedRun) was stopped by $(if ($budget) { 'its time budget' } else { "the owner's stop-now" }) during '$stoppedPhase'."
        'Its edits are restored in your working tree. They were never checked by their author: review them like the rest of the work before you build on them, keep what is correct and finish the rest.'
        $(if ($Mode -eq 'complete') { 'You take the task over from that worker: finish it and report as usual.' } else { '' })
        $(if ($budget) { "It ran out of its time budget: $budgetText Your run has the same budget. Do not repeat its loop (see its last steps below): finish the original scope, and report any remaining rendered checks in ``limitations`` instead of retrying." } else { '' })
        ''
        '### Where it stood'
        @($lines | ForEach-Object { "- $_" })
    )
    if ($reviewText) { $brief += @('', '### Review findings on that state', $reviewText) }
    if ($calls.Count) { $brief += @('', "### The stopped worker's last steps") + @($calls | ForEach-Object { "- $_" }) }
    if ($messages.Count) { $brief += @('', '### Its last messages') + @($messages | ForEach-Object { "> " + ($_ -replace "`r?`n", ' ') }) }
    if ($notesTail.Count) { $brief += @('', '### Task notes (latest)') + @($notesTail | ForEach-Object { "- $_" }) }
    $briefText = ($brief | Where-Object { $null -ne $_ }) -join "`n"
    Set-QueuePendingBrief -StateRoot $StateRoot -IssueNumber $n -Brief $briefText
    Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text ("hand-over ($Mode): " + ($lines -join ' | '))

    # ---- 3. Back to the queue.
    $next = if ($Mode -eq 'complete') { 'The watcher hands it to an agent of another runtime to finish, with this state as its brief.' }
    elseif ($label -eq 'agent:blocked') { 'It is parked `agent:blocked` for the owner; the kept work is restored when it is requeued.' }
    else { 'It is parked `agent:ready`; the next watcher resumes it from this state.' }
    $head = if ($budget) { "**Hand-over after the time budget stopped the run.** $budgetText" } else { '**Hand-over after stop-now.**' }
    $text = "$budgetMarker<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$stoppedRun -->`n$head`n`n" + (($lines | ForEach-Object { "- $_" }) -join "`n") +
        $(if ($reviewText) { "`n`n**Review findings on that state:**`n$reviewText" } else { '' }) + "`n`n$next"
    if ($recovery) { $text = "<!-- $script:QueueMarkerPrefix-preserved branch=$recovery -->`n" + $text }
    & $handBack $text
    Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'handover'; issue = $n; run = $RunId; stopped_run = $stoppedRun; mode = $Mode; recovery = $recovery; lines = $lines
            cause = $(if ($budget) { 'budget' } else { 'stop-now' }); label = $label })

    # The worktree holds nothing unique any more (it is on the recovery branch): drop its commits so
    # the slot's cleanup can remove it.
    if ($recovery -and $base) {
        $null = Invoke-QueueGitChecked -RepoRoot $work -Arguments @('reset', '-q', '--hard', $base)
    }
    return [pscustomobject]@{ Outcome = 'handover'; Reason = ("{0}: {1}" -f $Mode, ($lines -join '; ')); Mode = $Mode; Lines = $lines; Provider = $provider }
}

# ---- Stop one issue --------------------------------------------------------------------
# `START_AGENT_QUEUE.cmd /stop-issue:<n>[:discard]` (Supervise-AgentQueue.ps1 stop-issue) writes
# .agent-run\stop-issue-<n>.json naming the slot's current run. At its next tick the parallel
# watcher consumes it once: a request for another run (the issue finished, or was claimed again)
# is dropped with a note; a run that is committing, publishing or preserving keeps the request
# until it leaves that phase; otherwise the stop is claimed atomically in the slot record (phase
# 'stopping' with cancel_mode, so a watcher restart finishes it), only that slot's verified
# processes are stopped, and then:
#   park (default)  the work goes to agent-recovery/<n>/<run>-stopped (pushed, preserved marker),
#                   the worktree is removed, and the issue is parked agent:blocked so no watcher
#                   claims it again. /resume-issue:<n> puts it back to agent:ready; the next
#                   attempt restores the kept work.
#   discard         that run's worktree and task branch are deleted, nothing is preserved or
#                   published, and a discarded marker stops earlier preserved work from being
#                   restored. Only diagnostic logs (.agent-run\tasks) and an audit note stay.
# No gate, review or hand-over runs. Every other slot keeps running and new work is still claimed.

function Get-QueueIssueStopPath { param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber) Join-Path $StateRoot "stop-issue-$IssueNumber.json" }

function Request-QueueIssueStop {
    <# Queues a stop of issue IssueNumber's running slot for the watcher. Throws when there is no
       running slot to stop, so the owner learns at once that nothing will happen. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber,
        [ValidateSet('park', 'discard')][string]$Mode = 'park', [string]$Reason = '', [datetime]$Now = (Get-Date))
    $record = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $IssueNumber
    if ($null -eq $record -or -not (Test-QueueSlotRunning -Record $record)) {
        throw "#$IssueNumber has no running slot in this checkout, so there is nothing to stop. To park a task that is not running: Supervise-AgentQueue.ps1 park -Issue $IssueNumber -State blocked"
    }
    $names = @($record.PSObject.Properties.Name)
    $phase = if ($names -contains 'phase') { [string]$record.phase } else { '' }
    if ($phase -eq 'finished') { throw "#$IssueNumber has just finished ($(if ($names -contains 'outcome') { $record.outcome } else { 'no outcome' })); nothing to stop." }
    if ($names -contains 'stop_claim' -and [string]$record.stop_claim -eq [string]$record.run_id) { throw "#$IssueNumber is already being stopped ($(if ($names -contains 'handover_reason') { $record.handover_reason } else { 'stop' }))." }
    $value = [ordered]@{ issue = $IssueNumber; run_id = [string]$record.run_id; mode = $Mode; reason = $Reason
        requested = $Now.ToString('o'); phase_at_request = $phase; account = $(if ($names -contains 'account') { [string]$record.account } else { '' }) }
    Write-QueueJson -Path (Get-QueueIssueStopPath -StateRoot $StateRoot -IssueNumber $IssueNumber) -Value $value
    return [pscustomobject]$value
}

function Get-QueueIssueStopRequests {
    param([Parameter(Mandatory)][string]$StateRoot)
    if (-not (Test-Path -LiteralPath $StateRoot)) { return @() }
    return @(Get-ChildItem -LiteralPath $StateRoot -Filter 'stop-issue-*.json' -File | Where-Object { $_.BaseName -match '^stop-issue-\d+$' } | ForEach-Object {
            $r = Read-QueueJson -Path $_.FullName
            if ($null -ne $r) { $r | Add-Member -NotePropertyName path -NotePropertyValue $_.FullName -Force; $r }
        })
}

function Invoke-QueueIssueStopRequests {
    <# The watcher's side, once per tick. Returns one line per request it acted on. Waiting is said
       once per request (Told). Complete replaces the completion step (tests). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [switch]$NoPublish, [hashtable]$Told = @{}, [scriptblock]$Complete = $null)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($request in @(Get-QueueIssueStopRequests -StateRoot $StateRoot)) {
        $n = [int]$request.issue
        $run = [string]$request.run_id
        $requestFile = [string]$request.path
        $record = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
        $names = if ($null -ne $record) { @($record.PSObject.Properties.Name) } else { @() }
        $phase = if ($names -contains 'phase') { [string]$record.phase } else { '' }
        $drop = {
            param([string]$Why)
            [IO.File]::Delete($requestFile)
            Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'stop-issue-dropped'; issue = $n; run = $run; why = $Why })
            Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text "stop-issue request for run $run dropped: $Why"
            $lines.Add("#${n}: stop request dropped: $Why")
        }
        if ($null -eq $record -or [string]$record.run_id -ne $run) { & $drop "run $run is no longer running (it finished, or the issue was claimed again)"; continue }
        if ($phase -eq 'finished') { & $drop "run $run finished before it could be stopped ($(if ($names -contains 'outcome') { $record.outcome } else { 'no outcome' }))"; continue }
        if ($names -contains 'stop_claim' -and [string]$record.stop_claim -eq $run) {
            # Already being stopped (an earlier tick of this request, a stop-now, the time budget).
            [IO.File]::Delete($requestFile)
            if ($names -notcontains 'cancel_mode') { $lines.Add("#${n}: already being stopped by $(if ($names -contains 'handover_reason') { $record.handover_reason } else { 'another stop' }); request dropped") }
            continue
        }
        if ($phase -in $script:QueueStopNowProtectedPhases) {
            if (-not $Told.ContainsKey("$n/$run")) { $Told["$n/$run"] = $true; $lines.Add("#${n}: in '$phase' (committing, publishing or preserving); it is stopped once it leaves that phase, or the request is dropped if it finishes") }
            continue
        }
        $fields = @{ cancel_mode = [string]$request.mode; cancel_reason = [string]$request.reason; cancel_requested = [string]$request.requested }
        try { $stopped = Stop-QueueSlotForHandover -RepoRoot $RepoRoot -StateRoot $StateRoot -Record $record -Mode 'park' -Cause 'stop-issue' -Fields $fields }
        catch { $lines.Add("#${n}: could not stop it yet ($($_.Exception.Message)); retried at the next tick"); continue }
        if (-not $stopped.Stopped) {
            if ($stopped.Detail -match 'another run') { & $drop $stopped.Detail } else { $lines.Add("#${n}: not stopped yet ($($stopped.Detail)); retried at the next tick") }
            continue
        }
        [IO.File]::Delete($requestFile)
        $claimed = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
        try {
            $done = if ($null -ne $Complete) { & $Complete $claimed } else { Complete-QueueIssueStop -RepoRoot $RepoRoot -StateRoot $StateRoot -Repository $Repository -Record $claimed -NoPublish:$NoPublish }
            $lines.Add([string]$done.Line)
        }
        catch { $lines.Add("#${n}: stopped, but keeping its state failed ($($_.Exception.Message)); the worktree is left as it is and the next tick retries") }
    }
    return @($lines)
}

function Complete-QueueIssueStop {
    <# After a stop-issue claim, once the slot's processes are gone: park keeps the work and parks
       the issue; discard deletes this run's work. Idempotent: a failure throws with the record
       still 'stopping', and the watcher retries at its next tick (and after a restart). The
       worktree is only removed once its work is kept. Returns @{ Issue; Mode; Recovery; Line }. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Record, [switch]$NoPublish)
    $n = [int]$Record.issue
    $names = @($Record.PSObject.Properties.Name)
    $get = { param($k) if ($names -contains $k) { [string]$Record.$k } else { '' } }
    $runId = & $get 'run_id'
    $mode = & $get 'cancel_mode'
    if ($mode -notin @('park', 'discard')) { throw "#$n has no stop-issue claim to complete (cancel_mode '$mode')." }
    $reason = & $get 'cancel_reason'
    $phase = & $get 'stopped_phase'
    $account = & $get 'account'
    # Never act on a live process: the claim stopped them; a restart may land here before that.
    foreach ($key in 'pid', 'launcher_pid') {
        if ($names -notcontains $key -or [int]$Record.$key -le 0) { continue }
        $ticksKey = if ($key -eq 'pid') { 'pid_ticks' } else { 'launcher_ticks' }
        $ticks = if ($names -contains $ticksKey) { [long]$Record.$ticksKey } else { 0 }
        if (Test-QueueProcessAlive -ProcessId ([int]$Record.$key) -CreatedTicks $ticks) { throw "#$n's $key process is still alive" }
    }
    $worktree = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n
    $branch = Get-QueueTaskBranchName -IssueNumber $n
    $registered = (Test-Path -LiteralPath $worktree) -and (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $worktree)
    $when = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    $who = "during '$phase'$(if ($account) { " on $account" }) at $when$(if ($reason) { ". Reason: $reason" } else { '' })"
    $recovery = ''
    $kept = $true
    if ($mode -eq 'park') {
        if ($registered) { $recovery = Save-QueueSlotWork -Worktree $worktree -Record $Record -Suffix 'stopped' -NoPublish:$NoPublish }
        # An owner stop retains the worktree (its ignored evidence and caches) for review; removed
        # only when retention is off or fails. Its work is on $recovery either way.
        $retained = $null
        if ($registered) {
            try { $retained = Save-QueueRetainedWorktree -RepoRoot $RepoRoot -IssueNumber $n -RunId $(if ($runId) { $runId } else { 'slot' }) -Target (& $get 'target') -Kind review -Reason 'stopped by the owner (stop-issue)' -NoPublish:$NoPublish }
            catch { Write-Warning "Could not retain the stopped worktree of #${n}: $($_.Exception.Message)" }
        }
        $retainedUntil = if ($null -ne $retained -and (Get-QueueKeptRetention -Kept $retained)) { [string]$retained.retain_until } else { '' }
        $cleanup = if ($retainedUntil) { [pscustomobject]@{ removed = $true; detail = '' } } else { Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $n -Target (& $get 'target') }
        $kept = [bool]$cleanup.removed
        $text = "<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$runId -->`n<!-- $script:QueueMarkerPrefix-stopped run=$runId mode=park -->`n**Stopped by the owner (stop-issue)** $who.`n`n" +
            $(if ($recovery) { "Its work is kept on ``$recovery`` and is restored on the next attempt." } else { 'It had no uncommitted work to keep.' }) +
            $(if ($retainedUntil) { " The worktree ``$worktree`` is retained for review until $retainedUntil (ignored files such as screenshots included)." } else { '' }) +
            $(if (@(Get-QueueTaskEvidenceFiles -Dir (Get-QueueTaskEvidenceDir -StateRoot $StateRoot -IssueNumber $n)).Count) { " Review evidence: ``$(Get-QueueTaskEvidenceDir -StateRoot $StateRoot -IssueNumber $n)``." } else { '' }) +
            "`n`nParked as ``agent:blocked`` so no watcher claims it again. To requeue it (after fixing what made you stop it, e.g. the account policy): ``START_AGENT_QUEUE.cmd /resume-issue:$n`` or ``Supervise-AgentQueue.ps1 resume-issue -Issue $n``." +
            $(if (-not $kept) { "`n`nThe worktree ``$worktree`` could not be removed and is left as it is: $($cleanup.detail)" } else { '' })
        if ($recovery) { $text = "<!-- $script:QueueMarkerPrefix-preserved branch=$recovery -->`n" + $text }
    }
    else {
        if ($registered) {
            $null = Invoke-QueueGit -RepoRoot $worktree -Arguments @('merge', '--abort')
            $null = Invoke-QueueGitChecked -RepoRoot $worktree -Arguments @('reset', '-q', '--hard', 'HEAD')
            # Untracked files only, never ignored ones (a linked folder is ignored and unlinked by the removal).
            $null = Invoke-QueueGitChecked -RepoRoot $worktree -Arguments @('clean', '-q', '-f', '-d')
        }
        $cleanup = Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $n -Target (& $get 'target')
        if (-not $cleanup.removed) { throw "#$n's worktree could not be removed: $($cleanup.detail)" }
        if (-not $cleanup.branch_deleted -and (Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', "refs/heads/$branch")).ExitCode -eq 0) {
            # The discarded run's own task branch (its WIP commits). Never the target branch.
            $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('branch', '-D', $branch)
        }
        $text = "<!-- $script:QueueMarkerPrefix-discarded run=$runId -->`n<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$runId -->`n<!-- $script:QueueMarkerPrefix-stopped run=$runId mode=discard -->`n**Stopped and discarded by the owner (stop-issue, discard)** $who.`n`n" +
            "This run's implementation was deleted (its worktree and ``$branch``); nothing was kept or published, and earlier preserved work is not restored on a later attempt. Its logs stay in ``.agent-run\tasks`` for diagnosis. Nothing already on the target branch was touched.`n`n" +
            "Parked as ``agent:blocked``. To start it again from scratch: ``START_AGENT_QUEUE.cmd /resume-issue:$n``."
    }
    Add-QueueIssueComment -Repository $Repository -Number $n -Body $text
    Set-QueueIssueLabels -Repository $Repository -Number $n -Add @('agent:blocked') -Remove @('agent:running', 'agent:ready')
    Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'stop-issue'; issue = $n; run = $runId; mode = $mode; phase = $phase; account = $account; recovery = $recovery; reason = $reason })
    Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text ("stopped by the owner (stop-issue, {0}) {1}; {2}" -f $mode, $who, $(if ($mode -eq 'discard') { 'work discarded' } elseif ($recovery) { "work kept on $recovery" } else { 'nothing to keep' }))
    # The work is kept (or deliberately gone) and the issue parked: the record goes even when a
    # worktree could not be removed (said in the comment), so nothing is posted twice.
    Remove-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
    $line = if ($mode -eq 'discard') { "#${n}: stopped and discarded; parked agent:blocked" } else { "#${n}: stopped; $(if ($recovery) { "work kept on $recovery" } else { 'nothing to keep' }); parked agent:blocked" }
    return [pscustomobject]@{ Issue = $n; Mode = $mode; Recovery = $recovery; Line = $line }
}
