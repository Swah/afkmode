function Get-QueueRepositoryIssues {
    param([string]$Repository)
    if (Get-QueueFakeGitHubRoot) { return @(Get-QueueFakeIssues) }
    # Use the paginated issue listing for dedupe. Search results can lag a successful create.
    $json = Invoke-Checked gh @('api', "repos/$Repository/issues?state=all&per_page=100", '--paginate', '--slurp') -Capture
    $pages = ConvertFrom-Json -InputObject $json
    foreach ($page in $pages) {
        foreach ($row in $page) {
            if ($null -ne $row.PSObject.Properties['pull_request']) { continue }
            [pscustomobject]@{ number = $row.number; title = $row.title; body = $row.body
                state = $row.state; author = $row.user; labels = $row.labels; url = $row.html_url }
        }
    }
}

function Get-QueuePublishingLogin {
    if (Get-QueueFakeGitHubRoot) { return 'owner' }
    return (Invoke-Checked gh @('api', 'user', '--jq', '.login') -Capture).Trim()
}

function Get-QueueAllIssueComments {
    param([string]$Repository, [int]$Number)
    if (Get-QueueFakeGitHubRoot) { return @((Get-QueueIssue -Repository $Repository -Number $Number).comments) }
    $json = Invoke-Checked gh @('api', "repos/$Repository/issues/$Number/comments?per_page=100", '--paginate', '--slurp') -Capture
    $pages = ConvertFrom-Json -InputObject $json
    foreach ($page in $pages) {
        foreach ($row in $page) {
            [pscustomobject]@{ id = [string]$row.id; body = $row.body; author = $row.user }
        }
    }
}

function Add-QueueMarkedComment {
    param([string]$Repository, [int]$Number, [string]$Marker, [string]$Body, [string]$Login = (Get-QueuePublishingLogin))
    if (@(Get-QueueAllIssueComments -Repository $Repository -Number $Number | Where-Object {
        $_.author.login -eq $Login -and ([string]$_.body).StartsWith($Marker, [StringComparison]::Ordinal)
    }).Count -eq 0) {
        Add-QueueIssueComment -Repository $Repository -Number $Number -Body "$Marker`n$Body"
    }
}

function ConvertTo-QueueIssueTitleKey {
    param([string]$Title)
    return (($Title -replace '\s+', ' ').Trim()).ToLowerInvariant()
}

function Get-QueueTitleTokens {
    param([string]$Text)
    $normalized = (ConvertTo-QueueIssueTitleKey $Text) -replace '(?<=\p{L})(?=\d)|(?<=\d)(?=\p{L})', ' '
    return @($normalized -split '[^\p{L}\p{Nd}]+' | Where-Object { $_ -and $_ -notin @('a', 'an', 'the', 'is', 'are', 'to', 'of', 'for', 'and', 'or') } | Sort-Object -Unique)
}

function Test-QueueNearIssueTitle {
    param([string]$Title, [string[]]$ReferenceTokens, [string[]]$QueryTokens)
    if ($ReferenceTokens.Count -lt 6) { return $false }
    $tokens = @(Get-QueueTitleTokens $Title)
    if ($tokens.Count -lt 6) { return $false }
    $referenceNumbers = @($ReferenceTokens | Where-Object { $_ -match '^\d+$' })
    $numbers = @($tokens | Where-Object { $_ -match '^\d+$' })
    if (($referenceNumbers -join '|') -ne ($numbers -join '|')) { return $false }
    if (@($QueryTokens | Where-Object { $_ -notin $tokens }).Count) { return $false }
    $shared = @($ReferenceTokens | Where-Object { $_ -in $tokens }).Count
    return ((2.0 * $shared / ($tokens.Count + $ReferenceTokens.Count)) -ge 0.90)
}

function Select-QueueIssueRequestMatch {
    param($Request, [object[]]$Candidates, [int]$ParentNumber, [string]$Login)
    $titleKey = ConvertTo-QueueIssueTitleKey $Request.title
    $titleTokens = @(Get-QueueTitleTokens $Request.title)
    $queryTokens = @(Get-QueueTitleTokens $Request.query)
    $matchesFound = @($Candidates | Where-Object {
        $_.number -ne $ParentNumber -and (
            ($_.author.login -eq $Login -and ([string]$_.body).Contains($Request.marker)) -or
            (@(Get-LabelNames -Issue $_ | Where-Object { $_ -like 'agent:*' -or $_ -like 'decision:*' }).Count -eq 0 -and
                $_.title -notmatch '^\[(agent-task|decision)\]' -and
                (($_.state -eq 'OPEN' -and ((ConvertTo-QueueIssueTitleKey $_.title) -eq $titleKey -or
                    (Test-QueueNearIssueTitle -Title $_.title -ReferenceTokens $titleTokens -QueryTokens $queryTokens))) -or
                    $_.number -eq $Request.existing_issue_number)))
    } | Sort-Object -Property number -Unique)
    if ($matchesFound.Count -gt 1) { throw "Ambiguous follow-up '$($Request.title)' matches issues $($matchesFound.number -join ', ')." }
    if ($matchesFound.Count -eq 1) { return $matchesFound[0] }
    if ($Request.existing_issue_number) { throw "The packet-supplied issue #$($Request.existing_issue_number) is unavailable for follow-up." }
    return $null
}

