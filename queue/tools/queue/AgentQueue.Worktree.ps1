Set-StrictMode -Version Latest

# Parallel slots use one git worktree per claimed task and queue-owned junctions for linked folders.

function Get-QueueTaskWorktreePath {
    <# <worktrees root>\<issue> (Get-QueueWorktreesRoot): a bare number, so it never collides with hand-made
       issue-<n> worktrees of an interactive session. A worktree already in the default folder, or in the folder an
       earlier WorktreesRoot named, stays the issue's until it is removed, so changing WorktreesRoot never strands
       running or kept work. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber)
    $default = Join-Path (Get-QueueDefaultWorktreesRoot -RepoRoot $RepoRoot) ([string]$IssueNumber)
    if (Test-Path -LiteralPath $default) { return $default }
    $configured = Join-Path (Get-QueueWorktreesRoot -RepoRoot $RepoRoot) ([string]$IssueNumber)
    if (Test-Path -LiteralPath $configured) { return $configured }
    $earlier = @(Get-QueueRegisteredTaskWorktrees -RepoRoot $RepoRoot | Where-Object { $_.Issue -eq $IssueNumber })
    if ($earlier.Count) { return $earlier[0].Path }
    return $configured
}

function Get-QueueTaskBranchName { param([Parameter(Mandatory)][int]$IssueNumber) return "queue/issue-$IssueNumber" }

