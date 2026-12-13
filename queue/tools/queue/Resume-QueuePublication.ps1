[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoRoot,
    [Parameter(Mandatory)][string]$RecoveryBranch,
    [string]$Branch = 'main',
    # GitHub account to act as (default: GitHubUser of the queue configuration beside this script).
    [string]$GitHubUser = '',
    # The issue whose work this is. When given, a successful publication completes it through the
    # queue's one completion policy (AgentQueue.Completion.ps1): an ordinary task is commented,
    # agent:done and closed; an experiment gets its evidence comment and agent:needs-human-validation
    # and stays open. Without it the issue is left as it is (read from the recovery branch name only
    # to refuse publishing an experiment anywhere but its own branch).
    [int]$IssueNumber = 0,
    # The operator reviewed this candidate and publishes a change to the queue's protected security policy on
    # purpose (README.md, "Protected security policy"). Without it (or an issue that says security_maintenance: true)
    # such a candidate is refused like any other publication.
    [switch]$SecurityMaintenance
)

# Host/operator tool only. Use a dedicated clean checkout already at the recovery ref;
# never run this in a watcher's checkout. No model; issue state changes only with -IssueNumber.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($modulePath in @(Get-QueueModulePaths -Profile 'publication')) { . $modulePath }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
# The account comes from this script's checkout; the recovery checkout may be older than the setting.
# The binding and the branch allowlist come from there too, never from the recovery checkout, which holds the
# task's own commit (and so whatever it changed in the settings).
$bindingConfig = Get-QueueConfig
$queueRepository = Connect-QueueBoundGitHub -Config $bindingConfig -GitHubUser $GitHubUser -RepoRoot $RepoRoot -Write -Git
try {   # until the end of the script
$lockPath = Join-Path (Get-QueueRunRoot $RepoRoot) 'queue-host.lock'
$lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
try {
    if (-not (Test-QueueWorkingTreeClean $RepoRoot)) { throw 'Recovery publication requires a clean dedicated checkout.' }
    $null = Invoke-QueueGitChecked $RepoRoot @('fetch', 'origin', "refs/heads/$RecoveryBranch")
    $expected = Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'FETCH_HEAD')
    if ((Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD')) -ne $expected) { throw 'HEAD must already equal the specified remote recovery commit. Review it in a dedicated checkout first.' }
    $null = Assert-QueueGitLfsReady $RepoRoot
    $config = Get-QueueConfig $RepoRoot
    # an experiment publishes only to its own explicit target_branch, never to the main default.
    $issueFor = $IssueNumber
    if ($issueFor -le 0 -and $RecoveryBranch -match '^agent-recovery/(\d+)/') { $issueFor = [int]$Matches[1] }
    $issue = $null
    if ($issueFor -gt 0) { $issue = Get-QueueIssue -Repository $queueRepository -Number $issueFor }
    if ($null -ne $issue -and (Test-QueueRequiresHumanValidation -Body ([string]$issue.body))) {
        $declared = Get-MetadataValue -Body ([string]$issue.body) -Name 'target_branch'
        if (-not $PSBoundParameters.ContainsKey('Branch')) { throw "#$issueFor is an experiment: pass -Branch $declared explicitly; the '$Branch' default is refused." }
        $problem = Get-QueueExperimentTargetProblem -Body ([string]$issue.body) -Config $config
        if ($problem) { throw "#$issueFor is an experiment and cannot be published: $problem." }
        if ($Branch -cne $declared) { throw "#$issueFor is an experiment for '$declared'; refusing to publish it to '$Branch'." }
    }
    # The publication fence (AgentQueue.Binding.ps1): the issue's own target, on a branch this queue publishes to
    # (the bound branch, an AllowedTargetBranches entry, an experiment's own branch or, with AllowAnyTargetBranch, an existing branch).
    # With AllowAnyTargetBranch (this checkout's settings too) the branch must exist on origin and have no live owner.
    $fence = if ($null -ne $issue) { Get-QueuePublishTargetProblem -Config $bindingConfig -Target $Branch -Body ([string]$issue.body) -IssueNumber $issueFor -RepoRoot $RepoRoot }
        else { Get-QueueTargetBranchProblem -Config $bindingConfig -Target $Branch -RepoRoot $RepoRoot -Fresh }
    if ($fence) { throw "Refusing to publish $RecoveryBranch to '$Branch': $fence." }
    $run = 'publication-resume-' + [guid]::NewGuid().ToString('N')
    $logs = Join-Path $RepoRoot ".agent-scratch/$run"
    $null = New-Item -ItemType Directory -Path $logs
    $runCheckGates = if ($null -ne $issue) {
        $issueBody = [string]$issue.body
        Test-QueueShouldRunCheckGates -Config $config -Body $issueBody -TargetBranch $Branch -RunTests (Test-QueueFlag -Body $issueBody -Name 'run_tests' -Default $false)
    }
    else { Test-QueueShouldRunCheckGates -Config $config -TargetBranch $Branch -RunTests $true }
    $verify = {
        param($upstream, $candidate)
        $index = 0
        # Only the gates the recovered change needs (a queue-tooling or docs change skips the game gates).
        $gates = @((Select-QueueGates -Config $config -ChangedPaths @(Get-QueueChangedPaths -RepoRoot $RepoRoot -Base $upstream -Head $candidate) -SkipCheckGates:(-not $runCheckGates)).Gates)
        if (-not $runCheckGates) { $gates = @($gates | Where-Object { -not (Test-QueueCheckGate $_) }) }
        # A project check (Kind: check) compares with the upstream the candidate lands on (Base..HEAD).
        $gates = @(Set-QueueCheckBaseline -Gates $gates -Baseline (New-QueueCheckBaseline -Mode base -Base $upstream -Head 'HEAD'))
        foreach ($gate in $gates) {
            $index++
            $outcome = Invoke-QueueGate -RepoRoot $RepoRoot -Gate $gate -LogPath (Join-Path $logs "gate-$candidate-$index") -RunId $run -ProcessLogPath (Join-Path $logs 'processes.log')
            if (-not $outcome.Passed) { throw "Recovery gate '$($gate.Name)' failed: $($outcome.Detail)" }
        }
    }
    # the recovered candidate's map-proof artifact must match its proof inputs before it is
    # verified. The recovered change's paths on the new upstream decide; identical inputs reuse the
    # host's earlier result (map-proofs.json in this checkout's queue state).
    $mapSettings = Get-QueueHostArtifactSettings -Config $config
    $prepare = {
        param($upstream, $settled)
        $need = Test-QueueHostArtifactNeeded -Config $config -ChangedPaths @(Get-QueueChangedPaths -RepoRoot $RepoRoot -Base $upstream -Head 'HEAD')
        if (-not $need.Needed -and @($settled).Count -eq 0) { return }
        $o = Invoke-QueueHostArtifact -RepoRoot $RepoRoot -Config $config -StateRoot (Get-QueueRunRoot $RepoRoot) -LogDir $logs -RunId $run -ProcessLogPath (Join-Path $logs 'processes.log')
        Write-Host ("Map proof: {0} ({1})`n{2}" -f $o.ProofKind, $need.Reason, (@($o.Lines) -join "`n"))
        if (-not $o.Passed) { throw (New-QueuePublicationGateError -Gate 'Map proof' -Outcome $o -Upstream $upstream -Candidate (Invoke-QueueGitChecked $RepoRoot @('rev-parse', 'HEAD'))) }
        if (-not (Test-QueueWorkingTreeClean $RepoRoot)) {
            $null = Invoke-QueueGitChecked $RepoRoot @('add', '--', [string]$mapSettings.Artifact)
            $null = Invoke-QueueGitChecked $RepoRoot @('commit', '-m', 'Regenerate the map proof on the recovered candidate')
        }
    }
    $result = Publish-QueueBranch -RepoRoot $RepoRoot -Branch $Branch -RecoveryBranch "agent-recovery/resume/$run" -Verify $verify `
        -Prepare $(if ([bool]$mapSettings.Enabled) { $prepare }) -GeneratedPaths @(@([string]$mapSettings.Artifact) | Where-Object { $_ }) `
        -SecurityMaintenance ([bool]$SecurityMaintenance -or ($null -ne $issue -and (Test-QueueSecurityMaintenance -Issue $issue -TrustedLogins @(Get-QueueTrustedLogins -Repository $queueRepository -Config $bindingConfig))))
    $result | ConvertTo-Json
    if (-not $result.Ok) { exit 1 }
    if ($IssueNumber -gt 0) {
        # The original run's completion marker when the ref names it, so a completion that the
        # interrupted host already posted is not posted twice.
        $originalRun = if ($RecoveryBranch -match '^agent-recovery/\d+/([^/]+)') { $Matches[1] } else { $run }
        $report = "**Committed** ``$($result.Sha.Substring(0, 10))`` on ``$Branch`` (pushed by Resume-QueuePublication.ps1 from ``$RecoveryBranch``; the gates the change needs passed on the integrated candidate). Logs: ``$logs``."
        $completed = Complete-QueueTaskIssue -Repository $queueRepository -Number $IssueNumber -Marker "<!-- $script:QueueMarkerPrefix-done run=$originalRun -->" `
            -Report $report -RunId $originalRun -Sha $result.Sha -Target $Branch -RepoRoot $RepoRoot -Config $config
        Write-Host ("Issue #{0}: {1} ({2})" -f $IssueNumber, $completed.Outcome, $completed.Reason)
        if ($completed.Outcome -eq 'blocked') { exit 1 }
    }
}
finally { $lock.Dispose() }
}
finally { Restore-QueueGitHubAuth }
