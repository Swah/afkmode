<#
.SYNOPSIS
  Live, readable trace of what a queue slot's agent is doing (read-only).

.DESCRIPTION
  Follows the slot log (.agent-run\slots\<n>-<run>.log), which receives the runner's
  readable output alongside host status and errors. Raw provider streams stay in events.jsonl.

  It only reads files: closing its window never touches the run, and it can be started and stopped
  at any time while the watcher runs. The dashboard (START_AGENT_QUEUE.cmd /dashboard, README.md
  "Dashboard") shows every run's complete logs without opening any window; this script is the
  terminal alternative.

.EXAMPLE
  powershell -NoProfile -File tools\queue\Watch-QueueTrace.ps1 -Issue 42
  Trace one slot in this terminal until it finishes.

.EXAMPLE
  powershell -NoProfile -File tools\queue\Watch-QueueTrace.ps1 -All -Follow
  One tab per running slot now, and one more for each slot the watcher starts later. With Windows
  Terminal (wt.exe) the tabs open in the terminal window you run this from (or, from a plain
  console, in one Windows Terminal window named agent-queue-trace); without it, or with
  -Windows, each slot gets its own console window (-Minimized to keep them out of the way).
  Every new tab or window takes the foreground, so the watcher starts this only with
  queue.Dashboard.TraceTabs: true.
#>
param(
    [int]$Issue = 0,
    [switch]$All,
    [switch]$Follow,
    [switch]$Minimized,
    [switch]$Windows,
    [switch]$Once,
    # Internal: suppress the monitor's console chatter when auto-launched in the queue tab.
    [switch]$Quiet,
    [int]$Tail = 40,
    [string]$RepoRoot = '',
    # Internal: stop the auto-launched monitor if its queue watcher is killed.
    [int]$ParentProcessId = 0
)

$ErrorActionPreference = 'Stop'
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$stateRoot = Join-Path $RepoRoot '.agent-run'
$slotsRoot = Join-Path $stateRoot 'slots'

