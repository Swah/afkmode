Set-StrictMode -Version Latest

# Optional repository binding, worker denied paths and gate command refusals. Any project can
# opt in through its configuration:
#   Repository        'owner/name': every entry point refuses another repository, a checkout whose
#                     origin is not that repository, a RepoRoot that is not the work tree root, and
#                     tasks whose target_branch is not DefaultBranch (which then must be set), except an
#                     exact entry of AllowedTargetBranches and a visual experiment's own isolated branch
#                     (Get-QueueExperimentTargetProblem). Without it the queue keeps the unbound behaviour
#                     (the repository comes from -Repository or the checkout's origin; any target_branch
#                     is admitted).
#   AllowedTargetBranches  exact branch names (no patterns) a bound queue may also publish ordinary tasks
#                     to, closing them as usual. Read from the resolved host settings only, never from a
#                     task's worktree; the queue's own namespaces are refused (Get-QueueTargetBranchProblem).
#   AllowAnyTargetBranch  true: a bound queue also admits any other existing branch of its repository
#                     (Get-QueueAnyTargetBranchVerdict): a plain, unambiguous name that exists on origin now,
#                     whose live owner (a publication lease, another issue's recovery) does not conflict. Same
#                     source as above; the repository binding, the claim checks and the publication fence stay.
#   WorkerDeniedPaths paths the worker guard hook refuses ('~' = user profile, '{checkout}' = the
#                     host checkout); read from the host checkout, never from a worker's worktree.
#   Project.RefusedGateCommands  regex on each gate's program and argument file names; a match is
#                     refused before any process starts.

function ConvertTo-QueueRepositoryName {
    <# owner/name from a GitHub remote URL (https, ssh or scp form), or '' for anything else. #>
    param([AllowEmptyString()][string]$Url)
    $m = [regex]::Match(([string]$Url).Trim(), '^(?:https://(?:[^@/]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)([^/\s]+)/([^/\s]+?)(?:\.git)?/?$', 'IgnoreCase')
    if (-not $m.Success) { return '' }
    return ('{0}/{1}' -f $m.Groups[1].Value, $m.Groups[2].Value)
}

function Test-QueueRepoBound {
    <# True when the configuration binds the queue to one repository. #>
    param($Config)
    return ($Config -is [System.Collections.IDictionary] -and $Config.Contains('Repository') -and -not [string]::IsNullOrWhiteSpace([string]$Config['Repository']))
}

function Get-QueueBoundRepository {
    <# The repository this checkout's queue is bound to. Fails closed when the binding is malformed. #>
    param([Parameter(Mandatory)]$Config)
    $bound = ''
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('Repository')) { $bound = [string]$Config['Repository'] }
    if ($bound -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') {
        throw "The queue configuration must bind one repository (Repository = 'owner/name' in the queue settings); refusing to guess."
    }
    return $bound
}

function Get-QueueBoundBranch {
    <# The one branch a bound queue may publish to. Fails closed when the configuration names none. #>
    param([Parameter(Mandatory)]$Config)
    $branch = ''
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('DefaultBranch')) { $branch = [string]$Config['DefaultBranch'] }
    if (-not $branch) { throw "A bound queue must name one branch (DefaultBranch = 'main'); refusing to use whatever is checked out." }
    return $branch
}

