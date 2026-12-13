. (Join-Path $PSScriptRoot '..\queue\AgentQueue.Config.ps1')

function Get-WorkerAccounts {
    <# The accounts of the queue configuration (`Accounts`, in fallback order) for the command-line tools here.
       The project is AGENT_QUEUE_PROJECT_ROOT, else the current folder. Nothing is built in. #>
    param([switch]$IncludeDisabled)

    $projectRoot = if ($env:AGENT_QUEUE_PROJECT_ROOT) { $env:AGENT_QUEUE_PROJECT_ROOT } else { (Get-Location).Path }
    $section = Get-QueueResolvedSection -ProjectRoot $projectRoot
    if (-not $section.ContainsKey('Accounts')) { return }
    foreach ($entry in @($section['Accounts'])) {
        $disabled = $entry.ContainsKey('Disabled') -and [bool]$entry.Disabled
        if ($disabled -and -not $IncludeDisabled) { continue }
        $accountHome = [string]$entry.Home
        if ($accountHome.StartsWith('~')) { $accountHome = Join-Path $env:USERPROFILE $accountHome.Substring(1).TrimStart('\', '/') }
        [pscustomobject]@{
            Provider = [string]$entry.Provider
            Name = [string]$entry.Name
            Home = $accountHome.Replace('%USERPROFILE%', $env:USERPROFILE)
            WindowsSandbox = $(if ($entry.ContainsKey('WindowsSandbox')) { [string]$entry.WindowsSandbox } else { 'unelevated' })
            WeeklyUsageTargetPercent = Get-QueueWeeklyUsageTarget -Entry $entry
            Notes = $(if ($entry.ContainsKey('Notes')) { [string]$entry.Notes } else { '' })
            Disabled = $disabled
        }
    }
}

function Resolve-WorkerAccount {
    param([string]$Key)

    foreach ($entry in Get-WorkerAccounts) {
        if ("$($entry.Provider):$($entry.Name)" -eq $Key) { return $entry }
    }
    throw "Unknown or disabled account '$Key'. Accounts come from the queue.Accounts setting of the afkmode configuration."
}

function Get-UsageReadDisableMcpServers {
    <# The queue setting UsageReadDisableMcpServers: names of tool servers (beyond those the account's own
       config.toml lists) to switch off while usage is read. Empty by default. #>
    $projectRoot = if ($env:AGENT_QUEUE_PROJECT_ROOT) { $env:AGENT_QUEUE_PROJECT_ROOT } else { (Get-Location).Path }
    $section = Get-QueueResolvedSection -ProjectRoot $projectRoot
    if ($section.ContainsKey('UsageReadDisableMcpServers') -and $null -ne $section['UsageReadDisableMcpServers']) { return @($section['UsageReadDisableMcpServers'] | ForEach-Object { [string]$_ }) }
    return @()
}

function Get-CodexMcpDisableArguments {
    <# `-c mcp_servers.<name>.enabled=false` for each name, so a usage read starts no tool servers. The names
       come from the account's own config.toml (Get-CodexMcpNames) and the caller. #>
    param([string[]]$AdditionalNames)

    $names = @($AdditionalNames)
    foreach ($name in ($names | Where-Object { $_ -match '^[-A-Za-z0-9_]+$' } | Sort-Object -CaseSensitive -Unique)) {
        '-c'
        "mcp_servers.$name.enabled=false"
    }
}

function Get-CodexMcpNames {
    param([string]$HomePath)

    $config = Join-Path $HomePath 'config.toml'
    if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { return }
    foreach ($line in Get-Content -LiteralPath $config -Encoding UTF8) {
        if ($line -cmatch '^\s*\[\s*mcp_servers\s*\.\s*(?:"([-\w]+)"|''([-\w]+)''|([-\w]+))\s*(?:[.\]])') {
            foreach ($capture in 1..3) {
                if ($Matches.ContainsKey($capture)) { $Matches[$capture] }
            }
        }
    }
}

function Resolve-WorkerCli {
    param([ValidateSet('codex', 'claude')][string]$Provider)

    $command = Get-Command "$Provider.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { throw "The native $Provider.exe CLI was not found on PATH." }
    return $command.Source
}
