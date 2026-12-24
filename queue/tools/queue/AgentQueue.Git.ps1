Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'AgentQueue.Godot.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.GateSlots.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Publication.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.HostArtifact.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Antigravity.ps1')

# Host-owned git: sync, LFS safety, preserved work, commit, publish. The agent never runs git.

$script:QueueLfsPointerPrefix = 'version https://git-lfs.github.com/spec/v1'

# A dropped connection or a busy server, as git itself (or ssh) reports it. Only its own error lines
# count, so a hook's output that merely mentions a timeout is not one.
$script:QueueTransientGitError = '(?im)^(?:fatal|error|ssh|send-pack|fetch-pack|client_loop|kex_exchange_identification)\b.*(?:' +
    'RPC failed|(?:HTTP|returned error:) (?:408|429|500|502|503|504)\b|unexpected disconnect|hung up unexpectedly|' +
    'Connection (?:was )?(?:reset|closed by)|timed out|Recv failure|Send failure|Could(?: not|n''t) resolve host|' +
    'Temporary failure in name resolution|early EOF)'
# Refusals that another attempt would only repeat, whatever else the output says.
$script:QueueFinalGitError = '(?i)\[(?:remote )?rejected\]|non-fast-forward|hook declined|Authentication failed|' +
    'Permission denied|Permission to \S+ denied|could not read (?:Username|Password)|Repository not found|' +
    '(?:HTTP|returned error:) (?:401|403|404)\b'

# Another worktree's fetch moved or created a shared remote-tracking ref between this fetch reading and writing it.
# A held or stale .lock file is a different message and is not retried.
$script:QueueRefRaceError = "^error: cannot lock ref 'refs/remotes/[^']+': (?:is at [0-9a-f]+ but expected [0-9a-f]+|reference already exists)\s*$"

function Test-QueueRefRaceOnly {
    <# True when every error a fetch reported is that race. #>
    param([AllowNull()][string]$Output)
    $errors = @(([string]$Output) -split "`r?`n" | Where-Object { $_ -match '^(?:error|fatal):' })
    return $errors.Count -gt 0 -and @($errors | Where-Object { $_ -notmatch $script:QueueRefRaceError }).Count -eq 0
}

function Get-QueuePushExpectation {
    <# What origin holds once `git push ... origin <refspec>...` has landed: full ref name -> commit
       ('' for a deleted ref). Empty when that cannot be told, so nothing is then taken as landed. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Arguments)
    $expected = @{}
    $at = [Array]::IndexOf($Arguments, 'origin')
    if ($at -lt 0) { return $expected }
    foreach ($spec in @($Arguments | Select-Object -Skip ($at + 1))) {
        $source, $target = $spec.TrimStart('+') -split ':', 2
        if ($null -eq $target) { $target = $source }
        if (-not $target.StartsWith('refs/')) { $target = "refs/heads/$target" }
        $sha = ''
        if ($source) {
            $resolved = Invoke-Native -File 'git' -Arguments @('-C', $RepoRoot, 'rev-parse', '--verify', '--quiet', "$source^{commit}")
            if ($resolved.ExitCode -ne 0) { return @{} }
            $sha = $resolved.Output.Trim()
        }
        $expected[$target] = $sha
    }
    return $expected
}

function Test-QueueRemoteHolds {
    <# Whether origin's refs are exactly as Expected (Get-QueuePushExpectation). False when unreadable. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][hashtable]$Expected)
    if ($Expected.Count -eq 0) { return $false }
    $listed = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments (@('ls-remote', 'origin') + @($Expected.Keys))
    if ($listed.ExitCode -ne 0) { return $false }
    $lines = @($listed.Output -split "`r?`n")
    foreach ($ref in @($Expected.Keys)) {
        $sha = ''
        foreach ($line in $lines) {
            $value, $name = $line -split "`t", 2
            if ($name -ceq $ref) { $sha = $value }
        }
        if ($sha -cne $Expected[$ref]) { return $false }
    }
    return $true
}

function Invoke-QueueGit {
    <# Runs git in RepoRoot. push, fetch and ls-remote are tried up to three times over a transient
       transport error; any other failure is returned at once. A push can land and still lose its
       answer, so after such an error origin is read first: refs already as pushed mean success.
       A fetch that only lost the race for a remote-tracking ref (Test-QueueRefRaceOnly) is tried again too.
       Expect names the refs that prove it, when the refspecs do not. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Arguments, [hashtable]$Expect = $null)
    $command = @('-C', $RepoRoot) + $Arguments
    $verb = $Arguments[0]
    $ambiguous = $false
    for ($attempt = 1; ; $attempt++) {
        $result = Invoke-Native -File 'git' -Arguments $command
        if ($result.ExitCode -eq 0 -or @('push', 'fetch', 'ls-remote') -notcontains $verb) { return $result }
        $transient = $result.Output -match $script:QueueTransientGitError -and $result.Output -notmatch $script:QueueFinalGitError
        if ($transient) { $ambiguous = $true }
        # Also after a later refusal: the retry of a push that did land is refused.
        if ($verb -eq 'push' -and $ambiguous) {
            if ($null -eq $Expect) { $Expect = Get-QueuePushExpectation -RepoRoot $RepoRoot -Arguments $Arguments }
            if (Test-QueueRemoteHolds -RepoRoot $RepoRoot -Expected $Expect) {
                Write-Host "git push reported an error but origin already has it, so it succeeded: $($result.Output)"
                return [pscustomobject]@{ ExitCode = 0; Output = $result.Output }
            }
        }
        $race = $verb -eq 'fetch' -and (Test-QueueRefRaceOnly $result.Output)
        if (-not ($transient -or $race) -or $attempt -ge 3) { return $result }
        $kind = if ($race) { 'lost a shared tracking-ref race' } else { 'hit a transient transport error' }
        Write-Host "git $verb $kind (attempt $attempt of 3), retrying: $($result.Output)"
        if ($race) { Start-Sleep -Milliseconds (Get-Random -Minimum 100 -Maximum 500) }
        else { Start-Sleep -Seconds (2 * $attempt) }
    }
}

function Invoke-QueueGitChecked {
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Arguments)
    $result = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments $Arguments
    if ($result.ExitCode -ne 0) { throw ("git {0} failed ({1}): {2}" -f ($Arguments -join ' '), $result.ExitCode, $result.Output) }
    return $result.Output
}

function Get-QueueCurrentBranch {
    param([Parameter(Mandatory)][string]$RepoRoot)
    return (Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', '--abbrev-ref', 'HEAD'))
}

function Clear-QueueStaleIndexLock {
    <# Removes the index.lock a killed git process left in a worktree. Call it only once nothing of the
       worktree's run is alive (a stale slot after its sweep): every later git add would fail on it.
       Returns the removed path, or ''. #>
    param([Parameter(Mandatory)][string]$Worktree)
    $dir = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('rev-parse', '--git-dir')
    if ($dir.ExitCode -ne 0) { return '' }
    $gitDir = ([string]$dir.Output).Trim()
    if (-not [IO.Path]::IsPathRooted($gitDir)) { $gitDir = Join-Path $Worktree $gitDir }
    $lock = Join-Path $gitDir 'index.lock'
    if (-not (Test-Path -LiteralPath $lock)) { return '' }
    Remove-Item -LiteralPath $lock -Force
    return $lock
}

function Test-QueueWorkingTreeClean {
    param([Parameter(Mandatory)][string]$RepoRoot)
    return [string]::IsNullOrWhiteSpace((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('status', '--porcelain')))
}

function Get-QueueWorkingTreeChanges {
    <# The uncommitted changes as git status lines ("?? path", " M path"), each untracked file on its own. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $text = [string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('status', '--porcelain', '--untracked-files=all'))
    return @($text -split "`r?`n" | Where-Object { $_.Trim() })
}

# Separates a dirty-tree message from its file list: the list is never read for conflict words.
$script:QueueDirtyTreeListMarker = ' Uncommitted changes: '

function Get-QueueDirtyTreeMessage {
    <# The message plus what is uncommitted (a gate's Godot import wrote an
       untracked .import file, and "changed the committed tree" did not say which file). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Message, [int]$Limit = 20)
    $changes = @()
    try { $changes = @(Get-QueueWorkingTreeChanges -RepoRoot $RepoRoot) }
    catch { return "$Message (the changes could not be listed: $($_.Exception.Message))" }
    if ($changes.Count -eq 0) { return $Message }
    $more = if ($changes.Count -gt $Limit) { " (+$($changes.Count - $Limit) more)" } else { '' }
    return "$Message$script:QueueDirtyTreeListMarker$(@($changes | Select-Object -First $Limit) -join '; ')$more"
}

# ---- LFS --------------------------------------------------------------------------------------

function Test-QueueRepoUsesLfs {
    <# True when .gitattributes routes anything through the lfs filter. A project may start without it. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $path = Join-Path $RepoRoot '.gitattributes'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    return [bool](Select-String -LiteralPath $path -Pattern 'filter=lfs' -Quiet)
}

function Assert-QueueGitLfsReady {
    <# Fails before a claim when this checkout cannot round-trip an LFS path: without the filter, git
       would stage raw bytes into an LFS path and corrupt the file for every other checkout. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    if (-not (Test-QueueRepoUsesLfs -RepoRoot $RepoRoot)) { return $true }
    $version = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('lfs', 'version')
    if ($version.ExitCode -ne 0) {
        throw "Git LFS is unavailable, so the queue cannot handle LFS-tracked paths safely. Install git-lfs and run 'git lfs install'. $($version.Output)"
    }
    $process = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('config', '--get', 'filter.lfs.process')
    $clean = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('config', '--get', 'filter.lfs.clean')
    if ([string]::IsNullOrWhiteSpace($process.Output) -and [string]::IsNullOrWhiteSpace($clean.Output)) {
        throw "Git LFS filtering is not configured for this checkout. Run 'git lfs install' before starting the queue."
    }
    $required = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('config', '--get', 'filter.lfs.required')
    if ($required.Output.Trim() -ne 'true') {
        throw "filter.lfs.required is not 'true'. Run 'git lfs install' so a missing filter fails loudly instead of corrupting an LFS path."
    }
    return $true
}

function Test-QueueLfsPointerText {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    return ([string]$Text).StartsWith($script:QueueLfsPointerPrefix, [StringComparison]::Ordinal)
}

