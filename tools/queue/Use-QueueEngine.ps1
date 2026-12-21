# A project's tools\queue\Use-QueueEngine.ps1, dot-sourced by its shims (QueueEngineShim.ps1 copied under an
# engine script's name) and by its START_AGENT_QUEUE.cmd. Points the shared engine at this checkout as its
# project, the way Launch-AgentQueue.ps1 does, and finds the engine to run:
#   - START_AGENT_QUEUE.cmd always runs Launch-AgentQueue.ps1 of the engine checkout named by
#     queue.Engine.Checkout in `afkmode config` (machine layer): the launcher itself selects and copies the
#     engine, so a launcher fix applies at once and a broken copy is never what starts the queue;
#   - an engine-script shim (Get-QueueEngineDir) runs the script of the pinned copy the running watcher uses
#     (<project>\.agent-run\engine\current) when there is one that this engine made (its engine-snapshot.json
#     names it), otherwise the same script of the checkout.
# There is no sibling-folder search: an unconfigured machine stops with a message.
# A shim resolves the settings afresh with every call; the watcher keeps the settings it started with
# (README.md, "Settings").
# Windows PowerShell 5.1 compatible.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-QueueEngineArgument {
    <# Quotes one argument for CreateProcess (the rules the C runtime parses back; a trailing backslash is doubled). #>
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($char in $Value.ToCharArray()) {
        if ($char -eq [char]92) { $slashes++; continue }
        if ($char -eq '"') { [void]$builder.Append([string][char]92, $slashes * 2 + 1).Append('"') }
        else { [void]$builder.Append([string][char]92, $slashes).Append($char) }
        $slashes = 0
    }
    [void]$builder.Append([string][char]92, $slashes * 2).Append('"')
    return $builder.ToString()
}

