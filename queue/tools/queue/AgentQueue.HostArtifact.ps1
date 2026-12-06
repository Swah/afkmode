Set-StrictMode -Version Latest

# ---- Host artifact and publication hooks ------------------------------------------------------
# A project may have a file only the host regenerates (for example a proof cache) or a generated
# file whose merge conflict the host can settle (for example a checkpoints file). Its hooks file redefines
# these functions. It is host code: it is read from the host's checkout, never from a worktree.
# The hook contract is engine API 1.

function Get-QueueHostArtifactSettings { param($Config) @{ Enabled = $false; Artifact = '' } }
function Get-QueueHostArtifactName {
    <# The file name of the host artifact, for messages. #>
    param($Config)
    $name = ''
    try { $name = [IO.Path]::GetFileName([string](Get-QueueHostArtifactSettings -Config $Config).Artifact) } catch { }
    if ($name) { return $name }
    return 'artifact'
}
function Get-QueueHostArtifactRequest { param([AllowEmptyString()][string]$Body = '', $Result = $null) '' }
function Test-QueueHostArtifactNeeded { param($Config, [AllowNull()][string[]]$ChangedPaths, [string]$Request = '') [pscustomobject]@{ Needed = $false; Reason = '' } }
function Invoke-QueueHostArtifact { throw 'This project has no host artifact hook.' }
function Get-QueueHostArtifactClass { param($Outcome) 'infra' }
function Format-QueueHostArtifactDiagnosis { param($Outcome) '' }

# Called with a merge in progress whose conflicts are not all GeneratedPaths. Returns $true only when it
# settled and staged every conflicted file. Before/Upstream are the two sides' commits.
function Resolve-QueueGeneratedConflict { param([string]$RepoRoot, [string]$Before, [string]$Upstream, [string[]]$Files) $false }

$__queueHooks = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_PROJECT_HOOKS')
if ([string]::IsNullOrWhiteSpace($__queueHooks) -and -not [string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_PROJECT_ROOT)) {
    $__queueHooks = Join-Path $env:AGENT_QUEUE_PROJECT_ROOT 'tools\queue\queue.hooks.ps1'
    if (-not (Test-Path -LiteralPath $__queueHooks)) { $__queueHooks = '' }
}
if (-not [string]::IsNullOrWhiteSpace($__queueHooks)) { . $__queueHooks }
