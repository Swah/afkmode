<#
.SYNOPSIS
  Starts the queue dashboard once per machine, silently, and opens it when asked (-Open).

.DESCRIPTION
  The dashboard (dashboard\server.js, Node.js) shows a board per registered project, with every
  run's complete logs, at http://127.0.0.1:<Port>/ (default: where it last ran, else 8765). README.md, "Dashboard".

  Starting is idempotent: when the dashboard already answers on the port nothing new is started (only an
  older version is replaced), and
  two starts racing for the port leave one server (the other exits). The server runs hidden, with no
  console window, and is not tied to the caller: closing the watcher's window, the page or the server
  never touches a run, and a dashboard failure is only a warning. Nothing opens a browser unless -Open:
  START_AGENT_QUEUE.cmd /dashboard, and a watcher's start with queue.Dashboard.OpenOnStart (the default).

.EXAMPLE
  powershell -NoProfile -File tools\queue\Start-QueueDashboard.ps1 -Open
  Start it if needed, then open the page (START_AGENT_QUEUE.cmd /dashboard).

.EXAMPLE
  powershell -NoProfile -File tools\queue\Start-QueueDashboard.ps1 -Stop
  Stop the dashboard server (START_AGENT_QUEUE.cmd /dashboard:stop). Running tasks are not affected.
#>
[CmdletBinding()]
param(
    # Also open the page in the default browser: /dashboard, and a watcher's start (Dashboard.OpenOnStart).
    [switch]$Open,
    [switch]$Stop,
    [switch]$Status,
    [ValidateRange(0, 65535)][int]$Port = 0,
    # Machine-wide queue state (projects.json, cost receipts). Default: AGENT_QUEUE_SHARED_STATE, else %LOCALAPPDATA%\AgentQueue.
    [string]$SharedState = '',
    # No output unless something fails (the watcher's start).
    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$app = 'afkmode-queue-dashboard'
# VERSION in dashboard\server.js: a running server with a lower one is replaced. Raise both together.
$serverVersion = 14
if (-not $SharedState) { $SharedState = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_SHARED_STATE') }
if (-not $SharedState) {
    $base = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
    if (-not $base) { $base = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'AppData\Local' }
    $SharedState = Join-Path $base 'AgentQueue'
}
$SharedState = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SharedState)
if ($Port -le 0) {
    # No port named: the one this computer's board last ran on, whatever project set it.
    $Port = 8765
    $last = 0
    try { if ([int]::TryParse([IO.File]::ReadAllText((Join-Path $SharedState 'dashboard\port')).Trim(), [ref]$last) -and $last -gt 0 -and $last -le 65535) { $Port = $last } } catch { }
}
$url = "http://127.0.0.1:$Port/"

function Say([string]$Text) { if (-not $Quiet) { Write-Host $Text } }

function Get-DashboardHealth {
    <# The server's health record; $null when nothing listens; 'other' when another program holds the port.
       The listener table first: a refused loopback connection takes Windows about two seconds. #>
    $listening = @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq $Port })
    if ($listening.Count -eq 0) { return $null }
    $request = [Net.HttpWebRequest]::Create("http://127.0.0.1:$Port/api/health")
    $request.Timeout = 3000; $request.ReadWriteTimeout = 3000; $request.Proxy = $null
    $request.AllowAutoRedirect = $false
    $response = $null
    try {
        $response = $request.GetResponse()
        if ($response.ContentLength -lt 1 -or $response.ContentLength -gt 4096) { return 'other' }
        $reader = New-Object IO.StreamReader ($response.GetResponseStream())
        $health = $reader.ReadToEnd() | ConvertFrom-Json
        if ($null -ne $health -and $health.PSObject.Properties['app'] -and [string]$health.app -eq $app) { return $health }
        return 'other'
    }
    catch { return 'other' }
    finally { if ($null -ne $response) { $response.Dispose() } }
}

$health = Get-DashboardHealth

if ($Status) {
    if ($health -is [string]) { Say "Port $Port is used by another program; the dashboard cannot run there." }
    elseif ($null -eq $health) { Say "The dashboard is not running. Start it with START_AGENT_QUEUE.cmd /dashboard." }
    else { Say "The dashboard is running at $url (pid $($health.pid), since $($health.started))." }
    return
}

