[CmdletBinding(PositionalBinding = $false)]   # /pause must never become -Pin
param(
    # The project's main checkout (the one that holds .afkmode\config.yml and .agent-run).
    [Parameter(Mandatory)][string]$Project,
    # Run this engine commit instead of queue.Engine.Pin (or, for a command about a running watcher, the engine it runs).
    [string]$Pin = '',
    # Start even when the checkout's .afkmode differs from origin's default branch (also /allow-stale-settings).
    [switch]$AllowStaleSettings,
    # Arguments for START_AGENT_QUEUE.cmd.
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$QueueArguments = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Starts a project's queue from a pinned copy of the engine, so editing the engine checkout (or an upstream
# repair landing) never changes a running watcher. See README.md, "Pinned engine".
# Windows PowerShell 5.1 compatible: the cmd launchers start powershell.exe.

. (Join-Path $PSScriptRoot 'tools\queue\AgentQueue.Config.ps1')
$enginePath = 'queue'
$projectRoot = (Resolve-Path -LiteralPath $Project).Path.TrimEnd([char]92)

# A worker's leftover overrides never reach a watcher (the settings are resolved again below).
foreach ($name in 'AGENT_QUEUE_CONFIG', 'AGENT_QUEUE_CONFIG_JSON', 'AGENT_QUEUE_CONFIG_JSON_ROOT', 'AGENT_QUEUE_CONFIG_JSON_SHA256', 'AGENT_QUEUE_PROJECT_HOOKS', 'AGENT_QUEUE_FAKE_GITHUB') {
    [Environment]::SetEnvironmentVariable($name, $null)
}
# This launcher owns the settings of its watcher run: they are resolved once, written to a file of this run
# (<project>\.agent-run\engine\settings-<pid>-<ticks>.json) that every process of the watcher reads, and the
# file is deleted when the launcher ends.
$section = Start-QueueSettingsSession -ProjectRoot $projectRoot
try {
$engineSettings = if ($section.ContainsKey('Engine') -and $section['Engine'] -is [hashtable]) { $section['Engine'] } else { @{} }
$checkoutSetting = if ($engineSettings.ContainsKey('Checkout')) { [Environment]::ExpandEnvironmentVariables([string]$engineSettings['Checkout']) } else { '' }
$pinSetting = if ($engineSettings.ContainsKey('Pin')) { ([string]$engineSettings['Pin']).Trim() } else { '' }
if ([string]::IsNullOrWhiteSpace($checkoutSetting)) { throw 'queue.Engine.Checkout is not set. Set it in the machine layer of the afkmode configuration (machine.yml: queue: / Engine: / Checkout: <this machine''s clone of the engine repository>).' }
$engineRepo = (& git -C $checkoutSetting rev-parse --show-toplevel)
if ($LASTEXITCODE -ne 0) { throw "queue.Engine.Checkout ($checkoutSetting, set in the machine layer: machine.yml) is not a git checkout of the engine repository." }
$copies = Join-Path $projectRoot '.agent-run\engine'
$null = New-Item -ItemType Directory -Force -Path $copies

$engineIdentity = 'afkmode/queue'

function Test-OwnEngineCopy([string]$Copy) {
    <# A copy this engine made: its engine-snapshot.json names the engine's identity. A folder left by another
       engine (an earlier generation of the queue kept copies in the same place) is not one, whatever it holds. #>
    $recordPath = Join-Path $Copy 'engine-snapshot.json'
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) { return $false }
    try { $record = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json } catch { return $false }
    return ($null -ne $record.PSObject.Properties['source'] -and [string]$record.source -ceq $engineIdentity)
}

function Read-Sha([string]$Path) {
    <# A pin file (current, last-good): the sha it holds, or '' when there is none or it points at a copy that is
       not this engine's (such a pin is treated as absent). #>
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $value = [IO.File]::ReadAllText($Path).Trim()
    if ($value -cnotmatch '^[0-9a-f]{40}$') { Write-Warning "$Path does not hold a full commit sha; treating the pin as absent."; return '' }
    if (-not (Test-OwnEngineCopy (Join-Path $copies $value))) { return '' }
    return $value
}

function Get-TreeHash([string]$Root, [string[]]$Extra = @()) {
    # Every file below Root, and the named extra files (the launcher), by relative name and content hash.
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $lines = foreach ($file in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName)) {
            $name = $file.FullName.Substring($Root.Length)
                "$name $((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)"
        }
        $all = @($lines) + @($Extra | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | ForEach-Object { "$(Split-Path -Leaf $_) $((Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash)" })
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($all -join "`n")))).Replace('-', '')
    }
    finally { $sha.Dispose() }
}

