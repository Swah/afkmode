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

        # Reconcile a successful create whose response was lost before the issue number was journaled.
        $request.title = 'Another bag report'
        New-QueueFakeIssue -Number 44 -Title '[agent-task] Other parent' -Labels @('agent:running')
        $entries = @(New-QueueIssueRequestEntries -Result ([pscustomobject]@{ github_issue_requests = @($request) }) -ParentNumber 44)
        $entries[0].attempts = 1
        $entries[0].attempted_at = [datetimeoffset]::UtcNow.ToString('o')
        New-QueueFakeIssue -Number 45 -Title $entries[0].title -Body "$($entries[0].marker)`n$($entries[0].body)`n`n_Reported while completing #44._" -Labels @()
        Write-QueueJson -Path $path -Value @{ repository = $repository; parent = 44; run = 'lost-response'; report = 'Complete.'; requests = $entries; done = $false }
        Complete-QueueIssueRequests -Path $path -Repository $repository
        Assert-That ((Read-QueueJson -Path $path).requests[0].number -eq 45 -and @(Get-QueueFakeIssues).Count -eq 6) 'lost create response adopts the existing issue by its journal marker'
        $tokens = @(Get-QueueTitleTokens 'Bag stalls near bottom of region 4 during refill')
        Assert-That ((Test-QueueNearIssueTitle -Title 'Bag stalls near bottom of region 4 during fast refill' -ReferenceTokens $tokens -QueryTokens @('bag')) -and
            -not (Test-QueueNearIssueTitle -Title 'Bag stalls near bottom of region 5 during refill' -ReferenceTokens $tokens -QueryTokens @('bag'))) 'near-title matching preserves numeric identifiers'
        $request.existing_issue_number = 41
        $structured = [pscustomobject]@{ github_issue_requests = @($request) }
        $foreign = New-QueueIssueRequestEntries -Result $structured -ParentNumber 40 -Repository $repository -TrustedPacket 'https://github.com/other/repo/issues/41'
        $trusted = New-QueueIssueRequestEntries -Result $structured -ParentNumber 40 -Repository $repository -TrustedPacket "https://github.com/$repository/issues/41"
        Assert-That ($foreign.error -and -not $trusted.error) 'an issue hint must identify an issue in the task repository'

        $decisionBody = "target_branch: feature/widgets`n## Recommendation`nA`n## Alternative 1`nB`n## Alternative 2`nC`n## Alternative 3`nD"
        foreach ($verdict in $script:QueueDecisionLabels) {
            New-QueueFakeIssue -Number 50 -Title '[decision] Change the start' -Body $decisionBody -Labels @($verdict)
            $event = [pscustomobject]@{ event = 'labeled'; label = [pscustomobject]@{ name = $verdict }; actor = [pscustomobject]@{ login = 'owner' } }
            Update-QueueFakeIssue -Number 50 -Action { param($i) $i | Add-Member -NotePropertyName events -NotePropertyValue @($event) }
            if ($verdict -eq 'decision:amend') {
                Update-QueueFakeIssue -Number 50 -Action {
                    param($i) $i.comments = @([pscustomobject]@{ id = 'amend-1'; body = 'Use E.'; author = [pscustomobject]@{ login = 'owner' } })
                }
            }
            $decision = Get-QueueIssue -Repository $repository -Number 50
            $plan = Get-QueueDecisionPlan -Issue $decision -Events @($event) -Repository $repository -Comments $decision.comments
            if ($verdict -eq 'decision:reject') {
                Assert-That ($null -eq $plan.packet) 'decision:reject produces no task'
            }
            else {
                $expected = switch -Regex ($verdict) {
                    '^decision:alt-([123])$' { "Implement Alternative $($Matches[1])." }
                    'amend$' { '> Use E.' }
                    'accept$' { 'Implement the recommendation.' }
                }
                Assert-That ($plan.packet.body.Contains($expected) -and (Get-MetadataValue -Body $plan.packet.body -Name target_branch) -eq 'feature/widgets' -and
                    $plan.packet.title.StartsWith('[agent-task] ')) "$verdict produces a valid queue packet with the selected option"
            }
        }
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

        $floor = Get-QueueAdaptiveHeadroomFloor -Samples (@(1..10 | ForEach-Object { @{ FiveHour = 100; Weekly = 100 } }) +
            @(1..50 | ForEach-Object { @{ FiveHour = $_; Weekly = ($_ / 2) } }))
        $low = Get-QueueAdaptiveHeadroomFloor -Samples @(1..5 | ForEach-Object { @{ FiveHour = 1; Weekly = 1 } })
        $high = Get-QueueAdaptiveHeadroomFloor -Samples @(1..5 | ForEach-Object { @{ FiveHour = 100; Weekly = 100 } })
        Assert-That ($floor.FiveHour -eq 57 -and $floor.Weekly -eq 28.5 -and $low.FiveHour -eq 10 -and $low.Weekly -eq 5 -and
            $high.FiveHour -eq 60 -and $high.Weekly -eq 40 -and (Get-QueueAdaptiveHeadroomFloor).Weekly -eq 15) 'headroom uses the last 50 samples, nearest-rank p75, margin, clamps, and default'
        $creditsStop = 'Your workspace is out of credits. Add credits to continue.'
        $curlyQuote = [char]0x2019
        $usageStop = "You${curlyQuote}ve hit your usage limit. Please try again at 2026-11-30T16:00:00Z."
        $now = [datetimeoffset]'2026-11-25T12:00:00Z'
        $until = Get-QueueCapacityResumeTime -Text $usageStop -Now $now.LocalDateTime
        $human = Get-QueueCapacityResumeTime -Text 'You hit your usage limit. Please try again at Nov 30th, 2026 4:00 PM.' -Now $now.LocalDateTime
        $weekReset = $now.AddDays(2)
        $windows = [pscustomobject]@{ FiveHour = @{ UsedPercent = 20; ResetsAt = $now.AddHours(1).ToUnixTimeSeconds() }
            Weekly = @{ UsedPercent = 100; ResetsAt = $weekReset.ToUnixTimeSeconds() } }
        $fromWindow = Get-QueueCapacityResumeTime -Text $creditsStop -Windows $windows -Now $now.LocalDateTime
        Assert-That ((Get-QueueFailureKind -Text $creditsStop) -eq 'capacity' -and (Get-QueueFailureKind -Text $usageStop) -eq 'capacity' -and
            $until.ToUniversalTime() -eq ([datetimeoffset]'2026-11-30T16:00:00Z').UtcDateTime -and
            $human -eq [datetime]'2026-11-30 16:00:00' -and $fromWindow.ToUniversalTime() -eq $weekReset.UtcDateTime -and
            (Test-QueueTaskResultCapacityStop ([pscustomobject]@{ status = 'blocked'; blocker_class = 'infrastructure_blocked'; blocking_reason = 'account_capacity_reserve' }))) 'capacity stop recognizes both provider messages and the worker reserve, with exact reset times'

        Test-QueueBankedReset -Root $root -Repository $repository -Now $now
    }
    finally { $env:AGENT_QUEUE_FAKE_GITHUB = $savedGitHub }
}

