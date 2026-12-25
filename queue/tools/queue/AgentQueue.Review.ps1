Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'AgentQueue.GeminiReview.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Cloud.ps1')

# Worker rounds for the parallel host: one runner call (implement, fix, review, judgment), the
# cross-family reviewer and the briefs that send an implementer back. Used by Invoke-QueueTask
# when it runs with -Review / -MaxFixRounds (the single-slot queue keeps neither).

function Get-QueueRunnerScript {
    return (Join-Path $PSScriptRoot 'Invoke-AgentRunner.ps1')
}

function Invoke-QueueWorkerRun {
    <# One agent CLI run in Work with PromptText, its files in Dir. Returns the parsed result, the
       session id and the token usage; never decides whether the work is good.
       With a Cloud plan (Resolve-QueueCloudPlan) the run happens in the provider's cloud; ResumeSession is
       then a cloud session. One that is gone is replaced by a fresh one, and when no cloud session takes the
       round it runs here as usual, both from FreshPrompt. Execution says where it ran, CloudProblem why not
       in the cloud. #>
    param(
        [Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$PromptText,
        [Parameter(Mandatory)]$Account, [Parameter(Mandatory)]$Model, [Parameter(Mandatory)][string]$SchemaPath,
        [Parameter(Mandatory)][string]$RunId, [string]$Role = 'implement', [string]$ResumeSession = '',
        [string]$RefinementStatePath = '', [double]$MaxMinutes = 0, [switch]$ReadOnly, [switch]$NoEdits, [switch]$NoTools, [int]$IssueNumber = 0,
        [string]$CostDifficulty = '', [string]$CostRole = '', $Cloud = $null, [string]$FreshPrompt = ''
    )
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    if (-not $FreshPrompt) { $FreshPrompt = $PromptText }
    $promptPath = Join-Path $Dir 'prompt.md'
    [IO.File]::WriteAllText($promptPath, $PromptText, [Text.UTF8Encoding]::new($false))
    $resultPath = Join-Path $Dir $(if ($Role -in @('implement', 'fix')) { 'last-result.json' } else { "$Role-result.json" })
    $eventsPath = Join-Path $Dir 'events.jsonl'
    $stderrPath = Join-Path $Dir 'stderr.log'
    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    Set-QueueAgentAccountEnvironment -Account $Account
    $started = Get-Date
    $runnerArgs = @{
        Runtime = $Account.Provider; RepoRoot = $Work; PromptPath = $promptPath; ResultPath = $resultPath; EventsPath = $eventsPath
        StderrPath = $stderrPath; SchemaPath = $SchemaPath; Model = [string]$Model.Model; ReasoningEffort = [string]$Model.Effort
        RefinementStatePath = $RefinementStatePath; RunId = $RunId; ResumeSession = $ResumeSession; MaxMinutes = $MaxMinutes
    }
    if ($ReadOnly) { $runnerArgs.ReadOnly = $true }
    if ($NoEdits) { $runnerArgs.NoEdits = $true }
    if ($NoTools) { $runnerArgs.NoTools = $true }
    $api = Test-QueueApiAccount $Account
    if ($api) {
        # Every round (implement, each fix) re-checks the free-only setup and that the credits were
        # not already reported used up this cycle.
        $status = Get-QueueApiStatus -Account $Account
        if (-not $status.Eligible) {
            # Worded as spent credits, so the host classifies it as capacity and cools the account down.
            $why = "Out of credits for the queue's API account (used up or unverified); no API run started: $($status.Reason)"
            [IO.File]::WriteAllText($stderrPath, $why, [Text.UTF8Encoding]::new($false))
            Write-Host $why
            return [pscustomobject]@{
                Run = $null; ExitCode = 1; Result = $null; ResultPath = $resultPath; EventsPath = $eventsPath; StderrPath = $stderrPath; Stderr = $why
                Session = ''; Usage = (Get-QueueRunUsage -EventsPath ''); Minutes = 0.0; Dir = $Dir; Execution = 'local'; CloudProblem = ''; CloudEvidence = @()
            }
        }
        $runnerArgs.ApiKeyFile = (Get-QueueApiPaths -Account $Account).KeyPath
    }
    $history = Start-QueueCostAttempt $Account $Model $RunId $(if ($CostRole) { $CostRole } else { $Role }) $IssueNumber $ResumeSession $CostDifficulty `
        (Get-Variable Repository -ValueOnly -ErrorAction SilentlyContinue) (Get-Variable StateRoot -ValueOnly -ErrorAction SilentlyContinue)
    $worker = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        $cloudRun = $null
        $cloudProblem = ''
        if ($null -ne $Cloud -and $Cloud.Use) {
            $cloudArgs = @{ Work = $Work; Dir = $Dir; IssueNumber = $IssueNumber; RunId = $RunId; Account = $Account; Model = $Model; Plan = $Cloud; SchemaPath = $SchemaPath; ResultPath = $resultPath }
            $cloudRun = Invoke-QueueCloudRun @cloudArgs -PromptText $PromptText -ResumeSession $ResumeSession
            if (-not $cloudRun.Started -and $ResumeSession) {
                Write-Host 'The earlier cloud session cannot go on; starting a fresh one from the saved work.'
                $cloudRun = Invoke-QueueCloudRun @cloudArgs -PromptText $FreshPrompt
            }
            if (-not $cloudRun.Started) {
                $cloudProblem = $cloudRun.Problem
                Write-QueueStep -Step 'running on this host' -Detail 'no cloud session took this round'
                $cloudRun = $null
                [IO.File]::WriteAllText($promptPath, $FreshPrompt, [Text.UTF8Encoding]::new($false))
                $runnerArgs.ResumeSession = ''
            }
        }
        $run = if ($null -ne $cloudRun) { [pscustomobject]@{ ExitCode = $cloudRun.ExitCode; EventsPath = $eventsPath; StderrPath = $stderrPath; Permissions = $null } }
        else { & (Get-QueueRunnerScript) @runnerArgs }
        $clock.Stop()
        $run = @($run) | Select-Object -Last 1
        if ($null -ne $run -and $run.PSObject.Properties.Name -contains 'Permissions' -and $null -ne $run.Permissions) {
            $run.Permissions | Add-Member -NotePropertyName account -NotePropertyValue $Account.Key -Force
            Write-QueueJson -Path (Join-Path $Dir 'permissions.json') -Value $run.Permissions
        }
        # Once, reading a 43 MB events file after the run was a silent stretch of about twenty minutes.
        # It is a step of its own now, with the file size, so a slow read is visible as such.
        $eventsSize = 0
        try { if (Test-Path -LiteralPath $eventsPath) { $eventsSize = (Get-Item -LiteralPath $eventsPath).Length } } catch { }
        Write-QueueStep -Step "reading the $Role run's events" -Detail ('{0:N1} MB' -f ($eventsSize / 1MB))
        $stderr = ''
        if (Test-Path -LiteralPath $stderrPath) { $stderr = [string](Get-Content -Raw -LiteralPath $stderrPath) }
        if ($api) {
            # Anthropic's own refusal is the stop: rest the account until the credits renew.
            $null = Update-QueueApiAfterRun -Account $Account -ErrorText ($stderr + "`n" + (Get-QueueProviderErrorText -EventsPath $eventsPath))
        }
        $exit = -1
        if ($null -ne $run -and $run.PSObject.Properties.Name -contains 'ExitCode') { $exit = [int]$run.ExitCode }
        $worker = [pscustomobject]@{
            Run = $run; ExitCode = $exit; Result = (Read-QueueJson -Path $resultPath); ResultPath = $resultPath; EventsPath = $eventsPath
            StderrPath = $stderrPath; Stderr = $stderr; Session = (Get-QueueRunSessionId -EventsPath $eventsPath)
            Usage = (Get-QueueRunUsage -EventsPath $eventsPath); Minutes = ((Get-Date) - $started).TotalMinutes; Dir = $Dir
            Execution = $(if ($null -ne $cloudRun) { 'cloud' } else { 'local' }); CloudProblem = $cloudProblem
            CloudEvidence = @(if ($null -ne $cloudRun) { $cloudRun.Evidence })
        }
        return $worker
    }
    finally { Complete-QueueCostAttempt $history $Account $worker $clock.Elapsed.TotalSeconds }
}

