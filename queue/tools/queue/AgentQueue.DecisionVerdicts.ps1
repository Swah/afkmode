. (Join-Path $PSScriptRoot 'AgentQueue.IssueRequests.ps1')

$script:QueueDecisionLabels = @('decision:accept', 'decision:alt-1', 'decision:alt-2', 'decision:alt-3', 'decision:amend', 'decision:reject')

function Get-QueueDecisionPlan {
    param($Issue, [object[]]$Events, [string]$Repository, [scriptblock]$GetParent, [object[]]$Comments = @(), $Config = $null, [string[]]$TrustedLogins = @())
    $trusted = if ($TrustedLogins.Count -gt 0) { @($TrustedLogins) } else { @(Get-QueueTrustedLogins -Repository $Repository -Config $Config) }
    if ($Issue.state -ne 'OPEN' -or $Issue.title -notmatch '^\[decision\] .+' -or $trusted -notcontains [string]$Issue.author.login) { return $null }
    $labels = @(Get-LabelNames -Issue $Issue | Where-Object { $_ -in $script:QueueDecisionLabels })
    if (-not $labels.Count) { return $null }
    if ($labels.Count -ne 1) { throw 'Apply exactly one decision verdict label.' }
    $verdict = $labels[0]
    $last = $Events | Where-Object { $_.event -in @('labeled', 'unlabeled') -and $_.label.name -eq $verdict } | Select-Object -Last 1
    if ($null -eq $last -or $last.event -ne 'labeled' -or $trusted -notcontains [string]$last.actor.login) { throw 'A trusted maintainer must apply the verdict label.' }
    if ($verdict -eq 'decision:reject') { return [pscustomobject]@{ verdict = $verdict; packet = $null; admitted = $false } }
    $body = [string]$Issue.body
    $metadata = Get-QueueMetadataBlock -Body $body
    $links = [regex]::Matches($body, '(?im)^Parent investigation:[^\r\n]*')
    if ($links.Count) {
        $link = [regex]::Match($links[0].Value, '^Parent investigation:\s*https://github\.com/' + [regex]::Escape($Repository) + '/issues/(\d+)\s*$')
        if ($links.Count -ne 1 -or -not $link.Success) {
            throw 'Parent investigation must identify one issue in this repository.'
        }
        $parent = & $GetParent ([int]$link.Groups[1].Value)
        if ($null -eq $parent -or $trusted -notcontains [string]$parent.author.login) { throw 'Parent investigation must be written by a trusted maintainer.' }
        $metadata = Get-QueueMetadataBlock -Body ([string]$parent.body)
    }
    $branches = [regex]::Matches($metadata, '(?m)^target_branch:[^\r\n]*')
    $branch = Get-MetadataValue -Body $metadata -Name 'target_branch'
    if ($branches.Count -ne 1 -or $branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or
        $branch -match '\.\.|//|/$|/\.|(?:^|/)\.|\.lock(?:/|$)|\.$') { throw 'Supply one valid target_branch in the decision or its parent investigation.' }
    $choice = 'Implement the recommendation.'
    if ($verdict -match '^decision:alt-([123])$') {
        $option = $Matches[1]
        if ($body -notmatch "(?im)^#{2,3}\s+Alternative $option\b") { throw "Add the Alternative $option section before applying its verdict." }
        $choice = "Implement Alternative $option."
    }
    if ($verdict -eq 'decision:accept' -and $body -notmatch '(?im)^#{2,3}\s+Recommendation\b') { throw 'Add a Recommendation section before accepting.' }
    if ($verdict -eq 'decision:amend') {
        $comment = $Comments | Where-Object { $trusted -contains [string]$_.author.login -and $_.body -and
            $_.body -notmatch ('<!--\s*' + $script:QueueMarkerPrefix + '') } | Select-Object -Last 1
        if ($null -eq $comment) { throw 'Add a maintainer comment with the binding amendment.' }
        $choice = "Implement the owner amendment in comment $($comment.id).`n`n> " + (([string]$comment.body).Trim() -replace '\r?\n', "`n> ")
    }
    $marker = "<!-- $($script:QueueMarkerPrefix)-decision:$($Issue.number) -->"
    $title = '[agent-task] Implement owner decision: ' + $Issue.title.Substring(11).Trim()
    if ($title.Length -gt 200) { $title = $title.Substring(0, 200).TrimEnd() }
    $packetBody = @"
``````yaml
queue_schema: 1
priority: 50
difficulty: high
agent: any
run_tests: true
validation: light
depends_on: []
target_branch: "$branch"
origin: owner-design
``````

## Summary

$choice

## Decision context

Decision issue #$($Issue.number)

$body

$marker
"@
    return [pscustomobject]@{ verdict = $verdict; admitted = $false; packet = [pscustomobject]@{
        title = $title; body = $packetBody; marker = $marker; attempts = 0; attempted_at = ''; number = 0
    } }
}

