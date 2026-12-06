Set-StrictMode -Version Latest

# How a successful task ends. One function, Complete-QueueTaskIssue, for every host success path
# (the watcher and its parallel slots, Resume-QueuePublication.ps1, the Antigravity batch, the
# orchestrator):
#   - an ordinary task: completion comment, agent:done, closed (unchanged behaviour);
#   - an experiment (requires_human_test_after: true, queue_schema: 2): published to its own explicit
#     target branch; its before/after screenshots, read from that published commit, are posted inline
#     in the completion comment; agent:running/agent:ready go and agent:needs-human-validation comes;
#     the issue stays OPEN for the owner to merge or close. Nothing else claims it again.
# Missing or invalid evidence is never presented as owner-review-ready work: the issue is parked
# agent:blocked with the precise problem and the work stays where it was published.
# The completion comment's marker makes a repeat call (recovery, a resumed publication) idempotent:
# the comment is posted once, labels and state are re-applied.

$script:QueueEvidenceRoot = 'docs/visual-experiments'
$script:QueueEvidenceLimits = @{ Pairs = 12; Sheets = 6; ImageBytes = 8MB; TotalBytes = 48MB; ManifestBytes = 64KB; Caption = 300; Summary = 600; CaptureKeys = 12; CaptureValue = 200; Manifests = 50 }

function Read-QueueGitBlobBytes {
    <# The raw bytes of <sha>:<path> (no text decoding, which would mangle PNG/JPEG and UTF-8), or
       $null when it is not a blob in that commit or larger than MaxBytes. One git process. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string]$Path, [long]$MaxBytes = 8MB)
    $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $info = [Diagnostics.ProcessStartInfo]::new($git, ((@('-C', $RepoRoot, 'cat-file', 'blob', "${Sha}:$Path") | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '))
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $err = $process.StandardError.ReadToEndAsync()
        $stream = $process.StandardOutput.BaseStream
        $buffer = New-Object IO.MemoryStream
        $chunk = New-Object byte[] 65536
        while (($n = $stream.Read($chunk, 0, $chunk.Length)) -gt 0) {
            $buffer.Write($chunk, 0, $n)
            if ($buffer.Length -gt $MaxBytes) { return $null }
        }
        if (-not $process.WaitForExit(30000)) { return $null }
        $null = $err.Wait(1000)
        if ($process.ExitCode -ne 0) { return $null }
        return , $buffer.ToArray()
    }
    finally { if (-not $process.HasExited) { try { $process.Kill() } catch { } }; $process.Dispose() }
}

function Get-QueueImageKind {
    <# 'png', 'jpeg' or '' from the first bytes. #>
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -lt 8) { return '' }
    if ($Bytes[0] -eq 0x89 -and $Bytes[1] -eq 0x50 -and $Bytes[2] -eq 0x4E -and $Bytes[3] -eq 0x47 -and $Bytes[4] -eq 0x0D -and $Bytes[5] -eq 0x0A -and $Bytes[6] -eq 0x1A -and $Bytes[7] -eq 0x0A) { return 'png' }
    if ($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xD8 -and $Bytes[2] -eq 0xFF) { return 'jpeg' }
    return ''
}

function Get-QueueEvidenceText {
    <# A manifest string field, trimmed, one line, or '' (also for a non-string). #>
    param($Object, [string]$Name)
    if ($null -eq $Object -or $Object.PSObject.Properties.Name -notcontains $Name) { return '' }
    $value = $Object.$Name
    if ($null -eq $value -or $value -isnot [string]) { return '' }
    return (([string]$value) -replace '[\r\n\t]+', ' ').Trim()
}

