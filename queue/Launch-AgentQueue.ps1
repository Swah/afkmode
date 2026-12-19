[CmdletBinding(PositionalBinding = $false)]   # /pause must never become -Pin
param(
    # The project's main checkout (the one that holds .afkmode\config.yml and .agent-run).
    [Parameter(Mandatory)][string]$Project,
    # Run this engine commit instead of the selected one (the latest origin/main, or queue.Engine.Pin when that
    # troubleshooting override is set; for a command about a running watcher, the engine it runs).
    [string]$Pin = '',
    # Start even when the checkout's .afkmode differs from origin's default branch (also /allow-stale-settings).
    [switch]$AllowStaleSettings,
    # Arguments for START_AGENT_QUEUE.cmd.
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$QueueArguments = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Starts a project's queue from a copy of one engine commit (by default the latest origin/main, fetched at each
# launch), so editing the engine checkout (or an upstream repair landing) never changes a running watcher.
# See README.md, "Engine selection".
# Windows PowerShell 5.1 compatible: the cmd launchers start powershell.exe.

. (Join-Path $PSScriptRoot 'tools\queue\AgentQueue.Config.ps1')
. (Join-Path $PSScriptRoot 'tools\queue\AgentQueue.GitHubAuth.ps1')
function Get-QueueFakeGitHubRoot { return '' }
$enginePath = 'queue'
$projectRoot = (Resolve-Path -LiteralPath $Project).Path.TrimEnd([char]92)

# A worker's leftover overrides never reach a watcher (the settings are resolved again below).
foreach ($name in 'AGENT_QUEUE_CONFIG', 'AGENT_QUEUE_CONFIG_JSON', 'AGENT_QUEUE_CONFIG_JSON_ROOT', 'AGENT_QUEUE_CONFIG_JSON_SHA256', 'AGENT_QUEUE_PROJECT_HOOKS', 'AGENT_QUEUE_FAKE_GITHUB') {
    [Environment]::SetEnvironmentVariable($name, $null)
}
# Statistics are local, including when the engine origin is unreachable.
if ($QueueArguments.Count -and $QueueArguments[0] -ieq '/stats') {
    & (Join-Path $PSScriptRoot 'tools\queue\Show-QueueStats.ps1') -ProjectRoot $projectRoot -Options $QueueArguments
    exit $LASTEXITCODE
}
# The dashboard is local and read-only too: /dashboard starts it if needed and opens it, /dashboard:stop and
# /dashboard:status manage the server. Like /stats it fetches no engine and starts no watcher.
if ($QueueArguments.Count -and $QueueArguments[0] -imatch '^/dashboard(:stop|:status)?$') {
    $dashboardCommand = $Matches[1]
    $dashboardSection = if (Test-Path -LiteralPath (Join-Path $projectRoot '.afkmode/config.yml')) { Get-QueueResolvedSection -ProjectRoot $projectRoot } else { @{} }
    $dashboardSettings = Get-QueueDashboardSettings -Section $dashboardSection
    $dashboardArguments = @{ Port = $dashboardSettings.Port; SharedState = $(if ($env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE } else { Get-QueueDefaultSharedState $dashboardSection }) }
    switch ($dashboardCommand) { ':stop' { $dashboardArguments.Stop = $true } ':status' { $dashboardArguments.Status = $true } default { $dashboardArguments.Open = $true } }
    $global:LASTEXITCODE = 0
    & (Join-Path $PSScriptRoot 'tools\queue\Start-QueueDashboard.ps1') @dashboardArguments
    exit $LASTEXITCODE
}
# This launcher owns the settings of its watcher run: they are resolved once, written to a file of this run
# (<project>\.agent-run\engine\settings-<pid>-<ticks>.json) that every process of the watcher reads, and the
# file is deleted when the launcher ends.
$section = Start-QueueSettingsSession -ProjectRoot $projectRoot
try {
$fetchContext = @{
    Config = $section; User = ''; Auth = $null; Failure = ''
    Repository = [string]$section['Repository']
    # Where the engine is fetched from. Not Repair.EngineRepository, which only says where engine faults are filed.
    EngineRepository = if ($section['Engine']) { [string]$section['Engine']['Repository'] } else { '' }
}
foreach ($arg in $QueueArguments) {
    if ($arg -match '^/github-user:(.*)$') { $fetchContext.User = $Matches[1] }
    if ($arg -match '^/repo:(.+)$') {
        if ($fetchContext.Repository -and $fetchContext.Repository -ine $Matches[1]) { throw 'Repository override conflicts with project binding.' }
        $fetchContext.Repository = $Matches[1]
    }
}
$engineSettings = if ($section.ContainsKey('Engine') -and $section['Engine'] -is [hashtable]) { $section['Engine'] } else { @{} }
$checkoutSetting = if ($engineSettings.ContainsKey('Checkout')) { [Environment]::ExpandEnvironmentVariables([string]$engineSettings['Checkout']) } else { '' }
# queue.Engine.Pin: empty or 'latest' (the default) runs the latest origin/main; a full sha is a troubleshooting override.
$pinSetting = if ($engineSettings.ContainsKey('Pin') -and $null -ne $engineSettings['Pin']) { ([string]$engineSettings['Pin']).Trim() } else { '' }
if ($pinSetting -ieq 'latest') { $pinSetting = '' }
if ($pinSetting -and $pinSetting -cnotmatch '^[0-9a-f]{40}$') { throw "queue.Engine.Pin is '$pinSetting': leave it out (or set it to latest) to run the latest origin/main, or set a full commit sha to run that one." }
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
        $fetch = Invoke-QueueStartupFetch $engineRepo main $fetchContext -Engine
        if ($fetch.Code) { Write-Warning "Pinned engine fetch failed: $($fetch.Err)" }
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

function Get-LatestEngineCommit {
    <# The latest merged engine: origin/main of the checkout, fetched now. When the fetch fails (offline, GitHub
       down) the origin/main this checkout already knows is used, and the fallback is reported. One fetch per launch;
       a running watcher never fetches the engine. #>
    $fetch = Invoke-QueueStartupFetch $engineRepo main $fetchContext -Engine
    $output = $fetch.Err
    $fetchCode = $fetch.Code
    $sha = (& git -C $engineRepo rev-parse -q --verify 'refs/remotes/origin/main^{commit}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $sha) { throw "The engine checkout $engineRepo has no origin/main, and fetching it failed: $(($output | Out-String).Trim())" }
    $note = ''
    if ($fetchCode -ne 0) {
        $line = @($output | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1
        $note = "could not fetch origin/main ($line); using the latest engine this machine already has"
    }
    return [pscustomobject]@{ Sha = ([string]$sha).Trim(); Note = $note }
}

function Get-EngineSubject([string]$Sha) {
    $subject = (& git -C $engineRepo log -1 --format=%s $Sha 2>$null)
    if ($LASTEXITCODE -ne 0) { return '' }
    return [string]$subject
}

function Write-EngineChoice([string]$Sha, [string]$How, [string]$Previous) {
    <# One line at every launch: the engine commit, how it was chosen, and whether it changed since the last good one. #>
    $change = if (-not $Previous) { 'first engine for this project' } elseif ($Previous -eq $Sha) { 'unchanged' } else { "updated from $($Previous.Substring(0, 7))" }
    $subject = Get-EngineSubject $Sha
    Write-Host ("ENGINE: {0} ({1}; {2}){3}" -f $Sha.Substring(0, 7), $How, $change, $(if ($subject) { " - $subject" } else { '' })) -ForegroundColor Cyan
}

function Remove-OldEngineCopies([string[]]$Keep = @(), [string[]]$Failed = @(), [int]$MaxCopies = 2) {
    <# Prunes stale .agent-run\engine\<old-sha> snapshot directories (and failed or incomplete leftovers)
       so engine upgrades do not accumulate old snapshots. Always keeps the active/pinned/last-good SHAs
       and up to MaxCopies most-recently-written valid snapshots. Best-effort: locked folders are skipped. #>
    $keepSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($sha in @($Keep)) { if ($sha) { $null = $keepSet.Add($sha.Trim()) } }
    $failedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($sha in @($Failed)) { if ($sha -and -not $keepSet.Contains($sha.Trim())) { $null = $failedSet.Add($sha.Trim()) } }
    $dirs = @(Get-ChildItem -LiteralPath $copies -Directory -ErrorAction SilentlyContinue)
    $extraValid = @()
    foreach ($dir in $dirs) {
        $name = $dir.Name
        if ($name -match '^[0-9a-f]{40}\.(changed|incomplete)-') {
            try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop } catch { }
            continue
        }
        if ($name -cnotmatch '^[0-9a-f]{40}$') { continue }
        if ($keepSet.Contains($name)) { continue }
        if ($failedSet.Contains($name) -or -not (Test-OwnEngineCopy $dir.FullName)) {
            try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop } catch { }
            continue
        }
        $extraValid += $dir
    }
    $slotsLeft = [Math]::Max(0, $MaxCopies - $keepSet.Count)
    $toDrop = @($extraValid | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip $slotsLeft)
    foreach ($dir in $toDrop) {
        try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop } catch { }
    }
}

