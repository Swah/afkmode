[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$ProjectRoot = $(if ($env:AGENT_QUEUE_PROJECT_ROOT) { $env:AGENT_QUEUE_PROJECT_ROOT } else { (Get-Location).Path }),
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Options = @()
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Config.ps1')
$section = @{}
if (Test-Path -LiteralPath (Join-Path $ProjectRoot '.afkmode/config.yml')) {
    $section = Get-QueueResolvedSection -ProjectRoot $ProjectRoot
}
$root = if ($env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE } else { Get-QueueDefaultSharedState $section }
[string[]]$filters = foreach ($option in $Options) {
    if ($option -ieq '/stats') { continue }
    if ($option -match '^/(json|help|audit)$') { "--$($Matches[1].ToLowerInvariant())" }
    elseif ($option -match '^/(from|to|date|project|model|effort|difficulty|workload|account|plan|billing|billing-kind|role):(.+)$') {
        "--$($Matches[1])=$($Matches[2])"
    } else { throw "Unknown stats argument '$option'. Use /stats /help." }
}
$repo = if ($section['Repository']) { $section['Repository'] } else { 'unknown' }
& python -B (Join-Path $PSScriptRoot 'queue_stats.py') $root (Join-Path $ProjectRoot '.agent-run') $repo @filters
exit $LASTEXITCODE