function Test-QueueEmptyTaskResult {
    <# A schema-valid but empty report is no report. #>
    param($Result)
    if ($null -eq $Result -or [string]$Result.status -ne 'completed') { return $false }
    return (-not ([string]$Result.summary).Trim() -or -not ([string]$Result.commit_title).Trim())
}

function Get-QueueWorktreeFingerprint {
    param([Parameter(Mandatory)][string]$Work)
    return (Get-QueueTreeFingerprint -RepoRoot $Work)
}

function Select-QueueReviewerAccount {
    <# A reviewer from another model family than the implementer when one has capacity; the same
       family only as a fallback (said so in the report). #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$ImplementerProvider,
        [hashtable]$InFlight = @{}, [scriptblock]$QuotaReader = $null)
    $providers = @('claude', 'codex' | Where-Object { $_ -ne $ImplementerProvider })
    if ($ImplementerProvider -in @('claude', 'codex')) { $providers += $ImplementerProvider }
    $skips = @()
    $times = @()
    foreach ($provider in $providers) {
        $pick = Select-QueueAgentAccount -Config $Config -RunRoot $StateRoot -RunnerAgent $provider -InFlight $InFlight -QuotaReader $QuotaReader -ForReview
        if ($null -ne $pick.Account) {
            return [pscustomobject]@{ Account = $pick.Account; CrossFamily = ($provider -ne $ImplementerProvider); Reason = $pick.Reason }
        }
        $skips += @($pick.Skipped)
        if (@($pick.Skipped).Count -and $pick.RetryAt) { $times += $pick.RetryAt }
    }
    $temporary = $skips.Count -gt 0 -and @($skips | Where-Object { $_.Kind -ne 'temporary' }).Count -eq 0
    $reason = if ($skips.Count) { ($skips | ForEach-Object { "$($_.Name): $($_.Reason)" }) -join '; ' } else { 'No configured subscription reviewer account.' }
    return [pscustomobject]@{ Account = $null; CrossFamily = $false; Reason = $reason; Temporary = $temporary
        RetryAt = ($times | Sort-Object | Select-Object -First 1) }
}