function Test-QueueRegisteredWorktree {
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Path)
    $list = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('worktree', 'list', '--porcelain')
    $want = [IO.Path]::GetFullPath($Path).TrimEnd('\').Replace('\', '/')
    foreach ($line in (([string]$list.Output) -split '[\r\n]+')) {
        if ($line -like 'worktree *' -and [string]::Equals($line.Substring(9).TrimEnd('/'), $want, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-QueueLinkedFolders {
    <# Project.LinkedFolders: ignored folders of the host checkout (a game engine's editor folder, a package
       cache) that each worktree links instead of copying. Project-relative; none by default. #>
    param([AllowNull()]$Folders = $script:QueueProject.LinkedFolders)
    $result = @()
    foreach ($folder in @($Folders)) {
        $raw = ([string]$folder).Trim()
        if (-not $raw) { continue }
        $text = $raw.TrimEnd([char[]]@('\', '/'))
        if ([IO.Path]::IsPathRooted($text) -or @($text -split '[\\/]') -contains '..') { throw "Project.LinkedFolders entry '$text' must be a folder under the project root." }
        $result += $text
    }
    return @($result)
}

function Initialize-QueueWorktreeLinks {
    <# A fresh worktree lacks ignored folders. Each Project.LinkedFolders entry that exists in the main
       checkout becomes a junction to it, recorded in the worktree's .agent-run\links.json so cleanup
       unlinks exactly those. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Worktree)
    $links = @()
    $targets = @()
    foreach ($folder in @(Get-QueueLinkedFolders)) {
        $target = Join-Path $RepoRoot $folder
        $link = Join-Path $Worktree $folder
        if (-not (Test-Path -LiteralPath $target)) { continue }
        if (-not (Test-Path -LiteralPath $link)) {
            try {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $link) | Out-Null
                New-Item -ItemType Junction -Path $link -Target $target | Out-Null
            }
            catch {
                Write-Warning "Could not link folder '$folder' into worktree '$Worktree': $($_.Exception.Message)"
                continue
            }
        }
        $links += [IO.Path]::GetFullPath($link)
        $targets += [IO.Path]::GetFullPath($target)
    }
    $runRoot = Get-QueueRunRoot -RepoRoot $Worktree   # created even with nothing linked: later records live in it
    if ($links.Count -eq 0) { return @() }
    Write-QueueJson -Path (Join-Path $runRoot 'links.json') -Value @{ links = @($links); targets = @($targets) }
    return @($links)
}

function Remove-QueueReparseDirectory {
    <# Deletes a junction or directory symlink itself, never what it points at. #>
    param([Parameter(Mandatory)][string]$Path)
    $info = New-Object IO.DirectoryInfo($Path)
    if (-not $info.Exists) { return $false }
    if (($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { throw "Refusing to delete ${Path}: it is a real directory, not a link." }
    [IO.Directory]::Delete($Path, $false)
    return $true
}

function Find-QueueReparseDirectories {
    <# Junctions and directory links inside Root, without ever descending into one. #>
    param([Parameter(Mandatory)][string]$Root, [int]$Depth = 6)
    $found = New-Object System.Collections.Generic.List[string]
    $walk = {
        param($dir, $level)
        if ($level -gt $Depth) { return }
        try { $children = [IO.Directory]::GetDirectories($dir) } catch { return }
        foreach ($child in $children) {
            $attributes = [IO.File]::GetAttributes($child)
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $found.Add($child); continue }
            if ([IO.Path]::GetFileName($child) -in @('.git', 'node_modules', '.godot')) { continue }
            & $walk $child ($level + 1)
        }
    }
    & $walk $Root 0
    return @($found.ToArray())
}

function Remove-QueueWorktreeLinks {
    <# Unlinks the recorded junctions, then any other link an agent made inside the worktree.
       Returns the unlinked paths. #>
    param([Parameter(Mandatory)][string]$Worktree)
    $removed = @()
    $record = Read-QueueJson -Path (Join-Path $Worktree '.agent-run\links.json')
    $paths = @()
    if ($null -ne $record) { $paths += @($record.links) }
    if (Test-Path -LiteralPath $Worktree) { $paths += @(Find-QueueReparseDirectories -Root $Worktree) }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($rawPath in @($paths)) {
        if ([string]::IsNullOrWhiteSpace([string]$rawPath)) { continue }
        $normalized = try { [IO.Path]::GetFullPath([string]$rawPath).TrimEnd('\') } catch { ([string]$rawPath).TrimEnd('\') }
        if (-not $seen.Add($normalized)) { continue }
        try { if (Remove-QueueReparseDirectory -Path $normalized) { $removed += $normalized } }
        catch { Write-Warning "Could not unlink ${normalized}: $($_.Exception.Message)" }
    }
    return $removed
}

function Invoke-QueueCheckout {
    <# Runs Action (one full checkout) while no other queue checkout runs on this machine. The lock only
       spares the disk: when it cannot be opened or the wait runs out, Action runs without it. #>
    param([Parameter(Mandatory)][scriptblock]$Action, [string]$SyncDetail = '')
    # All repositories and Windows sessions share the disk. Wake every waiter on each
    # handoff so a busy queue gets a fresh timeout per checkout ahead of it.
    $mutex = $null
    $completed = $null
    $held = $false
    try {
        try {
            $mutex = [Threading.Mutex]::new($false, 'Global\AgentQueueCheckout')
            $completed = [Threading.EventWaitHandle]::new($false, 'ManualReset', 'Global\AgentQueueCheckoutCompleted')
        }
        catch [UnauthorizedAccessException] {
            # Created by an elevated watcher or another Windows user.
            Write-Warning 'The checkout lock belongs to another user or an elevated process. Continuing without it.'
            & $Action
            return
        }
        try { $held = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) {
            if ($SyncDetail) { Write-QueueStep -Step 'waiting for another checkout' -Detail $SyncDetail }
            $handles = [Threading.WaitHandle[]]@($mutex, $completed)
            do {
                try { $result = [Threading.WaitHandle]::WaitAny($handles, [TimeSpan]::FromMinutes(30)) }
                catch [Threading.AbandonedMutexException] { $result = 0 }
            } while ($result -eq 1)
            $held = $result -eq 0
            if (-not $held) { Write-Warning 'No checkout completed in 30 minutes. Continuing without the checkout lock.' }
            if ($SyncDetail) { Write-QueueStep -Step 'syncing' -Detail $SyncDetail }
        }
        & $Action
    }
    finally {
        if ($held) {
            try {
                $null = $completed.Set()
                $null = $completed.Reset()
            }
            finally { $mutex.ReleaseMutex() }
        }
        if ($completed) { $completed.Dispose() }
        if ($mutex) { $mutex.Dispose() }
    }
}

function New-QueueTaskWorktree {
    <# The worktree of one claimed task: queue/issue-<n> made (or reset) from origin/<target>, so no
       branch is checked out twice and the target branch is never checked out at all. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Target,
        [ValidatePattern('^([a-f0-9]{40})?$')][string]$ReviewBase = '')
    $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
    $branch = Get-QueueTaskBranchName -IssueNumber $IssueNumber
    $fetch = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('fetch', 'origin', $Target)
    if ($fetch.ExitCode -ne 0) { throw "git fetch origin $Target failed: $($fetch.Output)" }
    if (Test-Path -LiteralPath $path) {
        # A leftover that holds nothing (clean, and its HEAD is already in origin/<target>) is safe to drop.
        # Anything with work in it is kept and reported; slot recovery must preserve it first.
        $dirty = Invoke-QueueGit -RepoRoot $path -Arguments @('status', '--porcelain')
        $inTarget = Invoke-QueueGit -RepoRoot $path -Arguments @('merge-base', '--is-ancestor', 'HEAD', "origin/$Target")
        if ($dirty.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace([string]$dirty.Output) -and $inTarget.ExitCode -eq 0) {
            $dropped = Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Target $Target
            if ($dropped.removed) { Write-Warning "Removed the empty leftover worktree of #$IssueNumber at $path." }
            $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
        }
    }
    if (Test-Path -LiteralPath $path) {
        throw "A worktree for #$IssueNumber already exists at $path; the slot recovery must preserve and remove it first."
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $start = "origin/$Target"
    if ($ReviewBase) {
        $ancestry = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('merge-base', '--is-ancestor', $ReviewBase, $start)
        if ($ancestry.ExitCode -ne 0) { throw "Deferred review base $ReviewBase no longer belongs to $start." }
        $start = $ReviewBase
    }
    Invoke-QueueCheckout -SyncDetail "worktree of #$IssueNumber from origin/$Target" -Action {
        # Earlier checkouts may have consumed space while we waited.
        Assert-QueueDiskSpace -RepoRoot $RepoRoot -Config (Get-QueueConfig -RepoRoot $RepoRoot) -Worktree
        $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('-c', 'core.longpaths=true', 'worktree', 'add', '-q', '-B', $branch, $path, $start)
        $null = Invoke-QueueGitChecked -RepoRoot $path -Arguments @('config', 'core.longpaths', 'true')
        Sync-QueueLfsObjects -RepoRoot $path -Branch $Target
    }
    $links = @(Initialize-QueueWorktreeLinks -RepoRoot $RepoRoot -Worktree $path)
    return [pscustomobject]@{ Path = $path; Branch = $branch; BaseSha = (Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD')); Links = $links }
}

function Remove-QueueTaskCheckBaselines {
    <# The project-check baselines of a task whose worktree is being removed. Never an error: leftovers are swept hourly. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [string]$Work = '')
    if (-not (Get-Command Remove-QueueCheckBaselines -ErrorAction SilentlyContinue)) { return @() }
    try { return @(Remove-QueueCheckBaselines -StateRoot (Get-QueueRunRoot -RepoRoot $RepoRoot) -IssueNumber $IssueNumber -Work $Work) }
    catch { Write-Warning "Could not remove the check baseline of #${IssueNumber}: $($_.Exception.Message)"; return @() }
}

function Remove-QueueTaskWorktree {
    <# Unlinks, then `git worktree remove` (never forced: a dirty worktree is kept and reported).
       The task branch is deleted with -d only, i.e. when it holds nothing the target lacks. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [string]$Target = '')
    $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
    $branch = Get-QueueTaskBranchName -IssueNumber $IssueNumber
    $result = [ordered]@{ issue = $IssueNumber; path = $path; removed = $false; unlinked = @(); branch_deleted = $false; detail = '' }
    if (-not (Test-Path -LiteralPath $path)) {
        $result.removed = $true
        $null = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('worktree', 'prune')
        $null = Remove-QueueTaskCheckBaselines -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Work $path
    }
    else {
        # Whatever the outcome, the review evidence the worker left in the worktree goes first.
        $null = Save-QueueTaskEvidence -Worktree $path -StateRoot (Get-QueueRunRoot -RepoRoot $RepoRoot) -IssueNumber $IssueNumber
        $status = Invoke-QueueGit -RepoRoot $path -Arguments @('status', '--porcelain')
        if ($status.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$status.Output)) {
            $result.detail = "uncommitted changes; preserve them first: $($status.Output)"
            return [pscustomobject]$result
        }
        $result.unlinked = @(Remove-QueueWorktreeLinks -Worktree $path)
        if (@(Find-QueueReparseDirectories -Root $path).Count -gt 0) {
            $result.detail = 'a link is still inside the worktree; refusing to remove it'
            return [pscustomobject]$result
        }
        # The task ends without a kept worktree: its project-check session goes too (AgentQueue.Checks.ps1).
        $null = Remove-QueueTaskCheckBaselines -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Work $path
        $remove = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('-c', 'core.longpaths=true', 'worktree', 'remove', $path)
        $result.removed = ($remove.ExitCode -eq 0)
        $result.detail = [string]$remove.Output
    }
    if ($result.removed) {
        $exists = (Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', "refs/heads/$branch")).ExitCode -eq 0
        if ($exists) {
            $merged = $true
            if ($Target) { $merged = (Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('merge-base', '--is-ancestor', $branch, "origin/$Target")).ExitCode -eq 0 }
            if ($merged) { $result.branch_deleted = (Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('branch', '-D', $branch)).ExitCode -eq 0 }
            else { $result.detail = (($result.detail + " Branch $branch kept: it has commits $Target lacks.").Trim()) }
        }
    }
    return [pscustomobject]$result
}

# ---- Kept worktrees ----------------------------------------------------------------------
# A run released for an account reason (capacity, login, model not offered, one missing result) used
# to commit its work to a recovery branch, reset and remove its worktree; the next claim made a new
# worktree from origin/<target> and squash-merged the branch back. The diff survived, but nothing
# else did: Godot's import cache, a web export, the worker's scratch evidence, and (on the same
# account) its session. Now such a release keeps the worktree as it is: the work is still committed
# and pushed (Save-QueueWorkSnapshot, without touching the checkout), and .agent-run\kept.json in the
# worktree records the snapshot, the base and the session. The next claim of that issue on this
# checkout continues in it (Resume-QueueKeptWorktree): as it is when the base has not moved, merged
# onto the new base when it has. Another checkout restores from the pushed branch as before.

$script:QueueKeptWorktreeHours = 24

function Get-QueueKeptRecordPath { param([Parameter(Mandatory)][string]$Worktree) Join-Path $Worktree '.agent-run\kept.json' }

function Get-QueueKeptWorktree {
    <# The kept record of an issue's worktree, or $null (no worktree, or not kept). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber)
    $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Read-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $path))
}

function Save-QueueKeptWorktree {
    <# Keeps a released run's worktree for the next claim: snapshot (committed, pushed unless
       NoPublish), then kept.json. Returns the snapshot's recovery branch ('' when the worktree had no
       change and nothing earlier needs superseding). -Authoritative (the issue already names
       preserved work): the snapshot is made even when the content equals HEAD, so a worker that
       deliberately removed every earlier edit leaves a newer, empty snapshot that the release
       marker points to, instead of the old marker bringing those edits back. Throws on a git
       failure; the caller then falls back to the ordinary preservation. #>
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][string]$BaseSha, [Parameter(Mandatory)][string]$Reason,
        $Account = $null, [string]$Model = '', [string]$Session = '', [long]$Context = 0, [bool]$Resumable = $true, [switch]$Authoritative, [switch]$NoPublish,
        # Where the session lives: a cloud session's id is kept apart, so nothing resumes it as a local one.
        [ValidateSet('local', 'cloud')][string]$ExecutionMode = 'local')
    $snap = Save-QueueWorkSnapshot -RepoRoot $Worktree -IssueNumber $IssueNumber -RunId $RunId -Push:(-not $NoPublish) -Always:$Authoritative
    Write-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $Worktree) -Value ([ordered]@{
            issue = $IssueNumber; run = $RunId; kept_at = (Get-Date).ToString('o'); reason = $Reason
            recovery = $snap.Recovery; commit = $snap.Commit; tree = $snap.Tree; head = $snap.Head; base = $BaseSha; target = $Target
            account = $(if ($null -ne $Account) { [string]$Account.Key } else { '' }); provider = $(if ($null -ne $Account) { [string]$Account.Provider } else { '' })
            model = $Model; session = $(if ($ExecutionMode -eq 'local') { $Session } else { '' }); context = $Context; resumable = $Resumable; adopted_by = ''
            execution_mode = $ExecutionMode; cloud_session_id = $(if ($ExecutionMode -eq 'cloud') { $Session } else { '' }) })
    return [string]$snap.Recovery
}