function Get-QueueDecisionEvents {
    param([string]$Repository, [int]$Number)
    if (Get-QueueFakeGitHubRoot) {
        return @(Get-CodexRateLimitProperty (Get-QueueIssue -Repository $Repository -Number $Number) 'events')
    }
    $json = Invoke-Checked gh @('api', "repos/$Repository/issues/$Number/events?per_page=100", '--paginate', '--slurp') -Capture
    $pages = ConvertFrom-Json -InputObject $json
    foreach ($page in $pages) { foreach ($event in $page) { $event } }
}

function Invoke-QueueDecisionVerdicts {
    param([string]$StateRoot, [string]$Repository, $Config = $null, [switch]$Idle)
    $effectiveConfig = if ($null -ne $Config) { $Config } else { Get-QueueConfig }
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $effectiveConfig)
    $root = Join-Path $StateRoot 'decision-verdicts'
    $clock = Join-Path $root 'last-pass.json'
    $last = Read-QueueJson -Path $clock
    if (-not $Idle -and $null -ne $last -and ([datetimeoffset]$last.at).AddMinutes(10) -gt [datetimeoffset]::UtcNow) { return }
    $null = New-Item -ItemType Directory -Force -Path $root
    Write-QueueJson -Path $clock -Value @{ at = [datetimeoffset]::UtcNow.ToString('o') }
    $candidates = @(foreach ($label in $script:QueueDecisionLabels) { Get-QueueIssueSummaries -Repository $Repository -Label $label })
    foreach ($candidate in @($candidates | Where-Object { $_.title -match '^\[decision\] ' } | Sort-Object -Property number -Unique)) {
        try {
            Invoke-QueueStateLocked -Name "issue publication $Repository" -Action {
                $number = [int]$candidate.number
                $issue = Get-QueueIssue -Repository $Repository -Number $number
                $comments = if ((Get-LabelNames -Issue $issue) -contains 'decision:amend') {
                    @(Get-QueueAllIssueComments -Repository $Repository -Number $number)
                } else { @() }
                $plan = Get-QueueDecisionPlan -Issue $issue -Events @(Get-QueueDecisionEvents -Repository $Repository -Number $number) `
                    -Repository $Repository -Comments $comments -TrustedLogins $trusted -GetParent { param($n) Get-QueueIssue -Repository $Repository -Number $n }
                if ($null -eq $plan) { return }
                $path = Join-Path $root (($Repository -replace '/', '-') + "-$number.json")
                $journal = Read-QueueJson -Path $path
                if ($null -eq $journal) {
                    $journal = $plan
                    Write-QueueJson -Path $path -Value $journal
                }
                elseif ($journal.verdict -ne $plan.verdict) { throw 'The verdict changed after publication intent was saved.' }
                $marker = "<!-- $($script:QueueMarkerPrefix)-decision-done:$number -->"
                if ($null -eq $journal.packet) {
                    Add-QueueMarkedComment -Repository $Repository -Number $number -Marker $marker -Body 'The owner rejected this proposal.'
                    Close-QueueIssue -Repository $Repository -Number $number -Reason 'not planned'
                    return
                }
                $issues = @(Get-QueueRepositoryIssues -Repository $Repository)
                $login = Get-QueuePublishingLogin
                if ($trusted -notcontains $login) {
                    throw 'The queue publishing login must be a trusted task author.'
                }
                $child = Publish-QueueJournalIssue -Entry $journal.packet -Body $journal.packet.body -Repository $Repository `
                    -Issues $issues -Login $login -Save { Write-QueueJson -Path $path -Value $journal }
                Write-QueueJson -Path $path -Value $journal
                if (-not $journal.admitted) {
                    $labels = @(Get-LabelNames -Issue $child)
                    if ($child.state -ne 'OPEN' -or @($labels | Where-Object { $_ -like 'agent:*' -and $_ -ne 'agent:ready' }).Count) {
                        throw "Decision child #$($child.number) has a conflicting state."
                    }
                    if ($labels -notcontains 'agent:ready') {
                        $fresh = Get-QueueIssue -Repository $Repository -Number $number
                        $current = Get-QueueDecisionPlan -Issue $fresh -Events @(Get-QueueDecisionEvents -Repository $Repository -Number $number) `
                            -Repository $Repository -Comments $comments -TrustedLogins $trusted -GetParent { param($n) Get-QueueIssue -Repository $Repository -Number $n }
                        if ($null -eq $current -or $current.verdict -ne $journal.verdict) { throw 'The owner changed the verdict before admission.' }
                        Set-QueueIssueLabels -Repository $Repository -Number $child.number -Add @('agent:ready')
                    }
                    $verified = Get-QueueIssue -Repository $Repository -Number $child.number
                    if ((Get-LabelNames -Issue $verified) -notcontains 'agent:ready' -or $verified.state -ne 'OPEN' -or
                        $verified.title -cne $child.title -or $verified.body -cne $child.body -or $verified.author.login -ne $login) {
                        throw "Readiness verification failed for decision child #$($child.number)."
                    }
                    $journal.admitted = $true
                    Write-QueueJson -Path $path -Value $journal
                }
                Add-QueueMarkedComment -Repository $Repository -Number $number -Marker $marker -Body "Owner verdict queued in $($child.url)." -Login $login
                Close-QueueIssue -Repository $Repository -Number $number
            }
        }
        catch { Write-Warning "Decision #$($candidate.number): $($_.Exception.Message)" }
    }
}

function Start-QueueWeeklyAudit {
    param([string]$StateRoot, [string]$Repository, $Config)
    if (-not (Get-QueueConfigValue $Config 'WeeklyAudit' $true)) { return }
    $shared = Get-QueueAccountStateRoot $StateRoot
    $folder = Join-Path $shared 'audit'
    $warning = Join-Path $folder 'warning.txt'
    if ([IO.File]::Exists($warning) -and [IO.File]::GetLastWriteTimeUtc($warning) -gt $script:AuditWarningSeen) {
        $script:AuditWarningSeen = [IO.File]::GetLastWriteTimeUtc($warning)
        $message = [IO.File]::ReadAllText($warning)
        if ($message) { Write-Warning $message }
    }
    if ([IO.File]::GetLastWriteTimeUtc((Join-Path $folder 'last-run')) -gt [datetime]::UtcNow.AddDays(-7)) { return }
    # Do not wait for the lock, the scan, or GitHub on the claim path.
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PSScriptRoot 'Invoke-QueueAudit.ps1'), '-Shared', $shared, '-StateRoot', $StateRoot, '-Repository', $Repository)
    $engine = (Get-QueueRepairSettings $Config).EngineRepository
    if ($engine) {
        $arguments += @('-EngineRepository', $engine)
        if ($env:AGENT_QUEUE_GITHUB_USER) { $arguments += @('-GitHubUser', $env:AGENT_QUEUE_GITHUB_USER) }
        $settings = Get-QueueConfigValue $Config 'Engine' @{}
        $checkout = if ($settings['Checkout']) { [Environment]::ExpandEnvironmentVariables($settings['Checkout']) }
        if ($checkout) { $arguments += @('-Checkout', $checkout) }
    }
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path, (($arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    Remove-QueueGitHubCredential $info
    [Diagnostics.Process]::Start($info).Dispose()
}

$script:AuditWarningSeen = [datetime]::MinValue
function Invoke-QueueAddonMaintenance {
    param([string]$StateRoot, [string]$Repository, $Config, [switch]$Idle, [switch]$NoPublish)
    Resume-QueueIssueRequests -StateRoot $StateRoot -Repository $Repository
    if ($NoPublish) { return }
    try { Start-QueueWeeklyAudit $StateRoot $Repository $Config }
    catch { Write-Warning "Weekly queue audit unavailable: $($_.Exception.Message)" }
    try { Invoke-QueueDecisionVerdicts -StateRoot $StateRoot -Repository $Repository -Config $Config -Idle:$Idle }
    catch { Write-Warning "Decision verdict scan will retry: $($_.Exception.Message)" }
    $master = Get-QueueConfigValue -Config $Config -Name 'MasterIssue' -Default ''
    if ($master) {
        try { Sync-QueueResetAudit -RunRoot $StateRoot -MasterIssue $master }
        catch { Write-Warning "Banked reset audit pending: $($_.Exception.Message)" }
    }
}