function Test-QueueBankedReset {
    # The decision to spend a banked reset is the engine's; redeeming one is a configured command's. The command
    # is stood in for by an invoker (selection) and by a stub program (the argv and reply contract).
    param([string]$Root, [string]$Repository, [datetimeoffset]$Now)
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
    $withdrawn = Select-QueueAgentAccount @select -AdmittedIssueNumber 60 -ConfirmResetAdmission { $false }
    Assert-That ($null -eq $noTask.Account -and $null -eq $withdrawn.Account -and $server.calls.Count -eq 0) 'capacity selection redeems only for an admitted task whose admission still holds'
    $task = Select-QueueAgentAccount @select -AdmittedIssueNumber 60
    $argv = [string]$server.calls[0][1]
    Assert-That ($task.Tier -eq 'banked-reset' -and $task.Account.Key -eq 'codex:test' -and $server.calls.Count -eq 1 -and
        $argv -match '--provider codex' -and $argv -match '--issue 60' -and $argv -match '--account codex:test' -and $argv -match '--rolling-reserve') 'an admitted task redeems once, hands the command the account and issue, and gets the refreshed account'
    $server.weekly = 94
    $pinned = Select-QueueAgentAccount @select -AdmittedIssueNumber 60 -PinnedAccount 'codex:test'
    Assert-That ($pinned.Tier -eq 'pinned' -and $server.calls.Count -eq 1) 'an explicit pin below the weekly threshold retains its normal selection'
    $server.weekly = 96
    $off = @{ Config = @{ AutoOrder = @('codex'); RedeemBankedResets = $false; Accounts = $selectionConfig.Accounts }; RunRoot = $Root; QuotaReader = $usage; ResetInvoker = $invoker; Now = $Now.LocalDateTime }
    $notAsked = Select-QueueAgentAccount @off -AdmittedIssueNumber 60
    $noCommand = @{ Config = @{ AutoOrder = @('codex'); RedeemBankedResets = $true; Accounts = $selectionConfig.Accounts }; RunRoot = $Root; QuotaReader = $usage; Now = $Now.LocalDateTime }
    $unavailable = Select-QueueAgentAccount @noCommand -AdmittedIssueNumber 60
    Assert-That ($notAsked.Tier -ne 'banked-reset' -and $unavailable.Tier -ne 'banked-reset' -and $server.calls.Count -eq 1) 'nothing is redeemed unless RedeemBankedResets is on and Resets.RedeemCommand is configured'

    $stub = Join-Path $Root 'reset-stub.ps1'
    [IO.File]::WriteAllText($stub, @'
param([string]$Mode, [string]$Out, [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)
[IO.File]::WriteAllText($Out, ($Rest -join ' '))
if ($Mode -eq 'fail') { Write-Host 'provider refused'; exit 2 }
if ($Mode -eq 'silent') { exit 0 }
Write-Host '{"outcome":"nothingToReset","limits":null}'
'@)
    $account = [pscustomobject]@{ Provider = 'codex'; Name = 'test'; Key = 'codex:test'; Home = 'h' }
    $sent = Join-Path $Root 'reset-args.txt'
    $commandConfig = { param($mode) @{ Resets = @{ RedeemCommand = @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $stub, $mode, $sent) } } }
    $reply = Invoke-QueueBankedReset -Config (& $commandConfig 'ok') -Account $account -StateRoot $Root -IssueNumber 60 -RollingReserve 10
    $words = [IO.File]::ReadAllText($sent)
    Assert-That ($reply.outcome -eq 'nothingToReset' -and $null -eq $reply.limits -and $words -match '--provider codex --home h --state-root .+ --issue 60 --account codex:test --rolling-reserve 10') 'the configured command gets the reset arguments and its whole stdout is the reply'
    $failed = try { $null = Invoke-QueueBankedReset -Config (& $commandConfig 'fail') -Account $account -StateRoot $Root -IssueNumber 60; '' } catch { $_.Exception.Message }
    $silent = try { $null = Invoke-QueueBankedReset -Config (& $commandConfig 'silent') -Account $account -StateRoot $Root -IssueNumber 60; '' } catch { $_.Exception.Message }
    $missing = try { $null = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $Root -IssueNumber 60; '' } catch { $_.Exception.Message }
    Assert-That ($failed -match 'exit code 2' -and $silent -match 'printed nothing' -and $missing -match 'Resets.RedeemCommand') 'a failing, silent or unconfigured reset command is an error, never a redemption'

    # The command writes one audit file per attempt; the engine reports each once.
    New-QueueFakeIssue -Number 60 -Title 'Master issue' -Labels @()
    $audit = Join-Path $Root 'banked-resets'
    $null = New-Item -ItemType Directory -Force -Path $audit
    [IO.File]::WriteAllText((Join-Path $audit 'audit-a1.json'), ('{{"id":"a1","at":"{0}","account":"codex:test","issue":60,"outcome":"reset","weekly":96}}' -f $Now.ToString('o')))
    Sync-QueueResetAudit -RunRoot $Root -MasterIssue "$Repository#60"
    Sync-QueueResetAudit -RunRoot $Root -MasterIssue "$Repository#60"
    Assert-That ((Get-QueueIssue -Repository $Repository -Number 60).comments.Count -eq 1 -and
        @(Get-Content -LiteralPath (Join-Path $Root 'queue-ledger.jsonl')).Count -eq 1) 'reset audit logs the outcome and comments once per confirmed redemption'
}