function Get-EngineCopy([string]$Sha) {
    <# The copy of one commit, made once and checked against its own hash on every later start. #>
    $copy = Join-Path $copies $Sha
    $recordPath = Join-Path $copy 'engine-snapshot.json'
    if (Test-Path -LiteralPath $recordPath) {
        $record = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json
        if ((Test-OwnEngineCopy $copy) -and $record.commit -eq $Sha -and $record.hash -eq (Get-TreeHash (Join-Path $copy 'tools') -Extra @((Join-Path $copy 'Launch-AgentQueue.ps1')))) { return $copy }
        $aside = "$copy.changed-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
        Write-Host "The engine copy $($Sha.Substring(0, 7)) was changed since it was made; it is kept as $aside and made again."
        Move-Item -LiteralPath $copy -Destination $aside
    }
    & git -C $engineRepo merge-base --is-ancestor $Sha refs/remotes/origin/main
    if ($LASTEXITCODE -ne 0) {
        # After a pin bump the checkout may not have the commit yet: fetch once, then ask again.
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { & git -C $engineRepo fetch -q origin main 2>&1 | Out-Null } finally { $ErrorActionPreference = $previous }
        & git -C $engineRepo merge-base --is-ancestor $Sha refs/remotes/origin/main
        if ($LASTEXITCODE -ne 0) { throw "Engine commit $Sha is not on origin/main of the engine checkout, even after fetching it (check queue.Engine.Pin, or pick another)." }
    }
    $temp = Join-Path $copies "$($Sha.Substring(0, 7))-$([guid]::NewGuid().ToString('N'))"
    $zip = "$temp.zip"
    & git -C $engineRepo archive --format=zip -o $zip $Sha $enginePath
    if ($LASTEXITCODE -ne 0) { throw "Could not export engine commit $Sha." }
    Expand-Archive -LiteralPath $zip -DestinationPath $temp
    Remove-Item -LiteralPath $zip
    $inner = Join-Path $temp ($enginePath -replace '/', '\')
    $record = [ordered]@{ source = $engineIdentity; commit = $Sha; hash = (Get-TreeHash (Join-Path $inner 'tools') -Extra @((Join-Path $inner 'Launch-AgentQueue.ps1'))) }
    [IO.File]::WriteAllText((Join-Path $inner 'engine-snapshot.json'), ($record | ConvertTo-Json))
    if (Test-Path -LiteralPath $copy) { Move-Item -LiteralPath $copy -Destination "$copy.incomplete-$([guid]::NewGuid().ToString('N'))" }
    Move-Item -LiteralPath $inner -Destination $copy
    Remove-Item -LiteralPath $temp -Recurse -Confirm:$false
    return $copy
}

function Test-EngineCopy([string]$Copy) {
    # Out-Host: the check's output must not become this function's value.
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Copy 'tools\queue\Test-EngineStartup.ps1') | Out-Host
    return ($LASTEXITCODE -eq 0)
}

function Write-Rollback([string]$From, [string]$To, [string]$Why) {
    Write-Host ''
    Write-Host "ENGINE ROLLBACK: $($From.Substring(0, 7)) $Why; using $($To.Substring(0, 7))." -ForegroundColor Yellow
    [IO.File]::AppendAllText((Join-Path $copies 'rollbacks.log'), "$((Get-Date).ToString('o')) $From -> $To ($Why)`r`n")
}

$env:AGENT_QUEUE_PROJECT_ROOT = $projectRoot
if (-not $env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE = Get-QueueDefaultSharedState -Section $section }

