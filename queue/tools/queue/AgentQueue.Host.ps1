Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'AgentQueue.DecisionVerdicts.ps1')

# The parallel watcher (Start-AgentQueue.ps1 -Parallel 2+): one process that owns the queue state,
# picks work, starts one Invoke-QueueSlot.ps1 child per task, watches every run each minute
# (coded health, no tokens), runs judgment check-ins on its schedule, and recovers slots a crash
# left behind. The children do the task mechanics; judgments run in background jobs so they
# cannot block deadline monitoring.

function Start-QueueSlotProcess {
    <# Reserves the issue in the slot registry, then starts its child with output to slots\<n>.log. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Row, [string]$Agent = 'auto', [string]$Account = 'auto', [string]$Model = '', [string]$Thinking = '',
        [string]$StartBranch = 'main', [switch]$NoPublish, [switch]$Drain, [ValidateSet('', 'complete', 'park')][string]$Handover = '',
        [datetime]$DeadlineUtc = [datetime]::MinValue)
    $runId = New-QueueRunId
    $log = Join-Path (Get-QueueSlotsRoot -StateRoot $StateRoot) "$($Row.n)-$runId.log"
    $rowNames = @($Row.PSObject.Properties.Name)
    # A new run_id starts a fresh active-time clock and budget (Update-QueueSlotRecord).
    Update-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $Row.n -Fields @{
        run_id = $runId; phase = 'reserved'; started = (Get-Date).ToString('o'); log = $log; title = $Row.title
        checkin_minutes = [int]$Row.checkin_minutes; difficulty = $Row.difficulty; pid = 0; pid_ticks = 0
        budget_override_min = $(if ($rowNames -contains 'budget_minutes') { [double]$Row.budget_minutes } else { 0.0 })
        budget_override_reason = $(if ($rowNames -contains 'budget_reason') { [string]$Row.budget_reason } else { '' })
        # The issue's own account pin ('auto' when none); account (set when the run chooses) is the actual one.
        requested_account = $(if ($rowNames -contains 'account') { [string]$Row.account } else { '' })
    }
    $ps = (Get-Command powershell.exe).Source
    $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'Invoke-QueueSlot.ps1'),
        '-RepoRoot', $RepoRoot, '-Repository', $Repository, '-IssueNumber', [string]$Row.n, '-RunId', $runId, '-Agent', $Agent, '-Account', $Account,
        '-StartBranch', $StartBranch)
    if ($Model) { $arguments += @('-Model', $Model) }
    if ($Thinking) { $arguments += @('-Thinking', $Thinking) }
    if ($NoPublish) { $arguments += '-NoPublish' }
    if ($Drain) { $arguments += '-Drain' }
    if ($Handover) { $arguments += @('-Handover', $Handover) }
    if ($DeadlineUtc -ne [datetime]::MinValue) { $arguments += @('-DeadlineUtcTicks', [string]$DeadlineUtc.Ticks) }
    $arguments += @('-Unblocks', [string]$Row.unblocks, '-Priority', [string]$Row.priority)
    $command =(ConvertTo-NativeArgument $ps) + ' ' + ((@($arguments) | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' ') +
        ' > ' + (ConvertTo-NativeArgument $log) + ' 2>&1'
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $psi.Arguments = '/d /s /c "' + $command + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $RepoRoot
    $process = [Diagnostics.Process]::Start($psi)
    $launcherTicks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($process.Id)
    Update-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $Row.n -Fields @{ launcher_pid = $process.Id; launcher_ticks = $launcherTicks }
    # Inherited from the watcher's lifetime job; assigned here if a parent job let it escape.
    $membership = Confirm-QueueWatcherJobMember -ProcessId $process.Id -CreatedTicks $launcherTicks
    if ($membership -like 'failed*') { Write-Warning "#$($Row.n)'s launcher is not tied to this watcher ($membership); Ctrl+C still stops it." }
    # The slot-start ledger row is the slot's own: written when its start resolves, with what it
    # actually reused (worktree, diff, session) and why not, waits and withdrawals included.
    Write-Host ("{0:HH:mm:ss} {7} for #{1} {2} (run {3}, unblocks {4}, priority {5}). Log: {6}" -f (Get-Date), $Row.n, $Row.title, $runId, $Row.unblocks, $Row.priority, $log,
        $(if ($Handover) { "Hand-over ($Handover) started" } else { 'Slot started' }))
    return $runId
}

function Save-QueueSlotWork {
    <# Keeps a stopped slot's work: an unfinished conflict round as it is, uncommitted edits and any
       commits past the base go to agent-recovery/<n>/<run>-<Suffix> (pushed unless NoPublish; kept
       locally when the push fails), then the worktree is reset to its base, clean for removal.
       Returns the recovery branch, or '' when there was nothing to keep. Throws on a git failure,
       before the reset, so nothing is lost. #>
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)]$Record, [Parameter(Mandatory)][string]$Suffix, [switch]$NoPublish)
    $n = [int]$Record.issue
    $get = { param($k) if ($Record.PSObject.Properties.Name -contains $k) { [string]$Record.$k } else { '' } }
    $runId = & $get 'run_id'
    Remove-QueueAgyWorkerHook -Worktree $Worktree
    Restore-QueueCloudProgress -Worktree $Worktree
    if ((Invoke-QueueGit -RepoRoot $Worktree -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0) {
        # Keep an unfinished conflict round as it is, markers and all.
        $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('add', '-A')
        $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('commit', '--no-verify', '-q', '--no-edit')
    }
    $base = & $get 'base_sha'
    $ahead = if ($base) { (Invoke-QueueGit -RepoRoot $Worktree -Arguments @('rev-list', '--count', "$base..HEAD")).Output.Trim() } else { '0' }
    if ((Test-QueueWorkingTreeClean -RepoRoot $Worktree) -and $ahead -eq '0') { return '' }
    $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('add', '-A')
    if ((Invoke-QueueGit -RepoRoot $Worktree -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0) {
        $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('commit', '--no-verify', '-q', '-m', "WIP preserved for issue #$n ($runId, slot $Suffix)")
    }
    $headSha = (Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('rev-parse', 'HEAD')).Trim()
    $recovery = Get-QueueFreeBranchName -RepoRoot $Worktree -Name "agent-recovery/$n/$(if ($runId) { $runId } else { 'slot' })-$Suffix" -SameAs $headSha
    $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('branch', '-f', $recovery, 'HEAD')
    if (-not $NoPublish) {
        $push = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('push', 'origin', $recovery)
        if ($push.ExitCode -ne 0) { Write-Warning "Could not push $recovery (kept locally): $($push.Output)" }
    }
    $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('reset', '-q', '--hard', $(if ($base) { $base } else { 'HEAD' }))
    return $recovery
}

function Resolve-QueueStaleSlot {
    <# A slot whose child is gone without a 'finished' record (a crash, a hard kill, a reboot): keep
       its work on a recovery branch, hand the issue back and remove the worktree. Idempotent. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Record, [switch]$NoPublish)
    $n = [int]$Record.issue
    $get = { param($k) if ($Record.PSObject.Properties.Name -contains $k) { [string]$Record.$k } else { '' } }
    if ((& $get 'cancel_mode') -in @('park', 'discard')) {
        # The owner stopped this issue: finish that stop, never hand it back as ready.
        $done = Complete-QueueIssueStop -RepoRoot $RepoRoot -StateRoot $StateRoot -Repository $Repository -Record $Record -NoPublish:$NoPublish
        return [pscustomobject]@{ Issue = $n; Recovery = $done.Recovery; Removed = $true }
    }
    $runId = & $get 'run_id'
    $worktree = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n
    $recovery = ''
    # Sweep first: nothing of the dead run may still write while its work is kept.
    try {
        if ($runId) { $null = Invoke-QueueProcessSweep -RunId $runId -OwnedPrefix $worktree -LogPath (Join-Path $StateRoot 'process-sweeps.log') -Phase "stale slot #$n" -Quiet }
    } catch { }
    if ((Test-Path -LiteralPath $worktree) -and (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $worktree)) {
        # A watcher killed during a git command in this worktree leaves its index.lock; without this
        # every later start fails to keep the work and retries forever.
        try { $lock = Clear-QueueStaleIndexLock -Worktree $worktree; if ($lock) { Write-Host "Removed the stale $lock of #$n's interrupted run." } }
        catch { Write-Warning "Could not remove the stale index.lock of #${n}: $($_.Exception.Message)" }
        try { $recovery = Save-QueueSlotWork -Worktree $worktree -Record $Record -Suffix 'interrupted' -NoPublish:$NoPublish }
        catch { Write-Warning "Could not preserve the interrupted work of #${n}: $($_.Exception.Message)" }
    }
    $cleanup = Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $n -Target (& $get 'target')
    try {
        $issue = Get-QueueIssue -Repository $Repository -Number $n
        if ((Get-LabelNames -Issue $issue) -contains 'agent:running' -and [string]$issue.state -eq 'OPEN') {
            $text = "<!-- $script:QueueMarkerPrefix-recovered run=$runId -->`n<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$runId -->`nThe parallel slot running this task was interrupted; it is back in the queue."
            if ($recovery) { $text = "<!-- $script:QueueMarkerPrefix-preserved branch=$recovery -->`n" + $text + "`nPartial work is kept on ``$recovery`` and will be restored on the next attempt." }
            Add-QueueIssueComment -Repository $Repository -Number $n -Body $text
            Set-QueueIssueLabels -Repository $Repository -Number $n -Add @('agent:ready') -Remove @('agent:running')
        }
    }
    catch { Write-Warning "Could not hand #$n back: $($_.Exception.Message)" }
    Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'slot-recovered'; issue = $n; run = $runId; title = (& $get 'title'); recovery = $recovery; worktree_removed = [bool]$cleanup.removed })
    Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text "slot run $runId was interrupted; work kept on '$recovery', issue handed back"
    if ($cleanup.removed) { Remove-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n }
    return [pscustomobject]@{ Issue = $n; Recovery = $recovery; Removed = [bool]$cleanup.removed }
}

