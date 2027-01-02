Set-StrictMode -Version Latest

# Opt-in, host-owned headless browser for one task (docs/browser-broker.md). A worker in Codex's unelevated
# Windows sandbox cannot start Chromium (it cannot open a named pipe it created, and Chromium's Mojo channel
# needs exactly that), so the host starts browser-broker.js from this engine copy, never from the worktree,
# with a scrubbed environment, and the worker drives it through browser-client.js and files. Off unless
# queue.BrowserBroker.Enabled is true; a project that does not opt in runs exactly as before.
#
# Lifetime: started after the claim, before the first worker round; stopped when the task ends (done,
# blocked, released, failed, interrupted), by a stop file and then by its own run marker. It also exits
# when this host process is gone, after IdleMinutes without a request (the browser only) and after
# LifetimeMinutes. A crash leftover carries this checkout's marker, so the next task's stale sweep stops it.

$script:QueueBrowserProtocol = 'afkmode.browser/1'
$script:QueueBrowserEnvNames = @('AGENT_QUEUE_BROWSER_REQUESTS', 'AGENT_QUEUE_BROWSER_RESPONSES', 'AGENT_QUEUE_BROWSER_RUN',
    'AGENT_QUEUE_BROWSER_SESSION', 'AGENT_QUEUE_BROWSER_CLIENT', 'AGENT_QUEUE_BROWSER_PROTOCOL', 'AGENT_QUEUE_BROWSER_DELIVERY',
    'AGENT_QUEUE_BROWSER_EXPORT_MINUTES')
# The broker gets only what Windows, Node and the browser need: no token, key or account variable of the host.
$script:QueueBrowserInheritedEnv = @('SystemRoot', 'windir', 'SystemDrive', 'ComSpec', 'PATHEXT', 'PATH', 'OS',
    'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_IDENTIFIER', 'USERNAME', 'USERDOMAIN', 'USERPROFILE',
    'HOMEDRIVE', 'HOMEPATH', 'APPDATA', 'LOCALAPPDATA', 'ProgramData', 'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432',
    'CommonProgramFiles', 'CommonProgramFiles(x86)', 'CommonProgramW6432', 'PUBLIC', 'ALLUSERSPROFILE')

function Remove-QueueBrowserFolder {
    <# Deletes a folder a worker may have written into without ever following a link: a junction or symbolic
       link (the folder itself or anything in it) is removed as a link, its target untouched. Windows
       PowerShell 5.1's Remove-Item -Recurse can descend into a junction, so it is not used here. #>
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    $isLink = [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    if (-not $item.PSIsContainer) { [IO.File]::Delete($item.FullName); return }
    if (-not $isLink) {
        foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue)) { Remove-QueueBrowserFolder -Path $child.FullName }
    }
    # Non-recursive: removes an empty folder, or a junction or directory link itself.
    [IO.Directory]::Delete($item.FullName, $false)
}

function Get-QueueBrowserChannelRoot {
    <# <worktree>\.agent-run\browser, emptied: the worker may have left anything there, links included. The
       worktree's .agent-run is the host's; a link in its place is refused rather than followed. #>
    param([Parameter(Mandatory)][string]$Work)
    $runDir = Join-Path $Work '.agent-run'
    $item = Get-Item -LiteralPath $runDir -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "The worktree's .agent-run is a link; refusing to use it for the browser channel: $runDir" }
    $root = Join-Path $runDir 'browser'
    Remove-QueueBrowserFolder -Path $root
    return $root
}

