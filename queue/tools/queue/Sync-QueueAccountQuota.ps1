[CmdletBinding()]
param(
    # The one queue account to refresh: provider:name (e.g. claude:work) or a unique name.
    [Parameter(Mandatory)][string]$Account,
    # Report what would change; leave the queue's account state untouched.
    [switch]$ReportOnly
)

# Refreshes one account's quota from read-only usage telemetry and ends its quota cooldown when fresh usage
# contradicts it (the same rules the watcher applies every QuotaRecheckMinutes), without editing JSON by hand
# or restarting a watcher. Only the named account's state is touched. It sends no model request, redeems no
# banked reset, and never uses API credits. Provider throttles, login, model and permission cooldowns are
# reported and kept. Ping-AllAccounts.ps1 -NoPing stays a passive inspection that changes nothing.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Process.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Slots.ps1')

$repoRoot = Get-QueueRepoRoot
$config = Get-QueueConfig -RepoRoot $repoRoot
# The same machine-wide state the watchers use (Launch-AgentQueue.ps1 sets it the same way).
if (-not $env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE = Get-QueueDefaultSharedState -Section $config }
$runRoot = Get-QueueRunRoot -RepoRoot $repoRoot

$found = @(Get-QueueAccounts -Config $config | Where-Object { $_.Key -eq $Account -or $_.Name -eq $Account })
if ($found.Count -ne 1) { throw ("'{0}' matches {1} queue accounts; name exactly one (provider:name)." -f $Account, $found.Count) }
$target = $found[0]
if ($target.Provider -notin $script:QueueMeteredProviders) { throw "$($target.Key) has no subscription quota to refresh." }
if (Test-QueueApiAccount $target) { throw "$($target.Key) is an API credits account; it has no subscription quota windows." }

$now = Get-Date
$nowUtc = [DateTimeOffset]$now
Write-Host ("== {0}  (home: {1}; state: {2})" -f $target.Key, $target.Home, (Get-QueueAccountStateRoot -RunRoot $runRoot))
$windows = $null
try { $windows = Get-QueueAccountUsageWindows -Account $target -RunRoot $runRoot -RepoRoot $repoRoot -CacheSeconds 0 }
catch { Write-Host ("   fresh usage unavailable: {0}" -f $_.Exception.Message) }
if ($null -ne $windows) {
    Write-Host ("   {0}" -f (Format-QueueUsageReading -Windows $windows -NowUtc $nowUtc))
    if ($windows.PSObject.Properties.Name -contains 'Note') { Write-Host ("   note: {0}" -f $windows.Note) }
}

$state = Get-QueueAccountState -RunRoot $runRoot
if (-not (Test-QueueAccountCoolingDown -State $state -Key $target.Key -Now $now)) {
    Write-Host '   not cooling down; nothing to clear.'
    exit $(if ($null -eq $windows) { 1 } else { 0 })
}
$entry = $state[$target.Key]
Write-Host ("   {0}" -f (Format-QueueCooldownSkip -Entry $entry))
if (-not (Get-QueueQuotaCooldownKind -Reason $entry.reason)) {
    Write-Host '   kept: not a quota cooldown (provider throttle, login, model or permission); fresh usage cannot end it.'
    exit 0
}
try { $inFlight = Get-QueueInFlightAccounts -StateRoot $runRoot }
catch { Write-Host ("   kept: live runs could not be read ({0})." -f $_.Exception.Message); exit 1 }
if ($inFlight.ContainsKey($target.Key) -and [int]$inFlight[$target.Key] -gt 0) {
    Write-Host ("   kept: {0} run(s) still in flight on this account." -f $inFlight[$target.Key])
    exit 0
}
$since = $null
if ($entry.since) { try { $since = [datetime]$entry.since } catch { } }
$verdict = Test-QueueQuotaCooldownStale -Windows $windows -Reason $entry.reason -Since $since -Now $now `
    -Reserve ([double](Get-QueueConfigValue -Config $config -Name 'MandatoryReservePercent' -Default 10.0))
if (-not $verdict.Stale) {
    Write-Host ("   kept: {0}." -f $verdict.Why)
    exit $(if ($null -eq $windows) { 1 } else { 0 })
}
if ($ReportOnly) { Write-Host ("   would clear: {0} (-ReportOnly: nothing changed)." -f $verdict.Why); exit 0 }
if (Clear-QueueStaleQuotaCooldown -RunRoot $runRoot -Account $target -Until ([string]$entry.until) -Reason ([string]$entry.reason)) {
    Write-Host ("   cleared: {0}. Waiting tasks are picked up at the watcher's next try." -f $verdict.Why)
}
else { Write-Host '   kept: the cooldown changed while it was being checked; run this again.' }
exit 0