function Assert-QueueRepoBinding {
    <# For a bound queue: the requested repository, the configured one and the checkout's origin must all
       be the same repository, and the checkout must be the root of its own git work tree. Any mismatch
       throws. Only the self-tests' GitHub fixture (AGENT_QUEUE_FAKE_GITHUB) may use a local bare remote
       as origin. An unbound queue passes unchanged. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$RepoRoot)
    if (-not (Test-QueueRepoBound -Config $Config)) { return $Repository }
    $bound = Get-QueueBoundRepository -Config $Config
    if (-not [string]::Equals($Repository, $bound, [StringComparison]::OrdinalIgnoreCase)) {
        throw "This queue is bound to $bound; refusing to act on $Repository. Run that repository's queue from its own checkout."
    }
    $null = Get-QueueBoundBranch -Config $Config
    $top = Invoke-Native -File 'git' -Arguments @('-C', $RepoRoot, 'rev-parse', '--show-toplevel')
    if ($top.ExitCode -ne 0) { throw "Not a git checkout: $RepoRoot" }
    $normalize = { param($p) [IO.Path]::GetFullPath(([string]$p).Trim().Replace('/', '\')).TrimEnd('\') }
    if (-not [string]::Equals((& $normalize $top.Output), (& $normalize $RepoRoot), [StringComparison]::OrdinalIgnoreCase)) {
        throw "The queue must run from the root of the $bound checkout, not from $RepoRoot (work tree root: $($top.Output))."
    }
    # The configured URL as written: `git remote get-url` applies url.<base>.insteadOf, which only
    # redirects transport (a mirror, an SSH host alias, the self-tests' local bare remote) and does not
    # say which repository the checkout is.
    $origin = Invoke-Native -File 'git' -Arguments @('-C', $RepoRoot, 'config', '--get', 'remote.origin.url')
    if ($origin.ExitCode -ne 0) { throw "The $bound checkout has no origin remote." }
    $remote = ConvertTo-QueueRepositoryName -Url $origin.Output
    if (-not $remote -and (Get-QueueFakeGitHubRoot)) { return $bound }
    if (-not [string]::Equals($remote, $bound, [StringComparison]::OrdinalIgnoreCase)) {
        throw "This checkout's origin is '$($origin.Output)', not $bound; refusing to run the $bound queue from it."
    }
    return $bound
}

function Get-QueueAllowedTargetBranchList {
    <# The owner's exact allowlist of extra branches a bound queue may publish ordinary tasks to
       (AllowedTargetBranches in the resolved queue settings), split into the usable entries and the refused
       ones with why. An entry is one exact branch name: no wildcard, no pattern, nothing in the queue's own
       recovery, publication or task namespaces, no HEAD. Pure. #>
    param($Config)
    $valid = New-Object System.Collections.Generic.List[string]
    $refused = New-Object System.Collections.Generic.List[string]
    $raw = @()
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('AllowedTargetBranches') -and $null -ne $Config['AllowedTargetBranches']) {
        $raw = @($Config['AllowedTargetBranches'])
    }
    foreach ($entry in $raw) {
        if ($entry -isnot [string]) { $refused.Add("'$entry' is not a branch name (a string)"); continue }
        $name = $entry.Trim()
        if (-not $name) { continue }
        $why = Get-QueueAllowedTargetBranchEntryProblem -Name $name
        if ($why) { $refused.Add("'$name' $why") } elseif (-not $valid.Contains($name)) { $valid.Add($name) }
    }
    return [pscustomobject]@{ Branches = @($valid.ToArray()); Refused = @($refused.ToArray()) }
}

function Get-QueueAllowedTargetBranchEntryProblem {
    <# '' when Name may stand in AllowedTargetBranches, else why not. Pure. #>
    param([AllowEmptyString()][string]$Name)
    if ($Name -match '[*?\[\]{}\\^~:\s]') { return 'is refused: only exact branch names are allowed, no wildcard or pattern' }
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Name -match '\.\.|//|/$|/\.|\.lock(?:/|$)|\.$') { return 'is refused: not a plain branch name' }
    if ([string]::Equals($Name, 'HEAD', [StringComparison]::OrdinalIgnoreCase)) { return 'is refused: HEAD is not a branch' }
    foreach ($prefix in @($script:QueueExperimentReservedPrefixes)) {
        if ($Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return "is refused: '$prefix' is the queue's own namespace" }
    }
    return ''
}