function Show-QueueParallelDryRun {
    <# The next Count picks, each with the account and model it would get, charging every earlier
       pick to its account as the live host would. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$StateRoot, [int]$Count = 5,
        [string]$Agent = 'auto', [string]$Account = 'auto', [string]$Model = '', [string]$Thinking = '', [scriptblock]$QuotaReader = $null)
    $rows = @(Get-QueueReadyRows -Repository $Repository -Config $Config -RunnerAgent $Agent -RunnerAccount $Account)
    $busy = @(Get-QueueSlotRecords -StateRoot $StateRoot | Where-Object { Test-QueueSlotRunning -Record $_ } | ForEach-Object { [int]$_.issue })
    # The waits the watcher recorded (watcher.json), so the dry run matches what it would pick.
    $waits = Read-QueueWatcherDeferred -StateRoot $StateRoot
    $picks = @(Select-QueueSlotPicks -Rows $rows -Count $Count -Busy $busy -Holds (Get-QueueHolds -StateRoot $StateRoot) -Deferred $waits)
    # In launch order: issues pinned to an account start first (Select-QueueLaunchWave), so the accounts
    # shown for the unpinned picks are the ones they would get beside them.
    $picks = @(@($picks | Where-Object { [string]$_.account -and [string]$_.account -ne 'auto' }) + @($picks | Where-Object { -not ([string]$_.account -and [string]$_.account -ne 'auto') }))
    $inFlight = Get-QueueInFlightAccounts -StateRoot $StateRoot
    $refused = @($rows | Where-Object { $_.state -eq 'ready' -and [string]$_.problem })
    Write-Host ("Parallel dry run for {0}: {1} slot(s), {2} running, {3} eligible of {4} admissible, {5} ready but not admissible. Nothing is claimed." -f $Repository, $Count, $busy.Count,
        @($rows | Where-Object { $_.state -eq 'ready' -and @($_.open_deps).Count -eq 0 -and $_.agent_ok -and -not [string]$_.problem }).Count, @($rows | Where-Object { -not [string]$_.problem }).Count, $refused.Count)
    foreach ($line in @((Get-QueueAllowedTargetBranchList -Config $Config).Refused)) { Write-Host "   AllowedTargetBranches entry $line" }
    $anySettingWhy = Get-QueueAnyTargetBranchSettingProblem -Config $Config
    if ($anySettingWhy) { Write-Host "   $anySettingWhy" }
    if (Test-QueueAnyTargetBranchEnabled -Config $Config) { Write-Host '   Target branches: DefaultBranch, AllowedTargetBranches and any other existing branch (AllowAnyTargetBranch: true).' }
    $lines = @()
    $i = 0
    foreach ($p in $picks) {
        $i++
        $sel = Select-QueueAgentAccount -Config $Config -RunRoot $StateRoot -RunnerAgent $Agent -TaskAgent $p.agent -Difficulty ([string]$p.difficulty) -PinnedAccount $Account `
            -TaskAccount ([string]$p.account) -InFlight $inFlight -QuotaReader $QuotaReader
        $what = 'no account available: ' + $sel.Reason
        if ($null -ne $sel.Account) {
            $m = Resolve-QueueModel -Config $Config -Provider $sel.Account.Provider -Difficulty $p.difficulty -ModelOverride $Model -ThinkingOverride $Thinking -AccountEntry $sel.Account
            $what = '{0} / {1} / {2} ({3})' -f $sel.Account.Key, $(if ($m.Model) { $m.Model } else { '<cli default>' }), $m.Effort, $sel.Tier
            if ($inFlight.ContainsKey($sel.Account.Key)) { $inFlight[$sel.Account.Key]++ } else { $inFlight[$sel.Account.Key] = 1 }
        }
        $line = ('{0}. #{1} {2} | priority {3}, {4}, agent {5}{9}, unblocks {6}{7} -> {8}' -f $i, $p.n, $p.title, $p.priority, $p.difficulty, $p.agent, $p.unblocks,
            $(if ($p.repair) { ', REPAIR' } else { '' }), $what, $(if ([string]$p.account -ne 'auto') { ", account pin $($p.account)" } else { '' }))
        Write-Host $line
        $lines += $line
    }
    if ($picks.Count -eq 0) {
        $readyCount = @($rows | Where-Object { $_.state -eq 'ready' }).Count
        if ($readyCount -eq 0) { Write-Host 'No eligible agent:ready issue: no open trusted agent:ready task.' }
        elseif ($refused.Count -eq $readyCount) { Write-Host ("No eligible agent:ready issue: all {0} ready task(s) are not admissible (reasons below)." -f $readyCount) }
        else { Write-Host ("No eligible agent:ready issue: {0} ready task(s) wait or are not admissible (reasons below)." -f $readyCount) }
    }
    # Why each other ready issue is not picked: not admissible (metadata, target branch), its dependencies and their state, holds, pins.
    $diag = @(Get-QueueReadyDiagnosis -Rows $rows -Busy $busy -Holds (Get-QueueHolds -StateRoot $StateRoot) -Deferred $waits -RunnerAgent $Agent -Repository $Repository -DescribeIssue { param($i) Get-QueueIssue -Repository $Repository -Number $i })
    foreach ($d in @($diag | Where-Object { -not $_.eligible })) { Write-Host ("   not picked: #{0} {1}: {2}" -f $d.n, $d.title, (@($d.why) -join '; ')) }
    foreach ($c in @(Get-QueueCooldownLines -StateRoot $StateRoot)) { Write-Host "   cooling down: $c" }
    return $lines
}

$script:QueuePendingCheckins = @{}

function Invoke-QueueCheckins {
    <# One minute of coded health for every live slot, and the judgment check-ins that are due
       (grouped into incidents). $Checkins: issue -> schedule state, kept by the watcher. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][hashtable]$Checkins, [datetime]$Now = (Get-Date), [string]$Target = 'main',
        [switch]$NoPublish, [scriptblock]$Clock = { Get-Date })
    # Tests inject the clock; production refreshes it separately for every slot and result.
    if ($PSBoundParameters.ContainsKey('Now') -and -not $PSBoundParameters.ContainsKey('Clock')) { $Clock = { $Now }.GetNewClosure() }
    $settings = Get-QueueJudgmentSettings -Config $Config
    # Reap finished advisory jobs whose worker has already stopped or changed. Never apply them.
    foreach ($id in @($script:QueueJudgmentJobs.Keys)) {
        $e = Get-QueueEvent -StateRoot $StateRoot -Id $id
        if ($null -eq $e -or [string]$e.type -ne 'budget') { continue }
        $r = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber ([int]$e.issues[0])
        if ($null -ne $r -and [string]$r.run_id -eq [string]$e.run -and [string]$r.phase -eq 'agent') { continue }
        $received = Receive-QueueJudgmentAsync -EventId $id
        if ($received.Ready) { Complete-QueueEvent -StateRoot $StateRoot -Id $id -Outcome 'late budget judgment discarded: run stopped or changed' }
    }
    $snapshot = $null
    try { $snapshot = Get-QueueProcessSnapshot } catch { $snapshot = @() }
    # The time budget's controlled stop (AgentQueue.Budget.ps1): the stop-now hand-over path, park mode.
    $stopRun = {
        param($rec, $why, $label, $question)
        $Now = & $Clock
        $st = Get-QueueRunBudgetStatus -Record $rec -Policy (Get-QueueRunBudgetPolicyForRecord -Config $Config -Record $rec) -Now $Now
        Stop-QueueRunForBudget -RepoRoot $RepoRoot -StateRoot $StateRoot -Repository $Repository -Record $rec -Why $why -Label $label -Question $question `
            -Active $st.active -Deadline $st.deadline -StartBranch $Target -NoPublish:$NoPublish
    }
    $due = @()
    foreach ($record in @(Get-QueueSlotRecords -StateRoot $StateRoot)) {
        $Now = & $Clock
        $n = [int]$record.issue
        try {
            $record = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
            if ($null -eq $record) { continue }
            if (-not (Test-QueueSlotAlive -Record $record) -or [string]$record.phase -ne 'agent') { continue }
            if (-not $Checkins.ContainsKey($n)) {
                $base = if ($record.PSObject.Properties.Name -contains 'checkin_minutes' -and [int]$record.checkin_minutes -gt 0) { [int]$record.checkin_minutes } else { 60 }
                $Checkins[$n] = New-QueueCheckinState -BaseMinutes $base -Started ([datetime]$record.started)
            }
            $null = Test-QueueRunAccountSpent -StateRoot $StateRoot -Config $Config -Record $record -Snapshot $snapshot
            $health = Get-QueueRunHealth -Record $record -Now $Now -Snapshot $snapshot
            # the expensive parts (worktree scan, events tail) are kept in the slot record, so
            # `Supervise-AgentQueue.ps1 status` answers from local state without running git itself.
            try {
                Update-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n -ExpectRunId ([string]$record.run_id) -Now $Now -Fields @{
                    health_at = $Now.ToString('o'); health_diff = [string]$health.diffstat; health_signal = (Get-QueueHealthSignal -Health $health)
                    health_write_min = $health.worktree_write_min }
            }
            catch { if (-not (Test-QueueStopClaimedError $_)) { Write-Warning ("Could not keep the health of #{0}: {1}" -f $n, $_.Exception.Message) } }
            if ($null -ne $health.heartbeat_min -and $health.heartbeat_min -gt 3) { Write-Warning ("#{0}: the runner heartbeat is {1} min old; its host may be frozen." -f $n, $health.heartbeat_min) }
            # The time budget runs first and whatever the judgment settings and caps say: activity
            # never extends it. A run it stopped or just decided on gets no check-in this minute.
            $budget = $null
            try { $budget = Invoke-QueueRunBudget -StateRoot $StateRoot -Repository $Repository -Config $Config -Record $record -Health $health -Clock $Clock -RepoRoot $RepoRoot -Target $Target -StopRun $stopRun }
            catch { Write-Warning ("Time budget of #{0} failed: {1} ({2}:{3})" -f $n, $_.Exception.Message, $_.InvocationInfo.ScriptName, $_.InvocationInfo.ScriptLineNumber) }
            if ($null -ne $budget -and $budget.Action -eq 'stopped') { $Checkins.Remove($n); continue }
            if ($null -ne $budget -and $budget.Action -in @('decided', 'pending')) { continue }
            if (@($script:QueuePendingCheckins.Values | Where-Object { @($_.Members.Issue) -contains $n }).Count) { continue }
            $signal = Get-QueueHealthSignal -Health $health
            $when = Get-QueueCheckinDue -State $Checkins[$n] -Health $health -Now $Now -Signal $signal
            if ($when.Due) { $due += [pscustomobject]@{ Issue = $n; Record = $record; Health = $health; Signal = $signal; Reason = $when.Reason } }
        }
        catch {
            # A malformed slot/event must not suppress the check-ins for all other workers.
            Write-Warning ("Check-in health for #{0} failed: {1} ({2}:{3})" -f $n, $_.Exception.Message, $_.InvocationInfo.ScriptName, $_.InvocationInfo.ScriptLineNumber)
        }
    }
    if (-not $settings.Enabled) { foreach ($d in $due) { $null = Update-QueueCheckinState -State $Checkins[$d.Issue] -Now $Now -Fingerprint $d.Health.fingerprint -Reason $d.Reason }; return @() }
    $results = @()
    foreach ($id in @($script:QueuePendingCheckins.Keys)) {
        $pending = $script:QueuePendingCheckins[$id]
        $received = Receive-QueueJudgmentAsync -EventId $id
        if (-not $received.Ready) { continue }
        $script:QueuePendingCheckins.Remove($id)
        $Now = & $Clock
        if (-not (Test-QueueJudgmentMembersCurrent -StateRoot $StateRoot -Members $pending.Members)) {
            Complete-QueueEvent -StateRoot $StateRoot -Id $id -Outcome 'late judgment discarded: run changed or left implementation'
            continue
        }
        # No ordinary check-in may act on a run whose deadline has now passed.
        $expired = $false
        foreach ($m in $pending.Members) {
            $m.Record = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $m.Issue
            $b = Get-QueueRunBudgetStatus -Record $m.Record -Policy (Get-QueueRunBudgetPolicyForRecord -Config $Config -Record $m.Record) -Now $Now
            if ($b.enabled -and $b.level -eq 'over') { $expired = $true }
        }
        if ($expired) { Complete-QueueEvent -StateRoot $StateRoot -Id $id -Outcome 'late check-in discarded: deadline reached'; continue }
        $outcome = Invoke-QueueCheckinDecision -StateRoot $StateRoot -Repository $Repository -Config $Config -Event $pending.Event -Decision $received.Decision -Members $pending.Members -Snapshot $snapshot
        foreach ($m in $pending.Members) {
            if ($Checkins.ContainsKey($m.Issue) -and $null -ne $received.Decision -and [string]$received.Decision.action -eq 'continue' -and [int]$received.Decision.next_checkin_minutes -gt 0) {
                $state = $Checkins[$m.Issue]
                $state.interval = [Math]::Min(4 * [double]$state.base, [double]$received.Decision.next_checkin_minutes)
                $state.next_due = $Now.AddMinutes($state.interval).ToString('o')
            }
            Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $m.Issue -Text "check-in $id result: $outcome"
        }
        $results += [pscustomobject]@{ Event = $id; Issues = @($pending.Members.Issue); Kind = $pending.Kind; Outcome = $outcome }
    }
    foreach ($item in @(Group-QueueCheckins -Due $due)) {
        $members = @($item.Members)
        $issues = @($members | ForEach-Object { $_.Issue })
        $single = ($members.Count -eq 1)
        $allowed = if ($single) { @('continue', 'nudge', 'stop_process', 'rerun_fresh', 'escalate_repair') } else { @('continue', 'nudge', 'escalate_repair') }
        $summary = if ($single) { "Check-in on running task #$($issues[0]) ($($members[0].Reason))." } else { "Incident: $($members.Count) running tasks show the same signal '$($item.Signal)'." }
        $details = ($members | ForEach-Object {
                $elapsed = [Math]::Round(($Now - [datetime]$_.Record.started).TotalMinutes)
                $b = Get-QueueRunBudgetStatus -Record $_.Record -Policy (Get-QueueRunBudgetPolicyForRecord -Config $Config -Record $_.Record) -Now $Now
                "#{0}: {1} min since the run started, {2:0.#} active implementer min; time budget {3:0.#} min ({4}), warn {5:0.#}, decision {6:0.#} (check-ins every {7} min are a cadence, not the expected duration)" -f
                $_.Issue, $elapsed, $b.active, $b.deadline, $b.source, $b.warn, $b.decide, $Checkins[$_.Issue].base
            }) -join "`n"
        $event = New-QueueEvent -StateRoot $StateRoot -Type $(if ($single) { 'checkin' } else { 'incident' }) -Issues $issues -Summary $summary -Details $details `
            -Allowed $allowed -Signature $item.Signal -RunId $(if ($single) { [string]$members[0].Record.run_id } else { '' })
        $extra = (@('## Live runs', '') + @($members | ForEach-Object { Format-QueueHealthForSnapshot -Health $_.Health -Record $_.Record -Reason $_.Reason })) -join "`n`n"
        Start-QueueJudgmentAsync -StateRoot $StateRoot -Config $Config -Event $event -RepoRoot $RepoRoot -Target $Target -Extra $extra -Role 'checkin'
        $script:QueuePendingCheckins[[string]$event.id] = [pscustomobject]@{ Event = $event; Members = $members; Kind = $item.Kind }
        $decision = $null
        $outcome = 'judgment started asynchronously; deadline monitoring continues'
        foreach ($m in $members) {
            $next = if ($null -ne $decision -and [string]$decision.action -eq 'continue') { [int]$decision.next_checkin_minutes } else { 0 }
            $null = Update-QueueCheckinState -State $Checkins[$m.Issue] -Now $Now -Fingerprint $m.Health.fingerprint -Reason $m.Reason -NextMinutes $next
            Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $m.Issue -Text ("check-in ({0}{1}): {2}" -f $m.Reason, $(if ($item.Kind -eq 'incident') { ", incident '$($item.Signal)'" } else { '' }), $outcome)
        }
        Write-Host ("{0:HH:mm:ss} Check-in {1} for #{2}: {3}" -f $Now, $event.id, ($issues -join ', #'), $outcome)
        $results += [pscustomobject]@{ Event = $event.id; Issues = $issues; Kind = $item.Kind; Outcome = $outcome }
    }
    return $results
}

$script:QueueSpentRuns = @{}

function Test-QueueRunAccountSpent {
    <# A running slot whose provider already said the account is spent ("workspace is out of credits"):
       the account goes into cooldown at once, so no other slot picks it, and the run's agent is
       stopped (only a process the run provably owns), so the task's capacity path hands it to another
       account instead of waiting out the CLI's retries. Once per run. Returns the account key or ''. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Record, [object[]]$Snapshot = @())
    $names = @($Record.PSObject.Properties.Name)
    if ($names -notcontains 'events' -or $names -notcontains 'account' -or -not $Record.account) { return '' }
    $runId = [string]$Record.run_id
    if ($script:QueueSpentRuns.ContainsKey($runId)) { return '' }
    $text = Get-QueueProviderErrorText -EventsPath ([string]$Record.events) -Tail 200
    if (-not $text -or $text -notmatch $script:QueueAccountSpentPattern) { return '' }
    $script:QueueSpentRuns[$runId] = $true
    $key = [string]$Record.account
    $until = Get-QueueCapacityResumeTime -Text $text -FallbackMinutes (Get-QueueConfigValue -Config $Config -Name 'CapacityCooldownMinutes' -Default 60)
    Set-QueueAccountCooldown -RunRoot $StateRoot -Account ([pscustomobject]@{ Key = $key }) -Until $until -Reason "spent (seen live in run $runId)"
    $stopped = 'not stopped'
    $status = Read-QueueJson -Path (Join-Path (Split-Path -Parent ([string]$Record.events)) 'status.json')
    $agentPid = if ($null -ne $status -and $status.PSObject.Properties.Name -contains 'agent_pid') { [int]$status.agent_pid } else { 0 }
    $proc = @($Snapshot | Where-Object { [int]$_.Id -eq $agentPid }) | Select-Object -First 1
    if ($null -ne $proc -and (Test-QueueProcessOwnedByRun -ProcessId $agentPid -RunId $runId)) {
        $records = @(Stop-QueueOwnedProcesses -Items @(($proc | Select-Object *, @{ Name = 'Provenance'; Expression = { "account $key spent" } })))
        Write-QueueProcessLog -Path (Join-Path $StateRoot 'process-sweeps.log') -Phase "account $key spent" -Records $records
        $stopped = "agent pid $agentPid stopped"
    }
    $line = ($text -split "`n" | Where-Object { $_ -match $script:QueueAccountSpentPattern } | Select-Object -First 1)
    Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'account-spent'; issue = [int]$Record.issue; run = $runId; account = $key; minutes = $minutes; stopped = $stopped; message = $line })
    Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber ([int]$Record.issue) -Text "account $key reported spent ('$line'): cooldown $minutes min, $stopped; the task goes to another account"
    Write-Host ("{0:HH:mm:ss} #{1}: {2} is spent ({3}); cooling it down {4} min, {5}." -f (Get-Date), $Record.issue, $key, $line, $minutes, $stopped)
    return $key
}