function Assert-QueueStagedLfsPointers {
    <# Every staged path that .gitattributes sends through LFS must be staged as a pointer, never raw bytes. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    if (-not (Test-QueueRepoUsesLfs -RepoRoot $RepoRoot)) { return }
    $names = @((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('diff', '--cached', '--name-only', '--diff-filter=AM')) -split "`n" |
        Where-Object { $_.Trim() })
    foreach ($name in $names) {
        $attr = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('check-attr', 'filter', '--', $name)
        if ($attr.Output -notmatch 'filter:\s*lfs\s*$') { continue }
        $blob = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('show', ":$name")
        if (-not (Test-QueueLfsPointerText -Text $blob.Output)) {
            throw "LFS path '$name' was staged as raw content, not a pointer. Check 'git lfs install' in this checkout."
        }
    }
}

function Sync-QueueLfsObjects {
    <# Fetches only the LFS objects the branch needs; the broad `git lfs pull` is deliberately avoided. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Branch)
    if (-not (Test-QueueRepoUsesLfs -RepoRoot $RepoRoot)) { return }
    $null = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('lfs', 'fetch', 'origin', $Branch)
}

# ---- Sync, preserve, publish ------------------------------------------------------------------

function Remove-QueueObsoleteRecoveryBranches {
    <# Closed tasks no longer need old WIP, even after squash/reimplementation. After publication,
       only this run's candidates proven reachable from the published commit can be removed.
       Never remove the append-only agent-publication fencing refs or checked-out branches. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$Repository = '',
        [string]$PublishedPrefix = '', [string]$PublishedSha = '')
    try {
        $refs = @{}
        foreach ($line in ((Invoke-QueueGitChecked $RepoRoot @('for-each-ref', '--format=%(objectname) %(refname)',
                    'refs/heads/agent-recovery/', 'refs/remotes/origin/agent-recovery/')) -split '[\r\n]+')) {
            if ($line -match '^(\w+) refs/(heads|remotes/origin)/(agent-recovery/.+)$') {
                $sha = $Matches[1]; $kind = $Matches[2]; $name = $Matches[3]
                if (-not $refs.ContainsKey($name)) { $refs[$name] = @{} }
                $refs[$name][$kind] = $sha
            }
        }
        # Read live remote tips: tracking refs can be stale or absent in a new checkout.
        $remote = Invoke-QueueGitChecked $RepoRoot @('ls-remote', '--heads', 'origin', 'refs/heads/agent-recovery/*')
        foreach ($line in ($remote -split '[\r\n]+')) {
            if ($line -match '^(\w+)\s+refs/heads/(agent-recovery/.+)$') {
                $sha = $Matches[1]; $name = $Matches[2]
                if (-not $refs.ContainsKey($name)) { $refs[$name] = @{} }
                $refs[$name]['remote'] = $sha
            }
        }
        if ($refs.Count -eq 0) { return }
        $closed = @{}
        if ($Repository) {
            foreach ($number in @(Get-QueueClosedIssueNumbers -Repository $Repository)) { $closed[[string]$number] = $true }
        }
        $worktrees = Invoke-QueueGitChecked $RepoRoot @('worktree', 'list', '--porcelain')
        foreach ($name in @($refs.Keys)) {
            if (($worktrees -split '[\r\n]+') -contains "branch refs/heads/$name") { continue }
            $entry = $refs[$name]
            $obsolete = $name -match '^agent-recovery/(\d+)/' -and $closed.ContainsKey($Matches[1])
            if (-not $obsolete) {
                if (-not $PublishedPrefix -or -not $PublishedSha -or
                    -not $name.StartsWith($PublishedPrefix.TrimEnd('/') + '/', [StringComparison]::Ordinal)) { continue }
                # Check every copy, so a divergent local or remote recovery tip is never discarded.
                $unpublished = @($entry.Values | Where-Object {
                    (Invoke-QueueGit $RepoRoot @('merge-base', '--is-ancestor', $_, $PublishedSha)).ExitCode -ne 0
                })
                if ($unpublished.Count -gt 0) { continue }
            }
            if ($entry.ContainsKey('remote')) {
                # Compare-and-delete: a concurrent writer changing this tip makes deletion fail.
                $null = Invoke-QueueGitChecked $RepoRoot @('push', "--force-with-lease=refs/heads/${name}:$($entry.remote)",
                    'origin', ":refs/heads/$name")
            }
            foreach ($kind in @('heads', 'remotes/origin')) {
                # A successful push may already have removed its tracking ref.
                if ($entry.ContainsKey($kind) -and
                    (Invoke-QueueGit $RepoRoot @('rev-parse', '--verify', '--quiet', "refs/$kind/$name")).ExitCode -eq 0) {
                    $null = Invoke-QueueGitChecked $RepoRoot @('update-ref', '-d', "refs/$kind/$name", $entry[$kind])
                }
            }
            Write-Host "Removed obsolete queue branch $name"
        }
    }
    # Cleanup is best effort: publication/completion must never become a failed task because of it.
    catch { Write-Warning "Recovery branch cleanup deferred: $($_.Exception.Message)" }
}

function Initialize-QueueTaskBranch {
    <# Pre-task sync: be on $Branch, clean, and fast-forwarded to origin when it has the branch. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Branch)
    if (-not (Test-QueueWorkingTreeClean -RepoRoot $RepoRoot)) {
        throw "The working tree is not clean; the queue will not claim work on a dirty checkout."
    }
    if ((Get-QueueCurrentBranch -RepoRoot $RepoRoot) -ne $Branch) {
        $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('checkout', $Branch)
    }
    $fetch = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('fetch', 'origin')
    if ($fetch.ExitCode -ne 0) { Write-Warning "git fetch failed; continuing on the local branch: $($fetch.Output)" ; return }
    $remote = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', "origin/$Branch")
    if ($remote.ExitCode -ne 0) { return }
    Sync-QueueLfsObjects -RepoRoot $RepoRoot -Branch $Branch
    $merge = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('merge', '--ff-only', "origin/$Branch")
    if ($merge.ExitCode -ne 0) {
        $ahead = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-list', '--count', "origin/$Branch..HEAD")
        $behind = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-list', '--count', "HEAD..origin/$Branch")
        if ($behind.Output.Trim() -ne '0' -and $ahead.Output.Trim() -ne '0') {
            throw "Local $Branch has diverged from origin/$Branch; resolve it before the queue claims work."
        }
    }
}

function Get-QueueFreeBranchName {
    <# A branch name close to Name that Git can create here. Git refs are files: a branch
       cannot exist where another branch has refs beneath it (agent-recovery/145/<run> beside
       agent-recovery/145/<run>/<sha>), nor beneath an existing branch. Every path part that has
       to be a folder but is already a branch, and a leaf that exists or has refs beneath it, gets
       -2, -3, ... (local branches and origin's are both checked). A leaf that already points at
       SameAs (and has nothing beneath it) is returned unchanged, so re-preserving the same commit
       reuses its ref. Never deletes or moves an existing ref. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Name, [string]$SameAs = '')
    $taken = @{}
    $listed = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('for-each-ref', '--format=%(objectname) %(refname)', 'refs/heads/', 'refs/remotes/origin/')
    foreach ($line in @(([string]$listed.Output) -split "`r?`n")) {
        if ($line -match '^(\w+) refs/(?:heads|remotes/origin)/(.+)$' -and $Matches[2] -ne 'HEAD') { $taken[$Matches[2]] = $Matches[1] }
    }
    $hasChildren = { param([string]$p) @($taken.Keys | Where-Object { $_.StartsWith("$p/", [StringComparison]::Ordinal) }).Count -gt 0 }
    $parts = [Collections.Generic.List[string]]@($Name -split '/')
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $leaf = $i -eq $parts.Count - 1
        $base = $parts[$i]
        for ($k = 1; ; $k++) {
            $parts[$i] = if ($k -eq 1) { $base } else { "$base-$k" }
            $path = ($parts.GetRange(0, $i + 1)) -join '/'
            if (-not $leaf) {
                if (-not $taken.ContainsKey($path)) { break }   # free as a folder
                continue
            }
            if (& $hasChildren $path) { continue }
            if (-not $taken.ContainsKey($path)) { break }
            if ($SameAs -and $taken[$path] -eq $SameAs) { break }   # the same commit: reuse it
        }
    }
    return ($parts -join '/')
}

function Test-QueueRunRecoveryRef {
    <# Whether Ref is one of run RunId's refs under agent-recovery/<issue>/<run>[-k]/. #>
    param([string]$Ref, [int]$IssueNumber, [string]$RunId)
    return ([string]$Ref) -match ('^agent-recovery/{0}/{1}(-\d+)?/' -f $IssueNumber, [regex]::Escape($RunId))
}

function Save-QueuePreservedWork {
    <# Commits any task changes onto agent-recovery/<issue>/<run> and returns to $Branch with a clean
       tree. Returns the recovery branch name, or '' when there was nothing to keep. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId, [switch]$Push)
    Remove-QueueAgyWorkerHook -Worktree $RepoRoot
    if (Test-QueueWorkingTreeClean -RepoRoot $RepoRoot) { return '' }
    # Never a name Git cannot create (a publication candidate may already sit beneath it).
    $recovery = Get-QueueFreeBranchName -RepoRoot $RepoRoot -Name "agent-recovery/$IssueNumber/$RunId"
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('checkout', '-b', $recovery)
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('add', '-A')
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('commit', '--no-verify', '-m', "WIP preserved for issue #$IssueNumber ($RunId)")
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('checkout', $Branch)
    if ($Push) {
        $pushed = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('push', 'origin', $recovery)
        if ($pushed.ExitCode -ne 0) { Write-Warning "Could not push $recovery (it is kept locally): $($pushed.Output)" }
    }
    return $recovery
}

function Restore-QueuePreservedWork {
    <# Brings a recovery branch's changes back as uncommitted edits on the current branch. Returns
       @{ Restored; Conflicts }: when the branch has moved on since the work was saved, conflicting
       files keep their conflict markers (the index is cleared) for the agent to resolve. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$RecoveryBranch, [string]$ExpectedSha = '')
    $ref = $RecoveryBranch
    if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', $ref)).ExitCode -ne 0) {
        $null = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('fetch', 'origin', "refs/heads/${RecoveryBranch}:refs/remotes/origin/$RecoveryBranch")
        $ref = "origin/$RecoveryBranch"
        if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', $ref)).ExitCode -ne 0) {
            return [pscustomobject]@{ Restored = $false; Conflicts = @() }
        }
    }
    $sha = (Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', $ref)).Trim()
    if ($ExpectedSha -and $sha -cne $ExpectedSha) { throw "Recovery ref $ref changed since review was deferred." }
    $merge = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('merge', '--squash', $sha)
    $conflicts = @()
    if ($merge.ExitCode -ne 0) {
        $unmerged = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('diff', '--name-only', '--diff-filter=U')
        $conflicts = @(([string]$unmerged.Output) -split "`r?`n" | Where-Object { $_.Trim() })
        if ($conflicts.Count -eq 0) { throw "git merge --squash $ref failed ($($merge.ExitCode)): $($merge.Output)" }
    }
    $null = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('reset', '-q')
    # An older hand-over may have kept the queue's own Antigravity hook and manifest; never bring them back.
    Remove-QueueAgyWorkerHook -Worktree $RepoRoot
    return [pscustomobject]@{ Restored = $true; Conflicts = $conflicts }
}