function Clear-QueueWorktreeForRemoval {
    <# Makes a worktree whose content is already kept on a ref clean for `git worktree remove`:
       stages everything (so reset also drops the untracked files of the diff) and resets to HEAD.
       Ignored files stay (they never block the removal). #>
    param([Parameter(Mandatory)][string]$Worktree)
    if ((Invoke-QueueGit -RepoRoot $Worktree -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0) { $null = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('merge', '--abort') }
    $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('add', '-A')
    $null = Invoke-QueueGitChecked -RepoRoot $Worktree -Arguments @('reset', '-q', '--hard', 'HEAD')
    Remove-Item -LiteralPath (Get-QueueKeptRecordPath -Worktree $Worktree) -Force -ErrorAction SilentlyContinue
}

function Get-QueueKeptWorktreeState {
    <# Read-only: what an earlier run of this issue left on this checkout, and whether the next claim
       may continue in it. $null when there is no worktree. Otherwise Path, Kept (the record or
       $null), Tree and Head (now), Reusable, and Why (empty when reusable). Reusable needs a keep
       record whose snapshot is the issue's newest preserved work (Preserved), whose content is
       still exactly what was kept, kept less than QueueKeptWorktreeHours ago. Changes nothing, so
       a slot that then waits for an account leaves the worktree and its record as they were. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [string]$Preserved = '', [datetime]$Now = (Get-Date))
    $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if (-not (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $path)) {
        throw "A folder that git does not know as a worktree is in the way at $path; move it away (it is not deleted automatically)."
    }
    $kept = Read-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $path)
    $tree = Get-QueueContentTree -RepoRoot $path
    $head = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD'))).Trim()
    $why = ''
    $retention = Get-QueueKeptRetention -Kept $kept
    if ($null -eq $kept) { $why = 'an earlier run left this worktree without a keep record (a crash or a failed cleanup)' }
    elseif ($retention) { $why = "it was retained for the owner ($retention`: $([string]$kept.reason)), not kept for a continuation" }
    elseif ([string]$kept.recovery -ne $Preserved) { $why = "the issue's newest preserved work is '$Preserved', not this worktree's '$([string]$kept.recovery)'" }
    elseif ($tree -ne [string]$kept.tree -or $head -ne [string]$kept.head) { $why = 'its files changed after it was kept' }
    else {
        $age = $null
        try { $age = ($Now - [datetime]$kept.kept_at).TotalHours } catch { $why = 'its keep time is unreadable' }
        if ($null -ne $age -and $age -gt $script:QueueKeptWorktreeHours) { $why = "it was kept more than $($script:QueueKeptWorktreeHours) h ago" }
    }
    return [pscustomobject]@{ Path = $path; Kept = $kept; Tree = $tree; Head = $head; Reusable = (-not $why); Why = $why }
}

