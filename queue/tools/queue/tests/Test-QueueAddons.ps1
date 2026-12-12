function Test-QueueAddons {
    param([string]$Scratch)
    $root = Join-Path $Scratch 'addons'
    $null = New-Item -ItemType Directory -Path $root -Force
    $savedGitHub = $env:AGENT_QUEUE_FAKE_GITHUB
    $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $root 'github'
    $repository = 'owner/repo'
    try {
        New-QueueFakeIssue -Number 40 -Title '[agent-task] Parent' -Labels @('agent:running')
        New-QueueFakeIssue -Number 41 -Title 'Bag stalls in region 4' -Labels @()
        New-QueueFakeIssue -Number 42 -Title 'Bag stalls in region 5' -Labels @()
        $request = [pscustomobject]@{
            operation = 'create_or_update'; title = 'Bag stalls in region 4'; body = 'From seed 12, open the bag.'
            dedupe_query = 'bag stalls'; required = $true; existing_issue_number = $null
        }
        $requests = @(New-QueueIssueRequestEntries -Result ([pscustomobject]@{ github_issue_requests = @($request, $request) }) -ParentNumber 40)
        Assert-That ($requests.Count -eq 1) 'duplicate worker request collapses to one journal entry'
        $path = Join-Path $root 'requests.json'
        Write-QueueJson -Path $path -Value @{ repository = $repository; parent = 40; run = 'addon-fixture'; report = 'Complete.'; requests = $requests; done = $false }
        New-QueueFakeIssue -Number 43 -Title ' bag stalls in REGION 4 ' -Labels @()
        $pending = $false
        try { Complete-QueueIssueRequests -Path $path -Repository $repository } catch { $pending = $true }
        Assert-That ($pending -and (Get-QueueIssue -Repository $repository -Number 40).state -eq 'OPEN' -and
            (Get-QueueIssue -Repository $repository -Number 41).comments.Count -eq 0) 'ambiguous required match leaves parent open and writes no follow-up'
        Close-QueueIssue -Repository $repository -Number 43
        Complete-QueueIssueRequests -Path $path -Repository $repository
        Complete-QueueIssueRequests -Path $path -Repository $repository
        $parent = Get-QueueIssue -Repository $repository -Number 40
        Assert-That ($parent.state -eq 'CLOSED' -and $parent.comments.Count -eq 1 -and
            $parent.comments[0].body.Contains('## Requested issues') -and (Get-QueueIssue -Repository $repository -Number 41).comments.Count -eq 1 -and
            (Get-QueueIssue -Repository $repository -Number 42).comments.Count -eq 0) 'required follow-up retries with one update to the matching issue'

        $request.existing_issue_number = 41
        $structured = [pscustomobject]@{ github_issue_requests = @($request) }
        $foreign = New-QueueIssueRequestEntries -Result $structured -ParentNumber 40 -Repository $repository -TrustedPacket 'https://github.com/other/repo/issues/41'
        $trusted = New-QueueIssueRequestEntries -Result $structured -ParentNumber 40 -Repository $repository -TrustedPacket "https://github.com/$repository/issues/41"
        Assert-That ($foreign.error -and -not $trusted.error) 'an issue hint must identify an issue in the task repository'

        $decisionBody = "target_branch: feature/widgets`n## Recommendation`nA`n## Alternative 1`nB`n## Alternative 2`nC`n## Alternative 3`nD"
        New-QueueFakeIssue -Number 51 -Title '[decision] Publish a decision' -Body $decisionBody -Labels @('decision:accept')
        Update-QueueFakeIssue -Number 51 -Action {
            param($i) $i | Add-Member -NotePropertyName events -NotePropertyValue @(
                @{ event = 'labeled'; label = @{ name = 'decision:accept' }; actor = @{ login = 'owner' } })
        }
        New-QueueFakeIssue -Number 52 -Title '[decision] Untrusted label change' -Body $decisionBody -Labels @('decision:accept')
        Update-QueueFakeIssue -Number 52 -Action {
            param($i) $i | Add-Member -NotePropertyName events -NotePropertyValue @(
                @{ event = 'labeled'; label = @{ name = 'decision:accept' }; actor = @{ login = 'owner' } },
                @{ event = 'unlabeled'; label = @{ name = 'decision:accept' }; actor = @{ login = 'owner' } },
                @{ event = 'labeled'; label = @{ name = 'decision:accept' }; actor = @{ login = 'contributor' } })
        }
        Invoke-QueueDecisionVerdicts -StateRoot $root -Repository $repository -Idle
        Invoke-QueueDecisionVerdicts -StateRoot $root -Repository $repository -Idle
        $children = @(Get-QueueIssueSummaries -Repository $repository -Label 'agent:ready')
        Assert-That ($children.Count -eq 1 -and $children[0].title -eq '[agent-task] Implement owner decision: Publish a decision' -and
            (Get-QueueIssue -Repository $repository -Number 51).state -eq 'CLOSED' -and
            (Get-QueueIssue -Repository $repository -Number 52).state -eq 'OPEN') 'verdict processing admits one child and declines a collaborator reapplying the label'

        Test-QueueBankedReset -Root $root -Now ([datetimeoffset]'2026-11-25T12:00:00Z')
    }
    finally { $env:AGENT_QUEUE_FAKE_GITHUB = $savedGitHub }
}