function Get-QueueBrowserBrokerSettings {
    <# queue.BrowserBroker, validated, or $null when the project has not opted in. Throws on a setting that
       would weaken the boundary, so a misconfiguration stops the task before any worker starts. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Work, [string]$Checkout = '')
    $section = Get-QueueConfigValue -Config $Config -Name 'BrowserBroker' -Default $null
    if ($section -isnot [System.Collections.IDictionary] -or [string]$section['Enabled'] -ne 'True') { return $null }
    $value = { param($name, $default) if ($section.Contains($name) -and $null -ne $section[$name] -and [string]$section[$name] -ne '') { $section[$name] } else { $default } }
    # These messages can reach the issue as a host error, so they name the setting, never a local path.
    $browser = [string](& $value 'Browser' '')
    if (-not $browser -or -not [IO.Path]::IsPathRooted($browser)) { throw 'queue.BrowserBroker.Browser must be the absolute path of the approved browser (machine.yml).' }
    $browser = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($browser))
    if (-not (Test-Path -LiteralPath $browser -PathType Leaf)) { throw 'queue.BrowserBroker.Browser (machine.yml) names a file that does not exist on this machine.' }
    if ([IO.Path]::GetFileName($browser) -notmatch '^(chrome|msedge|chrome-headless-shell)\.exe$') { throw "queue.BrowserBroker.Browser must be chrome.exe, msedge.exe or chrome-headless-shell.exe, not $([IO.Path]::GetFileName($browser))." }
    # Every task's worktree, not only this one: they may live outside the host checkout (WorktreesRoot).
    $worktrees = if ($Checkout) { Get-QueueWorktreesRoot -RepoRoot $Checkout } else { '' }
    foreach ($root in @($Work, $Checkout, $worktrees) | Where-Object { $_ }) {
        $full = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
        if ($browser.StartsWith($full, [StringComparison]::OrdinalIgnoreCase)) { throw 'queue.BrowserBroker.Browser must be outside the project checkout and its worktrees.' }
    }
    $sha = ([string](& $value 'BrowserSha256' '')).ToLowerInvariant()
    if ($sha -and $sha -notmatch '^[0-9a-f]{64}$') { throw 'queue.BrowserBroker.BrowserSha256 must be 64 hex digits or empty.' }
    $export = ([string](& $value 'ExportRoot' '')).Replace('\', '/').Trim('/')
    if (-not $export -or [IO.Path]::IsPathRooted($export) -or $export -match '(^|/)\.\.?(/|$)' -or $export -match '(^|/)\.' -or $export -match '[:*?"<>|]') {
        throw 'queue.BrowserBroker.ExportRoot must be a project-relative folder (for example build/web), without ./ or .. or a hidden folder.'
    }
    $limits = [ordered]@{}
    foreach ($pair in @(@('IdleMinutes', 'idleMinutes', 15), @('LifetimeMinutes', 'lifetimeMinutes', 360), @('StartSeconds', 'startSeconds', 45),
            @('MaxScreenshots', 'maxScreenshots', 400), @('MaxFileMegabytes', 'maxFileMegabytes', 512))) {
        $n = 0
        if (-not [int]::TryParse([string](& $value $pair[0] $pair[2]), [ref]$n) -or $n -lt 1) { throw "queue.BrowserBroker.$($pair[0]) must be a positive whole number." }
        $limits[$pair[1]] = $n
    }
    return [pscustomobject]@{ Browser = $browser; BrowserSha256 = $sha; ExportRoot = $export; Limits = $limits
        Export = (Get-QueueBrowserExportSpec -Section $section -Work $Work) }
}