function Read-AfkmodeQueueSection {
    param([Parameter(Mandatory)][string]$ProjectRoot)
    $command = Get-Command -Name 'afkmode' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { throw "The 'afkmode' command was not found on PATH; the queue reads its settings from 'afkmode config --json --section queue'. Install it with: uv tool install `"afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core`" (afkmode README, Quick install), then open a new console so PATH is refreshed." }
    # Separate streams, decoded as UTF-8 (afkmode writes UTF-8 whatever the console code page is): a warning on
    # stderr is no part of the JSON, and under Windows PowerShell 5.1 it is no terminating error.
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $command.Source
    $info.Arguments = (@('config', '--json', '--section', 'queue', '--project', $ProjectRoot) | ForEach-Object { ConvertTo-QueueEngineArgument $_ }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    $info.EnvironmentVariables['PYTHONUTF8'] = '1'
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $info
    try {
        $null = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) { try { $process.Kill() } catch { }; throw "'afkmode config' did not finish within 120 s for $ProjectRoot." }
        $outText = $stdout.GetAwaiter().GetResult()
        $errText = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw "'afkmode config' failed for ${ProjectRoot}: $(($errText + ' ' + $outText).Trim())" }
        if ([string]::IsNullOrWhiteSpace($outText)) { throw "'afkmode config --json --section queue' printed nothing for ${ProjectRoot}. $($errText.Trim())" }
        try { return (ConvertFrom-Json -InputObject $outText) }
        catch { throw "'afkmode config --json --section queue' did not print JSON for ${ProjectRoot}: $($_.Exception.Message)" }
    }
    finally { $process.Dispose() }
}

function Initialize-QueueEngineLookup {
    <# Points the engine at this checkout and returns the resolved `queue` settings. #>
    $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    # A worker's leftover overrides never reach the host tools.
    foreach ($name in 'AGENT_QUEUE_CONFIG', 'AGENT_QUEUE_CONFIG_JSON', 'AGENT_QUEUE_CONFIG_JSON_ROOT', 'AGENT_QUEUE_CONFIG_JSON_SHA256', 'AGENT_QUEUE_PROJECT_HOOKS', 'AGENT_QUEUE_FAKE_GITHUB') {
        Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue
    }
    $env:AGENT_QUEUE_PROJECT_ROOT = $projectRoot
    $section = Read-AfkmodeQueueSection -ProjectRoot $projectRoot
    if (-not $env:AGENT_QUEUE_SHARED_STATE) {
        $state = if ($null -ne $section.PSObject.Properties['SharedState'] -and [string]$section.SharedState) { [Environment]::ExpandEnvironmentVariables([string]$section.SharedState) }
        else { Join-Path $env:LOCALAPPDATA 'AgentQueue' }
        $env:AGENT_QUEUE_SHARED_STATE = $state
    }
    return $section
}

function Get-QueueEngineCheckoutRoot {
    <# The `queue` folder of the engine checkout (queue.Engine.Checkout, machine layer). #>
    param([Parameter(Mandatory)]$Section)
    $checkout = ''
    if ($null -ne $Section.PSObject.Properties['Engine'] -and $null -ne $Section.Engine.PSObject.Properties['Checkout']) {
        $checkout = [Environment]::ExpandEnvironmentVariables([string]$Section.Engine.Checkout)
    }
    $configDir = if ($env:AFKMODE_CONFIG_DIR) { $env:AFKMODE_CONFIG_DIR } else { Join-Path $env:APPDATA 'afkmode' }
    $machineFile = Join-Path $configDir 'machine.yml'
    if ([string]::IsNullOrWhiteSpace($checkout)) {
        $example = '<folder of this machine''s clone of the afkmode repository>'
        # A clone of afkmode running its own queue is itself an engine checkout: name it as the example.
        if ($env:AGENT_QUEUE_PROJECT_ROOT -and (Test-Path -LiteralPath (Join-Path $env:AGENT_QUEUE_PROJECT_ROOT 'queue\Launch-AgentQueue.ps1'))) { $example = $env:AGENT_QUEUE_PROJECT_ROOT }
        throw "queue.Engine.Checkout is not set. Add it to $machineFile (create the file if it is missing):`n  queue:`n    Engine:`n      Checkout: $example`nThen check it with: afkmode config --explain"
    }
    if (-not (Test-Path -LiteralPath $checkout -PathType Container)) { throw "queue.Engine.Checkout is '$checkout', which does not exist. Clone the afkmode repository there, or point Checkout at an existing clone (in $machineFile; 'afkmode config --explain' shows which file set it)." }
    $engine = Join-Path $checkout 'queue'
    if (-not (Test-Path -LiteralPath (Join-Path $engine 'Launch-AgentQueue.ps1') -PathType Leaf)) { throw "queue.Engine.Checkout is '$checkout', which is not a clone of the afkmode repository: $engine\Launch-AgentQueue.ps1 is missing. Point Checkout at the clone's root folder (in $machineFile)." }
    return (Resolve-Path -LiteralPath $engine).Path
}

function Get-QueueEngineRootFolder {
    <# What START_AGENT_QUEUE.cmd runs: the checkout's launcher, never a copy. #>
    return (Get-QueueEngineCheckoutRoot -Section (Initialize-QueueEngineLookup))
}

function Get-QueuePinnedEngineCopy {
    <# The copy the running watcher uses, when there is one this engine made: its engine-snapshot.json carries the
       engine's identity. A leftover copy of another engine in the same folder is ignored. #>
    param([Parameter(Mandatory)][string]$ProjectRoot)
    $copies = Join-Path $ProjectRoot '.agent-run\engine'
    $currentPath = Join-Path $copies 'current'
    if (-not (Test-Path -LiteralPath $currentPath)) { return '' }
    $sha = [IO.File]::ReadAllText($currentPath).Trim()
    if ($sha -cnotmatch '^[0-9a-f]{40}$') { return '' }
    $pinned = Join-Path $copies $sha
    $recordPath = Join-Path $pinned 'engine-snapshot.json'
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf) -or -not (Test-Path -LiteralPath (Join-Path $pinned 'tools\queue') -PathType Container)) { return '' }
    try { $record = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json } catch { return '' }
    if ($null -eq $record.PSObject.Properties['source'] -or [string]$record.source -cne 'afkmode/queue') { return '' }
    return $pinned
}

function Get-QueueEngineDir {
    <# The tools\queue folder an engine-script shim runs: the pinned copy of the running watcher, else the checkout. #>
    $section = Initialize-QueueEngineLookup
    $pinned = Get-QueuePinnedEngineCopy -ProjectRoot $env:AGENT_QUEUE_PROJECT_ROOT
    if ($pinned) { return (Join-Path $pinned 'tools\queue') }
    return (Join-Path (Get-QueueEngineCheckoutRoot -Section $section) 'tools\queue')
}