# Which project this trace belongs to, shown first so traces from several queues can't be confused:
# owner/name from the origin remote, or the checkout's folder name.
$repoLabel = Split-Path -Leaf $RepoRoot
try {
    $origin = [string](& git -C $RepoRoot remote get-url origin 2>$null)
    if ($origin -match '[:/]([^/:]+/[^/]+?)(\.git)?/*$') { $repoLabel = $Matches[1] }
} catch { }

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Read-SlotRecord([int]$N) {
    $path = Join-Path $slotsRoot "$N.json"
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-RunningSlots {
    if (-not (Test-Path -LiteralPath $slotsRoot)) { return @() }
    $rows = @()
    foreach ($file in Get-ChildItem -LiteralPath $slotsRoot -Filter '*.json' -File) {
        if ($file.BaseName -notmatch '^\d+$' -or [int]$file.BaseName -le 0) { continue }
        $record = Read-SlotRecord ([int]$file.BaseName)
        # No phase: a step note (slots\0.json from a judgment run), not a claimed slot; a tab for it
        # would start with -Issue 0 and throw.
        if ($null -eq $record -or [string](Get-Prop $record 'phase') -notin @('claimed','agent','result','gates','map-proof','review','preserve','commit','publish','judgment','handover-preserve')) { continue }
        $rows += $record
    }
    return $rows
}

# ---------- -All: one window per slot ----------

if ($All) {
    $opened = @{}
    $open = {
        foreach ($record in Get-RunningSlots) {
            $key = '{0}-{1}' -f $record.issue, (Get-Prop $record 'run_id')
            if ($opened.ContainsKey($key)) { continue }
            $opened[$key] = $true
            $ps = (Get-Command powershell.exe).Source
            $arguments = @('-NoExit', '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'),
                '-Issue', [string]$record.issue, '-Tail', [string]$Tail, '-RepoRoot', ('"' + $RepoRoot + '"'))
            $wt = Get-Command wt.exe -ErrorAction SilentlyContinue
            if ($wt -and -not $Windows) {
                # One Windows Terminal window named for the repo; each slot is a tab in it. wt reads ';' as
                # a command separator, so the title must not hold one.
                $tabTitle = ('{0} #{1} {2}' -f ($repoLabel -replace '^.*/', ''), $record.issue, (Get-Prop $record 'title')) -replace '[;"]', ' '
                # A trailing backslash would escape the closing quote wt receives.
                if ($tabTitle.Length -gt 40) { $tabTitle = $tabTitle.Substring(0, 40) }
                $tabTitle = $tabTitle.TrimEnd('\')
                # Inside Windows Terminal (WT_SESSION set), '-w 0' is the window this command runs in.
                $target = if ($env:WT_SESSION) { '0' } else { 'agent-queue-trace' }
                $wtArgs = @('-w', $target, 'new-tab', '--title', ('"' + $tabTitle + '"'), '--suppressApplicationTitle', ('"' + $ps + '"')) + $arguments
                Start-Process -FilePath $wt.Source -ArgumentList $wtArgs | Out-Null
                $where = 'tab'
            } else {
                $style = if ($Minimized) { 'Minimized' } else { 'Normal' }
                Start-Process -FilePath $ps -ArgumentList $arguments -WindowStyle $style | Out-Null
                $where = 'window'
            }
            if (-not $Quiet) {
                Write-Host ("{0:HH:mm:ss} opened a trace {3} for #{1} {2}" -f (Get-Date), $record.issue, (Get-Prop $record 'title'), $where)
            }
            if ($where -eq 'tab') { Start-Sleep -Milliseconds 700 }   # lets wt create the window before the next tab targets it
        }
    }
    & $open
    if ($opened.Count -eq 0 -and -not $Quiet) { Write-Host 'No running slot yet.' }
    if (-not $Follow) { return }
    if (-not $Quiet) { Write-Host 'Watching for new slots (Ctrl+C to stop; trace windows stay open).' }
    while ($true) {
        if ($ParentProcessId -gt 0 -and -not (Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue)) {
            if (-not $Quiet) { Write-Host 'Queue watcher exited; stopping the trace monitor (trace tabs stay open).' }
            return
        }
        Start-Sleep -Seconds 10
        & $open
    }
}

if ($Issue -le 0) { throw 'Give -Issue <n>, or -All [-Follow] for one window per running slot.' }

function New-Tail([string]$Path) { return @{ path = $Path; pos = [long]0; rest = New-Object System.Collections.Generic.List[byte] } }

function Read-NewLines($T) {
    <# Complete lines appended since the last read (shared read, so the writers are never blocked). #>
    if (-not $T.path -or -not (Test-Path -LiteralPath $T.path)) { return @() }
    $fs = $null
    try {
        $fs = [IO.File]::Open($T.path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        if ($fs.Length -lt $T.pos) { $T.pos = 0; $T.rest.Clear() }
        if ($fs.Length -eq $T.pos) { return @() }
        [void]$fs.Seek($T.pos, [IO.SeekOrigin]::Begin)
        $buffer = New-Object byte[] ($fs.Length - $T.pos)
        $read = $fs.Read($buffer, 0, $buffer.Length)
        $T.pos += $read
    } catch { return @() } finally { if ($fs) { $fs.Dispose() } }
    if ($read -le 0) { return @() }
    $T.rest.AddRange([byte[]]$buffer[0..($read - 1)])
    $last = $T.rest.LastIndexOf([byte]10)
    if ($last -lt 0) { return @() }
    $bytes = $T.rest.GetRange(0, $last + 1).ToArray()
    $T.rest.RemoveRange(0, $last + 1)
    return ([Text.Encoding]::UTF8.GetString($bytes) -split "`r?`n" | Where-Object { $_ -ne '' })
}

function Show-SlotLines {
    param($Lines, [int]$Last = 0)
    # Historical logs may contain the old process heartbeat. Current runners report
    # occasional activity themselves, alongside the authored messages.
    $visible = @($Lines | Where-Object { $_ -notmatch '^\[\d\d:\d\d\] Agent still running, no output for ' })
    if ($Last -gt 0 -and $visible.Count -gt $Last) {
        $heading = $visible | Where-Object { $_ -match '^(\[\d\d:\d\d:\d\d\] )?Runtime: .* \| account: .* \| model: ' } | Select-Object -First 1
        $visible = @($visible | Select-Object -Last $Last)
        if ($heading -and $heading -cnotin $visible) { Write-Host $heading }
    }
    foreach ($line in $visible) { Write-Host $line }
}

$record = Read-SlotRecord $Issue
if ($null -eq $record -or [string](Get-Prop $record 'phase') -eq 'finished') {
    $log = Get-ChildItem -LiteralPath $slotsRoot -Filter "$Issue-*.log" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $log) { throw "No slot or past run log found for #$Issue." }
    Write-Host "$repoLabel #$($Issue): last run" -ForegroundColor White
    Show-SlotLines (@(Read-NewLines (New-Tail $log.FullName))) $Tail
    return
}

$runId = [string](Get-Prop $record 'run_id')
$title = [string](Get-Prop $record 'title')
try { $Host.UI.RawUI.WindowTitle = ('{0} #{1} {2}' -f ($repoLabel -replace '^.*/', ''), $Issue, $title) } catch { }
Write-Host ('{0} #{1} {2}' -f $repoLabel, $Issue, $title) -ForegroundColor White

$logTail = New-Tail ([string](Get-Prop $record 'log'))
Show-SlotLines (@(Read-NewLines $logTail)) $Tail
if ($Once) { return }
while ($true) {
    Start-Sleep -Milliseconds 1000
    $fresh = Read-SlotRecord $Issue
    $lines = @(Read-NewLines $logTail)
    Show-SlotLines $lines
    if ($null -eq $fresh -or (Get-Prop $fresh 'run_id') -ne $runId) { return }
    if ((Get-Prop $fresh 'phase') -eq 'finished') {
        # The slot publishes the outcome before printing its own final log line.
        $outcome = 'Slot #{0}: {1} - {2}' -f $Issue, (Get-Prop $fresh 'outcome'), (Get-Prop $fresh 'reason')
        if ($outcome -cnotin $lines) { Write-Host $outcome }
        return
    }
}
