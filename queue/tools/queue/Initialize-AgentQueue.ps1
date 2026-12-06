[CmdletBinding()]
param([string]$Repository = '', [string]$GitHubUser = '')

# Creates (or updates) the queue's labels on the GitHub repository. Safe to re-run.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')

foreach ($command in @('git', 'gh')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) { throw "Required command is not on PATH: $command" }
}
$Repository = Connect-QueueBoundGitHub -Config (Get-QueueConfig) -GitHubUser $GitHubUser -Repository $Repository -RepoRoot (Get-QueueRepoRoot) -Write
try {
    foreach ($label in $script:QueueLabels) {
        Invoke-Checked gh @('label', 'create', $label.Name, '--repo', $Repository, '--color', $label.Color,
            '--description', $label.Description, '--force')
    }
}
finally { Restore-QueueGitHubAuth }
Write-Host "Agent queue labels initialized for $Repository."
Write-Host 'Next: powershell -File tools\queue\Start-AgentQueue.ps1 -DryRun'
