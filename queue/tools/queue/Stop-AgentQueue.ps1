[CmdletBinding()]
param([switch]$Resume, [switch]$Pause, [switch]$Now, [switch]$Complete)

# Default: ask the watcher to exit after the current task. -Pause keeps it alive but claims nothing;
# -Resume removes the pause. -Now (parallel watcher): stop every running worker at once, keep, sync,
# gate and review its work, and park it agent:ready; -Now -Complete hands each to an agent of another
# runtime to finish (AgentQueue.Handover.ps1).

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
$runRoot = Get-QueueRunRoot

if ($Now) {
    . (Join-Path $PSScriptRoot 'AgentQueue.Handover.ps1')
    $null = Request-QueueStopNow -StateRoot $runRoot -Complete:$Complete
    # The single-slot watcher has no hand-over: it exits after its current task.
    Set-Content -LiteralPath (Join-Path $runRoot 'STOP_AFTER_CURRENT') -Value "Stop requested $(Get-Date -Format o)"
    Write-Host ("Stop-now requested{0}. The parallel watcher stops every worker at its next tick (within a minute), commits and pushes the kept work to a recovery branch (no gates, no review), then {1}. A single-slot watcher finishes its current task and exits." -f
        $(if ($Complete) { ' with completion' } else { '' }), $(if ($Complete) { 'hands each task to an agent of another runtime to finish and publish' } else { 'parks it agent:ready' }))
    return
}

if ($Resume) { Remove-Item -LiteralPath (Join-Path $runRoot 'PAUSE') -Force -ErrorAction SilentlyContinue; Write-Host 'Queue resumed.'; return }
if ($Pause) { Set-Content -LiteralPath (Join-Path $runRoot 'PAUSE') -Value "Paused $(Get-Date -Format o)"; Write-Host 'Queue paused (the current task finishes).'; return }
Set-Content -LiteralPath (Join-Path $runRoot 'STOP_AFTER_CURRENT') -Value "Stop requested $(Get-Date -Format o)"
$active = Read-QueueJson -Path (Join-Path $runRoot 'active-task.json')
# Parallel slots: one record per issue in slots\<n>.json; finished ones keep phase 'finished' until the host clears them.
$slots = @()
$slotsDir = Join-Path $runRoot 'slots'
if (Test-Path -LiteralPath $slotsDir) {
    foreach ($file in Get-ChildItem -LiteralPath $slotsDir -Filter '*.json' -File) {
        if ($file.BaseName -notmatch '^\d+$') { continue }
        $record = Read-QueueJson -Path $file.FullName
        if ($record -and $record.PSObject.Properties['phase'] -and [string]$record.phase -ne 'finished') { $slots += "#$($record.issue) ($($record.phase))" }
    }
}
if ($slots.Count) { Write-Host ("Stop requested: the watcher starts no new slots and exits when these finish: {0}. Graceful: each one still gates, is reviewed and publishes. Undo with: del .agent-run\STOP_AFTER_CURRENT" -f ($slots -join ', ')) }
elseif ($active) { Write-Host "The watcher will exit after issue #$($active.issue_number) finishes." }
else { Write-Host 'No task is running; the watcher exits at its next poll.' }
