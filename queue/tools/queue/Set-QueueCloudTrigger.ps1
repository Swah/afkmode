[CmdletBinding()]
param(
    # The Claude account whose scheduled task it is, as in the queue settings (claude:main or main).
    [Parameter(Mandatory)][string]$Account,
    # The scheduled task's id (trig_...), shown with its API trigger on claude.ai.
    [Parameter(Mandatory)][ValidatePattern('^trig_[A-Za-z0-9]+$')][string]$Trigger
)

# Owner-only: stores the token of a Claude scheduled task's API trigger, so the queue can start cloud
# sessions with it (README.md, "Cloud execution"). It asks for the token; never pass it as an argument.
# The file is encrypted for this Windows user and stays in the account's home. The token can only start
# that one scheduled task; revoke it on claude.ai.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($path in Get-QueueModulePaths -Profile slot) { . $path }

if (-not [Environment]::UserInteractive -or $env:AGENT_QUEUE_UNATTENDED -eq '1') {
    throw 'Set-QueueCloudTrigger.ps1 is for the owner at a console, never for an unattended run.'
}
$entry = @(Get-QueueAccounts -Config (Get-QueueConfig) | Where-Object { $_.Provider -eq 'claude' -and ($_.Key -eq $Account -or $_.Name -eq $Account) }) | Select-Object -First 1
if ($null -eq $entry) { throw "No Claude account '$Account' in the queue settings." }
if (-not $entry.Home) { throw "$($entry.Key) has no Home in the queue settings, so there is no place for its token." }
$file = Get-QueueCloudTokenPath -Account $entry -Trigger $Trigger
$secure = Read-Host -AsSecureString "Token of $Trigger (input is hidden)"
if ($secure.Length -lt 20) { throw 'That does not look like a trigger token; nothing was stored.' }
[IO.File]::WriteAllText($file, (ConvertFrom-SecureString -SecureString $secure), [Text.UTF8Encoding]::new($false))
Write-Host "Stored encrypted for this Windows user in $file."
Write-Host "Now set it in your afkmode profile, or in one project's .afkmode/local.yml:  queue: / Cloud: / Targets: / '$($entry.Key)': $Trigger"
