Set-StrictMode -Version Latest

# The remote ref is an append-only fencing log. Every transition is a normal fast-forward
# push of a sibling commit; Git's ref transaction chooses one winner, across machines.
function New-QueuePublicationToken {
    param([string]$RepoRoot, [string]$Parent = '', [string]$Owner, [int]$Seconds = 2700)
    # Only the message and the parent matter. A first token shares no history with the project, so any file in it
    # would be uploaded again in full: it is empty, and a later one repeats its parent's tree, which is on the remote.
    $tree = Invoke-QueueGitChecked $RepoRoot $(if ($Parent) { @('rev-parse', "$Parent^{tree}") } else { @('hash-object', '-w', '-t', 'tree', '/dev/null') })
    $message = @{ owner = $Owner; expires = [DateTime]::UtcNow.AddSeconds($Seconds).ToString('o') } | ConvertTo-Json -Compress
    # Windows PowerShell's native argument marshalling strips embedded JSON quotes.
    $message = 'queue-lease-v1:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($message))
    $args = @('-c', 'user.name=Agent Queue', '-c', 'user.email=queue@agent-queue.invalid', 'commit-tree', $tree)
    if ($Parent) { $args += @('-p', $Parent) }
    return (Invoke-QueueGitChecked $RepoRoot ($args + @('-m', $message)))
}

# Linked worktrees share the remote-tracking refs, so two fetches that both update one can fail on it. Publication
# reads FETCH_HEAD (one per worktree) only; an empty --refmap stops git's opportunistic tracking-ref update.
function Invoke-QueueIsolatedFetch {
    param([string]$RepoRoot, [string]$Ref)
    $null = Invoke-QueueGitChecked $RepoRoot @('fetch', '--no-tags', '--refmap=', 'origin', $Ref)
    return (Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'FETCH_HEAD'))
}

function Get-QueuePublicationToken {
    param([string]$RepoRoot, [string]$Ref)
    $remote = Invoke-QueueGit $RepoRoot @('ls-remote', '--exit-code', 'origin', $Ref)
    if ($remote.ExitCode -eq 2) { return $null }
    if ($remote.ExitCode -ne 0) { throw "Cannot read publication lease: $($remote.Output)" }
    $sha = Invoke-QueueIsolatedFetch $RepoRoot $Ref
    $message = Invoke-QueueGitChecked $RepoRoot @('show', '-s', '--format=%B', $sha)
    if (-not $message.StartsWith('queue-lease-v1:', [StringComparison]::Ordinal)) { throw "Unknown publication lease format at $Ref; operator review required." }
    $data = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($message.Substring(15))) | ConvertFrom-Json
    return @{ Sha = $sha; Owner = [string]$data.owner; Expires = ([datetime]$data.expires).ToUniversalTime() }
}