if ($Stop) {
    if ($null -eq $health -or $health -is [string]) { Say 'The dashboard is not running.'; return }
    if (-not $health.PSObject.Properties['instance'] -or [string]$health.instance -notmatch '\A[0-9a-f-]{36}\z') {
        Write-Warning "The server on port $Port does not support local shutdown."
        exit 1
    }
    $control = Join-Path $SharedState 'dashboard'
    $null = New-Item -ItemType Directory -Force -Path $control
    $requestFile = Join-Path $control "stop-$($health.instance)"
    $null = New-Item -ItemType File -Path $requestFile -Force
    $deadline = (Get-Date).AddSeconds(5)
    do {
        Start-Sleep -Milliseconds 200
        $current = Get-DashboardHealth
        if ($null -eq $current -or ($current -isnot [string] -and $current.instance -ne $health.instance)) {
            Say "Dashboard stopped (pid $($health.pid)). Running tasks are not affected."
            return
        }
    } while ((Get-Date) -lt $deadline)
    Remove-Item -LiteralPath $requestFile -ErrorAction SilentlyContinue
    Write-Warning 'The dashboard did not confirm shutdown. Check that this project uses the same shared state.'
    exit 1
}

if ($health -is [string]) {
    Write-Warning "The queue dashboard cannot start: port $Port on 127.0.0.1 is used by another program. Set queue.Dashboard.Port to a free port."
    exit 1
}
if ($null -ne $health -and [int]$health.version -lt $serverVersion) {
    & $PSCommandPath -Stop -Port $Port -SharedState $SharedState -Quiet
    $health = Get-DashboardHealth
}
if ($null -eq $health) {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) { Write-Warning 'The queue dashboard needs Node.js on PATH; it was not started.'; exit 1 }
    $logDir = Join-Path $SharedState 'dashboard'
    $null = New-Item -ItemType Directory -Force -Path $logDir
    $quote = { param([string]$Text) '"' + $Text.TrimEnd('\') + '"' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $node.Source
    $psi.Arguments = ((& $quote (Join-Path $PSScriptRoot 'dashboard\server.js')), '--port', $Port, '--shared-state', (& $quote $SharedState), '--log', (& $quote (Join-Path $logDir 'server.log'))) -join ' '
    # Hidden and windowless: no console flashes and nothing takes the foreground.
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $psi.WorkingDirectory = $logDir
    # Do not pass provider credentials or Node preload options into the long-lived server.
    foreach ($name in @($psi.EnvironmentVariables.Keys)) {
        if ($name -match '(?i)^(GH_|GITHUB_|GIT_|AGENT_QUEUE_GITHUB|OPENAI|ANTHROPIC|CLAUDE|CODEX|NODE_|GEMINI|GOOGLE_)') { $psi.EnvironmentVariables.Remove($name) }
    }
    $server = [Diagnostics.Process]::Start($psi)
    $deadline = (Get-Date).AddSeconds(8)
    do {
        Start-Sleep -Milliseconds 200
        $health = Get-DashboardHealth
    } while ($null -eq $health -and -not $server.HasExited -and (Get-Date) -lt $deadline)
    if ($null -eq $health -and $server.HasExited -and $server.ExitCode -eq 0) { $health = Get-DashboardHealth }   # another start won the port
    if ($null -eq $health -or $health -is [string]) {
        $why = if ($server.HasExited) { "it exited with code $($server.ExitCode)" } else { 'it did not answer in time' }
        Write-Warning "The queue dashboard did not start ($why). See $(Join-Path $logDir 'server.log')."
        exit 1
    }
    Say "Queue dashboard started at $url (it runs in the background, no window)."
}
else { Say "Queue dashboard already running at $url." }

if ($Open) {
    # The only place the dashboard ever opens a browser: /dashboard, or a watcher's start (Dashboard.OpenOnStart).
    # The server runs either way, so a missing default browser is only a warning.
    # The key in the fragment lets the page act (comment, label, start a thread). A browser never sends a
    # fragment to a server, and the page moves it to its own storage at once. Never print this address.
    $key = ''
    try { $key = ([IO.File]::ReadAllText((Join-Path $SharedState 'dashboard\action-key'))).Trim() } catch { }
    try { Start-Process $(if ($key -match '\A[0-9a-f]{64}\z') { "$url#key=$key" } else { $url }) }
    catch { Write-Warning "Could not open the browser ($($_.Exception.Message)). The dashboard is at $url." }
}