function Test-QueueAnyTargetBranchEnabled {
    <# True when a bound queue admits any existing ordinary branch of its repository as a task target
       (AllowAnyTargetBranch: true in the resolved host settings: engine defaults, then profile, project,
       machine and local layers, read when the watcher starts; never a task's worktree or an issue). Only an
       explicit boolean true, or the string 'true', opts in. An unbound queue already admits any target. #>
    param($Config)
    if (-not (Test-QueueRepoBound -Config $Config)) { return $false }
    if (-not ($Config -is [System.Collections.IDictionary] -and $Config.Contains('AllowAnyTargetBranch'))) { return $false }
    $value = $Config['AllowAnyTargetBranch']
    if ($value -is [bool]) { return $value }
    return ($value -is [string] -and [string]::Equals($value.Trim(), 'true', [StringComparison]::OrdinalIgnoreCase))
}

function Get-QueueAnyTargetBranchSettingProblem {
    <# '' when AllowAnyTargetBranch is unset, a boolean or 'true'/'false', else why it is ignored (off). Pure. #>
    param($Config)
    if (-not ($Config -is [System.Collections.IDictionary] -and $Config.Contains('AllowAnyTargetBranch'))) { return '' }
    $value = $Config['AllowAnyTargetBranch']
    if ($null -eq $value -or $value -is [bool]) { return '' }
    if ($value -is [string] -and @('true', 'false') -contains $value.Trim().ToLowerInvariant()) { return '' }
    return "AllowAnyTargetBranch is '$value', not true or false; it is treated as false (exact AllowedTargetBranches only)"
}

function Get-QueueTargetBranchNameProblem {
    <# '' when Name is one plain, unambiguous branch name a task may target, else why not. Refused: anything
       that is not a plain name (wildcards, revision syntax such as ^ ~ : @{ .., spaces, a leading dash or
       dot, a .lock component), HEAD, a name that git could read as another kind of ref ('refs/', 'heads/',
       'tags/', 'remotes/' or 'origin/' first) and a name that looks like a commit ID (7 to 64 hex digits).
       Nothing here is about the queue's own namespaces: those are judged by who owns the ref now
       (Get-QueueTargetRefOwnerVerdict). Pure. #>
    param([AllowEmptyString()][string]$Name)
    if ($Name -match '[*?\[\]{}\\^~:\s@]') { return 'is not a branch name: wildcards, patterns and revision syntax are not allowed' }
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Name -match '\.\.|//|/$|/\.|\.lock(?:/|$)|\.$') { return 'is not a plain branch name' }
    if ([string]::Equals($Name, 'HEAD', [StringComparison]::OrdinalIgnoreCase)) { return 'is HEAD, not a branch' }
    $first = ($Name -split '/', 2)[0]
    if (@('refs', 'heads', 'tags', 'remotes', 'origin') -contains $first.ToLowerInvariant()) { return "is ambiguous: '$first/' names another kind of ref (write the branch's short name)" }
    if ($Name -match '^[0-9A-Fa-f]{7,64}$') { return 'looks like a commit ID, not a branch name' }
    return ''
}

# The remote's branches and tags, read with one `git ls-remote` and kept for a minute, so listing every
# ready task costs one call. A claim and the publication fence read it afresh (-Fresh).
$script:QueueRemoteRefSnapshots = @{}
# Issue state of the owner of an agent-recovery/<n>/ ref, and the running tasks' targets, kept as briefly.
$script:QueueRefOwnerCache = @{}

function Get-QueueRemoteRefSnapshot {
    <# Heads and Tags (ordinal sets of short names) on origin of RepoRoot (default: the project checkout),
       or Error when origin could not be read. #>
    param([string]$RepoRoot = '', [switch]$Fresh, [int]$MaxAgeSeconds = 60)
    if (-not $RepoRoot) { $RepoRoot = Get-QueueRepoRoot }
    $key = ([string]$RepoRoot).ToLowerInvariant()
    $cached = $script:QueueRemoteRefSnapshots[$key]
    if (-not $Fresh -and $null -ne $cached -and ((Get-Date) - $cached.At).TotalSeconds -lt $MaxAgeSeconds) { return $cached }
    $heads = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $tags = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $listed = Invoke-Native -File 'git' -Arguments @('-C', $RepoRoot, 'ls-remote', '--heads', '--tags', 'origin')
    $snapshot = [pscustomobject]@{ At = (Get-Date); Heads = $heads; Tags = $tags; Error = '' }
    if ($listed.ExitCode -ne 0) { $snapshot.Error = ([string]$listed.Output).Trim() }
    else {
        foreach ($line in (([string]$listed.Output) -split "`r?`n")) {
            if ($line -match '^[0-9a-f]{40,64}\s+refs/heads/(.+)$') { $null = $heads.Add($Matches[1]) }
            elseif ($line -match '^[0-9a-f]{40,64}\s+refs/tags/(.+?)(?:\^\{\})?$') { $null = $tags.Add($Matches[1]) }
        }
    }
    $script:QueueRemoteRefSnapshots[$key] = $snapshot
    return $snapshot
}

function Get-QueueRefOwnerCached {
    <# Value of Producer for Key, kept MaxAgeSeconds (always recomputed with -Fresh). #>
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][scriptblock]$Producer, [switch]$Fresh, [int]$MaxAgeSeconds = 60)
    $cached = $script:QueueRefOwnerCache[$Key]
    if (-not $Fresh -and $null -ne $cached -and ((Get-Date) - $cached.At).TotalSeconds -lt $MaxAgeSeconds) { return $cached.Value }
    $value = & $Producer
    $script:QueueRefOwnerCache[$Key] = [pscustomobject]@{ At = (Get-Date); Value = $value }
    return $value
}

function Get-QueueRecoveryRefOwner {
    <# The issue that owns an agent-recovery/<n>/... ref (n), or 0 for any other name. Pure. #>
    param([AllowEmptyString()][string]$Name)
    if ($Name -match '^agent-recovery/(\d+)/.') { return [int]$Matches[1] }
    return 0
}

