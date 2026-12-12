[CmdletBinding()]
param([string]$Repository = '', [string]$GitHubUser = '', [switch]$DryRun, [string]$FixturePath)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($module in 'Common', 'Accounts', 'DecisionVerdicts') { . (Join-Path $PSScriptRoot "AgentQueue.$module.ps1") }
if ($DryRun) {
    if (-not $FixturePath -or -not $Repository) { throw 'Dry run requires FixturePath and Repository.' }
    $fixture = Read-QueueJson -Path $FixturePath
    $plan = Get-QueueDecisionPlan -Issue $fixture.issue -Events @($fixture.events) -Repository $Repository `
        -GetParent { param($number) Get-CodexRateLimitProperty $fixture 'parent' } -Comments @(Get-CodexRateLimitProperty $fixture 'comments')
    if ($null -eq $plan) { throw 'The fixture has no actionable verdict.' }
    if ($null -eq $plan.packet) { Write-Output 'Close as not planned.' }
    else { Write-Output $plan.packet.title; Write-Output $plan.packet.body }
    return
}
if ($FixturePath) { throw 'FixturePath is available only with DryRun.' }
$Repository = Connect-QueueBoundGitHub -Config (Get-QueueConfig) -GitHubUser $GitHubUser -Repository $Repository -RepoRoot (Get-QueueRepoRoot) -Write
try { Invoke-QueueDecisionVerdicts -StateRoot (Get-QueueRunRoot) -Repository $Repository -Idle }
finally { Restore-QueueGitHubAuth }
