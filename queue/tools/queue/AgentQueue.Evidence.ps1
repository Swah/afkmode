Set-StrictMode -Version Latest

# Durable review evidence of a queued task: screenshots, videos, contact sheets and other artifacts an
# owner reviews. One folder per issue, <host checkout>\.agent-run\evidence\<issue>, outside every
# disposable worktree: the worker gets its absolute path (AGENT_QUEUE_EVIDENCE_DIR and the task packet)
# and writes there directly. Files a worker left inside its worktree instead (the result's `evidence`
# paths, and anything untracked under Patterns.EvidenceDirs) are copied to <dir>\worktree\<path> when the
# result arrives and again before any removal of that worktree, whatever the outcome. The folder is
# per issue, not per run, so retries add to it instead of duplicating it. Its files are listed in the
# host's issue comments; EvidenceUpload also puts them on GitHub, never committed: 'auto' (the default) is
# 'issue-attach' in a private repository and 'none' in any other, 'issue-attach' uploads
# images and videos as attachments of an issue comment (`gh issue comment --attach`), 'release' uploads
# images to a GitHub release. The local copy stays the reliable fallback.
# Loaded by AgentQueue.Common.ps1, so every module profile has it.

$script:QueueTaskEvidenceDir = ''
# The evidence files this run's comments named (checked after cleanup), and the worker's own request to
# retain its worktree (preserve_worktree, owner_review), both reset per task by Invoke-QueueTask.
$script:QueueTaskEvidenceListed = @()
$script:QueueTaskRetainRequest = ''
$script:QueueTaskRetainRecovery = ''
$script:QueueEvidenceImageExtensions = @('.png', '.jpg', '.jpeg', '.gif', '.webp')
$script:QueueEvidenceListLimit = 40
$script:QueueEvidenceReleaseTag = 'agent-evidence'
$script:QueueEvidenceUploadMaxBytes = 25MB
$script:QueueEvidenceUploadMaxFiles = 20
# What `gh --attach` (GitHub CLI 2.99.0 and newer) uploads, with its size limits. GitHub refuses a video over
# 10 MB on a free plan; gh cannot know the plan, so that refusal is recorded and the file is not tried again.
$script:QueueEvidenceAttachImages = @('.png', '.jpg', '.jpeg', '.gif', '.webp', '.svg')
$script:QueueEvidenceAttachVideos = @('.mp4', '.mov', '.webm')
$script:QueueEvidenceAttachImageBytes = 10MB
$script:QueueEvidenceAttachVideoBytes = 100MB

function Get-QueueTaskEvidenceDir {
    <# The issue's durable evidence folder under the host checkout's .agent-run (StateRoot). #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber, [switch]$Create)
    $dir = Join-Path (Join-Path $StateRoot 'evidence') ([string]$IssueNumber)
    if ($Create) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return $dir
}

function Get-QueueDeclaredEvidencePath { param([Parameter(Mandatory)][string]$Worktree) Join-Path $Worktree '.agent-run\evidence-declared.json' }