function Get-QueueTargetRefOwnerVerdict {
    <# Who else writes or removes the existing branch Target while this task would publish to it, judged by
       what the host does with it now, not by its name:
         agent-publication/<b>   the publication lease (append-only fencing log) of branch <b>: every
                                 publication to <b>, by any watcher, writes it, and a commit that is not a
                                 lease token makes every later publication to <b> stop. Never a target.
         agent-recovery/<n>/...  issue #n's preserved work: #n's next claim restores the ref its newest
                                 preserved marker names, and the host removes all of #n's recovery refs when
                                 #n closes. Admitted only when it is the ref #n restores and #n is open and not
                                 running (deferred while it runs); never this task's own refs.
       Any other existing branch has no live owner here: publications to it already take its lease.
       Returns Problem ('' = admitted) and Defer (true when it clears by itself). #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Target, [int]$IssueNumber = 0, [switch]$Fresh)
    $ok = [pscustomobject]@{ Problem = ''; Defer = $false }
    if ($Target -match '^agent-publication/(.+)$') {
        return [pscustomobject]@{ Defer = $false
            Problem = "target_branch '$Target' is the publication lease of '$($Matches[1])' (the fencing log every publication to that branch takes); work pushed there would stop all later publications to '$($Matches[1])'. Owner action: set target_branch to '$($Matches[1])' or another branch" }
    }
    $owner = Get-QueueRecoveryRefOwner -Name $Target
    if ($owner -le 0) { return $ok }
    if ($IssueNumber -gt 0 -and $owner -eq $IssueNumber) {
        return [pscustomobject]@{ Defer = $false
            Problem = "target_branch '$Target' is this task's own recovery ref, which the host removes when this task closes, so its published work would be lost. Owner action: set target_branch to the branch this work should land on" }
    }
    $state = $null
    try {
        $repository = Get-QueueBoundRepository -Config $Config
        $state = Get-QueueRefOwnerCached -Key "issue:$owner" -Fresh:$Fresh -Producer {
            $i = Get-QueueIssue -Repository $repository -Number $owner
            [pscustomobject]@{ Open = ([string]$i.state -eq 'OPEN'); Running = (@(Get-LabelNames -Issue $i) -contains 'agent:running'); Restores = (Get-QueuePreservedBranch -Issue $i) }
        }
    }
    catch {
        return [pscustomobject]@{ Defer = $true; Problem = "target_branch '$Target' belongs to #${owner}'s recovery, and #$owner could not be read ($($_.Exception.Message)); retried later" }
    }
    if (-not $state.Open) {
        return [pscustomobject]@{ Defer = $false
            Problem = "target_branch '$Target' is a recovery ref of #$owner, which is closed: the host removes a closed issue's recovery refs, so work published there would be lost. Owner action: set target_branch to a branch that outlives #$owner (the task may still read '$Target')" }
    }
    if ($state.Running) {
        return [pscustomobject]@{ Defer = $true; Problem = "deferred: target_branch '$Target' is a recovery ref of #$owner, which is running now and owns it; claimed once #$owner stops running" }
    }
    if (-not [string]::Equals([string]$state.Restores, $Target, [StringComparison]::Ordinal)) {
        $restores = if ($state.Restores) { "restores '$($state.Restores)'" } else { 'restores no preserved work' }
        return [pscustomobject]@{ Defer = $false
            Problem = "target_branch '$Target' is a recovery ref of #$owner, but #$owner's next claim $restores, and the host removes all of #$owner's recovery refs when it closes, so work published there would be lost. Owner action: target $(if ($state.Restores) { "'$($state.Restores)'" } else { 'another branch' }) instead" }
    }
    return $ok
}

function Get-QueueRecoveryTargetHolder {
    <# A running trusted task (number and target) that publishes to one of IssueNumber's recovery refs, or
       $null. While it runs, #IssueNumber is not claimed: its claim would restore that ref, and its close would
       remove it, under the running task. Only for a queue with AllowAnyTargetBranch. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][int]$IssueNumber, [switch]$Fresh)
    if ($IssueNumber -le 0 -or -not (Test-QueueAnyTargetBranchEnabled -Config $Config)) { return $null }
    $repository = Get-QueueBoundRepository -Config $Config
    $holders = Get-QueueRefOwnerCached -Key 'running-recovery-targets' -Fresh:$Fresh -Producer {
        $map = @{}
        $trusted = @(Get-QueueTrustedLogins -Repository $repository -Config $Config)
        foreach ($i in @(Get-QueueIssueSummaries -Repository $repository -Label 'agent:running')) {
            if ($trusted -notcontains [string]$i.author.login) { continue }
            $t = Get-MetadataValue -Body ([string]$i.body) -Name 'target_branch'
            $n = Get-QueueRecoveryRefOwner -Name $t
            if ($n -gt 0 -and $n -ne [int]$i.number -and -not $map.ContainsKey([string]$n)) { $map[[string]$n] = [pscustomobject]@{ Number = [int]$i.number; Target = $t } }
        }
        $map
    }
    if ($holders.ContainsKey([string]$IssueNumber)) { return $holders[[string]$IssueNumber] }
    return $null
}