function Test-QueueReviewDeferred {
    param($Review)
    return ($Review.Verdict -eq 'none' -and -not $Review.ModelIncompatible -and
        $Review.PSObject.Properties.Name -contains 'Temporary' -and [bool]$Review.Temporary)
}

function Invoke-QueueReview {
    <# Runs the independent reviewer on the uncommitted change in Work. Returns Verdict
       (accept | fix_needed | reject | none), the review JSON and a Problem when there is no verdict. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$BaseSha, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$StateRoot,
        [Parameter(Mandatory)][string]$ImplementerProvider, [Parameter(Mandatory)][string]$RunId, $ImplementerResult = $null,
        # Effort follows the task's difficulty (low: the config's low model and effort); the tier is
        # what evidence the reviewer may ask for.
        [ValidateSet('low', 'high', 'complex', 'modeling')][string]$Difficulty = 'high', [ValidateSet('light', 'full')][string]$Validation = 'light',

        [string]$Role = 'review',
        # A later round: the earlier findings and the diff since that round. The reviewer only checks
        # those findings and reports new bugs.
        [string[]]$PriorFindings = @(), [string]$DeltaDiff = '', [switch]$LaterRound, [scriptblock]$OnReviewer = $null)
    # An account that rejects the configured model (model_not_found) is cooled down and the next
    # reviewer is tried, at most MaxReviewerAttempts in all; never the same account and model again.
    $tierText = if ($Validation -eq 'light') {
        '`light`: verify the changed behavior through the focused acceptance checks. Record missing evidence in evidence_gaps.'
    }
    else {
        '`full`: check the complete task acceptance criteria, including behavior and layout where applicable. Unverified parts are `evidence_gaps`; only an unplayed primary acceptance check is a missed requirement.'
    }
    $later = ''
    if ($LaterRound) {
        $diff = if ($DeltaDiff.Length -gt 60000) { $DeltaDiff.Substring(0, 60000) + "`n... (truncated; read the rest with git diff)" } else { $DeltaDiff }
        $later = "`n**This is a later review round.** The implementer was sent back with the findings below and changed the work. " +
            "Only (1) confirm each earlier finding is fixed (list any that is not in ``requirements_missed`` or ``bugs``, as before) and (2) report NEW bugs in what changed. " +
            "Raise no new evidence demands and no new requirements: anything else goes in ``evidence_gaps`` at most.`n`nEarlier findings:`n" +
            $(if (@($PriorFindings).Count) { (@($PriorFindings) | ForEach-Object { "- $_" }) -join "`n" } else { '- (none recorded)' }) +
            "`n`nThe change since that round:`n`n``````diff`n$diff`n```````n"
    }
    $prompt = (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'review-prompt.md')).Replace('{PROJECT}', [string]$script:QueueProject.Name).Replace('{ISSUE}', "$IssueNumber").Replace('{BASE}', $BaseSha).Replace('{VALIDATION}', $tierText).Replace('{LATER_ROUND}', $later)
    if ($null -ne $ImplementerResult) { Write-QueueJson -Path (Join-Path (Get-QueueRunRoot -RepoRoot $Work) 'result.json') -Value $ImplementerResult }
    # Gemini has a separate, optional attempt before the established reviewer selection.
    $geminiArgs = @{ Work = $Work; Dir = (Join-Path $Dir 'gemini'); IssueNumber = $IssueNumber; BaseSha = $BaseSha
        Config = $Config; StateRoot = $StateRoot; RunId = $RunId; Prompt = $prompt; ImplementerResult = $ImplementerResult
        ImplementerProvider = $ImplementerProvider; Role = $Role }
    $geminiStatus = @{}
    if (-not $LaterRound -or $DeltaDiff.Length -le 60000) {
        $gemini = Invoke-QueueGeminiReview @geminiArgs -Status $geminiStatus
        if ($null -ne $gemini) { return $gemini }
        if ($geminiStatus['Changed']) {
            return [pscustomobject]@{ Verdict = 'none'; Review = $null; Problem = $geminiStatus['Problem']
                Account = $null; Model = $null; Usage = $null; Minutes = 0; CrossFamily = $false
                ModelIncompatible = $false; Rejected = @(); WorktreeChanged = $true }
        }
    }
    $rejected = @()
    $attempts = [int](Get-QueueConfigValue -Config $Config -Name 'MaxReviewerAttempts' -Default 3)
    $select = {
        $candidate = Select-QueueReviewerAccount -Config $Config -StateRoot $StateRoot -ImplementerProvider $ImplementerProvider `
            -InFlight (Get-QueueInFlightAccounts -StateRoot $StateRoot -ExcludeRun $RunId)
        if ($OnReviewer -and $candidate.Account) { & $OnReviewer $candidate.Account.Key }
        $candidate
    }
    for ($try = 1; $try -le $attempts + 1; $try++) {
        $pick = if ($OnReviewer) { Invoke-QueueStateLocked -Name (Join-Path $StateRoot 'account-selection') -Action $select } else { & $select }
        if ($null -eq $pick.Account) {
            $why = "No reviewer account is available: $($pick.Reason)"
            if ($rejected.Count) { $why = "No compatible reviewer is left: $($rejected -join '; ') rejected the configured model. $why" }
            if ($geminiStatus['Problem']) { $why = "$($geminiStatus['Problem']). $why" }
            $temporary = -not $rejected.Count -and -not $geminiStatus['Problem'] -and
                (($pick.PSObject.Properties.Name -contains 'Temporary' -and $pick.Temporary) -or
                    ($pick.Reason -eq 'No configured subscription reviewer account.' -and $geminiStatus['RetryAt']))
            if ($geminiStatus['RetryAt']) { $why += ' Gemini is busy or cooling down.' }
            $times = @($geminiStatus['RetryAt'])
            if ($pick.PSObject.Properties.Name -contains 'RetryAt') { $times += $pick.RetryAt }
            return [pscustomobject]@{ Verdict = 'none'; Review = $null; Problem = $why; Account = $null; Model = $null; Usage = $null; Minutes = 0; CrossFamily = $false
                ModelIncompatible = ($rejected.Count -gt 0); Rejected = @($rejected); Temporary = [bool]$temporary
                RetryAt = ($times | Where-Object { $_ } | Sort-Object | Select-Object -First 1); GeminiWaiting = [bool]$geminiStatus['RetryAt'] }
        }
        if ($try -gt $attempts) { break }
        $model = Resolve-QueueModel -Config $Config -Provider $pick.Account.Provider -Difficulty $Difficulty -AccountEntry $pick.Account
        $before = Get-QueueWorktreeFingerprint -Work $Work
        Register-QueueAccountUse -RunRoot $StateRoot -Account $pick.Account
        $runDir = if ($try -eq 1) { $Dir } else { "$Dir-model-$try" }
        $run = Invoke-QueueWorkerRun -Work $Work -Dir $runDir -PromptText $prompt -Account $pick.Account -Model $model -SchemaPath (Join-Path $PSScriptRoot 'review.schema.json') `
            -RunId $RunId -Role $Role -NoEdits -MaxMinutes 90 -IssueNumber $IssueNumber -CostDifficulty $Difficulty
        $problem = ''
        $verdict = 'none'
        if ($null -eq $run.Result -or $run.Result.PSObject.Properties.Name -notcontains 'verdict' -or
            [string]$run.Result.verdict -notin @('accept', 'fix_needed', 'reject')) { $problem = 'The reviewer returned no verdict.' }
        else { $verdict = [string]$run.Result.verdict }
        $changed = (Get-QueueWorktreeFingerprint -Work $Work) -ne $before
        if ($changed) {
            # A reviewer that edits is not independent; its verdict does not count and the edits stay
            # visible to the next round (the task commit shows them).
            $problem = 'The reviewer changed files in the worktree, so its verdict was discarded.'
            $verdict = 'none'
        }
        Add-QueueUsageRecord -StateRoot $StateRoot -IssueNumber $IssueNumber -Role $Role -RunId $RunId -Runtime $pick.Account.Provider -Account $pick.Account.Key `
            -Model ([string]$model.Model) -Minutes $run.Minutes -Usage $run.Usage -Outcome $verdict
        if ($problem -and -not $changed -and $null -eq $run.Result -and
            ($run.PSObject.Properties.Name -notcontains 'ResultPath' -or -not (Test-Path -LiteralPath $run.ResultPath))) {
            $providerError = [string]$run.Stderr + "`n" + (Get-QueueProviderErrorText -EventsPath $run.EventsPath)
            $kind = Get-QueueFailureKind -Text $providerError
            if ($kind -eq 'model') {
                Set-QueueAccountCooldown -RunRoot $StateRoot -Account $pick.Account -Minutes 720 -Reason "model $($model.Model) not offered"
                $rejected += "$($pick.Account.Key) ($($model.Model))"
                continue
            }
            if ($kind -eq 'login') { Set-QueueAccountCooldown -RunRoot $StateRoot -Account $pick.Account -Minutes 720 -Reason $kind }
            if ($kind -eq 'capacity' -and ($providerError -match $script:QueueAccountSpentPattern -or
                    $providerError -match '(?i)rate.limit.(exceeded|reached)|too many requests|resource_exhausted|\b429\b')) {
                Set-QueueAccountCooldown -RunRoot $StateRoot -Account $pick.Account -Minutes ([int]$Config.CapacityCooldownMinutes) -Reason $kind
                continue
            }
        }
        return [pscustomobject]@{ Verdict = $verdict; Review = $(if ($verdict -ne 'none') { $run.Result }); Problem = $problem; Account = $pick.Account; Model = $model
            Usage = $run.Usage; Minutes = $run.Minutes; CrossFamily = $pick.CrossFamily; ModelIncompatible = $false; Rejected = @($rejected); WorktreeChanged = $changed }
    }
    $problem = if ($rejected.Count) { "No compatible reviewer after $attempts attempts: $($rejected -join '; ') rejected the configured model." } else { "No verdict after $attempts reviewer attempts hit capacity limits." }
    return [pscustomobject]@{ Verdict = 'none'; Review = $null; Problem = $problem
        Account = $null; Model = $null; Usage = $null; Minutes = 0; CrossFamily = $false; ModelIncompatible = ($rejected.Count -gt 0); Rejected = @($rejected) }
}