function Get-QueueVisualEvidence {
    <# Reads and checks the evidence manifest of issue IssueNumber in commit Sha: the one
       docs/visual-experiments/<slug>/evidence.json whose "issue" is that number. Every image it names
       must be a PNG or JPEG blob in that same commit, inside the manifest's own folder, within the size
       limits. Returns @{ Ok; Problems; ManifestPath; Summary; Capture; Pairs; Sheets }. Pure apart from
       reading git objects; never reads the working tree, so it judges exactly what was committed. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [AllowEmptyString()][string]$Sha = '', [Parameter(Mandatory)][int]$IssueNumber)
    $limits = $script:QueueEvidenceLimits
    $problems = New-Object System.Collections.Generic.List[string]
    $out = [ordered]@{ Ok = $false; Problems = @(); ManifestPath = ''; Summary = ''; Capture = @(); Pairs = @(); Sheets = @() }
    $finish = { $out.Problems = @($problems.ToArray()); $out.Ok = ($problems.Count -eq 0); return [pscustomobject]$out }
    if ($Sha -notmatch '^[0-9a-f]{40}$') { $problems.Add("no published commit to read the evidence from ('$Sha')"); return (& $finish) }
    $listing = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('ls-tree', '-r', '--name-only', $Sha, '--', "$script:QueueEvidenceRoot/")
    if ($listing.ExitCode -ne 0) { $problems.Add("could not list $script:QueueEvidenceRoot/ in commit $Sha`: $($listing.Output)"); return (& $finish) }
    $manifests = @(([string]$listing.Output -split "`r?`n") | Where-Object { $_ -match '^docs/visual-experiments/[A-Za-z0-9._-]+/evidence\.json$' } | Select-Object -First $limits.Manifests)
    $mine = @()
    foreach ($path in $manifests) {
        $bytes = Read-QueueGitBlobBytes -RepoRoot $RepoRoot -Sha $Sha -Path $path -MaxBytes $limits.ManifestBytes
        if ($null -eq $bytes) { continue }
        $parsed = $null
        try { $parsed = [Text.UTF8Encoding]::new($false).GetString($bytes).TrimStart([char]0xFEFF) | ConvertFrom-Json } catch { }
        if ($null -eq $parsed) {
            # An unreadable manifest might be this issue's; say so instead of "none found".
            if ([Text.Encoding]::UTF8.GetString($bytes) -match ('"issue"\s*:\s*' + $IssueNumber + '\b')) { $problems.Add("$path is not valid JSON") }
            continue
        }
        if ($parsed.PSObject.Properties.Name -contains 'issue' -and [string]$parsed.issue -eq [string]$IssueNumber) { $mine += [pscustomobject]@{ Path = $path; Manifest = $parsed } }
    }
    if ($problems.Count) { return (& $finish) }
    if ($mine.Count -eq 0) {
        $problems.Add("no evidence manifest for #$IssueNumber in commit $($Sha.Substring(0, 10)): commit $script:QueueEvidenceRoot/<slug>/evidence.json with ""issue"": $IssueNumber and the before/after screenshots beside it")
        return (& $finish)
    }
    if ($mine.Count -gt 1) { $problems.Add("more than one evidence manifest names #${IssueNumber}: $((@($mine) | ForEach-Object { $_.Path }) -join ', '); keep exactly one"); return (& $finish) }
    $manifestPath = [string]$mine[0].Path
    $m = $mine[0].Manifest
    $folder = $manifestPath.Substring(0, $manifestPath.Length - 'evidence.json'.Length)
    $out.ManifestPath = $manifestPath
    if ([string]$(if ($m.PSObject.Properties.Name -contains 'schema') { $m.schema } else { '' }) -ne '1') { $problems.Add("$manifestPath must declare ""schema"": 1") }
    $summary = Get-QueueEvidenceText $m 'summary'
    if ($summary.Length -gt $limits.Summary) { $summary = $summary.Substring(0, $limits.Summary) + '...' }
    $out.Summary = $summary

    # Capture settings: a small flat object of short scalar values (route, build, viewport, language...).
    $readCapture = {
        param($Object, [string]$Where, [bool]$Required)
        if ($null -eq $Object) { if ($Required) { $problems.Add("$Where needs a ""capture"" object (route, viewport, language, build...)") }; return }
        if ($Object -isnot [pscustomobject]) { $problems.Add("$Where ""capture"" must be an object of short values"); return }
        $props = @($Object.PSObject.Properties)
        if ($Required -and $props.Count -eq 0) { $problems.Add("$Where ""capture"" is empty; say how the screenshots were taken") }
        if ($props.Count -gt $limits.CaptureKeys) { $problems.Add("$Where ""capture"" has more than $($limits.CaptureKeys) settings") }
        foreach ($p in @($props | Select-Object -First $limits.CaptureKeys)) {
            if ($p.Name -notmatch '^[A-Za-z][A-Za-z0-9_ -]{0,31}$') { $problems.Add("$Where capture setting '$($p.Name)' is not a short plain name"); continue }
            if ($null -eq $p.Value -or $p.Value -is [pscustomobject] -or $p.Value -is [array]) { $problems.Add("$Where capture setting '$($p.Name)' must be a short text, number or true/false"); continue }
            $text = (([string]$p.Value) -replace '[\r\n\t]+', ' ').Trim()
            if ($text.Length -gt $limits.CaptureValue) { $text = $text.Substring(0, $limits.CaptureValue) + '...' }
            [pscustomobject]@{ Name = $p.Name; Value = $text }
        }
    }
    $out.Capture = @(& $readCapture $(if ($m.PSObject.Properties.Name -contains 'capture') { $m.capture } else { $null }) $manifestPath $true)

    $tally = @{ Bytes = 0L }
    $seen = @{}
    $checkImage = {
        param([string]$Path, [string]$Where)
        if (-not $Path) { $problems.Add("$Where names no image"); return '' }
        if ($Path -match '\\' -or $Path -match '(^|/)\.\.?(/|$)' -or $Path.StartsWith('/') -or $Path -match '^[A-Za-z]:' -or $Path -match '//') {
            $problems.Add("$Where '$Path' must be a plain repository-relative path (forward slashes, no '..')"); return ''
        }
        if (-not $Path.StartsWith($folder, [StringComparison]::Ordinal) -or $Path -notmatch '^docs/visual-experiments/[A-Za-z0-9._-]+/[A-Za-z0-9._/-]+$') {
            $problems.Add("$Where '$Path' must be inside $folder (letters, digits, '.', '_', '-' and '/' only)"); return ''
        }
        if ($Path -notmatch '(?i)\.(png|jpe?g)$') { $problems.Add("$Where '$Path' must be a .png, .jpg or .jpeg image"); return '' }
        if (-not $seen.ContainsKey($Path)) {
            $bytes = Read-QueueGitBlobBytes -RepoRoot $RepoRoot -Sha $Sha -Path $Path -MaxBytes $limits.ImageBytes
            if ($null -eq $bytes) {
                $problems.Add("$Where '$Path' is not in commit $($Sha.Substring(0, 10)) (or is larger than $([int]($limits.ImageBytes / 1MB)) MB)")
                $seen[$Path] = 'missing'; return ''
            }
            $kind = Get-QueueImageKind -Bytes $bytes
            $wanted = if ($Path -match '(?i)\.png$') { 'png' } else { 'jpeg' }
            if ($kind -ne $wanted) {
                $problems.Add("$Where '$Path' is not a real $wanted image$(if ([Text.Encoding]::ASCII.GetString($bytes, 0, [Math]::Min(40, $bytes.Length)) -match 'git-lfs') { ' (it is a Git LFS pointer)' })")
                $seen[$Path] = 'bad'; return ''
            }
            $tally.Bytes += $bytes.LongLength
            $seen[$Path] = 'ok'
        }
        if ($seen[$Path] -ne 'ok') { return '' }
        return $Path
    }
    $caption = {
        param($Entry, [string]$Where)
        $text = Get-QueueEvidenceText $Entry 'caption'
        if (-not $text) { $problems.Add("$Where needs a ""caption"" saying what the owner should compare") }
        if ($text.Length -gt $limits.Caption) { $text = $text.Substring(0, $limits.Caption) + '...' }
        return $text
    }

    $pairs = @(if ($m.PSObject.Properties.Name -contains 'pairs' -and $null -ne $m.pairs) { @($m.pairs) } else { @() })
    if ($pairs.Count -eq 0) { $problems.Add("$manifestPath needs at least one before/after pair in ""pairs"" (actual screenshots of the base and of this change)") }
    if ($pairs.Count -gt $limits.Pairs) { $problems.Add("$manifestPath has $($pairs.Count) pairs; at most $($limits.Pairs) (put the rest on a contact sheet)") }
    $index = 0
    foreach ($pair in @($pairs | Select-Object -First $limits.Pairs)) {
        $index++
        $where = "pair $index"
        if ($null -eq $pair -or $pair -isnot [pscustomobject]) { $problems.Add("$where must be an object with caption, before and after"); continue }
        $cap = & $caption $pair $where
        $before = & $checkImage (Get-QueueEvidenceText $pair 'before') "$where ""before"""
        $after = & $checkImage (Get-QueueEvidenceText $pair 'after') "$where ""after"""
        if ($before -and $before -eq $after) { $problems.Add("$where uses the same image for before and after") }
        $capture = @(& $readCapture $(if ($pair.PSObject.Properties.Name -contains 'capture') { $pair.capture } else { $null }) $where $false)
        $out.Pairs += [pscustomobject]@{ Caption = $cap; Before = $before; After = $after; Capture = $capture }
    }
    $sheets = @(if ($m.PSObject.Properties.Name -contains 'sheets' -and $null -ne $m.sheets) { @($m.sheets) } else { @() })
    if ($sheets.Count -gt $limits.Sheets) { $problems.Add("$manifestPath has $($sheets.Count) contact sheets; at most $($limits.Sheets)") }
    $index = 0
    foreach ($sheet in @($sheets | Select-Object -First $limits.Sheets)) {
        $index++
        $where = "contact sheet $index"
        if ($null -eq $sheet -or $sheet -isnot [pscustomobject]) { $problems.Add("$where must be an object with caption and path"); continue }
        $cap = & $caption $sheet $where
        $path = & $checkImage (Get-QueueEvidenceText $sheet 'path') "$where ""path"""
        $out.Sheets += [pscustomobject]@{ Caption = $cap; Path = $path }
    }
    if ($tally.Bytes -gt $limits.TotalBytes) { $problems.Add("the evidence images add up to $([Math]::Round($tally.Bytes / 1MB, 1)) MB; keep them under $([int]($limits.TotalBytes / 1MB)) MB") }
    return (& $finish)
}