function Get-QueueFilesWithConflictMarkers {
    <# The files of -Files (paths relative to the worktree) that still hold git conflict markers. #>
    param([Parameter(Mandatory)][string]$Worktree, [string[]]$Files = @())
    return @(foreach ($f in @($Files)) {
            if (-not [string]$f) { continue }
            $full = Join-Path $Worktree ([string]$f)
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $text = [IO.File]::ReadAllText($full)
            if ($text -match '(?m)^<<<<<<< ' -and $text -match '(?m)^>>>>>>> ') { [string]$f }
        })
}

function Resume-QueueKeptWorktree {
    <# Before a claim: what to do with a worktree an earlier run of this issue left in place.
         $null                        no worktree: make a new one.
         Reused = $true               a reusable kept worktree (Get-QueueKeptWorktreeState) continues
                                      here. Base unchanged: as it is. Base moved: its diff is merged
                                      onto origin/<Target> (Conflicts lists files left with markers;
                                      on an unchanged base, the files of an earlier, withdrawn
                                      adoption that still hold markers).
                                      The keep record is NOT consumed: it is rewritten to describe
                                      the adopted state, so a claim that is then withdrawn (another
                                      watcher won, the issue changed) leaves a worktree the next
                                      claim can still continue in. Complete-QueueKeptWorktree
                                      consumes it once this run has won its claim.
         Reused = $false, Removed     anything else (a crash leftover, a stale or superseded keep, a
                                      changed tree): its content is first kept on
                                      agent-recovery/<n>/<run>-orphan when it is not already on a
                                      ref (Orphan), then the worktree is removed.
       Throws when the worktree cannot be kept or removed (the claim then waits, as before). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Target,
        [string]$Preserved = '', [Parameter(Mandatory)][string]$RunId, [switch]$NoPublish)
    $state = Get-QueueKeptWorktreeState -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Preserved $Preserved
    if ($null -eq $state) { return $null }
    $path = $state.Path
    $kept = $state.Kept
    $tree = $state.Tree
    $head = $state.Head
    if ($state.Reusable) {
        $fetch = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('fetch', 'origin', $Target)
        if ($fetch.ExitCode -ne 0) { throw "git fetch origin $Target failed: $($fetch.Output)" }
        $tip = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', "origin/$Target"))).Trim()
        $conflicts = @()
        $moved = $tip -ne [string]$kept.base -or $head -ne [string]$kept.base
        $recordPath = Get-QueueKeptRecordPath -Worktree $path
        if ($moved) {
            # The diff is on the snapshot ref: put the worktree on the new base, then merge it back.
            Clear-QueueWorktreeForRemoval -Worktree $path
            $null = Invoke-QueueGitChecked -RepoRoot $path -Arguments @('checkout', '-q', '-B', (Get-QueueTaskBranchName -IssueNumber $IssueNumber), $tip)
            Sync-QueueLfsObjects -RepoRoot $path -Branch $Target
            if ([string]$kept.recovery) {
                $restore = Restore-QueuePreservedWork -RepoRoot $path -RecoveryBranch ([string]$kept.recovery)
                if (-not $restore.Restored) { throw "Kept snapshot $([string]$kept.recovery) is unavailable; no model started." }
                $conflicts = @($restore.Conflicts)
            }
        }
        else {
            # Same base: an earlier claim that adopted this worktree on a moved base and was then
            # withdrawn left its conflict markers here. Report them again, keeping only the files
            # that still hold markers (the record drops the rest below).
            $stored = if ($null -ne $kept.PSObject.Properties['conflicts']) { @($kept.conflicts) } else { @() }
            $conflicts = @(Get-QueueFilesWithConflictMarkers -Worktree $path -Files $stored)
        }
        # The record now describes the adopted worktree (same snapshot, new base and content).
        $adopted = [ordered]@{}
        foreach ($p in $kept.PSObject.Properties) { $adopted[$p.Name] = $p.Value }
        $adopted['tree'] = Get-QueueContentTree -RepoRoot $path
        $adopted['head'] = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD'))).Trim()
        $adopted['base'] = $tip
        $adopted['adopted_by'] = $RunId
        $adopted['conflicts'] = @($conflicts)
        Write-QueueJson -Path $recordPath -Value $adopted
        $links = @(Initialize-QueueWorktreeLinks -RepoRoot $RepoRoot -Worktree $path)
        return [pscustomobject]@{ Reused = $true; Path = $path; Branch = (Get-QueueTaskBranchName -IssueNumber $IssueNumber); BaseSha = $tip; Links = $links
            Kept = $kept; BaseMoved = $moved; Restored = [bool][string]$kept.recovery; Conflicts = $conflicts; Why = ''; Orphan = ''; Removed = $false }
    }
    $why = $state.Why
    # Not reusable: keep whatever is there that no ref holds yet, then remove it.
    $orphan = ''
    $onRef = $null -ne $kept -and $tree -eq [string]$kept.tree -and [string]$kept.recovery
    $headTree = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD^{tree}'))).Trim()
    $ahead = ([string](Invoke-QueueGit -RepoRoot $path -Arguments @('rev-list', '--count', "origin/$Target..HEAD")).Output).Trim()
    if (-not $onRef -and ($tree -ne $headTree -or ($ahead -and $ahead -ne '0'))) {
        $snap = Save-QueueWorkSnapshot -RepoRoot $path -IssueNumber $IssueNumber -RunId $RunId -Suffix '-orphan' -Push:(-not $NoPublish)
        $orphan = if ($snap.Recovery) { [string]$snap.Recovery } else {
            # Content equals HEAD, but HEAD has commits the target lacks: keep HEAD itself.
            $name = Get-QueueFreeBranchName -RepoRoot $path -Name "agent-recovery/$IssueNumber/$RunId-orphan" -SameAs $head
            $null = Invoke-QueueGitChecked -RepoRoot $path -Arguments @('update-ref', "refs/heads/$name", $head)
            if (-not $NoPublish) { $null = Invoke-QueueGit -RepoRoot $path -Arguments @('push', 'origin', $name) }
            $name
        }
    }
    # Untracked evidence would go with the reset below (it is on the snapshot ref, not in a folder).
    $null = Save-QueueTaskEvidence -Worktree $path -StateRoot (Get-QueueRunRoot -RepoRoot $RepoRoot) -IssueNumber $IssueNumber
    Clear-QueueWorktreeForRemoval -Worktree $path
    $cleanup = Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Target $Target
    if (-not $cleanup.removed) { throw "The earlier worktree of #$IssueNumber could not be removed: $($cleanup.detail)" }
    if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', "refs/heads/$(Get-QueueTaskBranchName -IssueNumber $IssueNumber)")).ExitCode -eq 0 -and -not $cleanup.branch_deleted) {
        # Its commits are on the orphan ref (or already on the target); the new worktree resets the branch.
        Write-Host ("#{0}: queue branch kept commits the target lacks; they are on {1}." -f $IssueNumber, $(if ($orphan) { $orphan } else { 'the preserved work' }))
    }
    return [pscustomobject]@{ Reused = $false; Path = $path; Kept = $kept; Why = $why; Orphan = $orphan; Removed = $true; BaseMoved = $false; Restored = $false; Conflicts = @() }
}