function Assert-QueueStagedWhitespace {
    <# The host owns staging and may fix harmless whitespace in generated log files,
       never in implementation files. Allow extra blank lines at EOF as before, and
       recheck all other whitespace rules after any log repair.
       While a merge is in progress the index also holds everything the merged branch brought in.
       That content is already published and not this task's (a trailer's .patch file on main
       blocked a merge), so the check compares with the merged branch (MERGE_HEAD): only what
       this task adds to it, conflict resolutions included, is checked.
       A failure is thrown as QueueStagedWhitespaceFailure (Test-QueueStagedWhitespaceError). #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    $against = @()
    if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0) { $against = @('MERGE_HEAD') }
    $check = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments (@('diff', '--cached', '--check') + $against)
    if ($check.ExitCode -eq 0) { return }

    # A command-scoped override avoids blank-at-EOF false positives without changing
    # Git configuration or disabling trailing-whitespace checks on source files.
    $recheck = @('-c', 'core.whitespace=-blank-at-eof', 'diff', '--cached', '--check') + $against
    $remaining = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments $recheck
    if ($remaining.ExitCode -eq 0) {
        Write-Warning 'Staged diff adds blank line(s) at EOF; all substantive whitespace checks passed.'
        return
    }

    # Browser and Godot console transcripts are evidence, not implementation. The
    # browser can append a space after its AudioContext warning; trim trailing spaces
    # and tabs ONLY in staged UTF-8 files that Patterns.RepairableLogs names (none by default).
    # Never touch source, documentation, unknown files, or a real application log.
    $repaired = @()
    $repairable = [string](Get-QueuePatternSetting 'RepairableLogs')
    if ($repairable -and [string]$remaining.Output -match 'trailing whitespace') {
        $names = @((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments (@(
            'diff', '--cached', '--name-only', '--diff-filter=AM'
        ) + $against)) -split '[\r\n]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        foreach ($name in $names) {
            if ($name -cnotmatch $repairable) { continue }
            $path = Join-Path $RepoRoot ($name.Replace('/', [IO.Path]::DirectorySeparatorChar))
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            # Reject non-UTF-8 instead of accidentally changing an encoded/binary artifact.
            $original = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true))
            $clean = [regex]::Replace($original, '(?m)[ \t]+(?=\r?$)', '')
            if ($clean -ceq $original) { continue }
            [IO.File]::WriteAllText($path, $clean, [Text.UTF8Encoding]::new($false))
            $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('add', '--', $name)
            $repaired += $name
        }
    }

    # Check the complete staged diff again. Unrelated whitespace issues still fail,
    # preserving the task for normal repair; no blanket bypass is possible.
    if ($repaired.Count -gt 0) {
        $remaining = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments $recheck
        if ($remaining.ExitCode -eq 0) {
            Write-Warning ("Queue host removed harmless trailing whitespace from generated log files: {0}" -f ($repaired -join ', '))
            return
        }
    }
    throw [System.Management.Automation.ErrorRecord]::new(
        [Exception]::new("Staged whitespace check failed after safe log repair: $($remaining.Output)"),
        'QueueStagedWhitespaceFailure', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Test-QueueStagedWhitespaceError {
    <# True for the error Assert-QueueStagedWhitespace throws: the task's own files need fixing. #>
    param([Parameter(Mandatory)]$ErrorRecord)
    return ([string]$ErrorRecord.FullyQualifiedErrorId -like 'QueueStagedWhitespaceFailure*')
}

function Invoke-QueueHostCommit {
    <# Stages everything, checks whitespace and LFS pointers, commits. Returns the commit sha, or ''
       when the task produced no change. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Message)
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('add', '-A')
    if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('diff', '--cached', '--quiet')).ExitCode -eq 0) { return '' }
    Assert-QueueStagedLfsPointers -RepoRoot $RepoRoot
    Assert-QueueStagedWhitespace -RepoRoot $RepoRoot
    $file = Join-Path ([IO.Path]::GetTempPath()) ("queue-commit-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($file, $Message, [Text.UTF8Encoding]::new($false))
        $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('commit', '--file', $file)
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    return (Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', 'HEAD'))
}

# ---- Host gates -------------------------------------------------------------------------------

# Which gates a change needs (README.md, "Which gates run"). A gate's Scope:
#   'game'  (Godot import, preflight, content checks): skipped when every changed path is under NonGamePaths
#           (queue tooling, docs, agent instructions) and none is a GameInputPaths file (a doc the
#           game reads or an import exclusion).
#   'queue' (queue checks and smoke): runs when a changed path is under QueuePaths (queue tooling
#           and queue docs).
#   absent: always runs.
# Unknown changes ($null: the paths could not be listed) count as game and queue changes.
# The defaults name nothing project-specific: with no NonGamePaths every change runs the 'game' gates, and
# only the engine's own folder counts as queue tooling. A project lists its own paths in its configuration.
$script:QueueDefaultNonGamePaths = @()
$script:QueueDefaultGameInputPaths = @()
$script:QueueDefaultQueuePaths = @('tools/queue/')

function Get-QueueGateScope {
    param($Gate)
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('Scope')) { return [string]$Gate.Scope }
    return ''
}