function Test-QueueBankedReset {
    # Spending a banked reset is the engine's decision; the configured command is stood in for by an invoker.
    param([string]$Root, [datetimeoffset]$Now)
    $server = @{ weekly = 96; rolling = 20; calls = @(); outcome = 'reset'; clock = $Now }
    $read = {
        [pscustomobject]@{
            rateLimits = [pscustomobject]@{
                primary = [pscustomobject]@{ windowDurationMins = 300; usedPercent = $server.rolling; resetsAt = $server.clock.AddHours(2).ToUnixTimeSeconds() }
                secondary = [pscustomobject]@{ windowDurationMins = 10080; usedPercent = $server.weekly; resetsAt = $server.clock.AddDays(5).ToUnixTimeSeconds() }
            }
        }
    }
    $invoker = {
        param($account, $arguments)
        $server.calls += , @($account.Key, ($arguments -join ' '))
        if ($server.outcome -eq 'reset') { $server.weekly = 0 }
        return [pscustomobject]@{ outcome = $server.outcome; limits = (& $read) }
    }
    $selectionConfig = @{
        AutoOrder = @('codex'); RedeemBankedResets = $true
        Accounts = @(@{ Provider = 'codex'; Home = (Join-Path $Root 'selection-profile'); Name = 'test' })
    }
    $usage = { param($account) ConvertTo-CodexUsageWindows -RateLimitResponse (& $read) }
    $select = @{ Config = $selectionConfig; RunRoot = $Root; QuotaReader = $usage; ResetInvoker = $invoker; Now = $Now.LocalDateTime }
    $noTask = Select-QueueAgentAccount @select
    $preview = Select-QueueAgentAccount @select -AdmittedIssueNumber 60 -Preflight
    Assert-That ($preview.Tier -eq 'pending-reset' -and $server.calls.Count -eq 0) 'preflight keeps a reset candidate without spending the reset'
    $withdrawn = Select-QueueAgentAccount @select -AdmittedIssueNumber 60 -ConfirmResetAdmission { $false }
    Assert-That ($null -eq $noTask.Account -and $null -eq $withdrawn.Account -and $server.calls.Count -eq 0) 'capacity selection redeems only for an admitted task whose admission still holds'
    $task = Select-QueueAgentAccount @select -AdmittedIssueNumber 60
    $argv = [string]$server.calls[0][1]
    Assert-That ($task.Tier -eq 'banked-reset' -and $task.Account.Key -eq 'codex:test' -and $server.calls.Count -eq 1 -and
        $argv -match '--provider codex' -and $argv -match '--issue 60' -and $argv -match '--account codex:test' -and $argv -match '--rolling-reserve') 'an admitted task redeems once, hands the command the account and issue, and gets the refreshed account'
    $off = @{ Config = @{ AutoOrder = @('codex'); RedeemBankedResets = $false; Accounts = $selectionConfig.Accounts }; RunRoot = $Root; QuotaReader = $usage; ResetInvoker = $invoker; Now = $Now.LocalDateTime }
    $notAsked = Select-QueueAgentAccount @off -AdmittedIssueNumber 60
    $noCommand = @{ Config = @{ AutoOrder = @('codex'); RedeemBankedResets = $true; Accounts = $selectionConfig.Accounts }; RunRoot = $Root; QuotaReader = $usage; Now = $Now.LocalDateTime }
    $unavailable = Select-QueueAgentAccount @noCommand -AdmittedIssueNumber 60
    Assert-That ($notAsked.Tier -ne 'banked-reset' -and $unavailable.Tier -ne 'banked-reset' -and $server.calls.Count -eq 1) 'nothing is redeemed unless RedeemBankedResets is on and Resets.RedeemCommand is configured'
}