function Get-QueueReviewList {
    <# One list field of a review result (an older result may lack it). #>
    param($Review, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Review -or $Review.PSObject.Properties.Name -notcontains $Name) { return @() }
    return @(@($Review.$Name) | Where-Object { ([string]$_).Trim() })
}

function Test-QueueReviewBlocks {
    <# Whether a verdict sends the work back. A fix_needed with nothing but evidence_gaps does not. #>
    param([Parameter(Mandatory)][string]$Verdict, $Review)
    if ($Verdict -eq 'accept') { return $false }
    if ($Verdict -ne 'fix_needed') { return $true }
    return (@(Get-QueueReviewList $Review 'requirements_missed') + @(Get-QueueReviewList $Review 'bugs') + @(Get-QueueReviewList $Review 'rule_violations')).Count -gt 0
}

function Test-QueueDocsOnlyChange {
    <# A change touching only docs/ and progress/ gets no reviewer. #>
    param([AllowNull()][string[]]$Paths)
    $list = @($Paths | Where-Object { $_ })
    return ($list.Count -gt 0 -and @($list | Where-Object { -not ($_.StartsWith('docs/') -or $_.StartsWith('progress/')) }).Count -eq 0)
}

function Format-QueueReviewLine {
    param($Review)
    if ($null -eq $Review -or $null -eq $Review.Account) { return 'review: not run' }
    $family = if ($Review.CrossFamily) { 'cross-family' } else { 'SAME family (no other runtime had capacity)' }
    $summary = ''
    if ($null -ne $Review.Review) { $summary = ([string]$Review.Review.summary).Trim() }
    if ($summary.Length -gt 300) { $summary = $summary.Substring(0, 300) + '...' }
    return ('{0} by {1} {2} ({3}){4}' -f $Review.Verdict, $Review.Account.Provider, $Review.Model.Model, $family, $(if ($summary) { ": $summary" } else { '' }))
}