function Enter-QueuePublicationLease {
    <# Publications to one branch take turns, a few minutes each. The default wait is long enough for every
       other slot to go first: the agent has already finished, so only the slot waits. #>
    param([string]$RepoRoot, [string]$Ref, [string]$Owner, [int]$WaitSeconds = 1800, [int]$LeaseSeconds = 2700)
    $until = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
    $told = ''
    do {
        $old = Get-QueuePublicationToken $RepoRoot $Ref
        if ($null -eq $old -or $old.Expires -le [DateTime]::UtcNow) {
            $parent = if ($null -eq $old) { '' } else { $old.Sha }
            $token = New-QueuePublicationToken $RepoRoot $parent $Owner $LeaseSeconds
            $push = Invoke-QueueGit $RepoRoot @('push', 'origin', "${token}:$Ref")
            if ($push.ExitCode -eq 0) {
                Write-Host "Publication lease acquired owner=$Owner token=$token previous=$parent"
                return $token
            }
            # Only a lease ref that moved is a lost race (another publisher won): wait and look again. A push
            # refused for any other reason (a pre-push hook, credentials) would be refused again every second.
            $now = Get-QueuePublicationToken $RepoRoot $Ref
            $moved = if ($null -eq $old) { $null -ne $now } else { $null -eq $now -or $now.Sha -ne $old.Sha }
            if (-not $moved) { throw "Publication lease push refused, not a race ($Ref did not move); retry publication of the preserved commit, without another implementation run, once the push works: $($push.Output)" }
            Write-Host "Publication lease acquisition raced: $($push.Output)"
        }
        else {
            # Said once per holder, not at every look.
            $news = $told -cne $old.Owner
            if ($news) { Write-Host "Publication lease waiting owner=$($old.Owner) expires=$($old.Expires.ToUniversalTime().ToString('o'))"; $told = $old.Owner }
            if ($news -and (Get-Command Write-QueueStep -ErrorAction SilentlyContinue)) { Write-QueueStep -Step 'waiting for the publication lease' -Detail "held by $($old.Owner) until $($old.Expires.ToString('HH:mm:ss')) UTC; at most ${WaitSeconds}s in all" }
        }
        if ([DateTime]::UtcNow -ge $until) { break }
        Start-Sleep -Seconds 5
    } while ($true)
    throw "Publication lease wait exhausted (${WaitSeconds}s); retry publication of the preserved commit, without another implementation run."
}

function Get-QueuePublicationJournalPath {
    param([string]$RepoRoot)
    return (Invoke-QueueGitChecked $RepoRoot @('rev-parse', '--path-format=absolute', '--git-path', 'queue-publication.json'))
}

function Save-QueuePublicationCandidate {
    param([string]$RepoRoot, [string]$RecoveryBranch, [string]$Branch)
    $sha = Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD')
    # A preserved-work branch may already be named like the folder this candidate goes in.
    $ref = Get-QueueFreeBranchName -RepoRoot $RepoRoot -Name "$RecoveryBranch/$sha" -SameAs $sha
    # Journal first: even interruption between ref creation and remote push can be recovered.
    Write-QueueJson -Path (Get-QueuePublicationJournalPath $RepoRoot) -Value @{
        recovery = $ref; sha = $sha; branch = $Branch; recorded_utc = [DateTime]::UtcNow.ToString('o')
    }
    $null = Invoke-QueueGitChecked $RepoRoot @('update-ref', "refs/heads/$ref", $sha)
    $null = Invoke-QueueGitChecked $RepoRoot @('push', 'origin', "refs/heads/${ref}:refs/heads/$ref")
    Write-Host "Publication candidate preserved ref=$ref sha=$sha target=$Branch"
    return $ref
}