function Invoke-QueueCheckinDecision {
    <# Executes a validated check-in decision on running slots. Returns what was done. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Event, $Decision, [object[]]$Members = @(), [object[]]$Snapshot = @())
    if ($null -eq $Decision) { return 'no decision (cap, disabled or refused): the schedule goes on' }
    $null = Set-QueueEventState -StateRoot $StateRoot -Id $Event.id -State 'executing'
    $action = [string]$Decision.action
    $outcome = ''
    switch ($action) {
        'continue' { $outcome = "continue (next in $([int]$Decision.next_checkin_minutes) min)" }
        'nudge' {
            $sent = @()
            foreach ($m in $Members) {
                $state = Get-QueueRefinementStatePath -RunRoot $StateRoot -RunId ([string]$m.Record.run_id)
                if (Add-QueueHostRefinement -StatePath $state -Text ([string]$Decision.brief)) { $sent += "#$($m.Issue)" }
            }
            $outcome = if ($sent.Count) { "nudged $($sent -join ', ') through the live channel" } else { 'nudge not delivered (no open live channel)' }
        }
        'stop_process' {
            $target = [int]$Decision.pid
            $proc = @($Snapshot | Where-Object { [int]$_.Id -eq $target }) | Select-Object -First 1
            # Validated already; checked again right before the stop (the process may have changed).
            if ($null -ne $proc -and (Test-QueueProcessOwnedByRun -ProcessId $target -RunId ([string]$Event.run))) {
                $records = @(Stop-QueueOwnedProcesses -Items @(($proc | Select-Object *, @{ Name = 'Provenance'; Expression = { "check-in $($Event.id)" } })))
                Write-QueueProcessLog -Path (Join-Path $StateRoot 'process-sweeps.log') -Phase "check-in $($Event.id)" -Records $records
                $outcome = "stopped pid $target ($($proc.Name))"
            }
            else { $outcome = "refused at execution: pid $target is not this run's" }
        }
        'rerun_fresh' {
            foreach ($m in $Members) {
                Set-QueuePendingBrief -StateRoot $StateRoot -IssueNumber $m.Issue -Brief ([string]$Decision.brief)
                $status = Read-QueueJson -Path (Join-Path (Split-Path -Parent ([string]$m.Record.events)) 'status.json')
                $agentPid = if ($null -ne $status -and $status.PSObject.Properties.Name -contains 'agent_pid') { [int]$status.agent_pid } else { 0 }
                $proc = @($Snapshot | Where-Object { [int]$_.Id -eq $agentPid }) | Select-Object -First 1
                if ($null -ne $proc -and (Test-QueueProcessOwnedByRun -ProcessId $agentPid -RunId ([string]$m.Record.run_id))) {
                    $null = Stop-QueueOwnedProcesses -Items @(($proc | Select-Object *, @{ Name = 'Provenance'; Expression = { "check-in restart $($Event.id)" } }))
                    $outcome = "stopped the worker of #$($m.Issue); its slot restarts it fresh with the brief"
                }
                else { $outcome = "brief kept for #$($m.Issue); the worker could not be stopped safely" }
            }
        }
        'escalate_repair' {
            # The repair goes to the running task's own target branch (never silently to another one).
            $repairTarget = ''
            try { $repairTarget = Get-MetadataValue -Body ([string](Get-QueueIssue -Repository $Repository -Number ([int]@($Event.issues)[0])).body) -Name 'target_branch' } catch { }
            $repair = New-QueueRepairIssue -Repository $Repository -StateRoot $StateRoot -Title ([string]$Decision.issue_title) -Body ([string]$Decision.issue_body) `
                -Signature ([string]$Event.signature) -Affected @($Event.issues) -Config $Config -Target $repairTarget `
                -RepairTarget (Get-QueueDecisionField $Decision 'repair_target') -RepairFile (Get-QueueDecisionField $Decision 'repair_file')
            $outcome = "repair $($repair.Repository)#$($repair.Number) ($($repair.State)$(if ([string]$repair.NeedsOwner) { ", waiting for the owner: $($repair.NeedsOwner)" }))"
        }
        default { $outcome = "refused: $action does not apply to a running task" }
    }
    Complete-QueueEvent -StateRoot $StateRoot -Id $Event.id -Outcome $outcome
    return $outcome
}