# ---- Step comments: every gate run and every review is posted on the issue as it happens, so
# the issue keeps the history of a task (rounds that failed and were fixed included), not only
# its final outcome. Short on purpose; the final comment still carries the whole report.

function Format-QueueGateStepComment {
    <# One comment for one round of host gates: each gate's line, and for a failure the first
       lines of its diagnosis. Reused (unchanged tree) results say so. #>
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][int]$Round, [string]$RunId = '',
        [string[]]$Lines = @(), [string]$FailureDetail = '', [switch]$Reused, [int]$MaxDetailLines = 40, [string]$Where = '')
    $failed = [bool]$FailureDetail
    if (-not $Where) { $Where = "round $Round" }
    $head = '**Host gates, {0}: {1}**' -f $Where, $(if ($failed) { 'failed' } else { 'passed' })
    if ($Reused) { $head += ' (not rerun: no file changed since the last run)' }
    $text = New-Object System.Collections.Generic.List[string]
    $text.Add("<!-- $script:QueueMarkerPrefix-step kind=gates round=$Round run=$RunId -->")
    $text.Add($head)
    $text.Add('')
    foreach ($line in @($Lines | Where-Object { $_ })) { $text.Add("- $line") }
    if ($failed) {
        $detail = @(([string]$FailureDetail) -split "`r?`n")
        $more = $detail.Count - $MaxDetailLines
        $text.Add('')
        $text.Add('```text')
        foreach ($line in @($detail | Select-Object -First $MaxDetailLines)) { $text.Add(($line -replace '```', "'''")) }
        if ($more -gt 0) { $text.Add("... $more more line(s) in the gate log") }
        $text.Add('```')
    }
    return ($text -join "`n")
}

