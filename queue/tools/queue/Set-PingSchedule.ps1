<#
.SYNOPSIS
  Makes the daily account ping of this project (queue.PingAt) a Windows scheduled task.

.DESCRIPTION
  Creates, changes or removes the task "afkmode account ping (<project folder>)" to match the setting. A watcher's
  start runs this; START_AGENT_QUEUE.cmd /tool:Set-PingSchedule applies a change at once. The task runs
  Ping-AllAccounts.ps1 through the launcher of queue.Engine.Checkout, hidden, as the signed-in user.
  ACCOUNT_PING.md, "From the board, and every day". Windows PowerShell 5.1 compatible.
#>
[CmdletBinding()]
param([switch]$Quiet)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')

$root = (Get-QueueRepoRoot).TrimEnd('\')
$config = Get-QueueConfig -RepoRoot $root
if (-not $env:AGENT_QUEUE_SHARED_STATE) { $env:AGENT_QUEUE_SHARED_STATE = Get-QueueDefaultSharedState -Section $config }
$at = ConvertTo-QueuePingTime (Get-QueueConfigValue -Config $config -Name 'PingAt' -Default '')
$taskName = 'afkmode account ping ({0})' -f (Split-Path -Leaf $root)
$task = Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue

if ($at) {
    $engine = [Environment]::ExpandEnvironmentVariables([string]$config.Engine.Checkout)
    if (-not $engine) { throw 'queue.Engine.Checkout is not set (machine.yml), so the task has no launcher to run.' }
    $launcher = Join-Path $engine 'queue\Launch-AgentQueue.ps1'
    # conhost --headless: no console window appears, not even for a moment.
    $arguments = '--headless powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}" -Project "{1}" /tool:Ping-AllAccounts -NonInteractive' -f $launcher, $root
    $same = $null -ne $task -and [string]$task.State -ne 'Disabled' -and [string]$task.Actions[0].Arguments -ceq $arguments -and ([string]$task.Triggers[0].StartBoundary).EndsWith("T${at}:00")
    if (-not $same) {
        $trigger = New-ScheduledTaskTrigger -Daily -At $at
        # Without an offset the time stays the local one across daylight saving changes.
        $trigger.StartBoundary = (Get-Date).ToString('yyyy-MM-dd') + "T${at}:00"
        # No StartWhenAvailable: a late ping would start the windows at a time nobody chose.
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
        $null = Register-ScheduledTask -TaskPath '\' -TaskName $taskName -Trigger $trigger -Settings $settings -Force `
            -Action (New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\conhost.exe') -Argument $arguments) `
            -Description 'Starts the 5-hour and weekly usage windows of the agent accounts (queue.PingAt in the afkmode settings).'
    }
    if (-not $Quiet -or -not $same) { Write-Host "Every account is pinged daily at $at (Windows task `"$taskName`")." }
}
elseif ($null -ne $task) {
    Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false
    Write-Host "The daily account ping is off (removed the Windows task `"$taskName`")."
}
elseif (-not $Quiet) { Write-Host 'No daily account ping: queue.PingAt is not set.' }

# For the board's Usage window.
$path = Join-Path (Get-QueueAccountStateRoot -RunRoot (Get-QueueRunRoot -RepoRoot $root)) 'ping-schedule.json'
if ($at -or (Test-Path -LiteralPath $path)) {
    Invoke-QueueStateLocked -Name $path -Action {
        $store = @{}
        $saved = Read-QueueJson -Path $path
        if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $store[$p.Name] = $p.Value } }
        $store.Remove($taskName)
        if ($at) { $store[$taskName] = @{ at = $at } }
        Write-QueueJson -Path $path -Value $store
    }
}