function Merge-QueuePublicationBase {
    <# Merges Upstream into the candidate. Returns the GeneratedPaths whose conflict it settled: when
       EVERY conflicted file is a generated artifact (the map-proof artifact), it takes upstream's copy
       only so the merge can complete, and the caller must regenerate it on the merged inputs before
       anything is verified or published (Publish-QueueBranch -Prepare). Any other conflict throws. #>
    param([string]$RepoRoot, [string]$Upstream, [string[]]$GeneratedPaths = @())
    if ((Invoke-QueueGit $RepoRoot @('merge-base', '--is-ancestor', $Upstream, 'HEAD')).ExitCode -eq 0) { return @() }
    $before = Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD')
    $merge = Invoke-QueueGit $RepoRoot @('merge', '--no-commit', '--no-ff', $Upstream)
    $settled = @()
    try {
        if ($merge.ExitCode -ne 0) {
            $files = @((Invoke-QueueGitChecked $RepoRoot @('diff', '--name-only', '--diff-filter=U')) -split '[\r\n]+' | Where-Object { $_ })
            $generated = @($files | Where-Object { @($GeneratedPaths).Count -gt 0 -and (Test-QueuePathUnder -Path $_ -Prefixes $GeneratedPaths) })
            if ($files.Count -gt 0 -and $generated.Count -eq $files.Count) {
                foreach ($file in $files) {
                    $null = Invoke-QueueGitChecked $RepoRoot @('checkout', '--theirs', '--', $file)
                    $null = Invoke-QueueGitChecked $RepoRoot @('add', '--', $file)
                }
                $settled = $files
                Write-Host "Generated artifact conflict ($($files -join ', ')): upstream's copy is taken only to finish the merge; it is regenerated on the merged inputs before verification."
            }
            elseif ($files.Count -eq 0 -or (Resolve-QueueGeneratedConflict -RepoRoot $RepoRoot -Before $before -Upstream $Upstream -Files $files) -ne $true -or
                (Invoke-QueueGitChecked $RepoRoot @('diff', '--name-only', '--diff-filter=U'))) {
                throw "Semantic publication conflict; review required. Files: $($files -join ', '). $($merge.Output)"
            }
        }
        try { Assert-QueueStagedWhitespace $RepoRoot }
        catch {
            if (-not (Test-QueueStagedWhitespaceError $_)) { throw }
            # The task's own files: a source failure for a worker, never a transport one.
            throw (New-QueuePublicationGateError -Gate 'Staged whitespace check' -Upstream $Upstream -Candidate $before `
                    -Outcome (New-QueueGateOutcome -Name 'Staged whitespace check' -Kind 'failed' -Detail $_.Exception.Message))
        }
        Assert-QueueStagedLfsPointers $RepoRoot
        $null = Invoke-QueueGitChecked $RepoRoot @('commit', '--no-edit')
    }
    catch {
        $null = Invoke-QueueGit $RepoRoot @('merge', '--abort')
        throw
    }
    return $settled
}

function Get-QueueTaskDeniedPaths {
    <# The current task's denied paths (Use-QueueTaskScope, AgentQueue.Binding.ps1); none when that is not loaded. #>
    if (-not (Test-Path -LiteralPath 'variable:script:QueueTaskDeniedPaths')) { return @() }
    return @(@($script:QueueTaskDeniedPaths) | Where-Object { $_ })
}

function Test-QueueTaskScopeLimited {
    <# True when the current task's publication scope limits anything (Use-QueueTaskScope). #>
    return (@($script:QueueProject.AllowedPaths).Count -gt 0 -or @(Get-QueueTaskDeniedPaths).Count -gt 0)
}

function Get-QueueForbiddenPaths {
    <# Paths outside Project.AllowedPaths (empty = no limit), and paths the task may never change (an automatic
       repair's protected paths, Use-QueueTaskScope). An unreadable change is refused whole. #>
    param([AllowNull()][string[]]$Paths)
    $allowed = @($script:QueueProject.AllowedPaths)
    $denied = @(Get-QueueTaskDeniedPaths)
    if ($allowed.Count -eq 0 -and $denied.Count -eq 0) { return @() }
    return @($Paths | Where-Object { $_ -and (($allowed.Count -gt 0 -and -not (Test-QueuePathUnder -Path $_ -Prefixes $allowed)) -or
                ($denied.Count -gt 0 -and (Test-QueueDeniedPath -Path $_ -Denied $denied))) })
}

function Publish-QueueBranch {
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Branch,
        [int]$Attempts = 3, [string]$RecoveryBranch = '', [Parameter(Mandatory)][scriptblock]$Verify,
        [int]$WaitSeconds = 1800, [int]$LeaseSeconds = 2700, [string]$VerifiedSha = '',
        [scriptblock]$Prepare = $null, [string[]]$GeneratedPaths = @(), [switch]$AlwaysVerify,
        # The issue authorizes security maintenance (Test-QueueSecurityMaintenance). Without it, a candidate that changes
        # the queue's protected security policy is refused before any verifier, preparation or push (AgentQueue.Security.ps1),
        # whatever gates, run_tests or AllowedPaths say.
        [bool]$SecurityMaintenance = $false)
    # AlwaysVerify runs the verifier even on the commit that is already VerifiedSha (a plain fast-forward of the
    # task's commits): the project's checks judge every publishable commit, whatever run_tests said.
    # Prepare (optional) runs on every integrated candidate before it is verified, given the upstream
    # and the generated paths whose merge conflict was settled with upstream's copy. It may regenerate
    # an artifact and must COMMIT what it changes (the map proof), so the candidate is preserved
    # and verified exactly as it will be published. Without Prepare a generated-file conflict is an
    # ordinary conflict: it is never resolved blindly. Its slow work (a 30-minute recorder run) happens
    # in a pass BEFORE the lease, on the candidate merged with the upstream of that moment, so other
    # slots are not kept from publishing; under the lease it reruns only if upstream moved the
    # artifact's inputs in the meantime.
    $owner = [guid]::NewGuid().ToString('N')
    $securityGuard = {
        param([string]$Upstream)
        $security = Get-QueueSecurityPolicyOutcome -RepoRoot $RepoRoot -Base $Upstream -Head 'HEAD' -Authorized $SecurityMaintenance
        if ($null -ne $security) { throw (New-QueuePublicationGateError -Gate 'Security policy' -Outcome $security -Upstream $Upstream -Candidate (Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD'))) }
    }
    if (-not $RecoveryBranch) { $RecoveryBranch = "agent-recovery/publication/$owner" }
    $recovery = ''; $token = ''; $leaseRef = "refs/heads/agent-publication/$Branch"
    try {
        if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw (Get-QueueDirtyTreeMessage $RepoRoot 'Publication requires a clean, committed tree.') }
        $recovery = Save-QueuePublicationCandidate $RepoRoot $RecoveryBranch $Branch
        if ($null -ne $Prepare) {
            $early = Invoke-QueueIsolatedFetch $RepoRoot "refs/heads/$Branch"
            $settled = @(Merge-QueuePublicationBase $RepoRoot $early $GeneratedPaths)
            & $securityGuard $early
            $null = & $Prepare $early $settled
            if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw (Get-QueueDirtyTreeMessage $RepoRoot 'Publication preparation left uncommitted changes.') }
            $recovery = Save-QueuePublicationCandidate $RepoRoot $RecoveryBranch $Branch
        }
        # A plain fast-forward of an already gated commit is verified (its project checks) BEFORE the lease, against the
        # fetched upstream: the slow check does not hold other slots from publishing, and under the lease the same
        # verification normally hits the gate pass cache (the same upstream and tree). If upstream moved meanwhile, the
        # in-lease verification below runs for real.
        if ($AlwaysVerify) {
            $preUpstream = Invoke-QueueIsolatedFetch $RepoRoot "refs/heads/$Branch"
            if ((Invoke-QueueGit $RepoRoot @('merge-base', '--is-ancestor', $preUpstream, 'HEAD')).ExitCode -eq 0) {
                & $securityGuard $preUpstream
                & $Verify $preUpstream (Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD'))
                if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw (Get-QueueDirtyTreeMessage $RepoRoot 'Publication verification changed the committed tree.') }
            }
        }
        $token = Enter-QueuePublicationLease $RepoRoot $leaseRef $owner $WaitSeconds $LeaseSeconds
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            $upstream = Invoke-QueueIsolatedFetch $RepoRoot "refs/heads/$Branch"
            $before = Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD')
            $settled = @(Merge-QueuePublicationBase $RepoRoot $upstream $(if ($null -ne $Prepare) { $GeneratedPaths } else { @() }))
            # The task's contribution on the upstream it lands on, before anything of it runs or is pushed.
            & $securityGuard $upstream
            if ($null -ne $Prepare) {
                $null = & $Prepare $upstream $settled
                if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw (Get-QueueDirtyTreeMessage $RepoRoot 'Publication preparation left uncommitted changes.') }
            }
            $forbidden = @(Get-QueueForbiddenPaths -Paths @(if (Test-QueueTaskScopeLimited) { Get-QueueChangedPaths -RepoRoot $RepoRoot -Base $upstream -Head 'HEAD' }))
            if ($forbidden.Count -gt 0) { throw "Publication refused: paths outside this project's allowed scope: $($forbidden -join ', ')" }
            $sha = Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD')
            $recovery = Save-QueuePublicationCandidate $RepoRoot $RecoveryBranch $Branch
            if ($sha -ne $before -and $null -eq $Verify) { throw 'Integrated tree needs host verification; no verifier supplied.' }
            if ($sha -ne $VerifiedSha -or $AlwaysVerify) {
                & $Verify $upstream $sha
                # The verifier's leftovers stay in place for inspection; they are named, never discarded.
                if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw (Get-QueueDirtyTreeMessage $RepoRoot 'Publication verification changed the committed tree.') }
                $VerifiedSha = $sha
            }
            # A sibling release commit fences expired holders. Atomic push makes it impossible
            # to update the target if another holder has advanced the lease in the meantime.
            $release = New-QueuePublicationToken $RepoRoot $token $owner -1
            # If the answer is lost, the target alone proves the atomic push landed: the next publisher may already
            # have moved the lease. With nothing new for the target, only the release commit can prove it.
            $proof = if ($sha -ne $upstream) { @{ "refs/heads/$Branch" = $sha } } else { @{ $leaseRef = $release } }
            $push = Invoke-QueueGit $RepoRoot @('push', '--atomic', 'origin', "HEAD:refs/heads/$Branch", "${release}:$leaseRef") -Expect $proof
            if ($push.ExitCode -eq 0) {
                $token = ''
                Remove-Item -LiteralPath (Get-QueuePublicationJournalPath $RepoRoot)
                Remove-QueueObsoleteRecoveryBranches -RepoRoot $RepoRoot -PublishedPrefix $RecoveryBranch -PublishedSha $sha
                return @{ Ok = $true; Reason = ''; Conflict = $false; Sha = $sha; Recovery = ''; GateFailure = $null }
            }
            Write-Host "Publication attempt=$attempt rejected: $($push.Output)"
            $current = Get-QueuePublicationToken $RepoRoot $leaseRef
            if ($null -eq $current -or $current.Sha -ne $token) { throw 'Publication lease lost; preserved candidate must be retried by the host.' }
        }
        throw "Publication exhausted $Attempts attempts; preserved candidate can be retried without another model run."
    }
    catch {
        $reason = $_.Exception.Message
        # A verifier gate failure (New-QueuePublicationGateError) keeps its kind and class for the
        # host; its output is not read for conflict words (a test log may say "conflict").
        $gateFailure = $null
        if ([string]$_.FullyQualifiedErrorId -like 'QueuePublicationGateFailure*') { $gateFailure = $_.TargetObject }
        # Read the journal too: a recovery push may fail after local preservation succeeded.
        $journal = Read-QueueJson -Path (Get-QueuePublicationJournalPath $RepoRoot)
        if ($null -ne $journal) { $recovery = [string]$journal.recovery }
        # A dirty-tree message's file list is not read for conflict words either (a path may say "conflict").
        $classified = $reason
        $listAt = $reason.IndexOf($script:QueueDirtyTreeListMarker)
        if ($listAt -ge 0) { $classified = $reason.Substring(0, $listAt) }
        return @{ Ok = $false; Reason = $reason; Conflict = ($null -eq $gateFailure -and $classified -match 'conflict|preimage|Nondeterministic'); Recovery = $recovery; GateFailure = $gateFailure }
    }
    finally {
        if ($token) {
            try {
                $release = New-QueuePublicationToken $RepoRoot $token $owner -1
                $result = Invoke-QueueGit $RepoRoot @('push', 'origin', "${release}:$leaseRef")
                Write-Host "Publication lease release owner=$owner exit=$($result.ExitCode) (a stale holder cannot release its successor)"
            }
            catch { Write-Warning "Lease expires automatically; release failed: $($_.Exception.Message)" }
        }
    }
}