function New-QueueIssueRequestEntries {
    param($Result, [int]$ParentNumber, [string]$TrustedPacket, [string]$Repository)
    $requests = Get-CodexRateLimitProperty $Result 'github_issue_requests'
    $keys = @{}
    foreach ($raw in @($requests | Where-Object { $null -ne $_ } | Select-Object -First 10)) {
        $title = ([string](Get-CodexRateLimitProperty $raw 'title')).Trim()
        $body = ([string](Get-CodexRateLimitProperty $raw 'body')).Trim()
        $hint = Get-CodexRateLimitProperty $raw 'existing_issue_number'
        $required = Get-CodexRateLimitProperty $raw 'required'
        $query = Get-CodexRateLimitProperty $raw 'dedupe_query'
        $citation = "(?<![\w/#])#$hint(?!\d)"
        if ($Repository) {
            $slug = [regex]::Escape($Repository)
            $citation += "|(?<![\w/])$slug#$hint(?!\d)|https://github\.com/$slug/issues/$hint(?!\d)"
        }
        $errorText = ''
        if ((Get-CodexRateLimitProperty $raw 'operation') -cne 'create_or_update' -or $required -isnot [bool] -or
            $query -isnot [string] -or $query.Length -gt 300 -or -not $title -or $title.Length -gt 200 -or
            $title -match '[\r\n]|^\[(agent-task|decision)\]' -or -not $body -or $body.Length -gt 20000 -or
            $body -match ('(?im)^\s*queue_schema\s*:|agent:(ready|running)|<!--\s*' + $script:QueueMarkerPrefix + '') -or
            @($raw.PSObject.Properties.Name | Where-Object { $_ -notin @('operation', 'title', 'body', 'dedupe_query', 'required', 'existing_issue_number') }).Count) {
            $errorText = 'Invalid ordinary issue request.'
        }
        elseif ($null -ne $hint -and (($hint -isnot [int] -and $hint -isnot [long]) -or $hint -lt 1 -or $hint -gt [int]::MaxValue -or $hint -eq $ParentNumber -or
            $TrustedPacket -notmatch $citation)) {
            $errorText = 'The existing issue number must come from the trusted task packet.'
        }
        $key = Get-QueueSha256Text "$ParentNumber|$(ConvertTo-QueueIssueTitleKey $title)"
        if ($keys.ContainsKey($key)) {
            $earlier = $keys[$key]
            $earlier.required = $earlier.required -or ($required -eq $true)
            if ($earlier.body -cne $body -or $earlier.existing_issue_number -ne $hint -or $errorText) {
                $earlier.error = 'Duplicate request title carries conflicting details.'
            }
            continue
        }
        $entry = [pscustomobject]@{ title = $title; body = $body; marker = "<!-- $($script:QueueMarkerPrefix)-request:$key -->"
            existing_issue_number = $hint; query = $query; required = ($required -eq $true); outcome = ''; url = ''; error = $errorText
            attempts = 0; attempted_at = ''; number = 0; updating = $false }
        $keys[$key] = $entry
        # Output references so duplicate inputs can reconcile the same entry before persistence.
        $entry
    }
}

function Publish-QueueJournalIssue {
    param($Entry, [string]$Body, [string]$Repository, [object[]]$Issues, [string]$Login, [scriptblock]$Save)
    $marked = @($Issues | Where-Object { ([string]$_.body).Contains($Entry.marker) -and $_.author.login -eq $Login })
    if ($marked.Count -gt 1) { throw "Multiple issues carry $($Entry.marker)." }
    if ($marked.Count -eq 1) {
        if ($marked[0].title -cne $Entry.title -or ([string]$marked[0].body).TrimEnd() -cne $Body.TrimEnd() -or
            ($Entry.number -and $marked[0].number -ne $Entry.number)) { throw "Issue #$($marked[0].number) differs from the saved packet." }
        $Entry.number = [int]$marked[0].number
    } elseif ($Entry.number) {
        throw "Saved issue #$($Entry.number) is missing or its provenance changed."
    } else {
        if ($Entry.attempted_at -and ([datetimeoffset]$Entry.attempted_at).AddMinutes(2) -gt [datetimeoffset]::UtcNow) {
            throw 'Awaiting reconciliation of the previous issue creation attempt.'
        }
        if ($Entry.attempts -ge 3) { throw 'Issue creation has reached the retry limit.' }
        $Entry.attempts++
        $Entry.attempted_at = [datetimeoffset]::UtcNow.ToString('o')
        & $Save
        $url = New-QueueFindingIssue -Repository $Repository -Title $Entry.title -Body $Body
        if ($url -notmatch '/issues/(\d+)$') { throw 'Issue creation returned no usable issue URL.' }
        $Entry.number = [int]$Matches[1]
        & $Save
    }
    $issue = Get-QueueIssue -Repository $Repository -Number $Entry.number
    if ($issue.author.login -ne $Login -or $issue.title -cne $Entry.title -or
        ([string]$issue.body).TrimEnd() -cne $Body.TrimEnd()) { throw "Issue #$($Entry.number) failed packet verification." }
    return $issue
}