function Complete-QueueKeptWorktree {
    <# The winning claim has adopted a kept worktree: its keep record is consumed (the worktree is
       this run's from now on, removed or kept again by its own outcome). #>
    param([Parameter(Mandatory)][string]$Worktree)
    Remove-Item -LiteralPath (Get-QueueKeptRecordPath -Worktree $Worktree) -Force -ErrorAction SilentlyContinue
}

function Complete-QueueSlotWorktree {
    <# The end of a slot: removes the issue's worktree unless a keep record is in it. A kept worktree
       stays whatever this slot's outcome: this run kept it (a release for an account reason), or an
       earlier run did and this one never adopted it (it waited for an account or a reviewer, or
       its claim was withdrawn). Git sees a worktree that holds only ignored state (import cache,
       evidence, the keep record) as clean, so without this check the removal would drop exactly
       what the next claim continues from. Returns @{ Kept; Cleanup }. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Target)
    if ($null -ne (Get-QueueKeptWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber)) { return [pscustomobject]@{ Kept = $true; Cleanup = $null } }
    Write-QueueStep -Step 'removing the worktree'
    return [pscustomobject]@{ Kept = $false; Cleanup = (Remove-QueueTaskWorktree -RepoRoot $RepoRoot -IssueNumber $IssueNumber -Target $Target) }
}