function Get-QueueEvidenceImagePaths {
    param([Parameter(Mandatory)]$Evidence)
    return @(@(@($Evidence.Pairs) | ForEach-Object { $_.Before; $_.After }) + @(@($Evidence.Sheets) | ForEach-Object { $_.Path }) | Where-Object { $_ } | Select-Object -Unique)
}

function ConvertTo-QueueEvidenceUrl {
    <# The commit-pinned GitHub address of a file. `blob/<sha>/<path>?raw=true` works for a private
       repository too: github.com checks the viewer's own session and redirects to a short-lived raw
       URL, so nothing is hosted publicly and no credential is written into the comment. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Sha, [Parameter(Mandatory)][string]$Path, [switch]$Page)
    $segments = @($Path -split '/' | ForEach-Object { [Uri]::EscapeDataString($_) })
    return ("https://github.com/{0}/blob/{1}/{2}{3}" -f $Repository, $Sha, ($segments -join '/'), $(if ($Page) { '' } else { '?raw=true' }))
}

function ConvertTo-QueueMarkdownText {
    <# One line of plain text that cannot open a link, an image, a table cell or HTML. #>
    param([AllowEmptyString()][string]$Text)
    $t = ($Text -replace '[\r\n\t]+', ' ').Trim()
    return ([regex]::Replace($t, '([\\`*_\[\]<>|#!])', '\$1'))
}