# ---- Watcher lifetime and abort --------------------------------------------------------
# Slots run with consoles of their own (hidden), so a Ctrl+C in the watcher's terminal never
# reaches them; before that nothing tied them to the watcher, and they kept editing after it was
# gone. Two layers now:
#   1. The OS fence. The watcher puts itself in a kill-on-close job before it starts anything, so
#      every process it starts afterwards (slot launchers, slots, agent CLIs, gates, Godot, tests)
#      is created inside that job, with no window between start and assignment. Whatever ends the
#      watcher (Ctrl+C, a closed window, a crash, a kill), Windows closes its job handle and ends
#      every process still in the job. Jobs the slots create inside it nest under it.
#   2. The orderly abort. On Ctrl+C or a crash the host loop's finally stops each running slot by
#      identity (pid and creation time, then the run marker), gives a slot that is committing,
#      publishing or preserving a short bounded grace first, keeps each slot's work on
#      agent-recovery/<n>/<run>-interrupted, hands the issue back as agent:ready, and prints one
#      line per slot and whether anything survived.
# At startup, a slot still alive from an earlier watcher (one that predates the fence) is stopped
# and recovered the same way before anything is claimed: no second agent on an orphaned worktree.

$script:QueueAbortGracePhases = @('commit', 'publish', 'preserve')
$script:QueueWatcherJob = $null

function Enable-QueueWatcherLifetime {
    <# Puts this process in a kill-on-close job of its own (once). Returns the job, or $null with a
       warning when Windows refuses (the orderly abort still runs then). #>
    if ($null -ne $script:QueueWatcherJob) { return $script:QueueWatcherJob }
    $job = $null
    try {
        $job = New-Object AgentQueueHost.AgentJob4
        $job.Add([Diagnostics.Process]::GetCurrentProcess().Handle)
        $script:QueueWatcherJob = $job
        return $job
    }
    catch {
        if ($null -ne $job) { $job.Dispose() }
        Write-Warning "Could not tie the slots' lifetime to this watcher ($($_.Exception.Message)); a hard kill of the watcher could leave workers running. Ctrl+C still stops them."
        return $null
    }
}

function Confirm-QueueWatcherJobMember {
    <# Makes sure a process this watcher started is in its lifetime job: inherited normally, assigned
       here when a parent job let it break away. Only the same process (id and creation time).
       Returns 'member', 'assigned', 'gone', 'no-job' or 'failed: ...'. #>
    param([Parameter(Mandatory)][int]$ProcessId, [long]$CreatedTicks = 0)
    if ($null -eq $script:QueueWatcherJob) { return 'no-job' }
    if (-not (Test-QueueProcessAlive -ProcessId $ProcessId -CreatedTicks $CreatedTicks)) { return 'gone' }
    $p = $null
    try {
        $p = [Diagnostics.Process]::GetProcessById($ProcessId)
        if ($script:QueueWatcherJob.Contains($p.Handle)) { return 'member' }
        $script:QueueWatcherJob.Add($p.Handle)
        return 'assigned'
    }
    catch { return "failed: $($_.Exception.Message)" }
    finally { if ($null -ne $p) { $p.Dispose() } }
}

function Get-QueueWatcherJobSurvivors {
    <# Processes other than this watcher still in its lifetime job. #>
    if ($null -eq $script:QueueWatcherJob) { return @() }
    return @(@($script:QueueWatcherJob.ProcessIds) | Where-Object { [int]$_ -ne $PID })
}

function Stop-QueueSlotChild {
    <# Stops a slot's recorded processes (worker, launcher) after checking each is still the same
       process (id and creation time), then every process carrying the run's marker in its
       worktree. Returns the names of what is still alive afterwards. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)]$Record, [string]$Phase = 'abort')
    $n = [int]$Record.issue
    $names = @($Record.PSObject.Properties.Name)
    $log = Join-Path $StateRoot 'process-sweeps.log'
    $snapshot = @(Get-QueueProcessSnapshot)
    $alive = @()
    foreach ($key in 'pid', 'launcher_pid') {
        if ($names -notcontains $key -or [int]$Record.$key -le 0) { continue }
        $ticksKey = if ($key -eq 'pid') { 'pid_ticks' } else { 'launcher_ticks' }
        $ticks = if ($names -contains $ticksKey) { [long]$Record.$ticksKey } else { 0 }
        if ($ticks -le 0) { if (Test-QueueProcessAlive -ProcessId ([int]$Record.$key)) { $alive += "$key $($Record.$key) (no creation time recorded: not stopped)" }; continue }
        if (-not (Test-QueueProcessAlive -ProcessId ([int]$Record.$key) -CreatedTicks $ticks)) { continue }
        $proc = @($snapshot | Where-Object { [int]$_.Id -eq [int]$Record.$key }) | Select-Object -First 1
        if ($null -ne $proc) {
            $records = @(Stop-QueueOwnedProcesses -Items @(($proc | Select-Object *, @{ Name = 'Provenance'; Expression = { "$Phase #$n" } })) -GraceSeconds 3)
            Write-QueueProcessLog -Path $log -Phase "$Phase #$n slot" -Records $records
        }
        if (Test-QueueProcessAlive -ProcessId ([int]$Record.$key) -CreatedTicks $ticks) { $alive += "$key $($Record.$key)" }
    }
    $runId = if ($names -contains 'run_id') { [string]$Record.run_id } else { '' }
    if ($runId) {
        try {
            $worktree = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n
            $sweep = @(Invoke-QueueProcessSweep -RunId $runId -OwnedPrefix $worktree -LogPath $log -Phase "$Phase #$n" -Quiet)
            $alive += @($sweep | Where-Object { $_.Disposition -like 'FAILED*' } | ForEach-Object { "$($_.Name) $($_.Id)" })
        }
        catch { $alive += "run sweep failed: $($_.Exception.Message)" }
    }
    return @($alive)
}