# ---- Retained worktrees ------------------------------------------------------------------------
# Only a published success removes its worktree at once. A run that ends blocked, failed, crashed or
# stopped by the owner, one whose worker asked for it (preserve_worktree: true, or the owner_review
# blocker), and a finished experiment waiting for owner validation keep theirs, untouched, for the
# owner to inspect (ignored screenshots, exports, caches included). The keep record says so
# (retention: review | validation). Such a worktree is never continued in: the run's work is on its
# recovery ref, and the next claim removes it (keeping on an orphan ref anything no ref holds) and
# starts afresh. The hourly sweep removes a review worktree after WorktreeRetentionDays (default 7)
# or once its issue is closed; a validation worktree only once its issue is closed or no longer
# carries the validation label. One worktree per issue: a retry never adds another.
# A blocked run that left nothing to inspect is not retained: ten such worktrees once filled the disk,
# and a watcher short of disk makes no claim, so nothing cleared them.

$script:QueueWorktreeRetentionDays = 7

function Set-QueueWorktreeRetention {
    <# WorktreeRetentionDays from the config (0 = no review retention). #>
    param([Parameter(Mandatory)]$Config)
    $script:QueueWorktreeRetentionDays = [double](Get-QueueConfigValue -Config $Config -Name 'WorktreeRetentionDays' -Default 7)
}

function Get-QueueKeptRetention {
    <# 'review' | 'validation' for a retained worktree's record; '' for a keep for the next claim or no record. #>
    param([AllowNull()]$Kept)
    if ($null -eq $Kept) { return '' }
    $p = $Kept.PSObject.Properties['retention']
    if ($null -eq $p) { return '' }
    return [string]$p.Value
}

function Get-QueueWorktreeRetentionKind {
    <# What a finished slot does with its worktree: 'validation', 'review', or '' (remove it). Request
       is the worker's own ask (preserve_worktree or owner_review), whatever the outcome. #>
    param([AllowNull()]$Outcome, [string]$Request = '')
    $name = if ($null -ne $Outcome) { [string]$Outcome.Outcome } else { 'crashed' }
    $validation = $null -ne $Outcome -and $null -ne $Outcome.PSObject.Properties['Validation'] -and [bool]$Outcome.Validation
    if ($name -eq 'done' -and $validation) { return 'validation' }
    if ($Request) { return 'review' }
    if ($name -in @('blocked', 'crashed')) { return 'review' }
    return ''
}

function Test-QueueWorktreeHoldsNothing {
    <# True when a blocked run's worktree has nothing for the owner to inspect: its content is HEAD's,
       HEAD is already in origin/<Target>, the issue has no review evidence, and no image or video sits
       in its ignored .agent-scratch or .agent-run (where the browser client and sandboxed workers put
       them). Any doubt or git failure is False, so the worktree is retained. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Target)
    try {
        $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
        if (-not (Test-Path -LiteralPath $path) -or -not (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $path)) { return $false }
        $headTree = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD^{tree}'))).Trim()
        if ((Get-QueueContentTree -RepoRoot $path) -ne $headTree) { return $false }
        if ((Invoke-QueueGit -RepoRoot $path -Arguments @('merge-base', '--is-ancestor', 'HEAD', "origin/$Target")).ExitCode -ne 0) { return $false }
        $stateRoot = Get-QueueRunRoot -RepoRoot $RepoRoot
        $null = Save-QueueTaskEvidence -Worktree $path -StateRoot $stateRoot -IssueNumber $IssueNumber
        if (@(Get-QueueTaskEvidenceFiles -Dir (Get-QueueTaskEvidenceDir -StateRoot $stateRoot -IssueNumber $IssueNumber)).Count) { return $false }
        $media = @($script:QueueEvidenceAttachImages) + @($script:QueueEvidenceAttachVideos)
        foreach ($name in '.agent-scratch', '.agent-run') {
            $dir = Join-Path $path $name
            if (-not (Test-Path -LiteralPath $dir)) { continue }
            if (@(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction Stop | Where-Object { $media -contains $_.Extension.ToLowerInvariant() }).Count) { return $false }
        }
        return $true
    }
    catch {
        Write-Warning "Could not tell whether the worktree of #$IssueNumber holds anything; it is retained: $($_.Exception.Message)"
        return $false
    }
}

function Save-QueueRetainedWorktree {
    <# Retains an issue's worktree as it is (Kind review | validation) by writing its keep record. A
       worktree already kept for the next claim (a capacity release) stays as that keep: no second copy.
       Changes no ref holds yet (content past HEAD) are first kept on a -retained snapshot ref, so
       no later removal can lose them. Returns the record, or $null when there is no worktree or
       a review retention is switched off (WorktreeRetentionDays 0). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][ValidateSet('review', 'validation')][string]$Kind,
        [string]$Reason = '', [string]$Recovery = '', [switch]$NoPublish, [datetime]$Now = (Get-Date))
    $path = Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $IssueNumber
    if (-not (Test-Path -LiteralPath $path) -or -not (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $path)) { return $null }
    $existing = Read-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $path)
    if ($null -ne $existing) { return $existing }
    if ($Kind -eq 'review' -and $script:QueueWorktreeRetentionDays -le 0) { return $null }
    $null = Save-QueueTaskEvidence -Worktree $path -StateRoot (Get-QueueRunRoot -RepoRoot $RepoRoot) -IssueNumber $IssueNumber
    # The run's own snapshot of exactly this content (Recovery) is reused, not made twice.
    $snap = $null
    if ($Recovery) {
        $tree = Get-QueueContentTree -RepoRoot $path
        $refTree = Invoke-QueueGit -RepoRoot $path -Arguments @('rev-parse', '-q', '--verify', "refs/heads/$Recovery^{tree}")
        if ($refTree.ExitCode -eq 0 -and ([string]$refTree.Output).Trim() -eq $tree) {
            $head = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', 'HEAD'))).Trim()
            $commit = ([string](Invoke-QueueGitChecked -RepoRoot $path -Arguments @('rev-parse', "refs/heads/$Recovery"))).Trim()
            $snap = [pscustomobject]@{ Recovery = $Recovery; Commit = $commit; Tree = $tree; Head = $head }
        }
    }
    if ($null -eq $snap) { $snap = Save-QueueWorkSnapshot -RepoRoot $path -IssueNumber $IssueNumber -RunId $RunId -Suffix '-retained' -Push:(-not $NoPublish) }
    $record = [ordered]@{
        issue = $IssueNumber; run = $RunId; kept_at = $Now.ToString('o'); reason = $Reason; retention = $Kind
        retain_until = $(if ($Kind -eq 'review') { $Now.AddDays($script:QueueWorktreeRetentionDays).ToString('o') } else { '' })
        recovery = $snap.Recovery; commit = $snap.Commit; tree = $snap.Tree; head = $snap.Head; base = ''; target = $Target
        account = ''; provider = ''; model = ''; session = ''; context = 0; resumable = $false; adopted_by = '' }
    Write-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $path) -Value $record
    return [pscustomobject]$record
}