function Complete-QueueIssueRequests {
    param([string]$Path, [string]$Repository)
    Invoke-QueueStateLocked -Name "issue publication $Repository" -Action {
        $journal = Read-QueueJson -Path $Path
        if ($null -eq $journal -or $journal.repository -ne $Repository -or $journal.done) { return }
        $parent = Get-QueueIssue -Repository $Repository -Number $journal.parent
        $login = Get-QueuePublishingLogin
        $doneMarker = "<!-- $script:QueueMarkerPrefix-done run=$($journal.run) -->"
        if ($parent.state -eq 'CLOSED') {
            if (@(Get-QueueAllIssueComments -Repository $Repository -Number $journal.parent | Where-Object {
                $_.author.login -eq $login -and ([string]$_.body).StartsWith($doneMarker, [StringComparison]::Ordinal)
            }).Count -eq 0) { throw "Task #$($journal.parent) was closed while follow-up finalization was pending." }
            $journal.done = $true
            Write-QueueJson -Path $Path -Value $journal
            return
        }
        $save = { Write-QueueJson -Path $Path -Value $journal }
        $pending = @()
        $issues = $null
        foreach ($entry in $journal.requests) {
            if ($entry.outcome -and ($entry.outcome -ne 'failed' -or -not $entry.required)) { continue }
            try {
                if ($entry.error) { throw $entry.error }
                if ($null -eq $issues) { $issues = @(Get-QueueRepositoryIssues -Repository $Repository) }
                $match = Select-QueueIssueRequestMatch -Request $entry -Candidates $issues -ParentNumber $journal.parent -Login $login
                $body = "$($entry.marker)`n$($entry.body)`n`n_Reported while completing #$($journal.parent)._"
                if ($entry.updating) {
                    if ($null -eq $match -or $match.number -ne $entry.number) { throw 'The existing issue match changed after the update was journaled.' }
                }
                elseif ($entry.attempts -gt 0 -or $null -eq $match -or ([string]$match.body).Contains($entry.marker)) {
                    if ($null -ne $match -and -not ([string]$match.body).Contains($entry.marker)) {
                        throw 'A different issue now matches the saved creation intent.'
                    }
                    $match = Publish-QueueJournalIssue -Entry $entry -Body $body -Repository $Repository -Issues $issues -Login $login -Save $save
                    $issues = @($issues | Where-Object { $_.number -ne $match.number }) + @($match)
                    $entry.outcome = 'filed'
                }
                else {
                    $entry.number = [int]$match.number
                    $entry.updating = $true
                    & $save
                }
                if ($entry.updating) {
                    Add-QueueMarkedComment -Repository $Repository -Number $match.number -Marker $entry.marker `
                        -Body ($body.Substring($entry.marker.Length + 1)) -Login $login
                    $entry.outcome = 'updated'
                }
                $entry.url = $match.url
            }
            catch {
                $issues = $null
                $entry.outcome = 'failed'
                if ($entry.required) { $pending += $entry.title }
                Write-Warning "Follow-up '$($entry.title)' on #$($journal.parent): $($_.Exception.Message)"
            }
            & $save
        }
        if ($pending.Count) { throw "Required issue requests pending host finalization for #$($journal.parent) ($($pending -join ', '))." }
        $lines = @($journal.requests | ForEach-Object {
            if ($_.url) { "- $($_.title) ($($_.outcome)) $($_.url)" }
            else { "- $($_.title) (filing failed)" }
        })
        Add-QueueMarkedComment -Repository $Repository -Number $journal.parent -Marker $doneMarker `
            -Body ($journal.report + "`n`n## Requested issues`n" + ($lines -join "`n")) -Login $login
        Set-QueueIssueLabels -Repository $Repository -Number $journal.parent -Add @('agent:done') -Remove @('agent:running', 'agent:ready', 'agent:infra-blocked')
        Close-QueueIssue -Repository $Repository -Number $journal.parent
        $journal.done = $true
        & $save
    }
}

function Get-QueueIssueRequestJournalPath {
    param([string]$StateRoot, [string]$Repository, [int]$Number)
    return (Join-Path (Join-Path $StateRoot 'issue-requests') (($Repository -replace '/', '-') + "-$Number.json"))
}

function Resume-QueueIssueRequests {
    param([string]$StateRoot, [string]$Repository)
    $dir = Join-Path $StateRoot 'issue-requests'
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { Complete-QueueIssueRequests -Path $file.FullName -Repository $Repository }
        catch { Write-Warning $_.Exception.Message }
    }
}