function Get-QueueResultField {
    param([AllowNull()]$Result, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Result) { return $null }
    $p = $Result.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Save-QueueTaskEvidence {
    <# Copies the evidence a worker left in its worktree to the durable folder. Declared: the result's
       `evidence` paths (relative to the worktree or absolute); they are remembered in the worktree
       (.agent-run\evidence-declared.json) so a later removal copies them again. Also every untracked
       or ignored file under Patterns.EvidenceDirs. A path outside the worktree is not copied (one in
       the durable folder already is where it belongs). Never throws; returns the files copied. #>
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber,
        [string[]]$Declared = @())
    $copied = @()
    try {
        if (-not (Test-Path -LiteralPath $Worktree -PathType Container)) { return @() }
        $root = [IO.Path]::GetFullPath($Worktree).TrimEnd('\') + '\'
        $record = Get-QueueDeclaredEvidencePath -Worktree $Worktree
        $known = @()
        $saved = Read-QueueJson -Path $record
        if ($null -ne $saved) { $known = @($saved.paths | ForEach-Object { [string]$_ }) }
        $relative = New-Object 'System.Collections.Generic.List[string]'
        $add = { param($p) if ($p -and -not $relative.Contains($p)) { $relative.Add($p) } }
        foreach ($raw in @($known) + @($Declared)) {
            $text = ([string]$raw).Trim()
            if (-not $text) { continue }
            $full = try { if ([IO.Path]::IsPathRooted($text)) { [IO.Path]::GetFullPath($text) } else { [IO.Path]::GetFullPath((Join-Path $Worktree $text)) } } catch { '' }
            if (-not $full -or -not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { continue }
            & $add ($full.Substring($root.Length).Replace('\', '/'))
        }
        if (@($Declared).Count) {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $record) | Out-Null
            Write-QueueJson -Path $record -Value @{ paths = @($relative.ToArray()) }
        }
        foreach ($dir in @(Get-QueuePatternSetting 'EvidenceDirs' @())) {
            $d = ([string]$dir).Trim().Trim('/', '\')
            if (-not $d -or [IO.Path]::IsPathRooted($d) -or @($d -split '[\\/]') -contains '..') { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $Worktree $d))) { continue }
            # Untracked and ignored files only: tracked evidence is already in git.
            $list = Invoke-Native -File 'git' -Arguments @('-C', $Worktree, '-c', 'core.quotepath=off', 'ls-files', '--others', '--', $d)
            if ($list.ExitCode -ne 0) { continue }
            foreach ($f in @(([string]$list.Output) -split "`r?`n")) { & $add ($f.Trim()) }
        }
        $dest = Join-Path (Get-QueueTaskEvidenceDir -StateRoot $StateRoot -IssueNumber $IssueNumber) 'worktree'
        foreach ($rel in $relative) {
            $source = Join-Path $Worktree $rel
            $files = if (Test-Path -LiteralPath $source -PathType Leaf) { @(Get-Item -LiteralPath $source) }
                elseif (Test-Path -LiteralPath $source -PathType Container) { @(Get-ChildItem -LiteralPath $source -Recurse -File -ErrorAction SilentlyContinue) }
                else { @() }
            foreach ($file in $files) {
                $sub = $file.FullName.Substring($root.Length)
                $target = Join-Path $dest $sub
                $existing = Get-Item -LiteralPath $target -ErrorAction SilentlyContinue
                if ($null -ne $existing -and $existing.Length -eq $file.Length -and $existing.LastWriteTimeUtc -eq $file.LastWriteTimeUtc) { continue }
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
                Copy-Item -LiteralPath $file.FullName -Destination $target -Force
                $copied += $target
            }
        }
    }
    catch { Write-Warning "Could not copy the review evidence of #$IssueNumber out of its worktree: $($_.Exception.Message)" }
    return @($copied)
}

function Get-QueueTaskEvidenceFiles {
    <# The files in an issue's durable evidence folder that exist right now (newest first). #>
    param([Parameter(Mandatory)][string]$Dir)
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'uploads.json' } | Sort-Object LastWriteTimeUtc -Descending)
}

function Get-QueueEvidenceUploadsPath { param([Parameter(Mandatory)][string]$Dir) Join-Path $Dir 'uploads.json' }

function Get-QueueEvidenceTicks {
    <# The time in uploads.json as UTC ticks: PowerShell 7 reads it back as a date, Windows PowerShell as text. #>
    param([AllowNull()]$Written)
    if ($Written -is [datetime]) { return $Written.ToUniversalTime().Ticks }
    $at = [datetime]::MinValue
    $null = [datetime]::TryParse([string]$Written, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$at)
    return $at.ToUniversalTime().Ticks
}

