[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StatePath,
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][int]$IssueNumber,
    [int]$PollSeconds = 20,
    # 0 = poll until the channel closes. The self-test drives exact passes with a positive count.
    [int]$MaxPolls = 0,
    [int]$ParentProcessId = 0
)

# Host sidecar of the live-refinement channel (AgentQueue.LiveRefinement.ps1): polls the claimed
# issue with the host's gh login and queues new owner comments for the running agent's hook. A quiet
# poll costs one gh read and no model turn. Always exits 0: a failed poll is a missed steering
# chance, never a reason to fail the task.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.LiveRefinement.ps1')

# The slot's account, inherited.
try { $null = Initialize-QueueGitHubAuth -Config (Get-QueueConfig) -AdoptInherited }
catch { Write-Host ('QUEUE_OWNER_REFINEMENT issue=#{0} not started: {1}' -f $IssueNumber, $_.Exception.Message); exit 0 }

function Test-ChannelOpen {
    $state = Read-QueueRefinementState -StatePath $StatePath
    return ($null -ne $state -and [string]$state.channel -eq 'open')
}

function Test-ParentAlive {
    if ($ParentProcessId -le 0) { return $true }
    return ($null -ne (Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue))
}

$poll = 0
while (Test-ChannelOpen) {
    $poll++
    $issue = $null
    try {
        $json = Invoke-Checked gh @('issue', 'view', "$IssueNumber", '--repo', $Repository, '--json', 'number,comments') -Capture
        $issue = ConvertFrom-Json -InputObject $json
    }
    catch { Write-Host ('QUEUE_OWNER_REFINEMENT issue=#{0} poll failed: {1}' -f $IssueNumber, $_.Exception.Message) }

    try {
        $result = Invoke-QueueRefinementPoll -StatePath $StatePath -Issue $issue
        if ($null -ne $result) {
            foreach ($entry in @($result.Queued)) { Write-Host (Format-QueueRefinementEvent -IssueNumber $IssueNumber -Entry $entry -Stage 'queued') }
            foreach ($entry in @($result.Delivered)) { Write-Host (Format-QueueRefinementEvent -IssueNumber $IssueNumber -Entry $entry -Stage 'delivered') }
        }
    }
    catch { Write-Host ('QUEUE_OWNER_REFINEMENT issue=#{0} poll failed: {1}' -f $IssueNumber, $_.Exception.Message) }

    if ($MaxPolls -gt 0 -and $poll -ge $MaxPolls) { break }
    # Sleep in short steps so a closed channel or a dead host ends the watcher promptly.
    for ($second = 0; $second -lt $PollSeconds; $second++) {
        if (-not (Test-ParentAlive) -or -not (Test-ChannelOpen)) { exit 0 }
        Start-Sleep -Seconds 1
    }
}
exit 0