function Get-QueueBrowserExportSpec {
    <# queue.BrowserBroker.ExportCommand / ExportArguments / ExportTimeoutMinutes: the export the broker runs on
       the host when the worker asks (operation export), or $null when the project names none. Resolved and
       checked like a gate (Invoke-QueueGate): a worktree-relative file or a program on PATH, a .ps1 through
       Windows PowerShell, the project's refused gate commands and the headless-Godot rule applied before any
       process exists. Messages name the setting, never a local path. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Section, [Parameter(Mandatory)][string]$Work)
    $command = if ($Section.Contains('ExportCommand')) { ([string]$Section['ExportCommand']).Trim() } else { '' }
    if (-not $command) { return $null }
    $arguments = @(if ($Section.Contains('ExportArguments') -and $null -ne $Section['ExportArguments']) { @($Section['ExportArguments']) | ForEach-Object { [string]$_ } })
    $minutes = 10
    if ($Section.Contains('ExportTimeoutMinutes') -and [string]$Section['ExportTimeoutMinutes'] -ne '') {
        if (-not [int]::TryParse([string]$Section['ExportTimeoutMinutes'], [ref]$minutes) -or $minutes -lt 1 -or $minutes -gt 120) { throw 'queue.BrowserBroker.ExportTimeoutMinutes must be a whole number 1..120.' }
    }
    $program = $command
    if (-not [IO.Path]::IsPathRooted($program)) {
        $candidate = Join-Path $Work $program
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $program = [IO.Path]::GetFullPath($candidate) }
        else {
            $found = Get-Command $program -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -eq $found) { throw 'queue.BrowserBroker.ExportCommand names a program that is neither in the project nor on PATH.' }
            $program = $found.Source
        }
    }
    elseif (-not (Test-Path -LiteralPath $program -PathType Leaf)) { throw 'queue.BrowserBroker.ExportCommand names a file that does not exist on this machine.' }
    if ($program -match '(?i)\.(cmd|bat)$') { throw 'queue.BrowserBroker.ExportCommand must be a program or a .ps1 script, not a .cmd or .bat file.' }
    # The same refusals as a gate, on the configured command (before a .ps1 is wrapped).
    Assert-QueueGateCommandAllowed -Command $program -Arguments $arguments
    Assert-QueueGodotLaunch -Command $program -Arguments $arguments
    if ($program -match '(?i)\.ps1$') {
        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $program) + $arguments
        $program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $environment = [ordered]@{}
    foreach ($name in @($script:QueueProject.GateEnvironment.Keys)) { $environment[[string]$name] = [string]$script:QueueProject.GateEnvironment[$name] }
    return [pscustomobject]@{ Command = $program; Arguments = $arguments; TimeoutMinutes = $minutes; Environment = $environment }
}

function Get-QueueBrowserBrokerEnvironment {
    <# The broker's whole environment: the allow-listed host variables, a private TEMP, its marker and token. #>
    param([Parameter(Mandatory)][string]$TempDir, [Parameter(Mandatory)][string]$Marker, [Parameter(Mandatory)][string]$Token)
    $envs = [ordered]@{}
    foreach ($name in $script:QueueBrowserInheritedEnv) {
        $v = [Environment]::GetEnvironmentVariable($name)
        if ($null -ne $v -and $v -ne '') { $envs[$name] = $v }
    }
    $envs['TEMP'] = $TempDir
    $envs['TMP'] = $TempDir
    $envs[$script:QueueRunMarkerName] = $Marker
    $envs['AGENT_QUEUE_BROWSER_SESSION'] = $Token
    return $envs
}