function Get-QueueRetainedWorktreeExpiry {
    <# Why a retained worktree may go now, or '' while it is still retained. Issue: its state and labels, or $null (unknown). #>
    param([Parameter(Mandatory)]$Kept, [AllowNull()]$Issue, [datetime]$Now = (Get-Date))
    $kind = Get-QueueKeptRetention -Kept $Kept
    if ($null -ne $Issue -and [string]$Issue.state -ne 'OPEN') { return 'issue closed' }
    if ($kind -eq 'validation') {
        if ($null -ne $Issue -and @(Get-LabelNames -Issue $Issue) -notcontains $script:QueueValidationLabel) { return 'owner validation resolved' }
        return ''
    }
    try { if ($Now -gt [datetime]$Kept.retain_until) { return "retained until $([string]$Kept.retain_until)" } }
    catch { return 'unreadable retention time' }
    return ''
}


function Get-QueueWorktreeIdleHours {
    <# Hours since anything visibly touched a worktree: the newest write time of its folder, its
       .agent-run folder and its git index. A live session writes at least one of them. #>
    param([Parameter(Mandatory)][string]$Worktree, [datetime]$Now = (Get-Date))
    $times = @((Get-Item -LiteralPath $Worktree).LastWriteTimeUtc)
    $runDir = Join-Path $Worktree '.agent-run'
    if (Test-Path -LiteralPath $runDir) { $times += (Get-Item -LiteralPath $runDir).LastWriteTimeUtc }
    $index = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('rev-parse', '--git-path', 'index')
    if ($index.ExitCode -eq 0) {
        $indexPath = ([string]$index.Output).Trim()
        if (-not [IO.Path]::IsPathRooted($indexPath)) { $indexPath = Join-Path $Worktree $indexPath }
        if (Test-Path -LiteralPath $indexPath -PathType Leaf) { $times += (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc }
    }
    $newest = ($times | Measure-Object -Maximum).Maximum
    return ($Now.ToUniversalTime() - $newest).TotalHours
}

function Get-QueueUnrecordedWorktreeExpiry {
    <# Why a worktree an earlier run left without a keep record (its cleanup failed on a file a gate
       generated, or it predates keep records) may go now, or '' to leave it. Untouched for
       QueueKeptWorktreeHours and its issue closed; or untouched for WorktreeRetentionDays (the
       review retention a blocked or crashed run gets), whatever the issue. An open, ready issue's
       leftover is also cleared by its next claim. IdleHours: Get-QueueWorktreeIdleHours. #>
    param([double]$IdleHours, [AllowNull()]$Issue)
    if ($IdleHours -le $script:QueueKeptWorktreeHours) { return '' }
    if ($null -ne $Issue -and [string]$Issue.state -ne 'OPEN') { return 'issue closed' }
    $days = if ($script:QueueWorktreeRetentionDays -gt 0) { $script:QueueWorktreeRetentionDays } else { $script:QueueKeptWorktreeHours / 24 }
    if ($IdleHours -gt $days * 24) { return ('untouched for more than {0} days' -f $days) }
    return ''
}

function Get-QueueIdleWorktreeNotes {
    <# One line for each worktree the queue does not own (a thread, a subagent, a person made it) that nothing
       touched for WorktreeRetentionDays. They are only reported: the queue cannot know whether someone still
       wants one. 'clean' means no uncommitted change and no commit the target lacks. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$Target = 'main', [datetime]$Now = (Get-Date))
    $days = if ($script:QueueWorktreeRetentionDays -gt 0) { $script:QueueWorktreeRetentionDays } else { 7 }
    $own = @(Get-QueueRegisteredTaskWorktrees -RepoRoot $RepoRoot | ForEach-Object { $_.Path })
    foreach ($tree in @(Get-QueueWorktreeList -RepoRoot $RepoRoot | Where-Object { $own -notcontains $_.Path })) {
        try {
            $idle = (Get-QueueWorktreeIdleHours -Worktree $tree.Path -Now $Now) / 24
            if ($idle -le $days) { continue }
            $status = Invoke-QueueGit -RepoRoot $tree.Path -Arguments @('--no-optional-locks', 'status', '--porcelain')
            $merged = Invoke-QueueGit -RepoRoot $tree.Path -Arguments @('merge-base', '--is-ancestor', 'HEAD', "origin/$Target")
            $state = if ($status.ExitCode -ne 0) { 'state unknown' }
            elseif (-not [string]::IsNullOrWhiteSpace([string]$status.Output)) { 'uncommitted changes' }
            elseif ($merged.ExitCode -ne 0) { "commits $Target lacks" }
            else { 'clean' }
            'Idle worktree, {0:N0} days, {1}: {2}' -f $idle, $state, $tree.Path
        }
        catch { Write-Warning "Could not check the worktree $($tree.Path): $($_.Exception.Message)" }
    }
}