function Stop-QueueAllSlots {
    <# Aborts every running slot now: the orderly half of a Ctrl+C (see above). A slot committing,
       publishing or preserving gets up to GraceSeconds to finish first (an interrupted publication
       is still recovered from its journal; the grace only avoids needing it). Returns the report
       lines and the slots whose processes could not be shown to be gone. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [switch]$NoPublish, [int]$GraceSeconds = 60, [string]$Why = 'watcher stopped', [scriptblock]$Recover = $null, [int[]]$Issues = $null)
    $lines = New-Object System.Collections.Generic.List[string]
    $survivors = New-Object System.Collections.Generic.List[string]
    $phaseOf = { param($r) if ($null -ne $r -and $r.PSObject.Properties.Name -contains 'phase') { [string]$r.phase } else { '' } }
    $live = @(Get-QueueSlotRecords -StateRoot $StateRoot | Where-Object { (Test-QueueSlotRunning -Record $_) -and (& $phaseOf $_) -ne 'finished' })
    if ($null -ne $Issues) { $live = @($live | Where-Object { @($Issues) -contains [int]$_.issue }) }
    if ($live.Count -eq 0) { return [pscustomobject]@{ Lines = @('No slot was running.'); Survivors = @(); Stopped = @() } }
    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $GraceSeconds))
    $told = @{}
    while ((Get-Date) -lt $deadline) {
        $busy = @(Get-QueueSlotRecords -StateRoot $StateRoot | Where-Object { (& $phaseOf $_) -in $script:QueueAbortGracePhases -and (Test-QueueSlotRunning -Record $_) })
        if ($busy.Count -eq 0) { break }
        foreach ($b in $busy) {
            if (-not $told.ContainsKey([int]$b.issue)) { Write-Host ("#{0} is in '{1}'; giving it up to {2} s to finish before stopping it." -f $b.issue, (& $phaseOf $b), $GraceSeconds); $told[[int]$b.issue] = $true }
        }
        Start-Sleep -Milliseconds 500
    }
    $stopped = @()
    foreach ($record in $live) {
        $n = [int]$record.issue
        $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
        if ($null -eq $fresh -or [string]$fresh.run_id -ne [string]$record.run_id) { $lines.Add("#${n}: finished on its own."); continue }
        $phase = & $phaseOf $fresh
        if ($phase -eq 'finished') { $lines.Add("#${n}: finished on its own ($([string]$fresh.outcome))."); continue }
        $alive = @(Stop-QueueSlotChild -RepoRoot $RepoRoot -StateRoot $StateRoot -Record $fresh -Phase 'abort')
        if ($alive.Count -gt 0) {
            $survivors.Add("#${n}: " + ($alive -join ', '))
            $lines.Add("#${n}: NOT stopped (still running: $($alive -join ', ')); its work is left in place.")
            continue
        }
        Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = 'abort'; issue = $n; run = [string]$fresh.run_id; phase = $phase; why = $Why })
        Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text "aborted during '$phase' (run $([string]$fresh.run_id)): $Why"
        $stopped += $n
        $line = "#${n}: stopped during '$phase'"
        try {
            $resolved = if ($null -ne $Recover) { & $Recover $fresh } else { Resolve-QueueStaleSlot -RepoRoot $RepoRoot -StateRoot $StateRoot -Repository $Repository -Record $fresh -NoPublish:$NoPublish }
            if ($null -ne $resolved -and $resolved.Recovery) { $line += "; work kept on $($resolved.Recovery)" } else { $line += '; no uncommitted work' }
            $line += '; issue back to agent:ready'
            if ($null -ne $resolved -and -not $resolved.Removed) { $line += ' (worktree kept: see the warning above)' }
        }
        catch { $line += "; recovery deferred to the next watcher start ($($_.Exception.Message))" }
        $lines.Add($line)
    }
    return [pscustomobject]@{ Lines = @($lines); Survivors = @($survivors); Stopped = @($stopped) }
}

function Write-QueueAbortReport {
    param([Parameter(Mandatory)]$Report, [string]$Title = 'Queue stopped')
    Write-Host ''
    Write-Host "$Title. Every running worker was stopped now (Ctrl+C aborts; STOP_AFTER_CURRENT drains; stop-now hands over):"
    foreach ($line in @($Report.Lines)) { Write-Host "  $line" }
    $inJob = @(Get-QueueWatcherJobSurvivors)
    if (@($Report.Survivors).Count -gt 0) {
        Write-Warning ("Some slot processes could not be shown to be gone: {0}. {1}" -f (@($Report.Survivors) -join '; '),
            $(if ($null -ne $script:QueueWatcherJob) { "They are in this watcher's job and end when it exits." } else { 'Check them with Supervise-AgentQueue.ps1 status before restarting.' }))
    }
    elseif ($inJob.Count -gt 0) { Write-Host ("  {0} leftover process(es) in the watcher's job end with it." -f $inJob.Count) }
    else { Write-Host '  No worker process is left.' }
    Write-Host '  The next start restores each kept branch on its task''s next attempt.'
}