$env:AGENT_QUEUE_PROJECT_ROOT = $projectRoot
if (-not $env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE = Get-QueueDefaultSharedState -Section $section }

$goodPath = Join-Path $copies 'last-good'
$currentPath = Join-Path $copies 'current'
$good = Read-Sha $goodPath
$allowStale = $AllowStaleSettings.IsPresent -or @($QueueArguments | Where-Object { $_ -ieq '/allow-stale-settings' }).Count -gt 0
$QueueArguments = @($QueueArguments | Where-Object { $_ -ine '/allow-stale-settings' })   # the engine's own launcher does not know it
$action = @($QueueArguments | Where-Object { $_ -match '^(/|-|--)?(test|smoke|usage|init|stop|pause|resume|raw|dry-run|status|ready|help|tool|set)\b|^[/-]\?$' }).Count -gt 0
$scheduled = @($QueueArguments | Where-Object { $_ -match '^/(at:|until:|for:|keep-awake$)' }).Count -gt 0
# A command about the running watcher (or its slots): it keeps talking to the engine that watcher runs.
# /set:<key>:<value> (live settings) is one: it changes that watcher, never starts one.
$watcherCommand = @($QueueArguments | Where-Object { $_ -match '^(/|-|--)?(stop|pause|resume|status|set)\b' }).Count -gt 0
# /tool:<Name> [arguments]: runs one script of the engine's tools\queue folder for this project, so a project
# reaches every engine command through START_AGENT_QUEUE.cmd without a forwarding script of its own.
$toolName = ''
$toolArguments = @()
if ($QueueArguments.Count -gt 0 -and $QueueArguments[0] -match '^(/|-|--)?tool(:(.*))?$') {
    $toolName = if ($Matches[3]) { $Matches[3] } elseif ($QueueArguments.Count -gt 1) { $QueueArguments[1] } else { '' }
    $toolArguments = @($QueueArguments | Select-Object -Skip $(if ($Matches[3]) { 1 } else { 2 }))
    if ($toolName -notmatch '^[A-Za-z][A-Za-z0-9_.-]*$' -or $toolName -match '\.\.') { throw "/tool needs the name of an engine script, such as /tool:Sync-QueueAccountQuota (got '$toolName')." }
}
function Find-EngineTool([string]$Copy) {
    $folder = Join-Path $Copy 'tools\queue'
    foreach ($name in @($toolName, "$toolName.ps1", "$toolName.cmd")) {
        $path = Join-Path $folder $name
        if ($name -match '\.(ps1|cmd)$' -and (Test-Path -LiteralPath $path -PathType Leaf)) { return $path }
    }
    return ''
}

