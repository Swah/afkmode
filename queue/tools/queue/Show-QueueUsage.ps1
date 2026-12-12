[CmdletBinding()]
param(
    # Also print the raw provider reply (Codex rate-limit JSON; Claude /usage text). Use it when an
    # account is "ranked blind" and the parser needs to be checked against what the CLI really says.
    [switch]$Raw,
    # Only this account (name or provider:name).
    [string]$Account = ''
)

# Prints each configured Claude/Codex account's real usage windows, as the queue's ranking sees them.
# Read-only: neither CLI starts a model turn.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')

$repoRoot = Get-QueueRepoRoot
$config = Get-QueueConfig -RepoRoot $repoRoot
foreach ($entry in @(Get-QueueAccounts -Config $config)) {
    if ($entry.Provider -notin @('claude', 'codex')) { continue }
    if ($Account -and $entry.Name -ne $Account -and $entry.Key -ne $Account) { continue }
    Write-Host ''
    if (Test-QueueApiAccount $entry) {
        # Included API credits that renew monthly, not rolling subscription windows.
        Write-Host ("== {0}  API credits, not a subscription  (home: {1})" -f $entry.Key, $entry.Home)
        foreach ($line in @(Format-QueueApiStatus -Status (Get-QueueApiStatus -Account $entry))) { Write-Host $line }
        continue
    }
    Write-Host ("== {0}  (home: {1})" -f $entry.Key, $entry.Home)
    if (-not (Test-Path -LiteralPath $entry.Home)) { Write-Host '   home directory does not exist'; continue }
    try {
        if ($Raw) {
            if ($entry.Provider -eq 'codex') {
                $client = Start-CodexRateLimitAppServerClient -CodexPath (Get-CodexRateLimitExecutable) -CodexHome $entry.Home -WorkingDirectory $repoRoot -TimeoutSeconds 30
                try {
                    $reply = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'account/rateLimits/read'
                    Write-Host '   raw account/rateLimits/read reply:'
                    Write-Host ($reply | ConvertTo-Json -Depth 20)
                }
                finally { Stop-CodexRateLimitAppServerClient -Client $client }
            }
            else {
                Write-Host '   raw claude /usage text:'
                Write-Host (Invoke-ClaudeRateLimitUsageText -ClaudePath (Get-ClaudeRateLimitExecutable) -ClaudeConfigDir $entry.Home -TimeoutSeconds 60)
            }
        }
        $windows = if ($entry.Provider -eq 'claude') {
            Get-ClaudeUsageWindows -ClaudeConfigDir $entry.Home -TimeoutSeconds 60
        }
        else {
            Get-CodexRateLimitWindows -CodexPath (Get-CodexRateLimitExecutable) -CodexHome $entry.Home -WorkingDirectory $repoRoot -TimeoutSeconds 30
        }
        if ($windows.PSObject.Properties.Name -contains 'Source') { Write-Host ("   source   {0}" -f $windows.Source) }
        if ($windows.PSObject.Properties.Name -contains 'Note') { Write-Host ("   note     {0}" -f $windows.Note) }
        foreach ($name in @('FiveHour', 'Weekly')) {
            $window = $windows.$name
            if ($null -eq $window) { Write-Host ("   {0,-8} not found in the reply" -f $name); continue }
            $reset = if ($null -eq $window.ResetsAt) { 'reset unknown' } else { 'resets ' + [DateTimeOffset]::FromUnixTimeSeconds([long]$window.ResetsAt).LocalDateTime.ToString('ddd HH:mm') }
            Write-Host ("   {0,-8} {1}% used, {2}" -f $name, $window.UsedPercent, $reset)
        }
    }
    catch { Write-Host ("   ERROR: {0}" -f $_.Exception.Message) }
}
