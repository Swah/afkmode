[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoRoot,
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][int]$IssueNumber,
    [Parameter(Mandatory)][string]$RunId,
    [string]$Agent = 'auto',
    [string]$Account = 'auto',
    [string]$Model = '',
    [string]$Thinking = '',
    [string]$StartBranch = 'main',
    [switch]$NoPublish,
    [switch]$Drain,
    # After stop-now: keep, sync, gate and review the stopped worker's worktree, then hand the issue
    # back (AgentQueue.Handover.ps1). complete = another runtime finishes it next; park = it waits.
    [ValidateSet('', 'complete', 'park')][string]$Handover = '',
    # What the watcher knew when it picked the issue, for this run's slot-start ledger row.
    [string]$Unblocks = '',
    [string]$Priority = '',
    [long]$DeadlineUtcTicks = 0
)

# One parallel slot: a child process of the watcher (AgentQueue.Host.ps1) that runs one task in its
# own worktree from claim to outcome, then removes the worktree. Its progress and outcome go to the
# slot record .agent-run\slots\<issue>.json, which the watcher reads.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($modulePath in @(Get-QueueModulePaths -Profile 'slot')) { . $modulePath }

# This output is the run's readable trace (slots\<n>-<run>.log). Each entry starts with when it was written,
# "[HH:mm:ss] ", unless it has a time already; the dashboard shows it beside the line. Readers of the trace
# drop it (AgentQueue.EarlierRuns.ps1, dashboard\model.js).
function Write-Host {
    param([Parameter(Position = 0)]$Object = '')
    $text = [string]$Object
    if ($text -match '\A\S' -and $text -notmatch '\A\d\d:\d\d:\d\d ') { $text = '[{0:HH:mm:ss}] {1}' -f (Get-Date), $text }
    Microsoft.PowerShell.Utility\Write-Host $text
}
function Write-Warning {
    param([Parameter(Position = 0)][string]$Message)
    Write-Host "WARNING: $Message"
}