function Format-QueueEvidenceSection {
    <# The completion comment's evidence section: images inline (when Inline), and always a direct link
       to each image, the manifest and the capture settings. #>
    param([Parameter(Mandatory)]$Evidence, [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Sha,
        [Parameter(Mandatory)][string]$Branch, [bool]$Inline = $true, [string]$Limitation = '')
    $url = { param($p) ConvertTo-QueueEvidenceUrl -Repository $Repository -Sha $Sha -Path $p }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('### Visual evidence for owner validation')
    $lines.Add('')
    $lines.Add(("Screenshots from the published commit ``{0}`` on ``{1}`` ([evidence manifest]({2}))." -f $Sha.Substring(0, 10), $Branch,
            (ConvertTo-QueueEvidenceUrl -Repository $Repository -Sha $Sha -Path $Evidence.ManifestPath -Page)))
    if ($Evidence.Summary) { $lines.Add(''); $lines.Add((ConvertTo-QueueMarkdownText $Evidence.Summary)) }
    if (@($Evidence.Capture).Count) {
        $lines.Add('')
        $lines.Add('Capture: ' + ((@($Evidence.Capture) | ForEach-Object { '{0}: {1}' -f (ConvertTo-QueueMarkdownText $_.Name), (ConvertTo-QueueMarkdownText $_.Value) }) -join '; ') + '.')
    }
    if ($Limitation) { $lines.Add(''); $lines.Add("_Inline images are not shown: $(ConvertTo-QueueMarkdownText $Limitation) Open the direct links below._") }
    $n = 0
    foreach ($pair in @($Evidence.Pairs)) {
        $n++
        $cap = ConvertTo-QueueMarkdownText $pair.Caption
        $lines.Add('')
        $lines.Add("**$n. $cap**")
        if (@($pair.Capture).Count) { $lines.Add('Capture: ' + ((@($pair.Capture) | ForEach-Object { '{0}: {1}' -f (ConvertTo-QueueMarkdownText $_.Name), (ConvertTo-QueueMarkdownText $_.Value) }) -join '; ') + '.') }
        if ($Inline) {
            $lines.Add('')
            $lines.Add('| Before | After |')
            $lines.Add('|:---:|:---:|')
            $lines.Add(('| ![Before: {0}]({1}) | ![After: {0}]({2}) |' -f $cap, (& $url $pair.Before), (& $url $pair.After)))
        }
        $lines.Add('')
        $lines.Add(('Direct links: [before]({0}), [after]({1})' -f (& $url $pair.Before), (& $url $pair.After)))
    }
    foreach ($sheet in @($Evidence.Sheets)) {
        $cap = ConvertTo-QueueMarkdownText $sheet.Caption
        $lines.Add('')
        $lines.Add("**Contact sheet: $cap**")
        if ($Inline) { $lines.Add(''); $lines.Add(('![{0}]({1})' -f $cap, (& $url $sheet.Path))) }
        $lines.Add('')
        $lines.Add(('Direct link: [contact sheet]({0})' -f (& $url $sheet.Path)))
    }
    return ($lines -join "`n")
}

function Test-QueueEvidenceRendering {
    <# Whether GitHub will show the images inline, checked through authenticated, supported API
       routes before anything is posted: each image exists at the published commit on GitHub
       (HEAD repos/<r>/contents/<path>?ref=<sha>), and GitHub's own Markdown renderer (POST /markdown,
       mode gfm, this repository as context) turns the section into one <img> per image with the
       commit-pinned address. Returns @{ Verified; Reason }. Offline (fake GitHub) it is verified
       unless the fake root holds a 'render-unverified' file. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Sha, [string[]]$Paths = @(),
        [Parameter(Mandatory)][string]$Markdown, [int]$TimeoutSeconds = 60)
    $fake = Get-QueueFakeGitHubRoot
    if ($fake) {
        if (Test-Path -LiteralPath (Join-Path $fake 'render-unverified')) { return [pscustomobject]@{ Verified = $false; Reason = 'GitHub rendering could not be checked (offline fixture).' } }
        return [pscustomobject]@{ Verified = $true; Reason = '' }
    }
    try {
        foreach ($path in @($Paths)) {
            $head = Invoke-QueueBoundedNative -File gh -Arguments @('api', '--method', 'HEAD', "repos/$Repository/contents/${path}?ref=$Sha") -TimeoutSeconds $TimeoutSeconds
            if ($head.ExitCode -ne 0) { return [pscustomobject]@{ Verified = $false; Reason = "GitHub does not serve $path at commit $($Sha.Substring(0, 10)) ($(([string]$head.Output).Trim()))." } }
        }
        $file = Join-Path ([IO.Path]::GetTempPath()) ("queue-evidence-{0}.md" -f [guid]::NewGuid().ToString('N'))
        try {
            [IO.File]::WriteAllText($file, $Markdown, [Text.UTF8Encoding]::new($false))
            $render = Invoke-QueueBoundedNative -File gh -Arguments @('api', '-X', 'POST', 'markdown', '-f', 'mode=gfm', '-f', "context=$Repository", '-F', "text=@$file") -TimeoutSeconds $TimeoutSeconds
        }
        finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        if ($render.ExitCode -ne 0) { return [pscustomobject]@{ Verified = $false; Reason = "GitHub's Markdown renderer refused the section ($(([string]$render.Output).Trim()))." } }
        $html = [string]$render.Output
        $images = [regex]::Matches($html, '<img\b[^>]*\bsrc="([^"]+)"')
        $sources = @($images | ForEach-Object { [Net.WebUtility]::HtmlDecode($_.Groups[1].Value) })
        foreach ($path in @($Paths)) {
            $expected = ConvertTo-QueueEvidenceUrl -Repository $Repository -Sha $Sha -Path $path
            if (@($sources | Where-Object { $_ -eq $expected -or ($_ -like '*githubusercontent.com*' -and $html.Contains($expected)) }).Count -eq 0) {
                return [pscustomobject]@{ Verified = $false; Reason = "GitHub's renderer did not turn $path into an inline image." }
            }
        }
        return [pscustomobject]@{ Verified = $true; Reason = '' }
    }
    catch { return [pscustomobject]@{ Verified = $false; Reason = "GitHub rendering could not be checked: $($_.Exception.Message)" } }
}

