Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The launcher's check of an engine copy with one project, before anything is claimed: every module
# parses and loads, the project config and hooks load, and the engine API matches. No network.
try {
    if ([string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_PROJECT_ROOT)) { throw 'AGENT_QUEUE_PROJECT_ROOT is not set.' }
    foreach ($file in @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File)) {
        $errors = $null; $tokens = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        if (@($errors).Count) { throw "$($file.Name): $($errors[0].Message)" }
    }
    foreach ($name in 'Common', 'Schedule', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process') { . (Join-Path $PSScriptRoot "AgentQueue.$name.ps1") }
    . (Join-Path $PSScriptRoot 'AgentQueue.HostArtifact.ps1')
    $config = Get-QueueConfig
    if (@($config.Gates).Count -eq 0) { throw 'queue.Gates is not set: list the checks a change must pass in the project''s .afkmode/config.yml (queue: / Gates:).' }
    if (@($config.Accounts).Count -eq 0) { throw 'queue.Accounts is not set: list the agent accounts in the profile (the afkmode profile file: queue: / Accounts:), not in the project.' }
    foreach ($schema in @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.schema.json' -File)) {
        $null = [IO.File]::ReadAllText($schema.FullName) | ConvertFrom-Json
    }
    $null = Get-QueueProjectPrompt
    $null = Get-QueueHostArtifactSettings -Config $config
    Write-Host "Engine check passed for $($script:QueueProject.Name)."
    exit 0
}
catch {
    Write-Host "Engine check failed: $($_.Exception.Message)"
    exit 1
}