function Format-QueueReviewStepComment {
    <# One comment for one independent review: who reviewed, the verdict, the summary and every
       finding by kind. #>
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][int]$Round, [string]$RunId = '',
        [Parameter(Mandatory)]$Review, [string]$Note = '', [string]$Where = '')
    $who = 'no reviewer'
    if ($null -ne $Review.Account) {
        $who = '{0} {1}' -f $Review.Account.Provider, $Review.Model.Model
        if ($Review.PSObject.Properties.Name -contains 'CrossFamily') { $who += $(if ($Review.CrossFamily) { ', cross-family' } else { ', same family' }) }
    }
    if (-not $Where) { $Where = "round $Round" }
    $text = New-Object System.Collections.Generic.List[string]
    $text.Add("<!-- $script:QueueMarkerPrefix-step kind=review round=$Round run=$RunId -->")
    $text.Add(('**Independent review, {0}: {1}** ({2})' -f $Where, $Review.Verdict, $who))
    if ($Review.Problem) { $text.Add(''); $text.Add([string]$Review.Problem) }
    if ($null -ne $Review.Review) {
        $summary = ([string]$Review.Review.summary).Trim()
        if ($summary) { $text.Add(''); $text.Add($summary) }
        foreach ($section in @(@('requirements_missed', 'Requirements missed'), @('bugs', 'Bugs'), @('rule_violations', 'Rule violations'), @('evidence_gaps', 'Evidence gaps'))) {
            $items = @(Get-QueueReviewList $Review.Review $section[0])
            if ($items.Count -eq 0) { continue }
            $text.Add('')
            $text.Add("$($section[1]):")
            foreach ($item in $items) { $text.Add("- $item") }
        }
    }
    if ($Note) { $text.Add(''); $text.Add("_$($Note)_") }
    return ($text -join "`n")
}