function Format-QueueTaskEvidenceItems {
    <# The report section's lines: the durable folder, then each file that exists (absolute path),
       with its GitHub copy when one was uploaded. Empty when there is no evidence. #>
    param([string]$Dir = $script:QueueTaskEvidenceDir)
    $files = @(Get-QueueTaskEvidenceFiles -Dir $Dir)
    if ($files.Count -eq 0) { return @() }
    $uploads = @{}
    $saved = Read-QueueJson -Path (Get-QueueEvidenceUploadsPath -Dir $Dir)
    if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $uploads[$p.Name] = $p.Value } }
    $root = [IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
    $items = @("Local folder on the queue host (kept after the worktree is removed): ``$([IO.Path]::GetFullPath($Dir))``")
    foreach ($file in @($files | Select-Object -First $script:QueueEvidenceListLimit)) {
        $rel = $file.FullName.Substring($root.Length).Replace('\', '/')
        $line = "``$($file.FullName)``"
        if ($uploads.ContainsKey($rel) -and [string]$uploads[$rel].url) {
            $u = [string]$uploads[$rel].url
            # An attachment already shows in its own comment, so the report only links to it.
            $shown = Get-QueueResultField $uploads[$rel] 'comment'
            $line += if ($shown) { " ([shown on this issue]($shown))" }
                elseif ($script:QueueEvidenceImageExtensions -contains $file.Extension.ToLowerInvariant()) { "<br>![$($file.Name)]($u)" } else { " ([GitHub copy]($u))" }
        }
        $items += $line
        if (@($script:QueueTaskEvidenceListed) -notcontains $file.FullName) { $script:QueueTaskEvidenceListed = @(@($script:QueueTaskEvidenceListed) + $file.FullName) }
    }
    if ($files.Count -gt $script:QueueEvidenceListLimit) { $items += "... and $($files.Count - $script:QueueEvidenceListLimit) more file(s) in that folder." }
    return @($items)
}

function Test-QueueTaskEvidenceIntact {
    <# After cleanup: every evidence file a comment named still exists. Returns the missing paths. #>
    param([string]$Dir, [string[]]$Listed = @())
    return @(@($Listed) | Where-Object { $_ -and -not (Test-Path -LiteralPath $_ -PathType Leaf) })
}

function Add-QueueEvidenceAttachments {
    <# EvidenceUpload = 'issue-attach': posts one issue comment that carries Files as GitHub attachments and
       records each asset's URL in Uploads. gh uploads in order, stops at the first refusal and still posts
       the comment with what did upload, so the comment is read back: a file with no URL is named as text
       instead of a broken image, and the refused one is recorded so no later round tries it again.
       gh needs the user's own login or token: GitHub answers 404 to an App installation token. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][object[]]$Files,
        [Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Uploads, [Parameter(Mandatory)][string]$Staging)
    $items = @()
    $arguments = @('issue', 'comment', "$IssueNumber", '--repo', $Repository, '--body-file', (Join-Path $Staging 'comment.md'))
    foreach ($file in $Files) {
        # Flat staged names, so no evidence path has to survive Markdown or the <file>#<alt text> syntax.
        $name = 'evidence-{0}{1}' -f ($items.Count + 1), $file.Extension.ToLowerInvariant()
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $Staging $name) -Force
        $arguments += @('--attach', (Join-Path $Staging $name))
        $rel = $file.FullName.Substring($Root.Length).Replace('\', '/')
        # The path is the worker's text: nothing in it may close the code span or the image's alt text.
        $items += [pscustomobject]@{ Rel = $rel; Name = $name; File = $file; Label = ($rel -replace '[`\[\]<>\r\n]', '_') }
    }
    $body = "<!-- $script:QueueMarkerPrefix-evidence -->`n**Review evidence** (attached by the queue host)`n"
    foreach ($item in $items) { $body += "`n``$($item.Label)```n`n![$($item.Label)](./$($item.Name))`n" }
    $utf8 = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText((Join-Path $Staging 'comment.md'), (Protect-QueuePublicIssueText -Repository $Repository -Text $body), $utf8)
    $post = Invoke-Native -File 'gh' -Arguments $arguments
    $posted = [regex]::Match([string]$post.Output, 'https://\S+/issues/\d+#issuecomment-(\d+)')
    if (-not $posted.Success) { throw "gh issue comment --attach failed ($($post.ExitCode)): $($post.Output)" }
    $api = "repos/$Repository/issues/comments/$($posted.Groups[1].Value)"
    $read = Invoke-Checked gh @('api', $api, '--jq', '.body') -Capture
    $done = @()
    $left = @()
    foreach ($item in $items) {
        $at = [regex]::Match($read, ('(?m)^`{0}`\s+(?:!\[[^\r\n]*\]\()?(https://[^\s)]+)' -f [regex]::Escape($item.Label)))
        if (-not $at.Success) { $left += $item; continue }
        $Uploads[$item.Rel] = [ordered]@{ url = $at.Groups[1].Value; comment = $posted.Value
            bytes = $item.File.Length; written = $item.File.LastWriteTimeUtc.ToString('o') }
        $done += $item.Rel
    }
    if ($left.Count) {
        Write-Warning "GitHub did not take $($left[0].Rel) (the local copy stays): $($post.Output)"
        $Uploads[$left[0].Rel] = [ordered]@{ url = ''; refused = $true; bytes = $left[0].File.Length; written = $left[0].File.LastWriteTimeUtc.ToString('o') }
        foreach ($item in $left) { $read = $read.Replace("![$($item.Label)](./$($item.Name))", '_Not uploaded; the copy on the queue host stays._') }
        [IO.File]::WriteAllText((Join-Path $Staging 'comment.md'), $read, $utf8)
        $null = Invoke-Native -File 'gh' -Arguments @('api', '--method', 'PATCH', $api, '--silent', '-F', "body=@$(Join-Path $Staging 'comment.md')")
    }
    return @($done)
}

function Resolve-QueueEvidenceUpload {
    <# EvidenceUpload with 'auto' (or nothing) resolved: 'issue-attach' only when GitHub says the repository is
       private, 'none' for a public or internal one and whenever GitHub does not answer. A worker's screenshot
       can show anything on this machine's screen, so a public repository never gets one by default. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][AllowEmptyString()][string]$Repository)
    $mode = [string](Get-QueueConfigValue -Config $Config -Name 'EvidenceUpload' -Default 'auto')
    if ($mode -and $mode -ne 'auto') { return $mode }
    if (Get-QueueFakeGitHubRoot) { return 'none' }
    $seen = Invoke-Native -File 'gh' -Arguments @('api', "repos/$Repository", '--jq', '.visibility')
    if ($seen.ExitCode -ne 0) { Write-Warning "Could not read the visibility of $Repository, so its review evidence stays on this machine: $($seen.Output)" }
    if ($seen.ExitCode -eq 0 -and ([string]$seen.Output).Trim() -ceq 'private') { return 'issue-attach' }
    return 'none'
}

function Publish-QueueTaskEvidenceImages {
    <# Puts the evidence folder's files not uploaded yet on GitHub, as EvidenceUpload says; nothing is
       committed and nothing goes through Git LFS.
         issue-attach   images and videos as attachments of one issue comment (Add-QueueEvidenceAttachments);
                        they are as private as the repository and render inline for everyone who can read it.
         release        images as assets of one pre-release (tag agent-evidence).
       The URLs are recorded in uploads.json and used by the reports. Best effort: a failure only warns,
       the local folder stays the reference. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$Config,
        [string]$Dir = $script:QueueTaskEvidenceDir)
    if (-not $Dir -or (Get-QueueFakeGitHubRoot) -or @(Get-QueueTaskEvidenceFiles -Dir $Dir).Count -eq 0) { return @() }
    $mode = Resolve-QueueEvidenceUpload -Config $Config -Repository $Repository
    if ($mode -notin @('release', 'issue-attach')) { return @() }
    $done = @()
    try {
        $uploadsPath = Get-QueueEvidenceUploadsPath -Dir $Dir
        $uploads = [ordered]@{}
        $saved = Read-QueueJson -Path $uploadsPath
        if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $uploads[$p.Name] = $p.Value } }
        $root = [IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
        $pending = @(Get-QueueTaskEvidenceFiles -Dir $Dir | Where-Object {
                $extension = $_.Extension.ToLowerInvariant()
                if ($mode -eq 'release') { $script:QueueEvidenceImageExtensions -contains $extension -and $_.Length -le $script:QueueEvidenceUploadMaxBytes }
                else {
                    $_.Length -gt 0 -and (($script:QueueEvidenceAttachImages -contains $extension -and $_.Length -le $script:QueueEvidenceAttachImageBytes) -or
                        ($script:QueueEvidenceAttachVideos -contains $extension -and $_.Length -le $script:QueueEvidenceAttachVideoBytes))
                }
            } | Where-Object {
                $rel = $_.FullName.Substring($root.Length).Replace('\', '/')
                -not ($uploads.Contains($rel) -and [long]$uploads[$rel].bytes -eq $_.Length -and (Get-QueueEvidenceTicks $uploads[$rel].written) -eq $_.LastWriteTimeUtc.Ticks)
            } | Select-Object -First $script:QueueEvidenceUploadMaxFiles)
        if ($pending.Count -eq 0) { return @() }
        $staging = Join-Path ([IO.Path]::GetTempPath()) ('queue-evidence-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $staging | Out-Null
        try {
            if ($mode -eq 'issue-attach') {
                # Images first, then videos from the smallest: the one GitHub may refuse for its size goes last.
                $ordered = @($pending | Sort-Object @{ Expression = { $script:QueueEvidenceAttachVideos -contains $_.Extension.ToLowerInvariant() } }, Length)
                $done = @(Add-QueueEvidenceAttachments -Repository $Repository -IssueNumber $IssueNumber -Files $ordered -Root $root -Uploads $uploads -Staging $staging)
            }
            else {
                $tag = $script:QueueEvidenceReleaseTag
                if ((Invoke-Native -File 'gh' -Arguments @('release', 'view', $tag, '--repo', $Repository, '--json', 'tagName')).ExitCode -ne 0) {
                    Invoke-Checked gh @('release', 'create', $tag, '--repo', $Repository, '--prerelease', '--title', 'Agent review evidence',
                        '--notes', 'Screenshots and other review evidence the local agent queue attaches to issue comments. Not a product release; assets are replaced as tasks are retried.')
                }
                foreach ($file in $pending) {
                    $rel = $file.FullName.Substring($root.Length).Replace('\', '/')
                    # Asset names are flat and unique per release: issue, then the evidence path.
                    $name = ('issue-{0}-{1}' -f $IssueNumber, ($rel -replace '[^A-Za-z0-9._-]+', '-'))
                    $copy = Join-Path $staging $name
                    Copy-Item -LiteralPath $file.FullName -Destination $copy -Force
                    $up = Invoke-Native -File 'gh' -Arguments @('release', 'upload', $tag, $copy, '--repo', $Repository, '--clobber')
                    if ($up.ExitCode -ne 0) { Write-Warning "Could not attach $rel to the $tag release: $($up.Output)"; continue }
                    $uploads[$rel] = [ordered]@{ url = ('https://github.com/{0}/releases/download/{1}/{2}' -f $Repository, $tag, [Uri]::EscapeDataString($name))
                        bytes = $file.Length; written = $file.LastWriteTimeUtc.ToString('o') }
                    $done += $rel
                }
            }
        }
        finally { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        Write-QueueJson -Path $uploadsPath -Value $uploads
    }
    catch { Write-Warning "Could not attach the review evidence of #$IssueNumber to GitHub (the local copy stays): $($_.Exception.Message)" }
    return @($done)
}
