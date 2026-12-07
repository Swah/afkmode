Set-StrictMode -Version Latest

# Durable review evidence of a queued task: screenshots, videos, contact sheets and other artifacts an
# owner reviews. One folder per issue, <host checkout>\.agent-run\evidence\<issue>, outside every
# disposable worktree: the worker gets its absolute path (AGENT_QUEUE_EVIDENCE_DIR and the task packet)
# and writes there directly. Files a worker left inside its worktree instead (the result's `evidence`
# paths, and anything untracked under Patterns.EvidenceDirs) are copied to <dir>\worktree\<path> when the
# result arrives and again before any removal of that worktree, whatever the outcome. The folder is
# per issue, not per run, so retries add to it instead of duplicating it. Its files are listed in the
# host's issue comments; with EvidenceUpload = 'release' images are also attached to a GitHub release
# (never committed), the local copy staying the reliable fallback.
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
            $line += if ($script:QueueEvidenceImageExtensions -contains $file.Extension.ToLowerInvariant()) { "<br>![$($file.Name)]($u)" } else { " ([GitHub copy]($u))" }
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

function Publish-QueueTaskEvidenceImages {
    <# EvidenceUpload = 'release': each image of the evidence folder not uploaded yet becomes an asset of
       one pre-release (tag agent-evidence) of the repository: nothing is committed and nothing goes
       through Git LFS. GitHub has no API for issue-comment attachments; release assets are the
       supported way. The URLs are recorded in uploads.json and shown in the comments. Best effort:
       a failure only warns, the local folder stays the reference. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)]$Config,
        [string]$Dir = $script:QueueTaskEvidenceDir)
    $mode = [string](Get-QueueConfigValue -Config $Config -Name 'EvidenceUpload' -Default 'none')
    if ($mode -ne 'release' -or -not $Dir -or (Get-QueueFakeGitHubRoot)) { return @() }
    $done = @()
    try {
        $uploadsPath = Get-QueueEvidenceUploadsPath -Dir $Dir
        $uploads = [ordered]@{}
        $saved = Read-QueueJson -Path $uploadsPath
        if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $uploads[$p.Name] = $p.Value } }
        $root = [IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
        $pending = @(Get-QueueTaskEvidenceFiles -Dir $Dir | Where-Object {
                $script:QueueEvidenceImageExtensions -contains $_.Extension.ToLowerInvariant() -and $_.Length -le $script:QueueEvidenceUploadMaxBytes
            } | Where-Object {
                $rel = $_.FullName.Substring($root.Length).Replace('\', '/')
                -not ($uploads.Contains($rel) -and [long]$uploads[$rel].bytes -eq $_.Length -and [string]$uploads[$rel].written -eq $_.LastWriteTimeUtc.ToString('o'))
            } | Select-Object -First $script:QueueEvidenceUploadMaxFiles)
        if ($pending.Count -eq 0) { return @() }
        $tag = $script:QueueEvidenceReleaseTag
        if ((Invoke-Native -File 'gh' -Arguments @('release', 'view', $tag, '--repo', $Repository, '--json', 'tagName')).ExitCode -ne 0) {
            Invoke-Checked gh @('release', 'create', $tag, '--repo', $Repository, '--prerelease', '--title', 'Agent review evidence',
                '--notes', 'Screenshots and other review evidence the local agent queue attaches to issue comments. Not a product release; assets are replaced as tasks are retried.')
        }
        $staging = Join-Path ([IO.Path]::GetTempPath()) ('queue-evidence-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $staging | Out-Null
        try {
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
        finally { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        Write-QueueJson -Path $uploadsPath -Value $uploads
    }
    catch { Write-Warning "Could not attach the review evidence of #$IssueNumber to GitHub (the local copy stays): $($_.Exception.Message)" }
    return @($done)
}