function Get-QueueAnyTargetBranchVerdict {
    <# AllowAnyTargetBranch: '' Problem when Target is a plain, unambiguous name of a branch that exists on
       origin now (never created by the queue) and no live owner conflicts (Get-QueueTargetRefOwnerVerdict).
       Defer is true when the refusal clears by itself (origin unreadable, an owner running). #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Target, [int]$IssueNumber = 0, [string]$RepoRoot = '', [switch]$Fresh)
    $nameWhy = Get-QueueTargetBranchNameProblem -Name $Target
    if ($nameWhy) { return [pscustomobject]@{ Defer = $false; Problem = "target_branch '$Target' $nameWhy. Owner action: set target_branch to the exact name of an existing branch" } }
    $remote = Get-QueueRemoteRefSnapshot -RepoRoot $RepoRoot -Fresh:$Fresh
    if ($remote.Error) { return [pscustomobject]@{ Defer = $true; Problem = "target_branch '$Target' could not be checked: origin's branches could not be listed ($($remote.Error)); retried later" } }
    $isHead = $remote.Heads.Contains($Target)
    $isTag = $remote.Tags.Contains($Target)
    if ($isHead -and $isTag) { return [pscustomobject]@{ Defer = $false; Problem = "target_branch '$Target' is ambiguous: origin has both a branch and a tag of that name. Owner action: rename one of them or target another branch" } }
    if ($isTag) { return [pscustomobject]@{ Defer = $false; Problem = "target_branch '$Target' is a tag on origin, not a branch; the queue publishes only to branches. Owner action: set target_branch to a branch" } }
    if (-not $isHead) {
        $near = @($remote.Heads | Where-Object { [string]::Equals($_, $Target, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
        return [pscustomobject]@{ Defer = $false
            Problem = ("target_branch '$Target' does not exist on origin, and the queue never creates a branch" +
                $(if ($near.Count) { " (origin has '$($near[0])'; names are compared exactly)" } else { '' }) +
                ". Owner action: push the branch first (git push origin <start>:refs/heads/$Target); the task is claimable at the next poll") }
    }
    return (Get-QueueTargetRefOwnerVerdict -Config $Config -Target $Target -IssueNumber $IssueNumber -Fresh:$Fresh)
}

function Get-QueueTargetBranchVerdict {
    <# Whether a bound queue may publish this task to Target: Problem ('' = admitted, else an actionable reason
       naming the target, the bound branch and the owner setting) and Defer (the reason clears by itself, so a
       claim waits briefly instead of an hour). Admitted, in this order: an empty target (the bound branch), the
       bound branch (DefaultBranch), an exact entry of the owner's AllowedTargetBranches, a visual experiment
       (requires_human_test_after: true, given -Body) for its own isolated branch (the experiment rule refuses
       the default branch and the queue's namespaces), and, only with AllowAnyTargetBranch: true, any other
       existing branch of the bound repository (Get-QueueAnyTargetBranchVerdict). An unbound queue admits any
       target. Completion is decided elsewhere (AgentQueue.Completion.ps1): an admitted branch does not make a
       task an experiment, and an experiment still waits for the owner. IssueNumber is the task's own number
       (its own recovery refs are never a target); RepoRoot is the checkout whose origin is listed. #>
    param([Parameter(Mandatory)]$Config, [AllowEmptyString()][string]$Target = '', [AllowEmptyString()][string]$Body = '',
        [int]$IssueNumber = 0, [string]$RepoRoot = '', [switch]$Fresh)
    $ok = [pscustomobject]@{ Problem = ''; Defer = $false }
    if (-not $Target -or -not (Test-QueueRepoBound -Config $Config)) { return $ok }
    $bound = Get-QueueBoundBranch -Config $Config
    if ([string]::Equals($Target, $bound, [StringComparison]::Ordinal)) { return $ok }
    $allowed = Get-QueueAllowedTargetBranchList -Config $Config
    if ($allowed.Branches -ccontains $Target) { return $ok }
    $experiment = $Body -and (Test-QueueRequiresHumanValidation -Body $Body)
    if ($experiment -and [string]::Equals($Target, (Get-MetadataValue -Body $Body -Name 'target_branch'), [StringComparison]::Ordinal)) {
        $why = Get-QueueExperimentTargetProblem -Body $Body -Config $Config
        if (-not $why) { return $ok }
        return [pscustomobject]@{ Defer = $false; Problem = "target_branch '$Target' is refused for this experiment: $why" }
    }
    if (Test-QueueAnyTargetBranchEnabled -Config $Config) {
        return (Get-QueueAnyTargetBranchVerdict -Config $Config -Target $Target -IssueNumber $IssueNumber -RepoRoot $RepoRoot -Fresh:$Fresh)
    }
    $text = "target_branch '$Target' is not admitted: this queue is bound to '$bound' (DefaultBranch) and '$Target' is not in AllowedTargetBranches"
    $near = @($allowed.Branches | Where-Object { [string]::Equals($_, $Target, [StringComparison]::OrdinalIgnoreCase) })
    if ($near.Count) { $text += " (it lists '$($near[0])'; names are compared exactly)" }
    $entryWhy = Get-QueueAllowedTargetBranchEntryProblem -Name $Target
    if ($entryWhy) { return [pscustomobject]@{ Defer = $false; Problem = "$text, and it cannot be: '$Target' $entryWhy. Owner action: set target_branch to '$bound' or to a branch of its own" } }
    return [pscustomobject]@{ Defer = $false
        Problem = "$text. Owner action: add '$Target' to queue.AllowedTargetBranches in this project's settings (.afkmode/config.yml or your profile), or set queue.AllowAnyTargetBranch: true to admit every existing branch, and restart the watcher; or set target_branch to '$bound'" }
}

function Get-QueueTargetBranchProblem {
    <# '' when a bound queue may publish this task to Target, else why not (Get-QueueTargetBranchVerdict). #>
    param([Parameter(Mandatory)]$Config, [AllowEmptyString()][string]$Target = '', [AllowEmptyString()][string]$Body = '',
        [int]$IssueNumber = 0, [string]$RepoRoot = '', [switch]$Fresh)
    return [string](Get-QueueTargetBranchVerdict -Config $Config -Target $Target -Body $Body -IssueNumber $IssueNumber -RepoRoot $RepoRoot -Fresh:$Fresh).Problem
}

function Test-QueueTargetBranchAllowed {
    <# Whether a bound queue may publish to Target (Get-QueueTargetBranchProblem says why not). #>
    param([Parameter(Mandatory)]$Config, [AllowEmptyString()][string]$Target = '', [AllowEmptyString()][string]$Body = '', [int]$IssueNumber = 0, [string]$RepoRoot = '')
    return (-not (Get-QueueTargetBranchProblem -Config $Config -Target $Target -Body $Body -IssueNumber $IssueNumber -RepoRoot $RepoRoot))
}

function Get-QueuePublishTargetProblem {
    <# The publication fence: '' when the work of the issue with Body may be pushed to Target now, else why
       not. Target must be the branch the issue declares (or, when it declares none, the bound branch), and
       that branch must still be admitted (Get-QueueTargetBranchProblem, read afresh: with AllowAnyTargetBranch
       the branch must still exist, so a branch deleted during the run is not recreated, and no live owner may
       have appeared). Run right before a push, with the issue as it is then, so an edited target or a narrowed
       setting never publishes elsewhere. IssueNumber is the publishing issue. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Target, [AllowEmptyString()][string]$Body = '',
        [int]$IssueNumber = 0, [string]$RepoRoot = '')
    $declared = Get-MetadataValue -Body $Body -Name 'target_branch'
    if ($declared -and -not [string]::Equals($Target, $declared, [StringComparison]::Ordinal)) {
        return "the work would go to '$Target', but the issue's target_branch is now '$declared'"
    }
    if (-not $declared -and (Test-QueueRepoBound -Config $Config)) {
        $bound = Get-QueueBoundBranch -Config $Config
        if (-not [string]::Equals($Target, $bound, [StringComparison]::Ordinal)) { return "the issue sets no target_branch, so its work goes only to the bound branch '$bound', not '$Target'" }
    }
    return (Get-QueueTargetBranchProblem -Config $Config -Target $Target -Body $Body -IssueNumber $IssueNumber -RepoRoot $RepoRoot -Fresh)
}

function Get-QueueWorkerDeniedPaths {
    <# WorkerDeniedPaths of the configuration, expanded: '~' is the user profile, '{checkout}' the host
       checkout. The worker guard hook (godot-launch-hook.js) refuses tool calls that name them. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Checkout)
    $entries = @()
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('WorkerDeniedPaths')) { $entries = @($Config['WorkerDeniedPaths']) }
    $userHome = [Environment]::GetFolderPath('UserProfile')
    $out = @()
    foreach ($entry in $entries) {
        $text = ([string]$entry).Trim()
        if (-not $text) { continue }
        $text = $text.Replace('{checkout}', $Checkout.TrimEnd('\', '/'))
        if ($text -eq '~' -or $text.StartsWith('~/') -or $text.StartsWith('~\')) { $text = $userHome + $text.Substring(1) }
        $out += $text.Replace('/', '\')
    }
    return @($out)
}

function Assert-QueueGateCommandAllowed {
    <# Refuses a gate whose program or argument file name matches Project.RefusedGateCommands (for example a
       queue that runs no game engine), before any process starts. No pattern: every gate is allowed. #>
    param([Parameter(Mandatory)][string]$Command, [string[]]$Arguments = @(), [string]$Pattern = $null)
    if ($null -eq $Pattern) { $Pattern = [string]$script:QueueProject.RefusedGateCommands }
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return }
    $parts = @([IO.Path]::GetFileName($Command)) + @($Arguments | ForEach-Object { [IO.Path]::GetFileName([string]$_) })
    foreach ($part in $parts) {
        if ([string]$part -match $Pattern) {
            throw "Gate refused: '$part' matches this project's refused gate commands ($Pattern)."
        }
    }
}

function Connect-QueueBoundGitHub {
    <# Connect-QueueGitHub, honouring the binding. For a bound queue a different -Repository is refused
       before any network call, an empty one means the bound repository, and the checkout itself is
       checked after the connection. Returns the repository. Pair with Restore-QueueGitHubAuth. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RepoRoot, [string]$GitHubUser = '', [string]$Repository = '',
        [switch]$Write, [switch]$Git, [switch]$NoPush)
    if (Test-QueueRepoBound -Config $Config) {
        $bound = Get-QueueBoundRepository -Config $Config
        if ($Repository -and -not [string]::Equals($Repository, $bound, [StringComparison]::OrdinalIgnoreCase)) {
            throw "This queue is bound to $bound; refusing to act on $Repository. Run that repository's queue from its own checkout."
        }
        if (-not $Repository) { $Repository = $bound }
    }
    $connected = Connect-QueueGitHub -Config $Config -GitHubUser $GitHubUser -Repository $Repository -RepoRoot $RepoRoot -Write:$Write -Git:$Git -NoPush:$NoPush
    try { $null = Assert-QueueRepoBinding -Config $Config -Repository $connected -RepoRoot $RepoRoot }
    catch { Restore-QueueGitHubAuth; throw }
    return $connected
}

$script:QueueProjectAllowedPathsBase = $null
# Paths the current task may never publish, whatever its allowed scope (an automatic repair's protected paths).
$script:QueueTaskDeniedPaths = @()

# ---- Automatic repairs (README.md, "Self-repair") ------------------------------------------------
# The host files a repair from a fixed template; the judgment model's text and the logs it quotes are
# evidence in it, never instructions. Such an issue is recognised by its metadata block, which the host
# writes first (`kind: repair` and `origin: infra`), and is bounded at every claim and publication: it may
# change only Repair.AllowedPaths, never the protected paths below. The owner lifts the bounds by changing
# `origin` (an explicit edit); nothing the model writes can.
# The queue's authorization and configuration, agent instructions, and code the host itself loads.
$script:QueueRepairProtectedPaths = @('.afkmode/', '.github/', '.agent-run/', '.agents/', '.claude/', '.codex/', '.gemini/', '.qwen/',
    'AGENTS.md', 'CLAUDE.md', 'GEMINI.md', 'QWEN.md', 'tools/queue/', 'tools/hooks/')

function Get-QueueRepairSettings {
    param($Config = $null)
    $settings = @{ Enabled = $true; MaxOpen = 2; EngineRepository = ''; EngineAutoQueue = $false; EngineIssueDetail = 'structured'; EvidenceInProject = $false; AllowedPaths = @() }
    if ($null -ne $Config) {
        $set = Get-QueueConfigValue -Config $Config -Name 'Repair' -Default @{}
        if ($set -is [System.Collections.IDictionary]) { foreach ($k in @($set.Keys)) { if ($null -ne $set[$k]) { $settings[$k] = $set[$k] } } }
    }
    return $settings
}

function Test-QueueAutomaticRepair {
    <# True for an issue body the host filed from its repair template. #>
    param([AllowEmptyString()][string]$Body)
    return ((Get-MetadataValue -Body $Body -Name 'kind') -eq 'repair' -and (Get-MetadataValue -Body $Body -Name 'origin') -eq 'infra')
}

function Get-QueueRepairBounds {
    <# What an automatic repair may change: Allowed (Repair.AllowedPaths, without the protected ones; empty =
       it cannot be bounded and is left for the owner) and Denied (the protected paths and Project.PromptFile). #>
    param($Config = $null)
    $denied = @($script:QueueRepairProtectedPaths)
    $prompt = ([string]$script:QueueProject.PromptFile).Replace('\', '/').TrimStart('/')
    if ($prompt) { $denied += $prompt }
    $allowed = @(@((Get-QueueRepairSettings -Config $Config).AllowedPaths) | ForEach-Object { ([string]$_).Replace('\', '/').Trim().TrimStart('/') } |
            Where-Object { $_ -and $_ -notmatch '(^|/)\.\.(/|$)' -and $_ -notmatch '^[A-Za-z]:' -and -not (Test-QueueDeniedPath -Path $_ -Denied $denied) })
    return [pscustomobject]@{ Allowed = @($allowed); Denied = @($denied) }
}

function Test-QueueDeniedPath {
    <# Path matches a denied entry: by prefix, and an entry of one segment (`.claude/`, `AGENTS.md`) also as any
       folder or file name deeper in the tree, where agents read it as well. Case-insensitive. #>
    param([string]$Path, [string[]]$Denied = @())
    $p = ([string]$Path).Replace('\', '/').Trim().TrimStart('/')
    if (Test-QueuePathUnder -Path $p -Prefixes $Denied) { return $true }
    $segments = @($p -split '/')
    foreach ($entry in @($Denied)) {
        $name = ([string]$entry).Replace('\', '/').Trim('/')
        if (-not $name -or $name.Contains('/')) { continue }
        if (@($segments | Where-Object { [string]::Equals($_, $name, [StringComparison]::OrdinalIgnoreCase) }).Count) { return $true }
    }
    return $false
}

function Test-QueueRepairPathBounded {
    <# A repo-relative path an automatic repair may change under Bounds. #>
    param([string]$Path, [Parameter(Mandatory)]$Bounds)
    $p = ([string]$Path).Replace('\', '/').Trim().TrimStart('/')
    if (-not $p -or $p -match '(^|/)\.\.(/|$)' -or $p -match '^[A-Za-z]:') { return $false }
    return ((Test-QueuePathUnder -Path $p -Prefixes @($Bounds.Allowed)) -and -not (Test-QueueDeniedPath -Path $p -Denied @($Bounds.Denied)))
}

function Use-QueueTaskScope {
    <# Sets the publication scope (Project.AllowedPaths) for one task: the project's own scope, restored
       after any earlier task changed it, narrowed for an automatic repair to its bounds (the repair paths
       inside the project's scope; the protected paths denied). The engine does not live inside a project
       repository, so an engine repair has no scope of its own beyond that. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Repository, [AllowEmptyString()][string]$Body = '')
    if ($null -eq $script:QueueProjectAllowedPathsBase) { $script:QueueProjectAllowedPathsBase = @($script:QueueProject.AllowedPaths) }
    $base = @($script:QueueProjectAllowedPathsBase)
    $script:QueueProject.AllowedPaths = $base
    $script:QueueTaskDeniedPaths = @()
    if (-not (Test-QueueAutomaticRepair -Body $Body)) { return }
    $bounds = Get-QueueRepairBounds -Config $Config
    $scope = @($bounds.Allowed)
    if ($base.Count -gt 0) {
        # Both limits hold: keep each prefix that lies inside the other list.
        $scope = @(@($bounds.Allowed | Where-Object { Test-QueuePathUnder -Path $_ -Prefixes $base }) + @($base | Where-Object { Test-QueuePathUnder -Path $_ -Prefixes @($bounds.Allowed) }) | Select-Object -Unique)
    }
    # Nothing is publishable without a bound (admission already refuses such a repair; this is the backstop).
    $script:QueueProject.AllowedPaths = if ($scope.Count -gt 0) { $scope } else { @(':no-repair-paths:') }
    $script:QueueTaskDeniedPaths = @($bounds.Denied)
}
