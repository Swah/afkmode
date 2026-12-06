[CmdletBinding()]
param(
    # How long a Godot window gets to close by itself before it is ended.
    [ValidateRange(0, 60)][int]$GraceSeconds = 5,
    # List what would be stopped; stop nothing.
    [switch]$WhatIf
)

# Per-test cleanup for a queue run: after a rendered Godot run, a headless test or a web test session,
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\queue\Stop-QueueTestProcesses.ps1
# closes what this run started for testing: Godot (game, editor, import, test runner), the local
# web server (python -m http.server and what Patterns.TestProcesses names) and browsers started for
# automation. Only processes carrying this run's AGENT_QUEUE_RUN marker are touched: the
# owner's Godot or browser, and another queue run's processes, are listed and left alone. Godot
# windows are asked to close first. The caller and its ancestors (the agent, its shell) are never
# touched. Outside a queue run (no marker) it does nothing. Decisions are appended to the task's
# .agent-run\task-*-<run>\processes.log. Docs: README.md, "Processes a run starts".

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Process.ps1')

$value = [Environment]::GetEnvironmentVariable($script:QueueRunMarkerName)
$marker = if ($value) { ConvertFrom-QueueRunMarker -Value $value } else { $null }
if ($null -eq $marker) {
    Write-Host "Not inside a queue run ($script:QueueRunMarkerName is not set): nothing was stopped. Close your own test windows by hand."
    exit 0
}

$logPath = ''
if ($marker.Checkout) {
    $taskDir = @(Get-ChildItem -LiteralPath (Join-Path $marker.Checkout '.agent-run') -Directory -Filter ("task-*-{0}" -f $marker.Run) -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($null -ne $taskDir) { $logPath = Join-Path $taskDir.FullName 'processes.log' }
}

if ($WhatIf) {
    # The same decisions, without stopping: list this run's test tooling and every Godot.
    $snapshot = Get-QueueProcessSnapshot
    $byId = @{}
    foreach ($p in $snapshot) { $byId[$p.Id] = $p }
    foreach ($p in $snapshot) {
        if ($p.Id -le 4 -or $p.Id -eq $PID) { continue }
        $isGodot = $p.Name -like 'godot*'
        if (-not $isGodot -and -not (Test-QueueTestTooling -Process $p -ById $byId -OwnedPrefix $marker.Checkout)) { continue }
        $found = Get-QueueProcessMarker -Id $p.Id
        $mine = $found.State -eq 'marked' -and $found.Marker.Run -eq $marker.Run
        Write-Host ('{0} {1} ({2}): {3}' -f $(if ($mine -and (Test-QueueTestTooling -Process $p -ById $byId -OwnedPrefix $marker.Checkout)) { 'would stop' } else { 'would leave' }),
            $p.Name, $p.Id, $(if ($found.State -eq 'marked') { 'run ' + $found.Marker.Run } else { $found.State }))
    }
    exit 0
}

$records = @(Invoke-QueueProcessSweep -RunId $marker.Run -TestTooling -OwnedPrefix $marker.Checkout -LogPath $logPath `
        -Phase 'per-test cleanup' -GraceSeconds $GraceSeconds -Quiet)
$stopped = @($records | Where-Object { $_.Stopped })
$failed = @($records | Where-Object { $_.Disposition -like 'FAILED*' })
$spared = @($records | Where-Object { $_.Disposition -like 'spared*' })
foreach ($r in $stopped) { Write-Host ('Stopped {0} ({1}): {2}' -f $r.Name, $r.Id, $r.Disposition) }
foreach ($r in $spared) { Write-Host ('Left alone {0} ({1}): {2}' -f $r.Name, $r.Id, $r.Disposition) }
foreach ($r in $failed) { Write-Host ('Could not stop {0} ({1}): {2}' -f $r.Name, $r.Id, $r.Disposition) }
if ($stopped.Count -eq 0 -and $failed.Count -eq 0) { Write-Host 'No test process of this run was still running.' }
if ($failed.Count -gt 0) { exit 1 }
exit 0