function New-QueueFixBrief {
    <# The message that sends the implementer back: what is wrong, and what done looks like. #>
    param([Parameter(Mandatory)][ValidateSet('result', 'gates', 'review', 'conflict', 'judgment')][string]$Kind,
        [Parameter(Mandatory)][int]$IssueNumber, [string]$Detail = '', $Review = $null, [string[]]$Files = @(), [int]$Round = 1, [int]$MaxRounds = 2)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("## Queue fix round $Round of $MaxRounds for issue #$IssueNumber")
    $lines.Add('')
    switch ($Kind) {
        'result' {
            $lines.Add('Your previous run ended without a usable structured result:')
            $lines.Add('')
            $lines.Add($Detail)
            $lines.Add('')
            $lines.Add('Check the work in the worktree, finish whatever is missing, and return the complete result JSON for the whole task, with a real `summary` and `commit_title`.')
        }
        'gates' {
            $lines.Add('A host gate failed, so the change cannot be published:')
            $lines.Add('')
            $lines.Add('```text')
            $lines.Add($Detail)
            $lines.Add('```')
            $lines.Add('')
            $lines.Add('Fix the cause (not the test), run the affected check once, and return the complete result again. The host reruns its gates only when a file changed: returning the same tree repeats this failure without running anything.')
        }
        'review' {
            $lines.Add('An independent reviewer from another model family checked your change and asks for fixes.')
            if ($null -ne $Review) {
                foreach ($section in @(@{ T = 'Requirements missed'; I = @($Review.requirements_missed) }, @{ T = 'Bugs'; I = @($Review.bugs) }, @{ T = 'Rule violations'; I = @($Review.rule_violations) })) {
                    $items = @($section.I | Where-Object { $_ })
                    if ($items.Count -eq 0) { continue }
                    $lines.Add('')
                    $lines.Add("**$($section.T)**")
                    foreach ($item in $items) { $lines.Add("- $item") }
                }
                if (([string]$Review.fix_instructions).Trim()) { $lines.Add(''); $lines.Add('**Fix instructions**'); $lines.Add(([string]$Review.fix_instructions).Trim()) }
                $gaps = @(Get-QueueReviewList $Review 'evidence_gaps')
                if ($gaps.Count) {
                    $lines.Add(''); $lines.Add('**Unverified (not blocking; cover it if it is cheap while you fix the points above)**')
                    foreach ($g in $gaps) { $lines.Add("- $g") }
                }
            }
            $lines.Add('')
            $lines.Add('Apply every point, or say in `deviations` why one is wrong. Re-run the checks that cover the changed code, then return the complete result again.')
        }
        'conflict' {
            $lines.Add('Other work landed on the target branch while you worked. The queue merged it into your worktree; these files conflict and hold git conflict markers (<<<<<<< / ======= / >>>>>>>):')
            $lines.Add('')
            foreach ($f in @($Files)) { $lines.Add("- ``$f``") }
            $lines.Add('')
            if ($Detail) { $lines.Add($Detail); $lines.Add('') }
            $lines.Add('Resolve every conflict so both intents survive' + $(if ($Detail) { '' } else { ' (read what landed with read-only `git log -p` / `git show`)' }) + ', re-run the affected checks, and return the complete result again. The host concludes the merge; do not run git commands that change state.')
        }
        'judgment' {
            $lines.Add($Detail)
            $lines.Add('')
            $lines.Add('Return the complete result JSON for the whole task when done.')
        }
    }
    return ($lines -join "`n")
}

