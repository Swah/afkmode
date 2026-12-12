. (Join-Path $PSScriptRoot 'AgentQueue.History.ps1')

function Get-QueueAdaptiveHeadroomFloor {
    param([object[]]$Samples = @(), $Default = @{ FiveHour = 40.; Weekly = 15. })
    $recent = @($Samples | Select-Object -Last 50)
    if ($recent.Count -lt 5) { return $Default }
    $index = [int][Math]::Ceiling(.75 * $recent.Count) - 1
    $five = @($recent | ForEach-Object { [double]$_.FiveHour } | Sort-Object)
    $week = @($recent | ForEach-Object { [double]$_.Weekly } | Sort-Object)
    return @{
        FiveHour = [Math]::Round([Math]::Min(60.0, [Math]::Max(10.0, 1.5 * $five[$index])), 2)
        Weekly = [Math]::Round([Math]::Min(40.0, [Math]::Max(5.0, 1.5 * $week[$index])), 2)
    }
}

function Get-QueueTaskCostPath {
    param([string]$RunRoot, [ValidateSet('codex', 'claude', 'antigravity')][string]$Provider)
    Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) "task-cost-$Provider.json"
}

function Get-QueueTaskCostObservation {
    param($Account, [string]$RunRoot, [string]$RunId)
    # Account windows measure all activity. Exclude shared slots, API usage and offline fixtures.
    if ($Account.Provider -notin $script:QueueMeteredProviders -or (Test-QueueApiAccount $Account) -or
        $env:AGENT_QUEUE_QUOTA_BLIND -eq '1' -or (Get-QueueFakeGitHubRoot)) { return $null }
    if ((Get-Command Get-QueueInFlightAccounts -ErrorAction SilentlyContinue) -and
        (Get-QueueInFlightAccounts -StateRoot $RunRoot -ExcludeRun $RunId).ContainsKey($Account.Key)) { return $null }
    try {
        $state = Get-QueueAccountState -RunRoot $RunRoot
        $lastUsed = [string]$state[$Account.Key].lastUsed
        $windows = Get-QueueAccountUsageWindows -Account $Account -RunRoot $RunRoot -RepoRoot (Get-QueueRepoRoot) -CacheSeconds 0
        $freshState = Get-QueueAccountState -RunRoot $RunRoot
        if ($null -eq $windows.FiveHour -or $null -eq $windows.Weekly -or
            $null -eq $windows.FiveHour.UsedPercent -or $null -eq $windows.Weekly.UsedPercent -or
            $null -eq $windows.FiveHour.ResetsAt -or $null -eq $windows.Weekly.ResetsAt -or
            $windows.FiveHour.ResetsAt -eq $windows.Weekly.ResetsAt -or $lastUsed -ne [string]$freshState[$Account.Key].lastUsed) { return $null }
        return [pscustomobject]@{ Windows = $windows; LastUsed = $lastUsed; Account = $Account.Key }
    }
    catch { Write-Verbose "Task cost observation unavailable: $($_.Exception.Message)" }
}

function Add-QueueTaskCostSample {
    param($Before, $After, [string]$RunRoot, [string]$Provider)
    if ($null -eq $Before -or $null -eq $After -or $Before.Account -ne $After.Account -or
        $Before.LastUsed -ne $After.LastUsed) { return }
    $sample = @{}
    foreach ($name in 'FiveHour', 'Weekly') {
        if ($Before.Windows.$name.ResetsAt -ne $After.Windows.$name.ResetsAt) { return }
        $delta = [double]$After.Windows.$name.UsedPercent - [double]$Before.Windows.$name.UsedPercent
        if ($delta -lt 0 -or $delta -gt 100) { return }
        $sample[$name] = $delta
    }
    if ($sample.FiveHour -eq 0 -and $sample.Weekly -eq 0) { return }
    $path = Get-QueueTaskCostPath -RunRoot $RunRoot -Provider $Provider
    Invoke-QueueStateLocked -Name $path -Action {
        $rows = @((Read-QueueJson -Path $path) | Where-Object { $null -ne $_ }) + @($sample)
        Write-QueueJson -Path $path -Value @($rows | Select-Object -Last 50)
    }
}