$stateRoot = Get-QueueRunRoot -RepoRoot $RepoRoot
$config = Get-QueueConfig -RepoRoot $RepoRoot
if ((Test-QueueRepoBound -Config $config) -and -not [string]::Equals($Repository, (Get-QueueBoundRepository -Config $config), [StringComparison]::OrdinalIgnoreCase)) {
    throw "This queue is bound to $(Get-QueueBoundRepository -Config $config); a slot refuses $Repository."
}
$null = Initialize-QueueGitHubAuth -Config $config -AdoptInherited   # the watcher's account
$config['Drain'] = [bool]$Drain
$script:QueueGateConcurrency = Get-QueueGateConcurrency -Config $config
Set-QueueWorktreeRetention -Config $config
$myTicks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($PID)
Update-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $IssueNumber -Fields @{ pid = $PID; pid_ticks = $myTicks; phase = 'starting'; run_id = $RunId } -ExpectRunId $RunId
$review = [bool](Get-QueueConfigValue -Config $config -Name 'Review' -Default $false)
$fixRounds = [int](Get-QueueConfigValue -Config $config -Name 'MaxFixRounds' -Default 2)
$judgment = [bool](Get-QueueJudgmentSettings -Config $config).Enabled
$outcome = $null
$onPhase = { param($name, $fields) $f = @{} + $fields; $f['phase'] = $name; Update-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $IssueNumber -Fields $f -ExpectRunId $RunId }
# Host steps inside a phase: slots\<n>.json says what the host is doing at every moment.
$script:QueueStepReporter = { param($step, $detail) Update-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $IssueNumber -Fields @{ step = [string]$step; step_detail = [string]$detail } -ExpectRunId $RunId }
# The slot-start ledger row is written by the run once its start resolves (Add-QueueSlotStartRow), with
# what it actually reused; these are the fields only the watcher knew.
$script:QueueSlotLaunch = [ordered]@{ unblocks = $Unblocks; priority = $Priority; handover = $Handover; agent = $Agent }
$script:QueueSlotStartLogged = $false
try {
    if ($Handover) {
        Add-QueueSlotStartRow -StateRoot $stateRoot -IssueNumber $IssueNumber -RunId $RunId -Start 'handover' -Why "stop-now hand-over ($Handover)" -Reuse ([ordered]@{
                worktree = 'stopped run''s'; worktree_why = 'a hand-over works in the stopped run''s own worktree'; diff = 'in place'; diff_why = 'the stopped worker''s edits, as it left them'
                session = 'none'; session_why = 'a hand-over gates and reviews; it starts no implementer session' })
        $outcome = Invoke-QueueHandover -RepoRoot $RepoRoot -Repository $Repository -Config $config -IssueNumber $IssueNumber -RunId $RunId `
            -StateRoot $stateRoot -Mode $Handover -NoPublish:$NoPublish -OnPhase $onPhase
    }
    else {
        $outcome = Invoke-QueueTask -RepoRoot $RepoRoot -Repository $Repository -Config $config -IssueNumber $IssueNumber -RunnerAgent $Agent `
            -AccountPin $Account -ModelOverride $Model -ThinkingOverride $Thinking -StartBranch $StartBranch -NoPublish:$NoPublish `
            -StateRoot $stateRoot -Worktree -Review:$review -MaxFixRounds $fixRounds -Judgment:$judgment -RunId $RunId -OnPhase $onPhase `
            -DeadlineUtc ([datetime]::new($DeadlineUtcTicks, [DateTimeKind]::Utc))
    }
}
catch {
    # A stop won the registry lock. Its handover owns the tree and outcome now.
    if (Test-QueueStopClaimedError $_) { return }
    $outcome = [pscustomobject]@{ Outcome = 'crashed'; Reason = $_.Exception.Message }
    Write-Warning "Slot #$IssueNumber crashed: $($_.Exception.Message)"
}
Complete-QueueCostTask $outcome
if (-not $script:QueueSlotStartLogged) {
    # The run ended (or crashed) before writing its own row: one row still marks this start.
    Add-QueueSlotStartRow -StateRoot $stateRoot -IssueNumber $IssueNumber -RunId $RunId -Start ([string]$outcome.Outcome) -Why ([string]$outcome.Reason) `
        -Reuse ([ordered]@{ worktree = 'unknown'; worktree_why = 'the run ended before it recorded what it reused' })
}
$cleanup = $null
$keep = $false
$retainedUntil = ''
try {
    # The record may not exist yet (a pre-claim failure such as "Checkout not ready"), or a racing
    # hand-over may have rewritten it without a target field; strict mode throws on a missing property.
    $slotRecord = Get-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $IssueNumber
    $target = if ($null -ne $slotRecord -and $slotRecord.PSObject.Properties.Name -contains 'target') { [string]$slotRecord.target } else { '' }
    if (-not $target) { $target = $StartBranch }
    # Only a published success removes its worktree: a blocked, failed or owner-stopped run, one whose
    # worker asked for it, and an experiment awaiting owner validation retain theirs (AgentQueue.Worktree.ps1).
    # A run that never claimed (wait) has no worktree of its own to retain, and a blocked one that left
    # nothing to inspect is removed at once unless its worker asked to keep it.
    $retainKind = Get-QueueWorktreeRetentionKind -Outcome $outcome -Request ([string]$script:QueueTaskRetainRequest)
    if ($retainKind -eq 'review' -and -not $script:QueueTaskRetainRequest -and [string]$outcome.Outcome -eq 'blocked' -and
        (Test-QueueWorktreeHoldsNothing -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Target $target)) {
        $retainKind = ''
        Write-Host "Worktree of #$IssueNumber is not retained: the blocked run left nothing in it to inspect."
    }
    if ($retainKind -and [string]$outcome.Outcome -ne 'wait') {
        $why = if ($script:QueueTaskRetainRequest) { [string]$script:QueueTaskRetainRequest } else { "$([string]$outcome.Outcome): $([string]$outcome.Reason)" }
        try {
            $retained = Save-QueueRetainedWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber -RunId $RunId -Target $target -Kind $retainKind -Reason $why -Recovery ([string]$script:QueueTaskRetainRecovery) -NoPublish:$NoPublish
            if ($null -ne $retained -and (Get-QueueKeptRetention -Kept $retained)) {
                $retainedUntil = $(if ([string]$retained.retain_until) { [string]$retained.retain_until } else { 'the owner resolves the issue' })
                Write-Host ("Worktree of #{0} retained for the owner ({1}) until {2}: {3}" -f $IssueNumber, $retainKind, $retainedUntil, (Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber))
            }
        }
        catch { Write-Warning "Could not retain the worktree of #${IssueNumber}; it is cleaned up as usual: $($_.Exception.Message)" }
    }
    # A slot that reached its deadline before checkout preparation leaves any earlier worktree alone.
    if (-not $outcome.PSObject.Properties['SkipWorktreeCleanup'] -or -not $outcome.SkipWorktreeCleanup) {
        # A worktree with a keep record stays, whether this run kept it or an earlier run did.
        $end = Complete-QueueSlotWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Target $target
        $keep = [bool]$end.Kept
        $cleanup = $end.Cleanup
        if ($keep -and -not $retainedUntil) { Write-Host "Worktree of #$IssueNumber kept for the next claim (its keep record is in .agent-run\kept.json; its work is also on its recovery ref)." }
        elseif ($null -ne $cleanup -and -not $cleanup.removed) { Write-Warning "Worktree of #$IssueNumber kept: $($cleanup.detail)" }
    }
}
catch { Write-Warning "Worktree cleanup of #$IssueNumber failed: $($_.Exception.Message)" }
# The evidence the issue comments named must have outlived the cleanup.
$evidenceMissing = @(Test-QueueTaskEvidenceIntact -Listed @($script:QueueTaskEvidenceListed))
if ($evidenceMissing.Count) { Write-Warning ("#{0}: {1} evidence file(s) named in its comments are gone after cleanup: {2}" -f $IssueNumber, $evidenceMissing.Count, ($evidenceMissing -join ', ')) }
$fields = @{ phase = 'finished'; outcome = [string]$outcome.Outcome; reason = [string]$outcome.Reason; finished = (Get-Date).ToString('o')
    worktree_removed = $(if ($null -ne $cleanup) { [bool]$cleanup.removed } else { $false }); worktree_kept = $keep
    worktree_retained_until = $(if ($retainedUntil) { $retainedUntil } else { '' }); evidence_missing = @($evidenceMissing) }
if ($outcome.PSObject.Properties.Name -contains 'RetryAt' -and $outcome.RetryAt) { $fields['retry_at'] = ([datetime]$outcome.RetryAt).ToString('o') }
if ($outcome.PSObject.Properties.Name -contains 'LocalOnly') { $fields['local_only'] = [bool]$outcome.LocalOnly }
if ($outcome.PSObject.Properties.Name -contains 'Mode') { $fields['handover_mode'] = [string]$outcome.Mode; $fields['handover_provider'] = [string]$outcome.Provider }
Update-QueueSlotRecord -StateRoot $stateRoot -IssueNumber $IssueNumber -Fields $fields -ExpectRunId $RunId
Write-Host ("Slot #{0}: {1} - {2}" -f $IssueNumber, $outcome.Outcome, $outcome.Reason)