function Test-QueuePathUnder {
    <# Path (repo-relative) equals a prefix, or lies under a prefix that ends in '/'. Case-insensitive. #>
    param([string]$Path, [string[]]$Prefixes = @())
    $p = ([string]$Path).Replace('\', '/').TrimStart('/')
    foreach ($prefix in @($Prefixes)) {
        $x = ([string]$prefix).Replace('\', '/').TrimStart('/')
        if (-not $x) { continue }
        if ($x.EndsWith('/')) { if ($p.StartsWith($x, [StringComparison]::OrdinalIgnoreCase)) { return $true } }
        elseif ([string]::Equals($p, $x, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-QueueGitPathList {
    <# The NUL-separated (-z) path list a git command prints, decoded as UTF-8: exact names, with no
       C-style quoting of accented or unusual names and nothing trimmed. Throws on a non-zero exit. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Arguments)
    $line = (@('-C', $RepoRoot) + $Arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo 'git', $line
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding($false)
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $err = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { throw ("git {0} failed ({1}): {2}" -f ($Arguments -join ' '), $p.ExitCode, $err.Result) }
        return @($out.Split([char]0) | Where-Object { $_.Length -gt 0 })
    }
    finally { $p.Dispose() }
}

function Get-QueueChangedPaths {
    <# Repo-relative paths that differ from Base: committed, staged, unstaged and untracked (renames
       count as a delete plus an add, so both names are listed). With Head, only Base..Head. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [string]$Head = '')
    $diff = @('diff', '--name-only', '-z', '--no-renames', $Base)
    if ($Head) { $diff += $Head }
    $paths = @(Get-QueueGitPathList -RepoRoot $RepoRoot -Arguments $diff)
    if (-not $Head) { $paths += @(Get-QueueGitPathList -RepoRoot $RepoRoot -Arguments @('ls-files', '-z', '--others', '--exclude-standard')) }
    # Ordinal and case-sensitive: Sort-Object -Unique compares case-insensitively and culture-aware, so
    # it would merge 'docs/.gdignore' with 'docs/.GDI<soft hyphen>gnore' and could keep only the one no
    # GameInputPaths entry matches (skipping the game gates wrongly).
    $unique = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($path in $paths) { $null = $unique.Add([string]$path) }
    $sorted = [string[]]@($unique)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    return @($sorted)
}

function Select-QueueGates {
    <# The configured gates this change needs, and one line per skipped gate saying why.
       ChangedPaths $null = unknown: every gate runs. -SkipCheckGates omits Kind: check gates
       and their check-only prerequisites (e.g. run_tests: false or experiment/* without opt-in). #>
    param([Parameter(Mandatory)]$Config, [AllowNull()][string[]]$ChangedPaths, [switch]$SkipCheckGates)
    $setting = {
        param($name, $default)
        if ($Config -is [System.Collections.IDictionary] -and $Config.Contains($name) -and $null -ne $Config[$name]) { return @($Config[$name]) }
        return $default
    }
    $nonGame = & $setting 'NonGamePaths' $script:QueueDefaultNonGamePaths
    $gameInputs = & $setting 'GameInputPaths' $script:QueueDefaultGameInputPaths
    $queuePaths = & $setting 'QueuePaths' $script:QueueDefaultQueuePaths
    $known = $null -ne $ChangedPaths
    $paths = @($ChangedPaths | Where-Object { $_ })
    $gameChange = (-not $known) -or @($paths | Where-Object {
            (Test-QueuePathUnder -Path $_ -Prefixes $gameInputs) -or -not (Test-QueuePathUnder -Path $_ -Prefixes $nonGame) }).Count -gt 0
    $queueChange = (-not $known) -or @($paths | Where-Object { Test-QueuePathUnder -Path $_ -Prefixes $queuePaths }).Count -gt 0
    $selected = @()
    $skipped = @()
    foreach ($gate in @($Config.Gates)) {
        # A project check (Kind: check) judges the task's own change when enabled for the task
        # (Test-QueueShouldRunCheckGates). The gates it Requires are added below, ahead of it.
        if (Test-QueueCheckGate $gate) {
            if ($SkipCheckGates) { continue }
            $selected += $gate
            continue
        }
        switch (Get-QueueGateScope $gate) {
            'game' {
                if ($gameChange) { $selected += $gate }
                else { $skipped += ('{0}: skipped (no game change: every changed path is queue tooling or docs no game test reads)' -f $gate.Name) }
            }
            'queue' {
                if ($queueChange) { $selected += $gate }
                else { $skipped += ('{0}: skipped (no queue change: none of {1} changed)' -f $gate.Name, ($queuePaths -join ', ')) }
            }
            default { $selected += $gate }
        }
    }
    $required = @(Expand-QueueCheckRequirements -Config $Config -Selected $selected)
    if ($required.Count -gt 0) {
        $names = @($required | ForEach-Object { [string]$_.Name })
        $skipped = @($skipped | Where-Object { $line = [string]$_; -not (@($names | Where-Object { $line.StartsWith("${_}: skipped") }).Count -gt 0) })
        $selected = $required
    }
    return [pscustomobject]@{ Gates = @($selected); Skipped = @($skipped); GameChange = $gameChange }
}

function Invoke-QueueGate {
    <# Runs one configured gate with a timeout. Output goes to a log file under the task root.
       The gate runs in its own job object and carries the run's marker (AgentQueue.Process.ps1),
       so when it ends, passes, fails or times out, whatever it started is stopped too: windows
       are asked to close, then what is left is ended. ProcessLogPath records each one. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$LogPath,
        [string]$RunId = '', [string]$ProcessLogPath = '', [int]$CloseGraceSeconds = 5, [string]$Label = '', [switch]$NoGateSlot, [switch]$CheckFallback, [switch]$Publication)
    # A project check is built here, not read from configuration: the program, the arguments and the baseline
    # (AgentQueue.Checks.ps1). Its launch is approved by shape below instead of by the game-launch patterns.
    $isCheck = Test-QueueCheckGate $Gate
    if ($isCheck) {
        $resolvedCheck = Resolve-QueueCheckGate -Gate $Gate -RepoRoot $RepoRoot
        if ($resolvedCheck.ContainsKey('Outcome')) { return $resolvedCheck.Outcome }
        $Gate = $resolvedCheck.Gate
    }
    $command = [string]$Gate.Command
    if (-not [IO.Path]::IsPathRooted($command)) {
        $candidate = Join-Path $RepoRoot $command
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $command = $candidate }
    }
    if (-not (Test-Path -LiteralPath $command -PathType Leaf) -and -not (Get-Command $command -ErrorAction SilentlyContinue)) {
        return (New-QueueGateOutcome -Name ([string]$Gate.Name) -Kind 'missing' -Detail "Gate command not found: $($Gate.Command)")
    }
    $stdout = "$LogPath.out"
    $stderr = "$LogPath.err"
    # Arguments is optional (a gate may be a bare command or script): read once, a missing key as no arguments,
    # never as one empty argument. Under StrictMode, $Gate.Arguments would throw on a gate without the key.
    $configuredArguments = @()
    $rawArguments = if ($Gate -is [System.Collections.IDictionary]) { if ($Gate.Contains('Arguments')) { $Gate['Arguments'] } }
        elseif ($null -ne $Gate.PSObject.Properties['Arguments']) { $Gate.Arguments }
    if ($null -ne $rawArguments) { $configuredArguments = @($rawArguments) }
    try {
        Assert-QueueGateCommandAllowed -Command $command -Arguments $configuredArguments
        if ($isCheck) { Assert-QueueApprovedCheckLaunch -Gate $Gate -Command $command -Arguments $configuredArguments -RepoRoot $RepoRoot }
        else { Assert-QueueGodotLaunch -Command $command -Arguments $configuredArguments }
    }
    catch { return (New-QueueGateOutcome -Name ([string]$Gate.Name) -Kind 'refused' -Detail $_.Exception.Message) }
    $gateName = [string]$Gate.Name
    # Before any afkmode process starts: a task that changed the check's own configuration or what its commands run is not
    # judged by them (it is parked for the owner). Computed from git objects, never by running the worktree's code.
    if ($isCheck -and -not $CheckFallback) {
        $baseline = $Gate['CheckBaseline']
        $policyBase = [string]$baseline['Base']
        $policyHead = if ($baseline -is [System.Collections.IDictionary] -and $baseline.Contains('Head')) { [string]$baseline['Head'] } else { '' }
        $policyCheck = $null
        try { $policyCheck = Get-QueueCheckPolicyChanges -RepoRoot $RepoRoot -Base $policyBase -Head $policyHead -Gate $Gate -Program $command -Detailed }
        catch { return (New-QueueCheckGateResult -Outcome (New-QueueGateOutcome -Name $gateName -Kind 'check-error' -Signature 'check-error:policy' -Detail "Project check not run: the protected paths could not be determined ($($_.Exception.Message))") -ErrorKind 'policy') }
        if ($null -ne $policyCheck -and @($policyCheck.Paths).Count -gt 0) {
            Write-Host ("Project check policy-changed ({0}): base={1} head={2} changed_paths={3} protected_hits={4}" -f $gateName, $policyCheck.Base, $policyCheck.Head, $policyCheck.TotalChangedCount, @($policyCheck.Paths).Count)
            return (New-QueueCheckPolicyOutcome -Gate $Gate -Paths @($policyCheck.Paths) -Base ([string]$policyCheck.Base) -Head ([string]$policyCheck.Head) -TotalChangedCount ([int]$policyCheck.TotalChangedCount))
        }
    }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $gateArguments = $configuredArguments
    if ([string]$Gate.Command -match '(?i)\.ps1$') {
        $gateArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $command) + $gateArguments
        $command = 'powershell.exe'
    }
    foreach ($name in @($script:QueueProject.GateEnvironment.Keys)) { $psi.EnvironmentVariables[$name] = [string]$script:QueueProject.GateEnvironment[$name] }
    $psi.EnvironmentVariables['AGENT_QUEUE_AGENT'] = '1'
    $psi.FileName = $command
    $psi.Arguments = ($gateArguments | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' '
    $psi.WorkingDirectory = $RepoRoot
    if ($isCheck) {
        # The check names its project with --project, so it needs no working folder in the worktree.
        $psi.WorkingDirectory = Get-QueueCheckHostDirectory -RepoRoot $RepoRoot
        Set-QueueCheckEnvironment -StartInfo $psi
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # A marker of its own (the role carries a nonce), so this gate's cleanup touches nothing else.
    $runName = if ($RunId) { $RunId } else { 'gate-' + [guid]::NewGuid().ToString('N').Substring(0, 12) }
    $marker = New-QueueRunMarker -RunId $runName -Role ('gate:{0}:{1}' -f $gateName, [guid]::NewGuid().ToString('N').Substring(0, 8)) -Checkout $RepoRoot
    $psi.EnvironmentVariables[$script:QueueRunMarkerName] = $marker
    Remove-QueueGitHubCredential -StartInfo $psi   # a gate needs no GitHub access

    $job = New-Object AgentQueueHost.AgentJob4
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    $outFile = $null
    $errFile = $null
    $copies = @()
    $timedOut = $false
    $exitCode = -1
    $clock = New-Object Diagnostics.Stopwatch
    $gateSlot = $null
    try {
        # The engine's offline credential check launches a gate inside the parent gate.
        # Reuse that slot or a single-slot host would wait on itself.
        $parentMarker = ConvertFrom-QueueRunMarker -Value $env:AGENT_QUEUE_RUN
        if (-not $NoGateSlot -and ($null -eq $parentMarker -or $parentMarker.Role -notlike 'gate:*')) {
            $gateSlot = Enter-QueueGateSlot -Publication:$Publication -Note "$gateName in $RepoRoot"
        }
        Write-QueueStep -Step 'gating' -Detail $(if ($Label) { "$gateName ($Label)" } else { $gateName })
        $outFile = [IO.File]::Open($stdout, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        $errFile = [IO.File]::Open($stderr, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        if (-not $process.Start()) { throw "Failed to start $command" }
        # From launch, not from the gate-slot wait: Seconds is how long the gate itself ran.
        $clock.Start()
        [IO.File]::WriteAllText("$LogPath.launch.json", (([ordered]@{
            pid = $process.Id; command = $command; arguments = $configuredArguments
            source = 'Invoke-QueueGate'; started_utc = [DateTime]::UtcNow.ToString('o')
            mode = $(if ([IO.Path]::GetFileName($command) -match '(?i)^godot') { 'headless' } else { 'helper' })
        }) | ConvertTo-Json -Depth 5))
        try { $job.Add($process.Handle) }
        catch { Write-Warning "Could not put gate '$gateName' in a job object; its leftovers are found by marker only: $($_.Exception.Message)" }
        $copies = @($process.StandardOutput.BaseStream.CopyToAsync($outFile), $process.StandardError.BaseStream.CopyToAsync($errFile))
        $timeoutMs = [int]([double]$Gate.TimeoutMinutes * 60000)
        if ($process.WaitForExit($timeoutMs)) { $exitCode = [int]$process.ExitCode }
        else { $timedOut = $true }
    }
    finally {
        try {
            # Passed, failed, timed out or interrupted: nothing the gate started outlives it.
            if ($clock.IsRunning) {
                $clock.Stop()
                try {
                    $phase = if ($timedOut) { "gate '$gateName' timed out" } else { "gate '$gateName' ended" }
                    $null = Invoke-QueueProcessSweep -ExactMarker $marker -Job $job -NoAudit -Phase $phase `
                        -LogPath $ProcessLogPath -GraceSeconds $CloseGraceSeconds -OwnedPrefix $RepoRoot
                }
                catch { Write-Warning "Could not clean up after gate '$gateName': $($_.Exception.Message)" }
                try { if (-not $process.HasExited) { $process.Kill() } } catch { }
            }
            if ($copies.Count -gt 0) { try { $null = [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$copies, 10000) } catch { } }
            foreach ($file in @($outFile, $errFile)) { if ($null -ne $file) { try { $file.Dispose() } catch { } } }
            $job.Release()
            $job.Dispose()
            $process.Dispose()
        }
        finally { Exit-QueueGateSlot -Mutex $gateSlot }
    }
    $seconds = [int]$clock.Elapsed.TotalSeconds
    $tail = ''
    if (Test-Path -LiteralPath $stdout) { $tail = ((Get-Content -LiteralPath $stdout -Tail 25) -join "`n") }
    if ($timedOut) {
        # The host's own limit: the gate never reported, so whatever it printed is not a result.
        $errTail = ''
        if (Test-Path -LiteralPath $stderr) { $errTail = ((Get-Content -LiteralPath $stderr -Tail 15) -join "`n").Trim() }
        return (New-QueueGateOutcome -Name $gateName -Kind 'gate-timeout' -Seconds $seconds -Signature 'gate-timeout' `
                -Detail ("Timed out after $($Gate.TimeoutMinutes) minutes (host gate limit), so the gate was stopped. Log: $stdout`n$tail" +
                    $(if ($errTail) { "`nstderr ($stderr):`n$errTail" } else { '' })))
    }
    if ($isCheck) {
        $checkOutcome = New-QueueCheckOutcome -Gate $Gate -ExitCode $exitCode -Seconds $seconds -StdoutPath $stdout -StderrPath $stderr
        # A snapshot that is gone (cleaned state) is not the task's fault: compare with the base commit once.
        $baseline = $Gate['CheckBaseline']
        if (-not $CheckFallback -and $checkOutcome.Kind -eq 'check-error' -and $checkOutcome.CheckErrorKind -eq 'baseline' -and [string]$baseline['Mode'] -eq 'session') {
            $second = @{}
            foreach ($key in @($Gate.Keys)) { $second[$key] = $Gate[$key] }
            $second['CheckBaseline'] = New-QueueCheckBaseline -Mode base -Base ([string]$baseline['Base']) -Note 'the session snapshot was unavailable'
            return (Invoke-QueueGate -RepoRoot $RepoRoot -Gate $second -LogPath ($LogPath + '-base') -RunId $RunId -ProcessLogPath $ProcessLogPath `
                    -CloseGraceSeconds $CloseGraceSeconds -Label $Label -Publication:$Publication -NoGateSlot:$NoGateSlot -CheckFallback)
        }
        return $checkOutcome
    }
    # A gate that stops itself early (for example, "SUITE ABORTED (<kind>): ...") names why:
    # a compile or startup error, a scene timeout, its own budget, an engine it could not launch.
    $kind = if ($exitCode -eq 0) { 'passed' } else { 'failed' }
    $signature = ''
    if ($Gate.ContainsKey('AbortPattern') -and (Test-Path -LiteralPath $stdout)) {
        $hit = @(Select-String -LiteralPath $stdout -Pattern ([string]$Gate.AbortPattern) -Encoding UTF8 | Select-Object -First 1)
        if ($hit.Count -gt 0) {
            $match = $hit[0].Matches[0]
            $kind = if ($match.Groups['kind'].Success) { $match.Groups['kind'].Value } else { 'aborted' }
            # Stable across runs: no log paths, no elapsed seconds.
            $signature = $kind + ':' + (($hit[0].Line.Substring($match.Index + $match.Length) -replace '\. Log: .*$', '' -replace '\s*\[\d+s\]\s*$', '').Trim(' ', ':'))
        }
    }
    if (-not $signature -and $kind -eq 'failed') {
        # The gate's FAIL lines (sorted, distinct), so the same failure reads the same on every run.
        $lines = @()
        if (Test-Path -LiteralPath $stdout) {
            $lines = @(Get-Content -LiteralPath $stdout -Encoding UTF8 | Where-Object { $_ -match '^(?:PREFLIGHT )?FAIL[: ]' } | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
        }
        $signature = 'failed:' + ($lines -join '|')
    }
    $detail = "exit $exitCode after ${seconds}s. Log: $stdout`n$tail"
    if ($kind -ne 'passed' -and (Test-Path -LiteralPath $stderr)) {
        # Failed before producing a report (a bad argument, a missing interpreter, a crash):
        # the reason is usually on stderr only.
        $errTail = ((Get-Content -LiteralPath $stderr -Tail 15) -join "`n").Trim()
        if ($errTail) { $detail += "`nstderr ($stderr):`n$errTail" }
    }
    return (New-QueueGateOutcome -Name $gateName -Kind $kind -ExitCode $exitCode -Seconds $seconds -Signature $signature -Detail $detail)
}

function Test-QueueCandidateNeedsGates {
    <# True when Head carries a merge commit Upstream does not have: an integrated tree no gate has
       seen, which must be gated before it is pushed whatever run_tests says. A plain fast-forward of
       task commits does not (run_tests decides for those). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Upstream, [string]$Head = 'HEAD')
    $merges = (Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-list', '--merges', '--count', "$Upstream..$Head")).Trim()
    return ([int]$merges -gt 0)
}

# ---- Gate outcomes ---------------------------------------------------------------------
# What kind of failure a gate had decides the host's next step (README.md, "Fail fast"):
# a fix round for the source, a park for the machine, a decision for a stall nobody could explain.

function New-QueueGateOutcome {
    <# One gate result. Kind: passed | failed | missing | refused | gate-timeout (the host's limit),
       or the gate's own abort kind (compile, startup, script, timeout, budget, launch, isolation,
       sentinel). Signature: stable across runs (no paths, no seconds), to recognise a repeat. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Kind, [string]$Detail = '',
        [int]$ExitCode = -1, [int]$Seconds = 0, [string]$Signature = '')
    $aborted = if ($Kind -in @('passed', 'failed', 'missing', 'refused', 'gate-timeout')) { '' } else { $Kind }
    return [pscustomobject]@{
        Passed = ($Kind -eq 'passed'); Missing = ($Kind -eq 'missing'); Name = $Name; Detail = $Detail
        ExitCode = $ExitCode; Kind = $Kind; TimedOut = ($Kind -eq 'gate-timeout')
        Aborted = $aborted; Seconds = $Seconds; Signature = $Signature
    }
}

function Get-QueueGateKind {
    <# The outcome's Kind; outcomes built by older code (or tests) have none. #>
    param([Parameter(Mandatory)]$Outcome)
    $property = $Outcome.PSObject.Properties['Kind']
    if ($null -ne $property -and $property.Value) { return [string]$property.Value }
    if ($Outcome.Passed) { return 'passed' }
    if ($Outcome.Missing) { return 'missing' }
    return 'failed'
}

function Get-QueueGateFailureClass {
    <# 'source', 'infra' or 'stall' for a gate that did not pass.
       infra (no fix round; parked as agent:infra-blocked): a missing or refused command, the host's
       own limit (the gate never reported), an engine that could not be launched or isolated.
       stall (no fix round; parked as agent:blocked for a decision): a scene timeout or the
       launcher's own budget that the worker did not move, either on an unchanged tree (the result
       is reused, not a second observation) or with the same signature as the previous gate failure
       of this task. Nothing shows whether the code or the machine stalls, and another identical
       run would only repeat it, so it is never called a machine problem and never rerun blindly.
       policy (the project check's own configuration changed, agent:blocked for the owner) is decided above.
       source: everything else, including a first stall (a script error before quit() is the usual
       way a scene hangs): a fix round whose brief says to run that scene once and read its log. #>
    param([Parameter(Mandatory)]$Outcome, [string]$PreviousSignature = '', [switch]$Unchanged)
    # The map proof classifies itself: 'proof' (no proof, missing Live answers) is a design or content
    # verdict for the owner and never a fix round or a blind rerun (AgentQueue.HostArtifact.ps1).
    if ($null -ne $Outcome.PSObject.Properties['ProofKind']) { return (Get-QueueHostArtifactClass -Outcome $Outcome) }
    $kind = Get-QueueGateKind -Outcome $Outcome
    # policy-changed: the task changed the check's own policy: a design question for the owner, never a fix round.
    if ($kind -eq 'policy-changed') { return 'policy' }
    # security-policy: the task changed the queue's protected security policy without the owner's authorization
    # (AgentQueue.Security.ps1): never published, parked for the owner.
    if ($kind -eq 'security-policy') { return 'policy' }
    if ($kind -in @('missing', 'refused', 'gate-timeout', 'launch', 'isolation', 'check-error')) { return 'infra' }
    if ($kind -in @('timeout', 'budget')) {
        if ($Unchanged) { return 'stall' }
        $signature = ''
        if ($null -ne $Outcome.PSObject.Properties['Signature']) { $signature = [string]$Outcome.Signature }
        if ($signature -and $signature -eq $PreviousSignature) { return 'stall' }
    }
    return 'source'
}

function Format-QueueGateDiagnosis {
    <# The first lines of a failed gate's report: what kind of failure, and what to do about it. #>
    param([Parameter(Mandatory)]$Outcome, [string]$Class = 'source', [switch]$Unchanged, [switch]$AtPublication)
    $kind = Get-QueueGateKind -Outcome $Outcome
    $seconds = 0
    if ($null -ne $Outcome.PSObject.Properties['Seconds']) { $seconds = [int]$Outcome.Seconds }
    $lines = @("Gate result: $kind after ${seconds}s ($Class).")
    switch ($kind) {
        'compile' { $lines += 'The code does not compile or load, so the tests stopped before running anything else. Fix the file:line errors listed below; {PREFLIGHT} reproduces them in seconds.' }
        'startup' { $lines += 'A scene could not start: a GDScript error while the compile preflight constructed the main scene, or a script or scene that failed to load. Fix the errors listed below; {PREFLIGHT} reproduces a preflight failure in seconds.' }
        'script' { $lines += 'A scene printed a GDScript error and then hung until its budget; the run stopped there. Fix the file:line errors listed below, then run {PREFLIGHT} once.' }
        'timeout' { $lines += 'One scene used up its time budget and the run stopped there; later scenes did not run. Run {PREFLIGHT} ONCE and read its log: if it hangs again, the change stalls it (a script error before quit(), an await that never returns). If it finishes well inside its budget, report that time in validation_run: it was a machine stall, and rerunning with another timeout fixes nothing.' }
        'budget' { $lines += 'The whole run used up the launcher''s own time budget (a slow or contended machine, or a change that slows every scene). Compare the scene times in the log with README.md, "Fail fast".' }
        'sentinel' { $lines += 'A scene changed or left behind save files in the isolated user directory: an isolation failure.' }
        'isolation' { $lines += 'The isolation probe failed, so no game test ran: a machine or engine problem, not the change.' }
        'launch' { $lines += 'The engine could not be started inside a job object of its own, so no test ran: a machine problem, not the change.' }
        'gate-timeout' { $lines += 'The gate hit the host limit without reporting: the machine stalled. Not a source failure.' }
        'missing' { $lines += 'The gate command is missing on this machine.' }
        'refused' { $lines += 'The queue refused to launch the gate as configured.' }
        'check-error' { $lines += 'The project check could not run (a setup or checker failure, not a finding): a machine or configuration problem, not a source failure.' }
        'policy-changed' { $lines += 'The task changed the project check''s own policy (its configuration or a file it names), so a pass is not accepted. Parked for the owner: review that change on its own, then return the task.' }
        'security-policy' { $lines += 'The task changed the queue''s protected security policy (an authorization setting or a protected security file) and the issue does not authorize security maintenance, so it is not published. Revert those changes; an intended one needs `security_maintenance: true` on the issue.' }
    }
    if ($kind -eq 'timeout' -and $null -ne $Outcome.PSObject.Properties['IsCheck']) {
        $lines = @($lines | Where-Object { $_ -notmatch '^One scene used up' })
        $lines += 'The project check ran out of its own time (afkmode reported a timeout): if the change makes a checked file or tool slower, fix that; if it finishes well inside the limit when run alone, the machine was slow (raise the check''s timeout_seconds in its configuration, as its own task).'
    }
    if ($kind -eq 'failed' -and $null -ne $Outcome.PSObject.Properties['IsCheck']) {
        $lines += 'The project check blocks this change: every FAIL line below is a finding in what this task changed (findings that already existed before the task are not listed). Fix the cause named on each line; do not edit the check or its configuration to make it pass (a change under .afkmode/ is not accepted).'
    }
    if ($Unchanged) { $lines += 'Not rerun: no file changed since this failure, so the same run would only repeat it. This is the same single observation, not a second one.' }
    if ($AtPublication -and $Class -eq 'stall') { $lines += 'On the integrated publication candidate: no worker round produced this tree, so a stall here is not sent back to a worker. Parked as agent:infra-blocked; a targeted run of that scene (`--only <scene>`) on a quiet machine, then a publication retry of the candidate, settles it.' }
    elseif ($Class -eq 'stall') { $lines += 'Unresolved stall: the worker''s round did not move it, so nothing shows whether the change or the machine stalls. Parked for a decision instead of calling it either; a targeted run of that scene (`--only <scene>`) on a quiet machine settles it.' }
    $lines = @($lines | ForEach-Object { ([string]$_).Replace('{PREFLIGHT}', [string]$script:QueueProject.PreflightHint) })
    return ($lines -join "`n")
}

function Get-QueueGateFailureExcerpt {
    <# The first failing lines of a gate's Detail, for an issue comment: its FAIL lines, else its
       error/abort lines, else the first lines of its output. #>
    param([string]$Detail = '', [int]$MaxLines = 12)
    $all = @(([string]$Detail) -split "`r?`n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Trim() })
    $pick = @($all | Where-Object { $_ -match '^\s*FAIL\b' })
    if ($pick.Count -eq 0) { $pick = @($all | Where-Object { $_ -match '(?i)\b(error|aborted|failed|failure)\b' -and $_ -notmatch '^exit -?\d+ after \d+s\. Log: ' }) }
    if ($pick.Count -eq 0) { $pick = $all }
    return (@($pick | Select-Object -First $MaxLines) -join "`n")
}

# ---- Gates on the integrated publication candidate ------------------------------------------------
# Publish-QueueBranch runs the task's verifier on the task merged with the new upstream. A gate that
# fails there is thrown as this typed error, so the host keeps its kind and class instead of reading
# a message string: a source failure goes back to a worker, a machine failure stays infra.

function New-QueuePublicationGateError {
    <# An ErrorRecord (FullyQualifiedErrorId QueuePublicationGateFailure) whose TargetObject is the
       gate failure: Gate, Kind, Class, Upstream, Candidate, Tree, Outcome, Detail (diagnosis and
       output), Excerpt, Unchanged. Class follows Get-QueueGateFailureClass with -Unchanged: nothing
       the worker did produced this merged tree, so a scene timeout or budget on it is a stall, never
       a blind fix round; compile, startup, script, sentinel and complete failing runs are source. #>
    param([Parameter(Mandatory)][string]$Gate, [Parameter(Mandatory)]$Outcome, [string]$Upstream = '', [string]$Candidate = '',
        [string]$Tree = '', [switch]$Unchanged)
    $kind = Get-QueueGateKind -Outcome $Outcome
    $class = Get-QueueGateFailureClass -Outcome $Outcome -Unchanged
    $diagnosis = if ($null -ne $Outcome.PSObject.Properties['ProofKind']) { Format-QueueHostArtifactDiagnosis -Outcome $Outcome } else { Format-QueueGateDiagnosis -Outcome $Outcome -Class $class -Unchanged:$Unchanged -AtPublication }
    $detail = $diagnosis + "`n`n" + [string]$Outcome.Detail
    $failure = [pscustomobject]@{
        Gate = $Gate; Kind = $kind; Class = $class; Upstream = $Upstream; Candidate = $Candidate; Tree = $Tree
        Outcome = $Outcome; Detail = $detail; Unchanged = [bool]$Unchanged; Check = ($null -ne $Outcome.PSObject.Properties['IsCheck'])
        Excerpt = $(if ($null -ne $Outcome.PSObject.Properties['Lines'] -and @($Outcome.Lines).Count -gt 0) { (Format-QueueHostArtifactDiagnosis -Outcome $Outcome) + "`n" + (@($Outcome.Lines) -join "`n") } else { Get-QueueGateFailureExcerpt -Detail ([string]$Outcome.Detail) })
    }
    $message = "Integrated publication gate '$Gate' failed ($kind, $class) against upstream $Upstream. $([string]$Outcome.Detail)"
    return [System.Management.Automation.ErrorRecord]::new([Exception]::new($message), 'QueuePublicationGateFailure',
        [System.Management.Automation.ErrorCategory]::InvalidResult, $failure)
}

function Get-QueuePublicationFailureRoute {
    <# What a failed Publish-QueueBranch result asks for (README.md, "Gate classes at
       publication"): 'source-gate' (a fix round, then a bounded agent:ready retry), 'infra-gate' (a
       gate that failed for the machine or stalled: agent:infra-blocked), 'proof-gate' (the map proof
       found no proof or missing Live answers: agent:blocked for the owner), 'policy-gate' (the task
       changed the project check's own policy: agent:blocked for the owner), 'conflict', or 'transport'
       (lease, network or push: agent:infra-blocked). #>
    param([Parameter(Mandatory)]$Published)
    $gate = $null
    if ($Published -is [System.Collections.IDictionary]) { if ($Published.Contains('GateFailure')) { $gate = $Published['GateFailure'] } }
    elseif ($null -ne $Published.PSObject.Properties['GateFailure']) { $gate = $Published.GateFailure }
    if ($null -ne $gate) { return $(switch ([string]$gate.Class) { 'source' { 'source-gate' } 'proof' { 'proof-gate' } 'policy' { 'policy-gate' } default { 'infra-gate' } }) }
    if ([bool]$Published.Conflict) { return 'conflict' }
    return 'transport'
}

function Test-QueuePublicationRetryable {
    <# Whether publishing the same commit again later can work: its turn never came or was lost, or the
       connection failed. A refusal (credentials, a hook, the task's scope) or a gate would only repeat. #>
    param([Parameter(Mandatory)]$Published)
    if ((Get-QueuePublicationFailureRoute -Published $Published) -ne 'transport') { return $false }
    $reason = [string]$Published.Reason
    if ($reason -match '^Publication (?:lease wait exhausted|lease lost|exhausted \d+ attempts)') { return $true }
    # The engine quotes git after its own words ("Cannot read publication lease: fatal: ..."): put git's part on its own line.
    $git = $reason -replace ':\s+(?=(?:fatal|error|ssh)\b)', ":`n"
    return $git -match $script:QueueTransientGitError -and $git -notmatch $script:QueueFinalGitError
}

# ---- Content trees, snapshots and the gate pass cache ----------------------------------

function Invoke-QueueGitIndexed {
    <# A git command against another index file (GIT_INDEX_FILE), so the real index stays as it is. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$IndexPath, [Parameter(Mandatory)][string[]]$Arguments)
    $old = [Environment]::GetEnvironmentVariable('GIT_INDEX_FILE', 'Process')
    [Environment]::SetEnvironmentVariable('GIT_INDEX_FILE', $IndexPath, 'Process')
    try { return (Invoke-QueueGit -RepoRoot $RepoRoot -Arguments $Arguments) }
    finally {
        # PowerShell passes $null to a .NET string as '', and newer .NET keeps an empty variable instead of
        # deleting it: every later git call of this process would then use an empty index path.
        if ($null -eq $old) { Remove-Item -LiteralPath 'Env:GIT_INDEX_FILE' -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable('GIT_INDEX_FILE', $old, 'Process') }
    }
}

function Get-QueueContentTree {
    <# The git tree id of the checkout's exact content, as `git add -A` would stage it now: tracked
       edits and deletions, untracked files that are not ignored, a merge in progress resolved as it
       stands. Written through a temporary copy of the index inside the git directory, so the working
       tree, the real index and HEAD are untouched. Two checkouts with the same content give the same
       id whatever their history. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $index = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', '--git-path', 'index'))).Trim()
    if (-not [IO.Path]::IsPathRooted($index)) { $index = Join-Path $RepoRoot $index }
    $temp = "$index.queue-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    try {
        if (Test-Path -LiteralPath $index -PathType Leaf) { Copy-Item -LiteralPath $index -Destination $temp }
        $add = Invoke-QueueGitIndexed -RepoRoot $RepoRoot -IndexPath $temp -Arguments @('add', '-A')
        if ($add.ExitCode -ne 0) { throw "git add -A (temporary index) failed: $($add.Output)" }
        $tree = Invoke-QueueGitIndexed -RepoRoot $RepoRoot -IndexPath $temp -Arguments @('write-tree')
        if ($tree.ExitCode -ne 0) { throw "git write-tree (temporary index) failed: $($tree.Output)" }
        return ([string]$tree.Output).Trim()
    }
    finally {
        foreach ($f in @($temp, "$temp.lock")) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    }
}

function Save-QueueWorkSnapshot {
    <# Keeps the checkout's work on agent-recovery/<issue>/<run>[<Suffix>] WITHOUT touching it: one
       commit of the exact content (Get-QueueContentTree) on top of HEAD (and MERGE_HEAD during a
       conflict round), pushed unless -Push is off. The working tree, its ignored files (import
       cache, exports, scratch evidence) and the index stay as they are, apart from the queue's own
       temporary Antigravity hook, so the next run can go on in
       the same worktree. Recovery is '' when the content equals HEAD (nothing to keep), unless
       -Always: then an empty snapshot is made too, to supersede an earlier one (a worker that
       reverted every preserved edit must not have them restored from the older ref). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId,
        [string]$Suffix = '', [switch]$Push, [switch]$Always)
    Remove-QueueAgyWorkerHook -Worktree $RepoRoot
    $tree = Get-QueueContentTree -RepoRoot $RepoRoot
    $head = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', 'HEAD'))).Trim()
    $headTree = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', 'HEAD^{tree}'))).Trim()
    $merge = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
    $merging = $merge.ExitCode -eq 0
    if ($tree -eq $headTree -and -not $merging -and -not $Always) { return [pscustomobject]@{ Recovery = ''; Commit = $head; Tree = $tree; Head = $head; Pushed = $false } }
    $parents = @('-p', $head)
    if ($merging) { $parents += @('-p', ([string]$merge.Output).Trim()) }
    $commit = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments (@('commit-tree', $tree) + $parents + @('-m', "WIP preserved for issue #$IssueNumber ($RunId$Suffix)")))).Trim()
    $recovery = Get-QueueFreeBranchName -RepoRoot $RepoRoot -Name "agent-recovery/$IssueNumber/$RunId$Suffix" -SameAs $commit
    $null = Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('update-ref', "refs/heads/$recovery", $commit)
    $pushed = $false
    if ($Push) {
        $p = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('push', 'origin', $recovery)
        $pushed = $p.ExitCode -eq 0
        if (-not $pushed) { Write-Warning "Could not push $recovery (it is kept locally): $($p.Output)" }
    }
    return [pscustomobject]@{ Recovery = $recovery; Commit = $commit; Tree = $tree; Head = $head; Pushed = $pushed }
}

# ---- Worker-made history ----------------------------------------------------------------------
# Only the host commits. A worker that commits anyway (a deny rule with a gap) would otherwise have
# its commits, intermediate and possibly broken, published beside the host's, and a fully committed
# tree looks clean, so the host's gates would not even run. The host takes the HEAD state before each
# worker run and compares after it (and again before its own commit): see Resolve-QueueHeadChange.

$script:QueueGitOperationMarkers = @('rebase-merge', 'rebase-apply', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'BISECT_LOG')

function Get-QueueHeadState {
    <# A checkout's HEAD as the host sees it: the commit, the branch it is on ('' when detached), a
       merge in progress (MERGE_HEAD, '' when none) and any other git operation left in progress
       (rebase, cherry-pick, revert, bisect). #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $head = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', 'HEAD'))).Trim()
    $ref = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('symbolic-ref', '-q', 'HEAD')
    $merge = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
    $ops = @(foreach ($name in $script:QueueGitOperationMarkers) {
            $path = ([string](Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', '--path-format=absolute', '--git-path', $name))).Trim()
            if (Test-Path -LiteralPath $path) { $name }
        })
    return [pscustomobject]@{
        Head = $head
        Ref = $(if ($ref.ExitCode -eq 0) { ([string]$ref.Output).Trim() } else { '' })
        Merge = $(if ($merge.ExitCode -eq 0) { ([string]$merge.Output).Trim() } else { '' })
        Operation = ($ops -join ',')
    }
}

function Test-QueueHeadStateMoved {
    <# Whether Current differs from the host's Expected state: another commit or branch, a new git
       operation, or a merge the host did not start. A host merge that disappeared while HEAD stayed
       (the worker aborted it) is not a move: the host then commits a plain change and publication
       merges upstream again. #>
    param([Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Current)
    return ($Current.Head -ne $Expected.Head -or $Current.Ref -ne $Expected.Ref -or $Current.Operation -ne $Expected.Operation -or
        ($Current.Merge -and $Current.Merge -ne $Expected.Merge))
}

function Resolve-QueueHeadChange {
    <# After a worker run (or before the host's commit): compares Work's HEAD with the host's Expected
       state (Get-QueueHeadState). Unchanged: Changed = $false, nothing touched.
       Changed: everything is first kept, untouched, on agent-recovery/<n>/<run>-worker-head (the moved
       HEAD and every commit under it, plus the exact content with uncommitted edits; the moved branch
       tip too when it is neither), pushed unless -Push is off. Then:
         Ordinary (-Rebuild): the expected HEAD is an ancestor of the new one, no git operation is in
           progress, and no merge commit brings in history other than the host's own merge in
           progress (concluded by the worker). The task branch is pointed back at the expected HEAD
           (the host's MERGE_HEAD restored) with the working tree and index untouched: the worker's
           final tree becomes uncommitted edits on the expected base, which the host gates, reviews
           and commits as its own, so no worker commit is ever published. The content is checked to be
           exactly what was kept.
         Otherwise (or without -Rebuild): Ordinary = $false and nothing else is moved; the caller
           parks the task with the recovery ref.
       Returns Changed, Ordinary, Recovery, BranchRecovery, Commits (the new commits, oldest first), Why, Head
       and ExpectedHead. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)]$Expected, [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$RunId, [switch]$Push, [switch]$Rebuild)
    $current = Get-QueueHeadState -RepoRoot $Work
    $out = [pscustomobject]@{ Changed = $false; Ordinary = $false; Recovery = ''; BranchRecovery = ''; Commits = @(); Why = ''; Head = $current.Head; ExpectedHead = $Expected.Head }
    if (-not (Test-QueueHeadStateMoved -Expected $Expected -Current $current)) { return $out }
    $out.Changed = $true
    $snap = Save-QueueWorkSnapshot -RepoRoot $Work -IssueNumber $IssueNumber -RunId $RunId -Suffix '-worker-head' -Push:$Push -Always
    $out.Recovery = [string]$snap.Recovery
    # The task branch itself, when the worker moved it and then left it (a checkout elsewhere).
    $branchTip = ''
    if ($Expected.Ref) {
        $tip = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', $Expected.Ref)
        if ($tip.ExitCode -eq 0) { $branchTip = ([string]$tip.Output).Trim() }
    }
    if ($branchTip -and $branchTip -ne $Expected.Head -and $branchTip -ne $current.Head) {
        $name = Get-QueueFreeBranchName -RepoRoot $Work -Name "agent-recovery/$IssueNumber/$RunId-worker-branch" -SameAs $branchTip
        $null = Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('update-ref', "refs/heads/$name", $branchTip)
        if ($Push) { $null = Invoke-QueueGit -RepoRoot $Work -Arguments @('push', 'origin', $name) }
        $out.BranchRecovery = $name
    }
    $listed = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-list', '--reverse', $current.Head, "^$($Expected.Head)")
    if ($listed.ExitCode -eq 0) { $out.Commits = @(([string]$listed.Output) -split "`r?`n" | Where-Object { $_.Trim() }) }
    $exclude = @("^$($Expected.Head)") + @(if ($Expected.Merge) { "^$($Expected.Merge)" })
    $why = ''
    if ($current.Operation) { $why = "a git operation is left in progress ($($current.Operation))" }
    elseif (-not $Expected.Ref) { $why = 'the host expected a detached HEAD' }
    elseif ($current.Merge) { $why = $(if ($current.Merge -eq $Expected.Merge) { 'HEAD moved while the host''s merge was still in progress' } else { 'a merge the host did not start is in progress' }) }
    elseif ($branchTip -and $branchTip -ne $Expected.Head -and $branchTip -ne $current.Head) { $why = "the task branch was moved to $branchTip, apart from HEAD" }
    elseif ((Invoke-QueueGit -RepoRoot $Work -Arguments @('merge-base', '--is-ancestor', $Expected.Head, $current.Head)).ExitCode -ne 0) {
        $why = "HEAD $($current.Head) no longer descends from the expected $($Expected.Head) (reset, rebase or another branch)"
    }
    elseif ($Expected.Merge -and (Invoke-QueueGit -RepoRoot $Work -Arguments @('merge-base', '--is-ancestor', $Expected.Merge, $current.Head)).ExitCode -ne 0) {
        $why = 'the host''s merge in progress was dropped and HEAD moved'
    }
    else {
        $merges = Invoke-QueueGitChecked -RepoRoot $Work -Arguments (@('rev-list', '--merges', $current.Head) + $exclude)
        foreach ($m in @(([string]$merges) -split "`r?`n" | Where-Object { $_.Trim() })) {
            $parents = @(([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-list', '--parents', '-n', '1', $m))).Trim() -split ' ' | Select-Object -Skip 2)
            foreach ($p in $parents) {
                if (-not $Expected.Merge -or (Invoke-QueueGit -RepoRoot $Work -Arguments @('merge-base', '--is-ancestor', $p, $Expected.Merge)).ExitCode -ne 0) {
                    $why = "worker merge commit $m brings in history the host did not merge"
                }
            }
        }
    }
    if ($why) { $out.Why = $why; return $out }
    $out.Why = 'ordinary descendant of the expected HEAD'
    if (-not $Rebuild) { return $out }
    # The host's own candidate: its branch back on the expected HEAD, the worker's tree as edits.
    $refNow = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', $Expected.Ref)
    $old = if ($refNow.ExitCode -eq 0) { ([string]$refNow.Output).Trim() } else { '' }
    $null = Invoke-QueueGitChecked -RepoRoot $Work -Arguments (@('update-ref', '-m', "queue: worker commits kept on $($snap.Recovery)", $Expected.Ref, $Expected.Head) + @(if ($old) { $old }))
    $null = Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('symbolic-ref', 'HEAD', $Expected.Ref)
    if ($Expected.Merge) {
        $mergeFile = ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-parse', '--path-format=absolute', '--git-path', 'MERGE_HEAD'))).Trim()
        [IO.File]::WriteAllText($mergeFile, "$($Expected.Merge)`n", [Text.UTF8Encoding]::new($false))
    }
    $after = Get-QueueContentTree -RepoRoot $Work
    if ($after -ne [string]$snap.Tree) { throw "Rebuilding the host candidate changed the content ($after, kept $($snap.Tree)); the worker's state is on $($snap.Recovery)." }
    $out.Ordinary = $true
    return $out
}

# A gate pass is reused when the same gate (same command, arguments and timeout, the same command
# binary) already passed on the same INPUT: the content tree for a gate without a scope or a queue
# gate; for a game gate, that tree without the paths it never reads (NonGamePaths, less
# GameInputPaths: the same rule that skips it for a docs-only change, "Which gates run"). So a fix
# round, a rerun after a capacity release or an integrated publication candidate whose upstream only
# moved queue tooling or docs does not pay for an identical run. Only passes are kept (a failure is
# reused only inside one run, by the tree fingerprint memo); at most 400 entries, 7 days.
$script:QueueGatePassMaxEntries = 400
$script:QueueGatePassMaxDays = 7

function Get-QueueGatePassPath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'gate-passes.json' }

function Get-QueueGateDefinitionKey {
    <# The parts of a gate that change its result whatever the tree: name, scope, command (and the
       size and time of the binary it resolves to), arguments, timeout, abort pattern. #>
    param([Parameter(Mandatory)]$Gate, [string]$RepoRoot = '')
    $get = { param($k) if ($Gate -is [System.Collections.IDictionary]) { if ($Gate.Contains($k)) { $Gate[$k] } else { $null } } elseif ($Gate.PSObject.Properties.Name -contains $k) { $Gate.$k } else { $null } }
    $command = [string](& $get 'Command')
    $binary = ''
    try {
        $path = $command
        if ($RepoRoot -and -not [IO.Path]::IsPathRooted($path)) { $candidate = Join-Path $RepoRoot $path; if (Test-Path -LiteralPath $candidate -PathType Leaf) { $path = $candidate } }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $cmd = Get-Command $command -ErrorAction SilentlyContinue; if ($cmd) { $path = [string]$cmd.Source } }
        if (Test-Path -LiteralPath $path -PathType Leaf) { $item = Get-Item -LiteralPath $path; $binary = '{0}@{1}' -f $item.Length, $item.LastWriteTimeUtc.Ticks }
    }
    catch { }
    $parts = @([string](& $get 'Name'), [string](& $get 'Scope'), $command, $binary, (@(& $get 'Arguments') -join [string][char]0x1f), [string](& $get 'TimeoutMinutes'), [string](& $get 'AbortPattern'))
    # A project check also depends on the baseline it compares with and on the check configuration.
    if (Test-QueueCheckGate $Gate) { $parts += @(Get-QueueCheckKeyParts -Gate $Gate -RepoRoot $RepoRoot) }
    return ($parts -join "`n")
}

function Get-QueueGateInputKey {
    <# The key a gate's pass is stored under: its definition plus the content it reads (see above). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)]$Gate, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Tree)
    $inputKey = $Tree
    if ((Get-QueueGateScope $Gate) -eq 'game') {
        $setting = { param($name, $default) if ($Config -is [System.Collections.IDictionary] -and $Config.Contains($name) -and $null -ne $Config[$name]) { @($Config[$name]) } else { $default } }
        $nonGame = & $setting 'NonGamePaths' $script:QueueDefaultNonGamePaths
        $gameInputs = & $setting 'GameInputPaths' $script:QueueDefaultGameInputPaths
        $entries = @(Get-QueueGitPathList -RepoRoot $RepoRoot -Arguments @('ls-tree', '-r', '-z', '--full-tree', $Tree))
        $kept = New-Object System.Collections.Generic.List[string]
        foreach ($entry in $entries) {
            $tab = $entry.IndexOf("`t")
            if ($tab -lt 0) { continue }
            $path = $entry.Substring($tab + 1)
            if ((Test-QueuePathUnder -Path $path -Prefixes $nonGame) -and -not (Test-QueuePathUnder -Path $path -Prefixes $gameInputs)) { continue }
            $kept.Add($entry)
        }
        $inputKey = 'game-input:' + (Get-QueueSha256Text -Text ($kept.ToArray() -join "`n"))
    }
    return (Get-QueueSha256Text -Text ((Get-QueueGateDefinitionKey -Gate $Gate -RepoRoot $RepoRoot) + "`n" + $inputKey))
}

function Get-QueueSha256Text {
    param([AllowEmptyString()][string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') })) }
    finally { $sha.Dispose() }
}

function Get-QueueGatePassEntry {
    <# The usable pass for Key in one read of gate-passes.json (All), or $null (none, unreadable, or
       older than QueueGatePassMaxDays). #>
    param($All, [string]$Key, [datetime]$Now = (Get-Date))
    if ($null -eq $All -or -not $Key -or $All.PSObject.Properties.Name -notcontains $Key) { return $null }
    $entry = $All.$Key
    try { if (($Now - [datetime]$entry.at).TotalDays -gt $script:QueueGatePassMaxDays) { return $null } } catch { return $null }
    return $entry
}

function Get-QueueGatePass {
    <# The recorded pass for Key, or $null (none, or older than QueueGatePassMaxDays). #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Key, [datetime]$Now = (Get-Date))
    return (Get-QueueGatePassEntry -All (Read-QueueJson -Path (Get-QueueGatePassPath -StateRoot $StateRoot)) -Key $Key -Now $Now)
}

function Add-QueueGatePass {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][hashtable]$Entry)
    $path = Get-QueueGatePassPath -StateRoot $StateRoot
    Invoke-QueueStateLocked -Name $path -Action {
        $all = [ordered]@{}
        $old = Read-QueueJson -Path $path
        if ($null -ne $old) { foreach ($p in $old.PSObject.Properties) { $all[$p.Name] = $p.Value } }
        $all.Remove($Key)
        $all[$Key] = $Entry
        while ($all.Count -gt $script:QueueGatePassMaxEntries) { $all.RemoveAt(0) }
        Write-QueueJson -Path $path -Value $all
    }
}

function Get-QueueGateReuseGroup {
    <# The gates whose passes are reused or rerun together. The game gates build on each other (the
       asset import fills the import cache that the preflight reads, and a fresh worktree has
       none), so they form one group. Any other gate stands alone. A gate's ReuseGroup key overrides this. #>
    param($Gate)
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('ReuseGroup') -and [string]$Gate.ReuseGroup) { return [string]$Gate.ReuseGroup }
    if ((Get-QueueGateScope $Gate) -eq 'game') { return 'game' }
    return 'gate:' + [string]$Gate.Name
}

function Get-QueueGateReusePlan {
    <# Decides ONCE per round, from ONE read of gate-passes.json, which gates are reused. A group
       (Get-QueueGateReuseGroup) is reused only when every gate in it has a pass on this input, and
       then all of them are; otherwise all of them run. Groups are independent of each other. The
       caller passes the plan to every Invoke-QueueGateCached of the round, which never reads the
       cache again, so an entry that expires or is evicted mid-round cannot split a group. Each
       gate's input key is computed here, before any gate runs, and its pass is stored under that key.
       A key that cannot be computed makes its whole group run. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [object[]]$Gates = @(), [string]$StateRoot = '', $Config = $null, [string]$Tree = '', [datetime]$Now = (Get-Date))
    $plan = [pscustomobject]@{ Tree = $Tree; StateRoot = $StateRoot; Keys = @{}; Passes = @{}; Reused = @(); Rerun = @() }
    if (-not $Tree -or -not $StateRoot -or $null -eq $Config -or @($Gates).Count -eq 0) { return $plan }
    $all = $null
    try { $all = Read-QueueJson -Path (Get-QueueGatePassPath -StateRoot $StateRoot) } catch { $all = $null }
    $groups = [ordered]@{}
    foreach ($g in @($Gates)) {
        $name = [string]$g.Name
        $key = ''
        try { $key = Get-QueueGateInputKey -RepoRoot $RepoRoot -Gate $g -Config $Config -Tree $Tree }
        catch { Write-Warning "Gate cache unavailable for '$name' (its group runs): $($_.Exception.Message)" }
        $plan.Keys[$name] = $key
        $group = Get-QueueGateReuseGroup $g
        if (-not $groups.Contains($group)) { $groups[$group] = New-Object System.Collections.Generic.List[string] }
        $groups[$group].Add($name)
    }
    foreach ($group in @($groups.Keys)) {
        $entries = @{}
        foreach ($name in $groups[$group]) {
            $entry = Get-QueueGatePassEntry -All $all -Key ([string]$plan.Keys[$name]) -Now $Now
            if ($null -eq $entry) { $entries = $null; break }
            $entries[$name] = $entry
        }
        if ($null -eq $entries) { $plan.Rerun += $group; continue }
        foreach ($name in @($entries.Keys)) { $plan.Passes[$name] = $entries[$name] }
        $plan.Reused += $group
    }
    return $plan
}

function Invoke-QueueGateCached {
    <# Invoke-QueueGate under a reuse plan (Get-QueueGateReusePlan). A gate the plan reuses is not
       run: a passed outcome with Reused = the earlier pass, and no process starts. Otherwise it runs,
       and a pass is recorded under the input key the plan computed before the round. No plan: the
       gate simply runs. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$LogPath,
        [string]$RunId = '', [string]$ProcessLogPath = '', $Plan = $null, [int]$IssueNumber = 0, [string]$Label = '', [switch]$Publication)
    $name = [string]$Gate.Name
    if ($null -ne $Plan -and $Plan.Passes.ContainsKey($name)) {
        $pass = $Plan.Passes[$name]
        Write-QueueStep -Step 'gate reused' -Detail ("{0}: passed on the same input at {1} (run {2})" -f $name, [string]$pass.at, [string]$pass.run)
        $outcome = New-QueueGateOutcome -Name $name -Kind 'passed' -ExitCode 0 -Seconds 0 -Detail ("not rerun: the same input passed at {0} (run {1}, #{2}, {3}s)" -f [string]$pass.at, [string]$pass.run, [string]$pass.issue, [string]$pass.seconds)
        $outcome | Add-Member -NotePropertyName Reused -NotePropertyValue $pass
        return $outcome
    }
    $outcome = Invoke-QueueGate -RepoRoot $RepoRoot -Gate $Gate -LogPath $LogPath -RunId $RunId -ProcessLogPath $ProcessLogPath -Label $Label -Publication:$Publication
    $key = if ($null -ne $Plan -and $Plan.Keys.ContainsKey($name)) { [string]$Plan.Keys[$name] } else { '' }
    if ($outcome.Passed -and $key -and $Plan.StateRoot) {
        try { Add-QueueGatePass -StateRoot $Plan.StateRoot -Key $key -Entry @{ gate = $name; tree = [string]$Plan.Tree; at = (Get-Date).ToString('o'); run = $RunId; issue = $IssueNumber; seconds = [int]$outcome.Seconds } }
        catch { Write-Warning "Could not record the pass of '$name': $($_.Exception.Message)" }
    }
    return $outcome
}

function Get-QueueTreeFingerprint {
    <# A hash of the checkout's exact content (HEAD, a merge in progress, tracked changes and
       untracked files), so the host can tell whether anything changed between two gate runs. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('rev-parse', 'HEAD')))
    $merge = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
    $parts.Add('merge:' + $(if ($merge.ExitCode -eq 0) { $merge.Output } else { '' }))
    $parts.Add((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('diff', 'HEAD', '--binary', '--no-ext-diff', '--no-color')))
    $untracked = @((Invoke-QueueGitChecked -RepoRoot $RepoRoot -Arguments @('ls-files', '--others', '--exclude-standard')) -split "`n" |
        Where-Object { $_.Trim() } | Sort-Object)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($name in $untracked) {
            $path = Join-Path $RepoRoot ($name.Replace('/', [IO.Path]::DirectorySeparatorChar))
            $hash = if (Test-Path -LiteralPath $path -PathType Leaf) { -join ($sha.ComputeHash([IO.File]::ReadAllBytes($path)) | ForEach-Object { $_.ToString('x2') }) } else { 'gone' }
            $parts.Add("untracked:$name=$hash")
        }
        return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))) | ForEach-Object { $_.ToString('x2') }))
    }
    finally { $sha.Dispose() }
}

# Project checks as gates (Kind: check).
. (Join-Path $PSScriptRoot 'AgentQueue.Checks.ps1')