# A start (not a helper command) refuses settings that are behind the remote: the engine reads this checkout's .afkmode.
if (-not $action) {
    $defaultBranch = if ($section.ContainsKey('DefaultBranch')) { [string]$section['DefaultBranch'] } else { '' }
    $extraPaths = @()
    if ($section.ContainsKey('Project') -and $section['Project'] -is [hashtable] -and $section['Project'].ContainsKey('PromptFile') -and -not [string]::IsNullOrWhiteSpace([string]$section['Project']['PromptFile'])) { $extraPaths += [string]$section['Project']['PromptFile'] }
    Assert-QueueProjectSettingsCurrent -ProjectRoot $projectRoot -Branch $defaultBranch -ExtraPaths $extraPaths -Allow:$allowStale -FetchContext $fetchContext
}

# Which engine: -Pin; else, for a command about the running watcher, the engine it runs; else the latest origin/main
# (fetched now), unless queue.Engine.Pin names a commit (a troubleshooting override).
$current = Read-Sha $currentPath
$toolCopy = ''
if ($toolName -and -not $Pin -and $current) {
    # A tool uses the running watcher's engine when that engine has it; a newer tool comes from the selected engine.
    $toolCopy = Get-EngineCopy $current
    if (-not (Find-EngineTool $toolCopy)) { Write-Host "The running engine $($current.Substring(0, 7)) has no tool '$toolName'; using the selected engine."; $toolCopy = '' }
}
if ($Pin) {
    $wanted = $Pin
    $how = 'pinned by -Pin'
}
elseif (($watcherCommand -and $current) -or $toolCopy) {
    $wanted = $current
    $how = 'the engine of the running watcher'
}
elseif ($pinSetting) {
    $wanted = $pinSetting
    $how = 'pinned by queue.Engine.Pin, a troubleshooting override; remove it to run the latest engine'
}
else {
    $latest = Get-LatestEngineCommit
    $wanted = $latest.Sha
    $how = 'latest origin/main'
    if ($latest.Note) { Write-Host "ENGINE: $($latest.Note)." -ForegroundColor Yellow; $how = 'cached origin/main' }
}
if ($wanted -cnotmatch '^[0-9a-f]{40}$') { throw "-Pin must be a full commit sha (got '$wanted')." }
Write-EngineChoice $wanted $how $good