function Invoke-QueueParallelHost {
    <# The watcher loop for worktree slots (-Parallel 2+, or 1 with RunBudget). Returns when stopped (STOP_AFTER_CURRENT waits for the
       running slots), or with -Once after the first wave has finished. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$Parallel, [string]$Agent = 'auto', [string]$Account = 'auto', [string]$Model = '', [string]$Thinking = '',
        [string]$StartBranch = 'main', [int]$PollSeconds = 60, [switch]$Once, [switch]$NoPublish, [int]$TickSeconds = 60,
        [datetime]$DeadlineUtc = [datetime]::MinValue,
        # Live settings (AgentQueue.Runtime.ps1): read every tick; Parallel, Agent, Account and drain follow them.
        $Runtime = $null)
    $stateRoot = Get-QueueRunRoot -RepoRoot $RepoRoot
    $drain = [bool](Get-QueueConfigValue -Config $Config -Name 'Drain' -Default $false)
    $checkins = @{}
    $localOnly = @()
    $launchedAny = $false
    $nextPick = [datetime]::MinValue
    $engineMarked = $false
    $watcherStarted = Get-Date        # holds whose repair closed later wait for a restart
    $lastLaunch = Get-Date
    $nextIdleHint = [datetime]::MinValue
    $diskPause = $false
    $nextIdleReport = [datetime]::MinValue
    $nextCleanup = [datetime]::MinValue
    $nightShiftHeld = ''              # the night shift's last reason not to start, as this loop gave it
    Set-QueueWorktreeRetention -Config $Config
    foreach ($r in @(Resume-QueueEvents -StateRoot $stateRoot -Repository $Repository)) { Write-Host ("Recovered decision {0}: {1}" -f $r.id, $r.outcome) }
    $stopFile = Join-Path $stateRoot 'STOP_AFTER_CURRENT'
    $pauseFile = Join-Path $stateRoot 'PAUSE'
    $stopping = $false
    $deadlineReached = $false
    # Stop-now (AgentQueue.Handover.ps1). A request written while no watcher ran is not this one's.
    $stopNowPath = Get-QueueStopNowPath -StateRoot $stateRoot
    if (Test-Path -LiteralPath $stopNowPath) { Remove-Item -LiteralPath $stopNowPath -Force -ErrorAction SilentlyContinue; Write-Host 'Dropped a stop-now request written before this watcher started.' }
    $stopNowSeen = $false
    $handoverQueue = @{}   # issue -> provider of the stopped worker; another runtime finishes it
    Write-Host ("Parallel host: up to {0} slots, {1} gate run(s) at a time; worktrees in {2}." -f $Parallel,
        (Get-QueueGateConcurrency -Config $Config), (Get-QueueWorktreesRoot -RepoRoot $RepoRoot))
    # tie every process this watcher starts to its lifetime, then stop what an earlier
    # watcher left running before anything is claimed.
    if ($null -ne (Enable-QueueWatcherLifetime)) { Write-Host 'Workers are tied to this watcher: if it ends (Ctrl+C, a closed window, a crash), they end with it.' }
    # A record with no phase is a step note (a judgment run with no issue writes slots\0.json), not a
    # claimed slot; reading .phase on it crashed the host at start under strict mode.
    $orphans = @(Get-QueueSlotRecords -StateRoot $stateRoot | Where-Object {
            $_.PSObject.Properties.Name -contains 'phase' -and
            (Test-QueueSlotRunning -Record $_) -and [string]$_.phase -ne 'finished' -and
            -not ([string]$_.phase -eq 'stopping' -and $_.PSObject.Properties.Name -contains 'stop_claim') })
    if ($orphans.Count -gt 0) {
        Write-Host ("{0} slot(s) still running from an earlier watcher ({1}); stopping them before claiming anything." -f $orphans.Count, (($orphans | ForEach-Object { "#$($_.issue)" }) -join ', '))
        $report = Stop-QueueAllSlots -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -NoPublish:$NoPublish -Why 'left running by an earlier watcher' -Issues @($orphans | ForEach-Object { [int]$_.issue })
        Write-QueueAbortReport -Report $report -Title 'Orphaned slots stopped'
        if (@($report.Survivors).Count -gt 0) { throw "Refusing to start: slot processes of an earlier watcher are still running ($(@($report.Survivors) -join '; '))." }
    }
    $fenced = @{}   # run id -> its worker's lifetime-job membership, checked once
    $stopIssueTold = @{}   # stop-issue requests already reported as waiting
    # issue -> @{ until; reason }: its last slot ended 'wait'; not picked again before. A restart
    # keeps the waits an earlier watcher recorded that have not expired, so it does not relaunch them all.
    $deferred = Read-QueueWatcherDeferred -StateRoot $stateRoot
    $capacityStamp = $null
    foreach ($k in @($deferred.Keys)) { Write-Host ("{0:HH:mm:ss} #{1} still waits until {2:HH:mm} (recorded before this start): {3}" -f (Get-Date), $k, [datetime]$deferred[$k].until, $deferred[$k].reason) }
    $watcherState = Get-QueueWatcherStatePath -StateRoot $stateRoot
    # The idle diagnosis is this watcher's own, refreshed when the frontier changes (and every 10
    # minutes); $null while it is working or when nothing is ready. Never carried over from the file.
    $idleReport = $null
    $frontierKey = $null
    $writeWatcher = {
        param([string]$State)
        $live = [ordered]@{}
        foreach ($k in @($deferred.Keys)) { if (Test-QueueDeferred -Deferred $deferred -IssueNumber ([int]$k)) { $live[$k] = $deferred[$k] } }
        $w = [ordered]@{ pid = $PID; started = $watcherStarted.ToString('o'); updated = (Get-Date).ToString('o'); state = $State; parallel = $Parallel
            agent = $Agent; account = $Account; drain = $drain
            running = @($running); deferred = $live; idle = $idleReport }
        try { Write-QueueJson -Path $watcherState -Value $w } catch { }
    }
    $running = @()
    $clean = $false
    try {
        while ($true) {
            # ---- Finished and abandoned slots.
            $running = @()
            foreach ($record in @(Get-QueueSlotRecords -StateRoot $stateRoot)) {
                $n = [int]$record.issue
                # A restart between the atomic stop claim and launching its handover must finish that
                # stop, even if the claimed child is still alive. It cannot enter another phase now.
                if ([string]$record.phase -eq 'stopping' -and $record.PSObject.Properties.Name -contains 'stop_claim' -and
                    $record.PSObject.Properties.Name -contains 'cancel_mode') {
                    # An owner's stop-issue claimed, not completed yet (a failure or a restart):
                    # make sure its processes are gone, then finish it. Retried every tick until it is.
                    try {
                        $stopped = Stop-QueueSlotForHandover -RepoRoot $RepoRoot -StateRoot $stateRoot -Record $record -Mode 'park' -Cause 'stop-issue' -ResumeClaim
                        if ($stopped.Stopped) {
                            $done = Complete-QueueIssueStop -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Record (Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $n) -NoPublish:$NoPublish
                            Write-Host ("{0:HH:mm:ss} {1}" -f (Get-Date), $done.Line)
                            $checkins.Remove($n)
                            continue
                        }
                    }
                    catch { Write-Warning "Finishing the stop of #$n failed (retried at the next tick): $($_.Exception.Message)" }
                    $running += $n
                    continue
                }
                if ([string]$record.phase -eq 'stopping' -and $record.PSObject.Properties.Name -contains 'stop_claim') {
                    try {
                        $cause = if ($record.PSObject.Properties.Name -contains 'handover_reason' -and [string]$record.handover_reason -eq 'budget') { 'budget' } else { 'stop-now' }
                        $mode = [string]$record.handover
                        $stopped = Stop-QueueSlotForHandover -RepoRoot $RepoRoot -StateRoot $stateRoot -Record $record -Mode $mode -Cause $cause -ResumeClaim
                        if ($stopped.Stopped) {
                            $row = [pscustomobject]@{ n = $n; title = $record.title; checkin_minutes = $record.checkin_minutes; difficulty = $record.difficulty; unblocks = 0; priority = 0 }
                            $null = Start-QueueSlotProcess -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Row $row -StartBranch $StartBranch -NoPublish:$NoPublish -Handover $mode
                        }
                    }
                    catch { Write-Warning "Pending handover of #$n failed: $($_.Exception.Message)" }
                    $running += $n
                    continue
                }
                if (Test-QueueSlotRunning -Record $record) {
                $running += $n
                # The slot's worker (its pid appears once it starts) is checked once per run.
                $rid = [string]$record.run_id
                if ($record.PSObject.Properties.Name -contains 'pid' -and [int]$record.pid -gt 0 -and -not $fenced.ContainsKey($rid)) {
                    $ticks = if ($record.PSObject.Properties.Name -contains 'pid_ticks') { [long]$record.pid_ticks } else { 0 }
                    $m = Confirm-QueueWatcherJobMember -ProcessId ([int]$record.pid) -CreatedTicks $ticks
                    if ($m -ne 'gone') { $fenced[$rid] = $m }
                    if ($m -like 'failed*') { Write-Warning "#$n's worker is not tied to this watcher ($m); Ctrl+C still stops it." }
                }
                continue
            }
                if ([string]$record.phase -eq 'finished') {
                    $local = $record.PSObject.Properties.Name -contains 'local_only' -and [bool]$record.local_only
                    if ($local) { $localOnly += $n }
                    Write-Host ("{0:HH:mm:ss} Slot #{1} finished: {2} - {3}" -f (Get-Date), $n, $record.outcome, $record.reason)
                    # The title too: the slot record goes now, and the dashboard names past runs from the ledger.
                    Add-QueueLedger -StateRoot $stateRoot -Record ([ordered]@{ kind = 'slot-end'; issue = $n; run = [string]$record.run_id; outcome = [string]$record.outcome; reason = [string]$record.reason
                            title = $(if ($record.PSObject.Properties.Name -contains 'title') { [string]$record.title } else { '' }) })
                    Remove-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $n
                    $checkins.Remove($n)
                    if ([string]$record.outcome -eq 'handover' -and $record.PSObject.Properties.Name -contains 'handover_mode' -and [string]$record.handover_mode -eq 'complete') {
                        $handoverQueue[$n] = $(if ($record.PSObject.Properties.Name -contains 'handover_provider') { [string]$record.handover_provider } else { '' })
                    }
                    if ([string]$record.outcome -ne 'wait') { $nextPick = [datetime]::MinValue; $deferred.Remove([string]$n) }
                    else {
                        # honour the slot's retry_at; never relaunch the same wait every poll.
                        $retry = if ($record.PSObject.Properties.Name -contains 'retry_at') { [string]$record.retry_at } else { '' }
                        $until = Get-QueueWaitUntil -RetryAt $(if ($retry) { $retry } else { $null })
                        $deferred[[string]$n] = @{ until = $until.ToString('o'); reason = ([string]$record.reason -split "`r?`n")[0] }
                        Write-Host ("{0:HH:mm:ss} #{1} waits until {2:HH:mm} before another try." -f (Get-Date), $n, $until)
                    }
                    continue
                }
                Write-Host ("{0:HH:mm:ss} Slot #{1} ended without an outcome; recovering its work." -f (Get-Date), $n)
                $null = Resolve-QueueStaleSlot -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Record $record -NoPublish:$NoPublish
                $checkins.Remove($n)
            }

            # ---- Stop one issue: only the named slot; everything else keeps running.
            try {
                foreach ($line in @(Invoke-QueueIssueStopRequests -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -NoPublish:$NoPublish -Told $stopIssueTold)) {
                    Write-Host ("{0:HH:mm:ss} {1}" -f (Get-Date), $line)
                }
            }
            catch { Write-Warning "Stop-issue pass failed: $($_.Exception.Message)" }

            # ---- Stop-now: stop every running worker and start its hand-over (keep, sync, gate, review).
            $stopNow = Get-QueueStopNowRequest -StateRoot $stateRoot
            if ($null -ne $stopNow -and -not $stopNowSeen) {
                $stopNowSeen = $true
                $stopping = $true
                $mode = if ($stopNow.Complete) { 'complete' } else { 'park' }
                Write-Host ("{0:HH:mm:ss} Stop-now ({1}): stopping every running worker; nothing new is claimed." -f (Get-Date), $mode)
                foreach ($record in @(Get-QueueSlotRecords -StateRoot $stateRoot)) {
                    if (-not (Test-QueueSlotRunning -Record $record)) { continue }
                    $names = @($record.PSObject.Properties.Name)
                    if ($names -contains 'handover' -and $record.handover) { continue }
                    $n = [int]$record.issue
                    $ph = if ($names -contains 'phase') { [string]$record.phase } else { '' }
                    if ($ph -in @('commit', 'publish', 'preserve')) { Write-Host "#$n is already committing, publishing or preserving its work; it finishes."; continue }
                    try {
                        # The phase check above is a hint; the claim inside is the atomic one.
                        $stopped = Stop-QueueSlotForHandover -RepoRoot $RepoRoot -StateRoot $stateRoot -Record $record -Mode $mode
                        if (-not $stopped.Stopped) { Write-Host "#$n was not stopped: $($stopped.Detail); it finishes."; continue }
                        $checkins.Remove($n)
                        $row = [pscustomobject]@{ n = $n; title = $(if ($names -contains 'title') { [string]$record.title } else { '' }); unblocks = 0; priority = 0
                            checkin_minutes = $(if ($names -contains 'checkin_minutes') { [int]$record.checkin_minutes } else { 0 }); difficulty = $(if ($names -contains 'difficulty') { [string]$record.difficulty } else { 'low' }) }
                        $null = Start-QueueSlotProcess -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Row $row -StartBranch $StartBranch -NoPublish:$NoPublish -Handover $mode
                    }
                    catch { Write-Warning "Stop-now of #$n failed: $($_.Exception.Message)" }
                }
            }

            if (Test-Path -LiteralPath $stopFile) { if (-not $stopping) { Write-Host 'Stop requested: no new slots; waiting for the running ones.' }; $stopping = $true }
            if (-not $deadlineReached -and $DeadlineUtc -ne [datetime]::MinValue -and (Test-QueueScheduleDeadline $DeadlineUtc)) {
                $deadlineReached = $true
                $stopping = $true
                Write-Host 'Scheduled drain deadline reached: no new claims; waiting for the running slots.'
            }
            if ($deadlineReached) { $handoverQueue.Clear() }  # finished handovers stay ready for a later run
            if ($stopping -and $running.Count -eq 0 -and $handoverQueue.Count -eq 0 -and -not ($stopNowSeen -and @(Get-QueueSlotRecords -StateRoot $stateRoot | Where-Object { Test-QueueSlotRunning -Record $_ }).Count -gt 0)) {
                Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $stopNowPath -Force -ErrorAction SilentlyContinue
                Write-Host 'All slots finished; exiting.'
                break
            }
            if ($Once -and $launchedAny -and $running.Count -eq 0) { Write-Host 'Once: the wave has finished; exiting.'; break }

            # ---- Health and check-ins of the running slots.
            if ($running.Count -gt 0) {
                try { $null = Invoke-QueueCheckins -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Config $Config -Checkins $checkins -Target $StartBranch -NoPublish:$NoPublish }
                catch { Write-Warning ("Check-in pass failed: {0} ({1}:{2})" -f $_.Exception.Message, $_.InvocationInfo.ScriptName, $_.InvocationInfo.ScriptLineNumber) }
            }

            # ---- Live settings (/set): the next launches use them; running slots are never stopped.
            if ($null -ne $Runtime) {
                try {
                    foreach ($line in @(Update-QueueRuntimeSettings -Runtime $Runtime -Config $Config)) { Write-Host $line }
                    $eff = $Runtime.Effective
                    if ([int]$eff.parallel -ne $Parallel -or [string]$eff.agent -ne $Agent -or [string]$eff.account -ne $Account -or [bool]$eff.drain -ne $drain) {
                        if ([int]$eff.parallel -lt $running.Count) {
                            Write-Host ("{0:HH:mm:ss} {1} slot(s) are running, above the new limit of {2}: they finish normally; no slot starts until fewer run." -f (Get-Date), $running.Count, $eff.parallel)
                        }
                        $Parallel = [int]$eff.parallel
                        $Agent = [string]$eff.agent
                        $Account = [string]$eff.account
                        $drain = [bool]$eff.drain
                        $Config['Drain'] = $drain
                        $nextPick = [datetime]::MinValue
                        $idleReport = $null
                        $frontierKey = $null
                    }
                }
                catch { Write-Warning "Reading the live settings failed (the watcher keeps its current ones): $($_.Exception.Message)" }
            }

            # ---- Hourly usage check, one account per tick. New quota lets waiting tasks try again at once.
            if (-not $Once -and -not $stopping) {
                try {
                    $usage = Update-QueueHourlyUsage -Config $Config -RunRoot $stateRoot -RepoRoot $RepoRoot
                    if ($null -ne $usage -and $usage.Line) { Write-Host ('{0:HH:mm:ss} {1}' -f (Get-Date), $usage.Line) }
                    if ($null -ne $usage -and $usage.Freed) {
                        foreach ($k in @($deferred.Keys)) { if ($deferred[$k]['capacity']) { $deferred.Remove($k) } }
                        $nextPick = [datetime]::MinValue
                    }
                }
                catch { Write-Warning "Usage check failed: $($_.Exception.Message)" }
            }

            $paused = Test-Path -LiteralPath $pauseFile
            # Sweep before checking space so cleanup can lift a pause. Keep supervising live slots.
            $pickDue = -not $stopping -and (Get-Date) -ge $nextPick -and -not ($Once -and $launchedAny)
            if (-not $paused -and (($handoverQueue.Count -gt 0 -and (-not $diskPause -or (Get-Date) -ge $nextPick)) -or
                ($pickDue -and $running.Count -lt $Parallel))) {
                if ((Get-Date) -ge $nextCleanup) {
                    try {
                        if (-not $NoPublish) { Remove-QueueObsoleteRecoveryBranches -RepoRoot $RepoRoot -Repository $Repository }
                        # a kept worktree nobody came back for (closed, blocked, older than a day), and an idle leftover without a keep record.
                        foreach ($line in @(Remove-QueueStaleKeptWorktrees -RepoRoot $RepoRoot -Busy $running -Target $StartBranch -NoPublish:$NoPublish -IssueState { param($i) Get-QueueIssue -Repository $Repository -Number $i })) { Write-Host ("{0:HH:mm:ss} {1}" -f (Get-Date), $line) }
                        # project-check sessions of tasks that ended long ago and kept no worktree.
                        try { $null = Remove-QueueCheckBaselines -StateRoot $stateRoot -OlderThan (Get-Date).AddDays(-3) } catch { Write-Warning "Check baseline sweep failed: $($_.Exception.Message)" }
                    }
                    catch { Write-Warning "Worktree cleanup deferred. $($_.Exception.Message)" }
                    Remove-QueueStaleRunLogs -RepoRoot $RepoRoot -Busy $running -Repository $Repository
                    if ((Get-Date) -ge $nextIdleReport) {
                        foreach ($line in @(Get-QueueIdleWorktreeNotes -RepoRoot $RepoRoot -Target $StartBranch)) { Write-Warning $line }
                        $nextIdleReport = (Get-Date).AddDays(1)
                    }
                    $nextCleanup = (Get-Date).AddHours(1)
                }
                try {
                    Assert-QueueDiskSpace -RepoRoot $RepoRoot -Config $Config -Worktree
                    if ($diskPause) { Write-Host 'Disk space recovered. Resuming queue claims.' }
                    $diskPause = $false
                }
                catch {
                    Write-Warning "New claims paused. $($_.Exception.Message) Retrying in $PollSeconds seconds."
                    $diskPause = $true
                    $nextPick = (Get-Date).AddSeconds($PollSeconds)
                    if ($Once -and -not $launchedAny) { break }
                }
            }
            $paused = $paused -or $diskPause
            # ---- Stop-now with completion: each handed-over task goes to an agent of another runtime.
            if ($handoverQueue.Count -gt 0 -and -not $paused) {
                try {
                    $rows = @(Get-QueueReadyRows -Repository $Repository -Config $Config -RunnerAgent 'auto')
                    foreach ($n in @($handoverQueue.Keys)) {
                        if ($DeadlineUtc -ne [datetime]::MinValue -and (Test-QueueScheduleDeadline $DeadlineUtc)) { break }
                        $row = @($rows | Where-Object { [int]$_.n -eq [int]$n -and $_.state -eq 'ready' }) | Select-Object -First 1
                        if ($null -eq $row) { Write-Warning "#$n is no longer agent:ready; its hand-over waits for the owner."; $handoverQueue.Remove($n); continue }
                        $finisher = if ($Account -ne 'auto') { $Agent } else { Get-QueueHandoverRuntime -StoppedProvider ([string]$handoverQueue[$n]) -WatcherAgent $Agent -TaskAgent ([string]$row.agent) }
                        Write-Host ("{0:HH:mm:ss} Handing #{1} to {2} to finish (stopped worker: {3})." -f (Get-Date), $n, $finisher, $handoverQueue[$n])
                        $null = Start-QueueSlotProcess -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Row $row -Agent $finisher -Account $Account `
                            -Model $Model -Thinking $Thinking -StartBranch $StartBranch -NoPublish:$NoPublish -Drain:$drain -DeadlineUtc $DeadlineUtc
                        $handoverQueue.Remove($n)
                        $running += [int]$n
                        Start-Sleep -Seconds 2
                    }
                }
                catch { Write-Warning "Hand-over launch failed: $($_.Exception.Message)" }
            }

            # ---- What the owner decided on the board about the night shift's work.
            if (-not $Once) {
                try { if (Invoke-QueueNightShiftDecisions -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Config $Config -Target $StartBranch -NoPublish:$NoPublish) { $nextPick = [datetime]::MinValue; $nightShiftHeld = '' } }
                catch { Write-Warning "Night shift decisions failed: $($_.Exception.Message)" }
            }

            # ---- New work.
            $nightShiftRows = $null   # set when this tick looked for work and started none
            if ($pickDue -and -not $paused -and $running.Count -lt $Parallel) {
                try {
                    Invoke-QueueAddonMaintenance -StateRoot $stateRoot -Repository $Repository -Config $Config -Idle:($running.Count -eq 0) -NoPublish:$NoPublish
                    if (-not $engineMarked -and ((Get-Date) - $watcherStarted).TotalSeconds -ge 60) { Set-QueueEngineMark -Name 'last-good'; $engineMarked = $true }
                    foreach ($released in @(Update-QueueHolds -StateRoot $stateRoot -Repository $Repository -WatcherStarted $watcherStarted)) { Write-Host "Hold released: #$released (its repair landed)." }
                    $rows = @(Get-QueueReadyRows -Repository $Repository -Config $Config -RunnerAgent $Agent -RunnerAccount $Account)
                    $holds = Get-QueueHolds -StateRoot $stateRoot
                    # A restart may change pins/configuration. Account state or slot exits may clear capacity sooner.
                    $stamp = [IO.File]::GetLastWriteTimeUtc((Join-Path (Get-QueueAccountStateRoot $stateRoot) 'account-state.json')).Ticks
                    $stamp = "$stamp/$($running -join ',')/$Agent/$Account/$drain"
                    foreach ($row in $rows) {
                        $wait = $deferred[[string]$row.n]
                        # An edited agent, difficulty or account pin re-decides the wait at once.
                        if ($wait -and $wait['capacity'] -and ($stamp -ne $capacityStamp -or $wait['capacity'] -ne "$($row.agent)/$($row.difficulty)/$($row.account)")) {
                            $deferred.Remove([string]$row.n)
                        }
                    }
                    $capacityStamp = $stamp
                    $candidates = @(Select-QueueSlotPicks -Rows $rows -Count $rows.Count -Busy $running -Holds $holds -LocalOnly $localOnly -Deferred $deferred)
                    # A night shift task starts only when nothing of the owner's is ready or running.
                    $candidates = @(Select-QueueNightShiftPicks -Candidates $candidates -Rows $rows -Running $running -StateRoot $stateRoot -Config $Config -Deferred $deferred -DeadlineUtc $DeadlineUtc -Agent $Agent -Account $Account)
                    $picks = @(Select-QueueLaunchWave $candidates ($Parallel - $running.Count) $Repository $Config $stateRoot $Agent $Account $deferred -NoPublish:$NoPublish)
                    foreach ($p in $picks) {
                        if ($DeadlineUtc -ne [datetime]::MinValue -and (Test-QueueScheduleDeadline $DeadlineUtc)) { break }
                        $null = Start-QueueSlotProcess -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Row $p -Agent $Agent -Account $Account `
                            -Model $Model -Thinking $Thinking -StartBranch $StartBranch -NoPublish:$NoPublish -Drain:$drain -DeadlineUtc $DeadlineUtc
                        $launchedAny = $true
                        $running += $p.n
                        Start-Sleep -Seconds 2   # distinct claim comments; spreads account reads
                    }
                    if ($picks.Count -gt 0) { $lastLaunch = Get-Date; $nextIdleHint = [datetime]::MinValue }
                    $readyCount = @($rows | Where-Object { $_.state -eq 'ready' }).Count
                    # The frontier: what decides eligibility (ready issues, their open dependencies and
                    # their states, slots, holds, live waits). A change refreshes the idle diagnosis at once.
                    $frontier = Get-QueueFrontierKey -Rows $rows -Busy $running -Holds $holds -Deferred $deferred -LocalOnly $localOnly
                    $frontierMoved = $frontier -ne $frontierKey
                    $frontierKey = $frontier
                    if ($picks.Count -gt 0 -or $running.Count -ge $Parallel) { $idleReport = $null }
                    elseif ($readyCount -eq 0) {
                        $idleReport = [ordered]@{ at = (Get-Date).ToString('o'); ready = 0; eligible = 0; issues = @(); cooldowns = @(Get-QueueCooldownLines -StateRoot $stateRoot); note = 'no open agent:ready issue' }
                        if ($running.Count -eq 0) { Write-Host ('{0:HH:mm:ss} No ready tasks.' -f (Get-Date)) }
                    }
                    elseif ($frontierMoved -or (Get-Date) -ge $nextIdleHint) {
                        # ready issues but none eligible. Say why for each (dependencies and their
                        # state, holds, waits for an account, pins), when the frontier changes and every 10
                        # minutes, and keep it in watcher.json for `Supervise-AgentQueue.ps1 status`.
                        # Nothing is claimed to find out: the diagnosis only reads.
                        $diag = @(Get-QueueReadyDiagnosis -Rows $rows -Busy $running -Holds $holds -LocalOnly $localOnly -Deferred $deferred -RunnerAgent $Agent -Repository $Repository `
                                -DescribeIssue { param($i) Get-QueueIssue -Repository $Repository -Number $i })
                        $cool = @(Get-QueueCooldownLines -StateRoot $stateRoot)
                        foreach ($line in @(Format-QueueIdleReport -Diagnosis $diag -Running $running.Count -Parallel $Parallel -Cooldowns $cool -State 'running, nothing eligible')) { Write-Host $line }
                        $notAdmissible = @($diag | Where-Object { -not $_.admissible }).Count
                        $idleReport = [ordered]@{ at = (Get-Date).ToString('o'); ready = $readyCount; eligible = @($diag | Where-Object { $_.eligible }).Count; not_admissible = $notAdmissible
                            issues = @($diag | Where-Object { -not $_.eligible }); cooldowns = $cool
                            note = $(if ($notAdmissible -and $notAdmissible -eq $readyCount) { 'every ready issue is not admissible: owner action needed (see each issue)' } else { '' }) }
                        $nextIdleHint = (Get-Date).AddMinutes(10)
                    }
                    $nextPick = (Get-Date).AddSeconds($PollSeconds)
                    if ($picks.Count -eq 0) { $nightShiftRows = $rows }
                }
                catch {
                    Write-Warning "Queue pass failed: $($_.Exception.Message)"
                    $nextPick = (Get-Date).AddSeconds([Math]::Max($PollSeconds, 120))
                }
                if ($Once -and -not $launchedAny -and ($DeadlineUtc -eq [datetime]::MinValue -or -not (Test-QueueScheduleDeadline $DeadlineUtc))) {
                    Write-Host 'Once: nothing to start; exiting.'
                    break
                }
            }
            # ---- The night shift (AgentQueue.NightShift.ps1): off by default, and then this does nothing.
            $nightShiftHold = if ($Once) { 'The watcher runs one pass only.' } elseif ($stopNowSeen -or $stopping) { 'The watcher is stopping.' } elseif ($paused) { 'The queue is paused.' }
                elseif ($running.Count) { "The queue is working on $((@($running) | ForEach-Object { "#$_" }) -join ', ')." } else { '' }
            if (($nightShiftHold -and ($nightShiftHold -ne $nightShiftHeld -or (Test-QueueNightShiftDryRunEnded))) -or (-not $nightShiftHold -and $null -ne $nightShiftRows)) {
                try {
                    $nightShiftFiled = Invoke-QueueNightShiftPass -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -Config $Config -Target $StartBranch -Hold $nightShiftHold `
                        -Rows @($nightShiftRows | Where-Object { $null -ne $_ }) -Running $running -DeadlineUtc $DeadlineUtc -Agent $Agent -Account $Account -NoPublish:$NoPublish
                    if ($nightShiftFiled) { $nextPick = [datetime]::MinValue }
                    $nightShiftHeld = $nightShiftHold
                }
                catch { Write-Warning "Night shift pass failed: $($_.Exception.Message)" }
            }
            $tickState = if ($stopNowSeen) { 'stop-now' } elseif ($stopping) { 'stopping (no new claims)' } elseif ($paused) { 'paused (no new claims)' } elseif ($running.Count -gt 0) { 'working' } else { 'idle' }
            # Paused or stopping: that is why nothing is claimed; an older diagnosis would be stale.
            if ($stopNowSeen -or $stopping -or $paused) { $idleReport = $null; $frontierKey = $null }
            & $writeWatcher $tickState
            # A /set request wakes the loop at once instead of waiting for the end of the tick.
            $tickDeadline = if ($DeadlineUtc -ne [datetime]::MinValue -and -not $deadlineReached) { $DeadlineUtc } else { [datetime]::MinValue }
            Wait-QueueScheduleTick -Seconds $TickSeconds -DeadlineUtc $tickDeadline -WakePath $(if ($null -ne $Runtime) { Get-QueueRuntimeOverridesPath -StateRoot $stateRoot } else { '' })
        }
        $clean = $true
    }
    finally {
        try { & $writeWatcher $(if ($clean) { 'exited' } else { 'interrupted' }) } catch { }
        if (-not $clean) {
            # Ctrl+C, a crash or an exception: abort every running worker now (the job ends anything
            # left when this process exits; this stops them in order and keeps their work first).
            try {
                $report = Stop-QueueAllSlots -RepoRoot $RepoRoot -StateRoot $stateRoot -Repository $Repository -NoPublish:$NoPublish -GraceSeconds 30 -Why 'the watcher was interrupted (Ctrl+C or a crash)'
                Write-QueueAbortReport -Report $report
            }
            catch { Write-Warning "Stopping the slots failed: $($_.Exception.Message). Anything left in this watcher's job ends when it exits; the next start recovers their work." }
        }
    }
}

function Select-QueueLaunchWave {
    param($Candidates, $Count, $Repository, $Config, $StateRoot, $Agent, $Account, $Deferred, [switch]$NoPublish)
    if (-not $Candidates) { return }
    $inFlight = Get-QueueInFlightAccounts -StateRoot $StateRoot
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $Config)
    $review = [bool](Get-QueueConfigValue -Config $Config -Name Review -Default $false)
    $wave = New-Object System.Collections.Generic.List[object]
    foreach ($row in $Candidates) {
        $journal = Read-QueueJson -Path (Get-QueueIssueRequestJournalPath $StateRoot $Repository $row.n)
        if ($journal -and -not $journal.done) {
            $wave.Add($row)
            if (--$Count -le 0) { break }
            continue
        }
        # Summaries omit comments, including the review snapshot and permission retry markers.
        $issue = Get-QueueIssue -Repository $Repository -Number $row.n
        $context = Get-QueueReviewTaskContext -Issue $issue -TrustedLogins $trusted
        $resume = Get-QueueApplicableReview $issue $StateRoot $row.n $trusted $context -Worktree
        $pick = if ($resume) {
            Select-QueueResumeCapacity $Config $StateRoot $resume $inFlight -Enabled:($review -and -not (Test-QueueNightShiftAccepted -Resume $resume))
        } else {
            Select-QueueImplementationCapacity $Config $StateRoot $issue $Agent $row.agent $row.difficulty $Account $inFlight `
                -AdmittedIssueNumber $(if ($NoPublish) { 0 } else { $row.n }) -Preflight
        }
        if ($pick -and -not $pick.Account) {
            $until = Get-QueueWaitUntil -RetryAt $pick.RetryAt
            $Deferred[[string]$row.n] = @{ until = $until.ToString('o'); reason = $pick.Reason; capacity = "$($row.agent)/$($row.difficulty)/$($row.account)" }
            Write-Host ("#{0} deferred until {1:HH:mm}: {2}" -f $row.n, $until, $pick.Reason)
            continue
        }
        if ($pick) { $inFlight[$pick.Account.Key] = 1 + [int]$inFlight[$pick.Account.Key] }
        $wave.Add($row)
        if (--$Count -le 0) { break }
    }
    # Issues pinned to an account start first: their slot records count on that account at once
    # (Get-QueueInFlightAccounts), so unpinned slots of the same wave choose among the other accounts.
    $pinned = { param($r) $null -ne $r.PSObject.Properties['account'] -and [string]$r.account -and [string]$r.account -ne 'auto' }
    foreach ($row in $wave) { if (& $pinned $row) { $row } }
    foreach ($row in $wave) { if (-not (& $pinned $row)) { $row } }
}