$goodPath = Join-Path $copies 'last-good'
$currentPath = Join-Path $copies 'current'
$good = Read-Sha $goodPath
$allowStale = $AllowStaleSettings.IsPresent -or @($QueueArguments | Where-Object { $_ -ieq '/allow-stale-settings' }).Count -gt 0
$QueueArguments = @($QueueArguments | Where-Object { $_ -ine '/allow-stale-settings' })   # the engine's own launcher does not know it
$action = @($QueueArguments | Where-Object { $_ -match '^(/|-|--)?(test|smoke|usage|init|stop|pause|resume|raw|dry-run|status|ready|help)\b|^[/-]\?$' }).Count -gt 0

# A start (not a helper command) refuses settings that are behind the remote: the engine reads this checkout's .afkmode.
if (-not $action) {
    $defaultBranch = if ($section.ContainsKey('DefaultBranch')) { [string]$section['DefaultBranch'] } else { '' }
    $extraPaths = @()
    if ($section.ContainsKey('Project') -and $section['Project'] -is [hashtable] -and $section['Project'].ContainsKey('PromptFile') -and -not [string]::IsNullOrWhiteSpace([string]$section['Project']['PromptFile'])) { $extraPaths += [string]$section['Project']['PromptFile'] }
    Assert-QueueProjectSettingsCurrent -ProjectRoot $projectRoot -Branch $defaultBranch -ExtraPaths $extraPaths -Allow:$allowStale
}

# Commands about a running watcher use the engine that watcher runs; a start uses queue.Engine.Pin.
$wanted = if ($Pin) { $Pin } elseif ($action -and (Read-Sha $currentPath)) { Read-Sha $currentPath } else { $pinSetting }
if ($wanted -cnotmatch '^[0-9a-f]{40}$') { throw "queue.Engine.Pin is not set to a full commit sha. Set it in the profile (the afkmode profile file: queue: / Engine: / Pin: `"<sha>`"; Promote-AgentQueue.ps1 prints one), or pass -Pin <full sha>." }

$usedRollback = $false
$why = ''
try {
    $copy = Get-EngineCopy $wanted
    if (-not (Test-EngineCopy $copy)) { $why = 'failed its startup check' }
}
catch { $why = "could not be prepared ($($_.Exception.Message))" }
if ($why) {
    if (-not $good -or $good -eq $wanted) { throw "Engine $wanted $why, and there is no earlier engine to fall back to." }
    $usedRollback = $true
    Write-Rollback $wanted $good $why
    $copy = Get-EngineCopy $good
    if (-not (Test-EngineCopy $copy)) { throw "The previous engine $good failed too: the problem is probably the project config, the hooks or this machine." }
    $wanted = $good
}

while ($true) {
    $started = Join-Path $copies "started-$PID"   # written by the watcher once it owns the checkout, with 'current'
    if (Test-Path -LiteralPath $started) { Remove-Item -LiteralPath $started }
    $env:AGENT_QUEUE_STARTED_FILE = $started
    $clock = [Diagnostics.Stopwatch]::StartNew()
    & (Join-Path $copy 'tools\queue\START_AGENT_QUEUE.cmd') @QueueArguments
    $code = $LASTEXITCODE
    $reached = Test-Path -LiteralPath $started
    if ($reached) { Remove-Item -LiteralPath $started }
    # "Good" needs a watcher that got going and did not die in its first minute (one stopped with Ctrl+C
    # takes this launcher with it, so the watcher records itself after that minute too).
    $healthy = $reached -and ($code -eq 0 -or $clock.Elapsed.TotalSeconds -ge 60)
    if ($healthy) { [IO.File]::WriteAllText($goodPath, $wanted) }
    if ($action -or $code -eq 0 -or $healthy -or $usedRollback -or -not $good -or $good -eq $wanted -or $clock.Elapsed.TotalSeconds -ge 60) { exit $code }
    $usedRollback = $true
    Write-Rollback $wanted $good "stopped with exit code $code during startup"
    $copy = Get-EngineCopy $good
    $wanted = $good
}
}
finally { Remove-QueueSettingsFile }