$failedShas = @()
if ($toolCopy) {
    $toolPath = Find-EngineTool $toolCopy
}
else {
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
    $failedShas += $wanted
    Write-Rollback $wanted $good $why
    $copy = Get-EngineCopy $good
    if (-not (Test-EngineCopy $copy)) { throw "The previous engine $good failed too: the problem is probably the project config, the hooks or this machine." }
    $wanted = $good
}
if ($toolName) { $toolPath = Find-EngineTool $copy }
}

if ($toolName) {
    if (-not $toolPath) { throw "Engine $($wanted.Substring(0, 7)) has no tool '$toolName' in tools\queue." }
    $global:LASTEXITCODE = 0
    if ($toolPath -match '\.cmd$') { & $toolPath @toolArguments }
    else { & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $toolPath @toolArguments }
    exit $LASTEXITCODE
}

while ($true) {
    $started = Join-Path $copies "started-$PID"   # written by the watcher once it owns the checkout, with 'current'
    if (Test-Path -LiteralPath $started) { Remove-Item -LiteralPath $started }
    $env:AGENT_QUEUE_STARTED_FILE = $started
    $clock = [Diagnostics.Stopwatch]::StartNew()
    & (Join-Path $copy 'tools\queue\START_AGENT_QUEUE.cmd') @QueueArguments
    $code = $LASTEXITCODE
    $reached = Test-Path -LiteralPath $started
    $activeSeconds = $clock.Elapsed.TotalSeconds
    if ($scheduled -and $reached) {
        # Waiting for a scheduled start does not count as healthy watcher time.
        $activeSeconds = ([datetime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($started)).TotalSeconds
    }
    if ($reached) { Remove-Item -LiteralPath $started }
    # "Good" needs a watcher that got going and did not die in its first minute (one stopped with Ctrl+C
    # takes this launcher with it, so the watcher records itself after that minute too).
    # A helper command (/status, /stop, /dry-run...) never makes an engine good: only a watcher run does.
    $healthy = $reached -and -not $action -and ($code -eq 0 -or $activeSeconds -ge 60)
    if ($healthy) {
        [IO.File]::WriteAllText($goodPath, $wanted)
        $good = $wanted
    }
    # A runtime retry would re-resolve the window (possibly for tomorrow). Report the error instead.
    if ($scheduled -or $action -or $code -eq 0 -or $healthy -or $usedRollback -or -not $good -or $good -eq $wanted -or $clock.Elapsed.TotalSeconds -ge 60) {
        if (-not $action -and $code -eq 0) { Remove-OldEngineCopies -Keep @($wanted, $good, (Read-Sha $currentPath), $pinSetting) -Failed $failedShas }
        exit $code
    }
    $usedRollback = $true
    $failedShas += $wanted
    Write-Rollback $wanted $good "stopped with exit code $code during startup"
    $copy = Get-EngineCopy $good
    $wanted = $good
}
}
finally { Remove-QueueSettingsFile }