function Initialize-QueueLabel {
    <# Creates one registered queue label on GitHub if a watcher's repository lacks it (/init not rerun
       since the label was added). Idempotent; offline it does nothing. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Name)
    if (Get-QueueFakeGitHubRoot) { return }
    $label = @($script:QueueLabels | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if ($null -eq $label) { throw "Unknown queue label $Name." }
    Invoke-Checked gh @('label', 'create', $label.Name, '--repo', $Repository, '--color', $label.Color, '--description', $label.Description, '--force')
}

function Test-QueueIssueHasMarker {
    param($Issue, [Parameter(Mandatory)][string]$Marker)
    foreach ($c in @($Issue.comments)) { if ($null -ne $c -and ([string]$c.body).Contains($Marker)) { return $true } }
    return $false
}

function Complete-QueueTaskIssue {
    <# The completion step of every host success path. Marker is the completion comment's first line
       (e.g. <!-- <MarkerPrefix>-done run=<run> -->): a comment already carrying it is not posted
       again. Returns @{ Outcome = done | validation | blocked; Reason; Closed }. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Marker,
        [AllowEmptyString()][string]$Report = '', [string]$RunId = '', [string]$Sha = '', [string]$Target = '', [string]$RepoRoot = '',
        $Config = $null, [switch]$Unpublished, [string]$StartBranch = '')
    $issue = Get-QueueIssue -Repository $Repository -Number $Number
    $body = [string]$issue.body
    # Only the queue's own state labels this issue carries are removed; every other label stays.
    $current = @(Get-LabelNames -Issue $issue)
    $present = { param([string[]]$Names) @($Names | Where-Object { $current -contains $_ }) }
    $stateLabels = @('agent:running', 'agent:ready', 'agent:blocked', 'agent:infra-blocked', 'agent:source-failed')
    if (-not (Test-QueueRequiresHumanValidation -Body $body)) {
        if (-not (Test-QueueIssueHasMarker -Issue $issue -Marker $Marker)) { Add-QueueIssueComment -Repository $Repository -Number $Number -Body ($Marker + "`n" + $Report) }
        Set-QueueIssueLabels -Repository $Repository -Number $Number -Add @('agent:done') -Remove @(& $present (@('agent:running') + $stateLabels | Select-Object -Unique))
        if ([string]$issue.state -eq 'OPEN') { Close-QueueIssue -Repository $Repository -Number $Number }
        return [pscustomobject]@{ Outcome = 'done'; Reason = 'closed'; Closed = $true }
    }

    $run = if ($RunId) { $RunId } else { 'unknown' }
    $problem = Get-QueueExperimentTargetProblem -Body $body -Config $Config -StartBranch $StartBranch
    $declared = Get-MetadataValue -Body $body -Name 'target_branch'
    if (-not $problem -and $Target -and -not [string]::Equals($Target, $declared, [StringComparison]::Ordinal)) { $problem = "the work went to '$Target', not the experiment's own target_branch '$declared'" }
    if (-not $problem -and ($Unpublished -or -not $Sha)) { $problem = 'nothing was published to the experiment branch (a no-publish run, or no commit), so there is no published commit to show the owner' }
    $evidence = $null
    if (-not $problem) {
        if (-not $RepoRoot) { $problem = 'the host has no checkout to read the published commit from' }
        else {
            $evidence = Get-QueueVisualEvidence -RepoRoot $RepoRoot -Sha $Sha -IssueNumber $Number
            if (-not $evidence.Ok) { $problem = 'the visual evidence is missing or invalid: ' + (@($evidence.Problems) -join '; ') }
        }
    }
    if ($problem) {
        # Fail closed: never presented as ready for the owner and never closed, never claimed blindly again.
        $refused = "<!-- $script:QueueMarkerPrefix-human-validation-refused run=$run -->"
        if (-not (Test-QueueIssueHasMarker -Issue $issue -Marker $refused)) {
            $where = if ($Sha -and -not $Unpublished) { "The work is on ``$Target`` at ``$($Sha.Substring(0, [Math]::Min(10, $Sha.Length)))``; nothing was merged into the default branch." } else { 'Nothing was published.' }
            Add-QueueIssueComment -Repository $Repository -Number $Number -Body ($refused + "`n**Not ready for owner validation.** $problem`n`n$where Fix the cause (for example commit the screenshots and ``$script:QueueEvidenceRoot/<slug>/evidence.json`` on that branch, see README.md, ""Visual experiments""), then return the issue to ``agent:ready``.`n`n" + $Report)
        }
        Set-QueueIssueLabels -Repository $Repository -Number $Number -Add @('agent:blocked') -Remove @(& $present @('agent:running', 'agent:ready', 'agent:done', 'agent:infra-blocked', 'agent:source-failed', $script:QueueValidationLabel))
        return [pscustomobject]@{ Outcome = 'blocked'; Reason = "Not ready for owner validation: $problem"; Closed = $false }
    }

    if (-not (Test-QueueIssueHasMarker -Issue $issue -Marker $Marker)) {
        $paths = @(Get-QueueEvidenceImagePaths -Evidence $evidence)
        $section = Format-QueueEvidenceSection -Evidence $evidence -Repository $Repository -Sha $Sha -Branch $Target -Inline $true
        $render = Test-QueueEvidenceRendering -Repository $Repository -Sha $Sha -Paths $paths -Markdown $section
        if (-not $render.Verified) {
            Write-Warning "#${Number}: inline evidence not verified ($($render.Reason)); posting direct links."
            $section = Format-QueueEvidenceSection -Evidence $evidence -Repository $Repository -Sha $Sha -Branch $Target -Inline $false -Limitation $render.Reason
        }
        $decision = "**Owner decision.** This experiment is published to ``$Target`` only; nothing was merged into the default branch. Merge the branch (or not) yourself, then close this issue. While it carries ``$script:QueueValidationLabel`` the queue never claims it again, even if ``agent:ready`` is added."
        $validationMarker = "<!-- $script:QueueMarkerPrefix-human-validation run=$run sha=$Sha branch=$Target -->"
        Add-QueueIssueComment -Repository $Repository -Number $Number -Body ($Marker + "`n" + $validationMarker + "`n" + $Report + "`n`n" + $section + "`n`n" + $decision)
    }
    Initialize-QueueLabel -Repository $Repository -Name $script:QueueValidationLabel
    Set-QueueIssueLabels -Repository $Repository -Number $Number -Add @($script:QueueValidationLabel) -Remove @(& $present (@('agent:done') + $stateLabels))
    return [pscustomobject]@{ Outcome = 'validation'; Reason = "published to $Target for owner validation"; Closed = $false }
}
