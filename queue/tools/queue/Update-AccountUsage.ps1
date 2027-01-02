#Requires -Version 7
[CmdletBinding()]
param()

# Reads the usage of every account the board lists, all at once, into the queue's shared usage cache: the
# "Refresh usage" button of the board's Usage window. It covers the queue's subscriptions, PingAccounts and both
# Antigravity pools. It sends no model request, opens no sign-in and redeems no banked reset. A quota cooldown
# that the new reading contradicts ends, as in the watcher's own rechecks. Writes one JSON array of the accounts
# that could not be read to stdout: [{ "account": "provider:name", "problem": "..." }].

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Process.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Slots.ps1')

$root = Get-QueueRepoRoot
$config = Get-QueueConfig -RepoRoot $root
# The same machine-wide state the watchers use (Launch-AgentQueue.ps1 sets it the same way).
if (-not $env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE = Get-QueueDefaultSharedState -Section $config }
$runRoot = Get-QueueRunRoot -RepoRoot $root
$cache = Read-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot $runRoot) 'usage-cache.json')
$inFlight = Get-QueueInFlightAccounts -StateRoot $runRoot

$queueAccounts = @(Get-QueueAccounts -Config $config)
$extra = @(Get-QueueAccounts -Config @{ Accounts = @(Get-QueueConfigValue -Config $config -Name 'PingAccounts' -Default @()) })
$accounts = @(@($queueAccounts) + @($extra) | Where-Object { $_.Provider -in @('claude', 'codex') -and -not (Test-QueueApiAccount $_) } |
        Group-Object Key | ForEach-Object { $_.Group[0] })
# One `agy usage` answers for both pools.
if (@($queueAccounts | Where-Object { $_.Provider -eq 'antigravity' }).Count -or
    ($null -ne $cache -and @($cache.PSObject.Properties.Name -like 'antigravity:*').Count)) {
    $accounts += [pscustomobject]@{ Provider = 'antigravity'; Name = 'gemini'; Key = 'antigravity:gemini'; Home = ''; Kind = 'subscription' }
}

$problems = @($accounts | ForEach-Object -ThrottleLimit 8 -Parallel {
        $account = $_
        $root = $using:root; $runRoot = $using:runRoot
        $ErrorActionPreference = 'Stop'
        try {
            . (Join-Path $using:PSScriptRoot 'AgentQueue.Common.ps1')
            . (Join-Path $using:PSScriptRoot 'AgentQueue.Accounts.ps1')
            $windows = $null
            if ($account.Provider -eq 'antigravity') {
                $reply = Invoke-AgyCliProcess -Exe (Resolve-AgyWorkerCli) -ArgsList @('usage', '--json') -Cwd $root -Timeout 30
                if ($reply.ExitCode -ne 0) { throw "agy usage failed (exit $($reply.ExitCode))" }
                $windows = ConvertFrom-AgyUsageJson -Text $reply.Out
                $other = ConvertFrom-AgyUsageJson -Text $reply.Out -Group 'claude'
                if ($null -ne $other) {
                    $other | Add-Member -NotePropertyName ObservedAt -NotePropertyValue ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) -Force
                    Set-QueueCachedUsage -RunRoot $runRoot -Key 'antigravity:claude-gpt' -Windows $other
                }
            }
            elseif ($account.Provider -eq 'codex') {
                $windows = Get-CodexRateLimitWindows -CodexPath (Get-CodexRateLimitExecutable) -CodexHome $account.Home -WorkingDirectory $root -TimeoutSeconds 30
                # A free plan has only a monthly window, which the reader reports as both: nothing to show.
                if ($null -ne $windows -and $null -ne $windows.FiveHour -and $windows.FiveHour.WindowDurationMins -gt 10080) {
                    Clear-QueueSignInNeeded -RunRoot $runRoot -Account $account
                    return
                }
                if ($null -ne $windows) { $windows | Add-Member -NotePropertyName Source -NotePropertyValue 'codex' -Force }
            }
            else { $windows = Get-ClaudeUsageWindows -ClaudeConfigDir $account.Home -TimeoutSeconds 60 }
            if ($null -eq $windows -or $null -eq $windows.FiveHour -or $null -eq $windows.Weekly) { throw 'no complete usage windows were reported' }

            $now = [DateTimeOffset]::UtcNow
            $windows | Add-Member -NotePropertyName ObservedAt -NotePropertyValue $now.ToUnixTimeSeconds() -Force
            Set-QueueCachedUsage -RunRoot $runRoot -Key $account.Key -Windows $windows -ObservedAt $now -HomeIdentity (Get-QueueAccountHomeIdentity -Account $account)
            Clear-QueueSignInNeeded -RunRoot $runRoot -Account $account
            $counts = $using:inFlight
            if (-not ($counts.ContainsKey($account.Key) -and [int]$counts[$account.Key] -gt 0)) {
                $null = Clear-QueueContradictedCooldown -Config $using:config -RunRoot $runRoot -Account $account -Windows $windows
            }
        }
        catch {
            $problem = $_.Exception.Message
            try {
                if ((Get-QueueAccountSignInStatus -Account $account) -eq 'signed-out') {
                    $problem = 'sign in needed'
                    Show-QueueSignInNeeded -RunRoot $runRoot -Account $account
                }
            }
            catch { }
            [pscustomobject]@{ account = $account.Key; problem = $problem }
        }
    })
ConvertTo-Json -InputObject @($problems) -Compress