function Save-QueueConflictFiles {
    <# For a worker whose sandbox cannot run git: writes both sides of every conflicting file, and what landed,
       into <worktree>\.agent-run\conflict (git-ignored, emptied first). Returns the brief's text about them,
       or '' when they could not be written: the conflict markers are then all the worker has. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$TaskCommit, [Parameter(Mandatory)][string]$LandedCommit,
        [Parameter(Mandatory)][string[]]$Files)
    try {
        $runDir = Join-Path $Work '.agent-run'
        $item = Get-Item -LiteralPath $runDir -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "the worktree's .agent-run is a link" }
        $root = Join-Path $runDir 'conflict'
        Remove-QueueBrowserFolder -Path $root
        $utf8 = [Text.UTF8Encoding]::new($false)
        $base = (Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('merge-base', $TaskCommit, $LandedCommit)).Trim()
        foreach ($side in @(@('before', $base), @('task', $TaskCommit), @('landed', $LandedCommit))) {
            foreach ($file in $Files) {
                # A file one side added or deleted has no copy there; a binary one is no use as text.
                $content = Invoke-QueueGit -RepoRoot $Work -Arguments @('show', "$($side[1]):$file")
                if ($content.ExitCode -ne 0 -or ([string]$content.Output).Contains([string][char]0)) { continue }
                $path = Join-Path (Join-Path $root $side[0]) ($file.Replace('/', [IO.Path]::DirectorySeparatorChar))
                $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
                [IO.File]::WriteAllText($path, ([string]$content.Output + "`n"), $utf8)
            }
        }
        $null = New-Item -ItemType Directory -Force -Path $root
        $log = Invoke-QueueGitChecked -RepoRoot $Work -Arguments (@('log', '--no-merges', '--format=commit %h %s%n%n%b', "$base..$LandedCommit", '--') + $Files)
        $diff = Invoke-QueueGitChecked -RepoRoot $Work -Arguments (@('diff', $base, $LandedCommit, '--') + $Files)
        [IO.File]::WriteAllText((Join-Path $root 'landed.patch'), "$log`n`n$diff`n", $utf8)
        return 'Git cannot run in your sandbox, so the host wrote what you need into `.agent-run/conflict/`: `landed.patch` (the commits that landed in these files, with their messages and diff), and each file as it was `before/` both changes, in your `task/` and as it `landed/`. They are reading copies: resolve the markers in the real files.'
    }
    catch {
        Write-Warning "Could not write the conflict files for the worker: $($_.Exception.Message)"
        return ''
    }
}

function New-QueueFreshSeed {
    <# Context for a fresh session that replaces one too large or gone: the notes, the diff stat
       and the brief, on top of the normal task prompt. The stat leaves out what the worktree got by merging
       Target (a conflict or gate round after publication): that work is not the task's. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$BaseSha, [string]$Target = '', [string]$Notes = '', [Parameter(Mandatory)][string]$Brief)
    $against = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
    if ($against.ExitCode -ne 0 -and $Target) { $against = Invoke-QueueGit -RepoRoot $Work -Arguments @('merge-base', 'HEAD', "origin/$Target") }
    if ($against.ExitCode -eq 0) { $BaseSha = ([string]$against.Output).Trim() }
    $stat = Invoke-QueueGit -RepoRoot $Work -Arguments @('diff', '--stat', $BaseSha)
    $untracked = Invoke-QueueGit -RepoRoot $Work -Arguments @('ls-files', '--others', '--exclude-standard')
    $text = "A previous session already worked on this task; its changes are in this worktree (compared with $BaseSha, the target branch it builds on):`n`n" +
        '```text' + "`n" + [string]$stat.Output + "`n" + [string]$untracked.Output + "`n" + '```' + "`n`n"
    if ($Notes) { $text += "Queue notes on this task so far:`n`n$Notes`n`n" }
    return $text + $Brief
}
