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

function Get-QueueTargetBranchProblem {
    <# '' when a bound queue may publish this task to Target, else an actionable reason (the target, the
       bound branch and the owner setting). Admitted: an empty target (the bound branch), the bound branch
       (DefaultBranch), an exact entry of the owner's AllowedTargetBranches, and a visual experiment
       (requires_human_test_after: true, given -Body) for its own isolated branch (the experiment rule
       refuses the default branch and the queue's namespaces). An unbound queue admits any target.
       Completion is decided elsewhere (AgentQueue.Completion.ps1): an allowed branch does not make a
       task an experiment, and an experiment on an allowed branch still waits for the owner. #>
    param([Parameter(Mandatory)]$Config, [AllowEmptyString()][string]$Target = '', [AllowEmptyString()][string]$Body = '')
    if (-not $Target -or -not (Test-QueueRepoBound -Config $Config)) { return '' }
    $bound = Get-QueueBoundBranch -Config $Config
    if ([string]::Equals($Target, $bound, [StringComparison]::Ordinal)) { return '' }
    $allowed = Get-QueueAllowedTargetBranchList -Config $Config
    if ($allowed.Branches -ccontains $Target) { return '' }
    $experiment = $Body -and (Test-QueueRequiresHumanValidation -Body $Body)
    if ($experiment -and [string]::Equals($Target, (Get-MetadataValue -Body $Body -Name 'target_branch'), [StringComparison]::Ordinal)) {
        $why = Get-QueueExperimentTargetProblem -Body $Body -Config $Config
        if (-not $why) { return '' }
        return "target_branch '$Target' is refused for this experiment: $why"
    }
    $text = "target_branch '$Target' is not admitted: this queue is bound to '$bound' (DefaultBranch) and '$Target' is not in AllowedTargetBranches"
    $near = @($allowed.Branches | Where-Object { [string]::Equals($_, $Target, [StringComparison]::OrdinalIgnoreCase) })
    if ($near.Count) { $text += " (it lists '$($near[0])'; names are compared exactly)" }
    $entryWhy = Get-QueueAllowedTargetBranchEntryProblem -Name $Target
    if ($entryWhy) { return "$text, and it cannot be: '$Target' $entryWhy. Owner action: set target_branch to '$bound' or to a branch of its own" }
    return "$text. Owner action: add '$Target' to queue.AllowedTargetBranches in this project's settings (.afkmode/config.yml or your profile) and restart the watcher, or set target_branch to '$bound'"
}

function Test-QueueTargetBranchAllowed {
    <# Whether a bound queue may publish to Target (Get-QueueTargetBranchProblem says why not). #>
    param([Parameter(Mandatory)]$Config, [AllowEmptyString()][string]$Target = '', [AllowEmptyString()][string]$Body = '')
    return (-not (Get-QueueTargetBranchProblem -Config $Config -Target $Target -Body $Body))
}

function Get-QueuePublishTargetProblem {
    <# The publication fence: '' when the work of the issue with Body may be pushed to Target now, else why
       not. Target must be the branch the issue declares (or, when it declares none, the bound branch), and
       that branch must still be admitted (Get-QueueTargetBranchProblem). Run right before a push, with the
       issue as it is then, so an edited target or a narrowed allowlist never publishes elsewhere. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Target, [AllowEmptyString()][string]$Body = '')
    $declared = Get-MetadataValue -Body $Body -Name 'target_branch'
    if ($declared -and -not [string]::Equals($Target, $declared, [StringComparison]::Ordinal)) {
        return "the work would go to '$Target', but the issue's target_branch is now '$declared'"
    }
    if (-not $declared -and (Test-QueueRepoBound -Config $Config)) {
        $bound = Get-QueueBoundBranch -Config $Config
        if (-not [string]::Equals($Target, $bound, [StringComparison]::Ordinal)) { return "the issue sets no target_branch, so its work goes only to the bound branch '$bound', not '$Target'" }
    }
    return (Get-QueueTargetBranchProblem -Config $Config -Target $Target -Body $Body)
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

function Use-QueueTaskScope {
    <# Sets the publication scope (Project.AllowedPaths) for one task: the project's own scope, restored
       after any earlier task changed it. The engine does not live inside a project repository, so an engine
       repair no longer has a scope of its own (Repair.EngineAutoQueue lets a repository that does hold the
       engine claim them like any task). #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Repository, [AllowEmptyString()][string]$Body = '')
    if ($null -eq $script:QueueProjectAllowedPathsBase) { $script:QueueProjectAllowedPathsBase = @($script:QueueProject.AllowedPaths) }
    $script:QueueProject.AllowedPaths = @($script:QueueProjectAllowedPathsBase)
}