function Remove-QueueStaleKeptWorktrees {
    <# The hourly sweep: a kept worktree whose issue is no longer waiting for this checkout (closed,
       blocked, running elsewhere) or that was kept more than QueueKeptWorktreeHours ago is removed;
       its work is on its snapshot ref (re-kept first if anything changed). A worktree retained for
       the owner goes only by Get-QueueRetainedWorktreeExpiry (expired, issue closed, validation resolved),
       or when a blocked run left nothing in it to inspect (Test-QueueWorktreeHoldsNothing).
       A worktree without a keep record goes by Get-QueueUnrecordedWorktreeExpiry; anything in it no
       ref holds is first kept on an -orphan ref, as a claim would. Target: the watcher's target
       branch, for a leftover that records none (a wrong guess only keeps more on refs). IssueState {param($n)}
       returns the issue (labels, state). Slots in Busy are never touched. Returns what it did. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [int[]]$Busy = @(), [scriptblock]$IssueState = $null, [string]$Target = 'main', [switch]$NoPublish, [datetime]$Now = (Get-Date))
    $done = @()
    $roots = @(Get-QueueWorktreesRoots -RepoRoot $RepoRoot | Where-Object { Test-Path -LiteralPath $_ })
    if ($roots.Count -eq 0) { return $done }
    foreach ($dir in @(Get-ChildItem -LiteralPath $roots -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' })) {
        $n = [int]$dir.Name
        if ($Busy -contains $n) { continue }
        if ($dir.FullName -ine (Get-QueueTaskWorktreePath -RepoRoot $RepoRoot -IssueNumber $n)) { continue }
        $kept = Read-QueueJson -Path (Get-QueueKeptRecordPath -Worktree $dir.FullName)
        if ($null -eq $kept) {
            # A folder git does not know is not the queue's to remove (Get-QueueKeptWorktreeState says so at the next claim).
            if (-not (Test-QueueRegisteredWorktree -RepoRoot $RepoRoot -Path $dir.FullName)) { continue }
            $why = ''
            try {
                $issue = $null
                if ($null -ne $IssueState) { try { $issue = & $IssueState $n } catch { } }
                $why = Get-QueueUnrecordedWorktreeExpiry -IdleHours (Get-QueueWorktreeIdleHours -Worktree $dir.FullName -Now $Now) -Issue $issue
                if (-not $why) { continue }
                $r = Resume-QueueKeptWorktree -RepoRoot $RepoRoot -IssueNumber $n -Target $Target -Preserved '<retired>' -RunId ('sweep-{0:yyyyMMdd-HHmmss}' -f $Now) -NoPublish:$NoPublish
                $where = if ($r.Orphan) { "; its content is on $($r.Orphan)" } else { '' }
                $done += ("#{0}: leftover worktree removed ({1}){2}" -f $n, $why, $where)
            }
            catch { $done += ("#{0}: leftover worktree not removed ({1}): {2}" -f $n, $why, $_.Exception.Message) }
            continue
        }
        $why = ''
        if (Get-QueueKeptRetention -Kept $kept) {
            # Retained for the owner: a blocked or parked issue is exactly why it is kept.
            $issue = $null
            if ($null -ne $IssueState) { try { $issue = & $IssueState $n } catch { } }
            $why = Get-QueueRetainedWorktreeExpiry -Kept $kept -Issue $issue -Now $Now
            # 'blocked: ' is what Invoke-QueueSlot.ps1 records when nobody asked for the worktree (a worker's or the owner's request reads otherwise).
            if (-not $why -and (Get-QueueKeptRetention -Kept $kept) -eq 'review' -and [string]$kept.reason -like 'blocked: *' -and
                (Test-QueueWorktreeHoldsNothing -RepoRoot $RepoRoot -IssueNumber $n -Target ([string]$kept.target))) { $why = 'blocked with nothing to inspect' }
            if (-not $why) { continue }
        }
        else {
            try { if (($Now - [datetime]$kept.kept_at).TotalHours -gt $script:QueueKeptWorktreeHours) { $why = "kept more than $($script:QueueKeptWorktreeHours) h" } } catch { $why = 'unreadable keep time' }
            if (-not $why -and $null -ne $IssueState) {
                try {
                    $issue = & $IssueState $n
                    $labels = @(Get-LabelNames -Issue $issue)
                    if ([string]$issue.state -ne 'OPEN') { $why = 'issue closed' }
                    elseif ($labels -notcontains 'agent:ready') { $why = "issue is $(@($labels | Where-Object { $_ -like 'agent:*' }) -join '+')" }
                }
                catch { }
            }
        }
        if (-not $why) { continue }
        try {
            $r = Resume-QueueKeptWorktree -RepoRoot $RepoRoot -IssueNumber $n -Target ([string]$kept.target) -Preserved '<retired>' -RunId ([string]$kept.run) -NoPublish:$NoPublish
            $where = if ($r.Orphan) { "; changed content kept on $($r.Orphan)" } elseif ([string]$kept.recovery) { "; its work is on $([string]$kept.recovery)" } else { '' }
            $done += ("#{0}: kept worktree removed ({1}){2}" -f $n, $why, $where)
        }
        catch { $done += ("#{0}: kept worktree not removed ({1}): {2}" -f $n, $why, $_.Exception.Message) }
    }
    return $done
}