function Start-QueueBrowserBroker {
    <# Starts the broker for one task and exports the worker's AGENT_QUEUE_BROWSER_* variables. Returns the
       broker record, or $null when the project has not opted in. Throws when it is enabled but cannot start:
       the worker would otherwise be told about a browser that is not there.
       -WorktreeDelivery: for a runtime whose sandbox cannot read outside its worktree (Antigravity), the broker
       also writes each answer and screenshot into <worktree>\.agent-run\browser, and the worker gets a copy of
       the client there (with channel.json) instead of the engine's. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Work,
        [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId, [string]$Checkout = '', [string]$ProcessLog = '',
        [switch]$WorktreeDelivery)
    $settings = Get-QueueBrowserBrokerSettings -Config $Config -Work $Work -Checkout $Checkout
    if ($null -eq $settings) { return $null }
    $node = (Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $script = Join-Path $PSScriptRoot 'browser-broker.js'
    $client = Join-Path $PSScriptRoot 'browser-client.js'
    $Work = [IO.Path]::GetFullPath($Work).TrimEnd('\')
    $stateDir = Join-Path (Join-Path $StateRoot 'browser') ('{0}-{1}' -f $IssueNumber, $RunId)
    Remove-QueueBrowserFolder -Path $stateDir
    $tempDir = Join-Path $stateDir 'temp'
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    # The worker's side of the channel: a plain folder of its own worktree (git-ignored .agent-run), so no
    # sandbox needs a new writable root. The broker only reads it; it never writes where the worker can.
    $channel = Get-QueueBrowserChannelRoot -Work $Work
    $requests = Join-Path $channel 'requests'
    $bytes = [byte[]]::new(32)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    $brokerRun = "$RunId.browser"
    $marker = New-QueueRunMarker -RunId $brokerRun -Role 'browser-broker' -Checkout $Work
    $settingsPath = Join-Path $stateDir 'settings.json'
    $brokerSettings = [ordered]@{
        runId = $RunId; worktree = $Work; exportRoot = (Join-Path $Work $settings.ExportRoot.Replace('/', '\')); requestsDir = $requests
        stateDir = $stateDir; browser = $settings.Browser; browserSha256 = $settings.BrowserSha256; hostPid = $PID; limits = $settings.Limits
        worktreeDelivery = [bool]$WorktreeDelivery
    }
    if ($settings.Export) {
        $brokerSettings['export'] = [ordered]@{ command = $settings.Export.Command; args = @($settings.Export.Arguments)
            timeoutMinutes = $settings.Export.TimeoutMinutes; env = $settings.Export.Environment }
    }
    [IO.File]::WriteAllText($settingsPath, ($brokerSettings | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $node
    $psi.Arguments = (@($script, '--settings', $settingsPath) | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' '
    $psi.WorkingDirectory = $stateDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables.Clear()
    foreach ($entry in (Get-QueueBrowserBrokerEnvironment -TempDir $tempDir -Marker $marker -Token $token).GetEnumerator()) { $psi.EnvironmentVariables[$entry.Key] = [string]$entry.Value }
    $process = [Diagnostics.Process]::Start($psi)
    $readyPath = Join-Path $stateDir 'ready.json'
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Test-Path -LiteralPath $readyPath) -and -not $process.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path -LiteralPath $readyPath)) {
        $detail = ''
        $why = if ($process.HasExited) { $detail = $process.StandardError.ReadToEnd().Trim(); "it exited with code $($process.ExitCode)" } else { 'it did not report ready within 20 s' }
        try { if (-not $process.HasExited) { $process.Kill() } } catch { }
        try { $null = Invoke-QueueProcessSweep -ExactMarker $marker -LogPath $ProcessLog -Phase 'browser broker, failed start' -Quiet } catch { }
        Remove-QueueBrowserFolder -Path (Split-Path -Parent $requests)
        # The full diagnostic stays on this machine (console, process log, broker.log); the error, which can
        # reach the issue, names no local path.
        $local = "The headless browser broker did not start ($why): $detail Log: $(Join-Path $stateDir 'broker.log')"
        Write-Warning $local
        if ($ProcessLog) { try { Add-Content -LiteralPath $ProcessLog -Encoding UTF8 -Value ('{0} {1}' -f (Get-Date).ToString('o'), $local) } catch { } }
        $reason = ($detail -split "`r?`n" | Where-Object { $_ -match '^browser-broker: ' } | Select-Object -First 1) -replace '^browser-broker: ', ''
        if ($reason -match '[A-Za-z]:\\|\\\\') { $reason = '' }
        throw ("The headless browser broker did not start ($why){0}. Its log is browser\{1}-{2}\broker.log in the queue state folder." -f $(if ($reason) { ": $reason" } else { '' }), $IssueNumber, $RunId)
    }
    $ready = Get-Content -Raw -LiteralPath $readyPath | ConvertFrom-Json
    $responses = [string]$ready.responses
    $screenshots = [string]$ready.screenshots
    $exportMinutes = if ($settings.Export) { [int]$settings.Export.TimeoutMinutes } else { 0 }
    if ($WorktreeDelivery) {
        # Everything the worker needs inside its worktree: the answers (written there by the broker), the
        # client, and its settings for a terminal that does not pass the variables through. The worker may
        # change these copies; they only ever act for its own run. The engine's client stays the host's.
        $responses = [string]$ready.worktree_responses
        $screenshots = [string]$ready.worktree_screenshots
        $workerClient = Join-Path $channel 'browser-client.js'
        $channelFile = Join-Path $channel 'channel.json'
        $channelJson = [ordered]@{ protocol = $script:QueueBrowserProtocol; requests = $requests; responses = $responses; run = $RunId
            session = $token; export_minutes = $exportMinutes } | ConvertTo-Json
        foreach ($pair in @(@($workerClient, [IO.File]::ReadAllText($client)), @($channelFile, $channelJson))) {
            $stream = [IO.File]::Open($pair[0], [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try { $data = [Text.UTF8Encoding]::new($false).GetBytes([string]$pair[1]); $stream.Write($data, 0, $data.Length) } finally { $stream.Dispose() }
        }
        $client = $workerClient
    }
    $env:AGENT_QUEUE_BROWSER_REQUESTS = $requests
    $env:AGENT_QUEUE_BROWSER_RESPONSES = $responses
    $env:AGENT_QUEUE_BROWSER_RUN = $RunId
    $env:AGENT_QUEUE_BROWSER_SESSION = $token
    $env:AGENT_QUEUE_BROWSER_CLIENT = $client
    $env:AGENT_QUEUE_BROWSER_PROTOCOL = $script:QueueBrowserProtocol
    $env:AGENT_QUEUE_BROWSER_DELIVERY = $(if ($WorktreeDelivery) { 'worktree' } else { 'host' })
    $env:AGENT_QUEUE_BROWSER_EXPORT_MINUTES = $(if ($exportMinutes) { [string]$exportMinutes } else { $null })
    $record = [pscustomobject]@{ Process = $process; Pid = $process.Id; Marker = $marker; StateDir = $stateDir; Requests = $requests
        Responses = $responses; Screenshots = $screenshots; Origin = [string]$ready.origin; Client = $client
        ExportRoot = $settings.ExportRoot; Browser = $settings.Browser; ProcessLog = $ProcessLog; Work = $Work
        Delivery = $(if ($WorktreeDelivery) { 'worktree' } else { 'host' }); ExportMinutes = $exportMinutes }
    if ($ProcessLog) {
        try { Add-Content -LiteralPath $ProcessLog -Encoding UTF8 -Value ('{0} browser broker started: pid {1}, {2}, export {3}, browser {4}, delivery {5}, host export {6}' -f (Get-Date).ToString('o'), $process.Id, $record.Origin, $settings.ExportRoot, $settings.Browser, $record.Delivery, $(if ($settings.Export) { "$($settings.Export.TimeoutMinutes) min" } else { 'none' })) } catch { }
    }
    return $record
}

function Stop-QueueBrowserBroker {
    <# Stops one task's broker: a stop file first (it closes the browser and removes its profile and the
       requests folder), then whatever still carries exactly its marker. Never another run's processes. #>
    param($Broker, [string]$Phase = 'task end')
    foreach ($name in $script:QueueBrowserEnvNames) { Set-QueueEnvironmentValue -Name $name -Value $null }
    if ($null -eq $Broker) { return }
    try {
        [IO.File]::WriteAllText((Join-Path $Broker.StateDir 'stop'), (Get-Date).ToString('o'))
        if (-not $Broker.Process.WaitForExit(15000)) { Write-Warning 'The headless browser broker did not stop within 15 s; stopping its processes.' }
    }
    catch { Write-Warning "Could not ask the headless browser broker to stop: $($_.Exception.Message)" }
    try { $null = Invoke-QueueProcessSweep -ExactMarker $Broker.Marker -LogPath $Broker.ProcessLog -Phase "browser broker, $Phase" -Quiet }
    catch { Write-Warning "Could not clean up the headless browser broker: $($_.Exception.Message)" }
    try { $Broker.Process.Dispose() } catch { }
    # The profile and temp folders are the broker's own; screenshots and the log stay with the run's state.
    foreach ($dir in @(Get-ChildItem -LiteralPath $Broker.StateDir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'profile-*' -or $_.Name -eq 'temp' })) {
        try { Remove-QueueBrowserFolder -Path $dir.FullName } catch { Write-Warning "Could not remove $($dir.FullName): $($_.Exception.Message)" }
    }
    # The worker's request files, when the broker could not remove them itself (it was killed).
    try { $null = Get-QueueBrowserChannelRoot -Work $Broker.Work } catch { Write-Warning "Could not remove the browser requests folder: $($_.Exception.Message)" }
}

function Get-QueueBrowserPacketSection {
    <# What the task packet tells the worker about its browser. #>
    param($Broker)
    if ($null -eq $Broker) { return '' }
    $c = $Broker.Client
    $worktree = [string]$Broker.Delivery -eq 'worktree'
    $build = if ($Broker.ExportMinutes) { "``export`` asks the host to build it for you (the project's configured export, run outside your sandbox, at most $($Broker.ExportMinutes) min; it answers with success, duration and the last log lines). Run it after each change you want to see, then ``start`` to reload" }
        else { 'Build or export into that folder first' }
    $shots = if ($worktree) { "``screenshot --name <name>``: PNG of the page, written into ``.agent-run/browser/screenshots/`` (the answer's ``path``; a repeated name gets a numbered file). Your sandbox cannot reach the review evidence folder, so ``--evidence`` reports ``evidence_error``: copy a screenshot you want the owner to see into ``.agent-scratch/<task>/`` and list it under ``evidence``." }
        else { "``screenshot --name <name> [--evidence]``: PNG of the page; ``--evidence`` also copies it into your review evidence folder." }
    $channel = if ($worktree) { 'The client writes its requests into ``.agent-run/browser/requests`` and reads the answers the host writes into ``.agent-run/browser/responses``: use ``.agent-run/browser/`` only through the client' }
        else { 'The client writes its requests into ``.agent-run/browser/requests``: that is the one place in ``.agent-run/`` it may write, and only through the client' }
    return @"

## Headless browser (host broker)

This project lets you validate its web export in a headless browser that the queue host runs for you. Do not start a browser yourself: drive this one with ``node "$c" <operation>`` (also in ``AGENT_QUEUE_BROWSER_CLIENT``). It serves only ``$($Broker.ExportRoot)/`` of your worktree, from a private loopback origin that cannot reach the network or other local services. $build.

- ``start [--page index.html?query] [--width 1280] [--height 720] [--touch]``: opens (or reloads) a page of the export and reports whether WebGL2 is available. ``status``: browser state, page title, recent console lines, message boxes the page opened (the host closes them), refused requests, WebGL2 renderer.
- $shots
- ``pointer --action click|double_click|down|up|move|drag|wheel --x X --y Y [--to-x --to-y]``, ``key --key <key> [--action press|down|up] [--hold-ms N]``, ``text --text <text>``, ``touch --action tap|start|move|end|swipe --x X --y Y`` (needs ``start --touch``), ``resize --width W --height H``, ``wait --ms N``, ``close``$(if ($Broker.ExportMinutes) { ', ``export``' }).

It prints one JSON answer (exit 0 ok, 1 refused, 2 unavailable). There is no script evaluation, no other URL and no file access. "helper ready" means the broker runs; a screenshot shows whether your page actually renders. The browser closes after an idle period and when the run ends; ``start`` opens it again. $channel. Protocol and limits: ``docs/browser-broker.md`` in the afkmode repository.
"@
}
