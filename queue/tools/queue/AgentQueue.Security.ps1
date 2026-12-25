Set-StrictMode -Version Latest

# Who may steer the queue, and the security policy an ordinary task may not change (README.md, "Protected
# security policy"). The host reads all of it from its own engine copy and settings, never from a task's
# worktree, and decides it from git objects and afkmode's resolver alone: no worktree code runs for it.

# ---- Authorization: trusted authors and control comments --------------------------------------

function Get-QueueTrustedLogins {
    <# Whose issues, comments and decision verdicts count as maintainer instructions:
       the repository owner plus TrustedAuthors (trimmed, optional leading '@' stripped,
       deduplicated case-insensitively to match GitHub logins). #>
    param([Parameter(Mandatory)][string]$Repository, $Config = $null)
    $logins = @(($Repository -split '/', 2)[0])
    if ($null -ne $Config -and $Config.ContainsKey('TrustedAuthors')) { $logins += @($Config.TrustedAuthors) }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($raw in $logins) {
        $clean = ([string]$raw).Trim().TrimStart('@')
        if ($clean -and $seen.Add($clean)) { [void]$result.Add($clean) }
    }
    return @($result.ToArray())
}

function Select-QueueControlComments {
    param([object[]]$Comments, [string[]]$TrustedLogins, [string]$HostLogin = '')
    foreach ($comment in @($Comments)) {
        if ($null -eq $comment -or $null -eq $comment.PSObject.Properties['author'] -or $null -eq $comment.author) { continue }
        $author = [string]$comment.author.login
        if (-not $author) { continue }
        if ($TrustedLogins -contains $author -or ($HostLogin -and $author -eq $HostLogin -and
                ([string]$comment.body).StartsWith("<!-- $script:QueueMarkerPrefix", [StringComparison]::Ordinal))) {
            $comment
        }
    }
}

function Get-QueueTaskAuthorizationProblem {
    <# Last-mile authorization, independent of how an issue number reached the host. #>
    param($Issue, [string[]]$TrustedLogins, $Config, [switch]$Claimed, [switch]$IdentityOnly)
    if ($null -eq $Issue -or $null -eq $Issue.PSObject.Properties['author'] -or $null -eq $Issue.author -or
        -not [string]$Issue.author.login -or $TrustedLogins -notcontains [string]$Issue.author.login) {
        return 'issue author is not trusted'
    }
    if (-not ([string]$Issue.title).StartsWith([string]$Config.TitlePrefix, [StringComparison]::Ordinal)) {
        return 'issue does not have the configured task title prefix'
    }
    if ($IdentityOnly) { return '' }
    if ([string]$Issue.state -ne 'OPEN') { return 'issue is not open' }
    $labels = @(Get-LabelNames -Issue $Issue)
    $required = if ($Claimed) { 'agent:running' } else { 'agent:ready' }
    if ($labels -notcontains $required) { return "missing $required label" }
    if (-not $Claimed -and $labels -contains 'agent:running') { return 'issue is already running' }
    if (@($labels | Where-Object { $script:QueueBlockedLabels -contains $_ -or $_ -eq $script:QueueValidationLabel }).Count) {
        return 'issue has a blocking label'
    }
    return ''
}

function Get-QueueOwnerComments {
    <#
        The issue comments that are task instructions, oldest first: written by a trusted login and
        not one of the queue host's own comments (every host comment carries a queue marker). The
        task packet and the live-refinement channel share this filter, so a comment that could never
        steer a task before the claim cannot steer it after.
    #>
    param([Parameter(Mandatory)]$Issue, [Parameter(Mandatory)][string[]]$TrustedLogins)
    $selected = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($comment in @($Issue.comments)) {
        $index++
        if ($null -eq $comment) { continue }
        $author = [string]$comment.author.login
        if ($TrustedLogins -notcontains $author) { continue }
        $body = [string]$comment.body
        if ($body -match ('<!-- ' + [regex]::Escape($script:QueueMarkerPrefix))) { continue }
        if ([string]::IsNullOrWhiteSpace($body)) { continue }
        [void]$selected.Add([pscustomobject]@{
                Key = (Get-QueueCommentKey -Comment $comment); Author = $author
                CreatedAt = [string]$comment.createdAt; Body = $body.Trim(); Order = $index
            })
    }
    return @($selected.ToArray() | Sort-Object -Property @{ Expression = 'CreatedAt' }, @{ Expression = 'Order' })
}

# ---- Protected security policy ------------------------------------------------------------------
# A queued task publishes to the branch the next watcher, and (in the engine's own repository) the next
# engine, runs from. So a task that loosened who may steer the queue, or the code that enforces it, would
# change every later run. The host refuses to publish such a change unless the owner asked for it on the
# issue itself (Test-QueueSecurityMaintenance); everything else a task changes is ordinary work.

# The engine files that implement authorization, credentials, the settings precedence and the publication
# fence, and the engine's security checks (repository paths; they exist only in the engine's repository).
# A project adds its own with SecurityPaths; nothing a project sets removes these.
$script:QueueSecurityEnginePaths = @(
    'queue/tools/queue/AgentQueue.Security.ps1'
    'queue/tools/queue/AgentQueue.Config.ps1'
    'queue/tools/queue/AgentQueue.GitHubAuth.ps1'
    'queue/tools/queue/AgentQueue.Binding.ps1'
    'queue/tools/queue/AgentQueue.Publication.ps1'
    'queue/tools/queue/AgentQueue.LiveRefinement.ps1'
    'queue/tools/queue/AgentQueue.Cloud.ps1'
    'queue/tools/queue/cloud-worker.sh'
    'queue/tools/queue/live-refinement-hook.js'
    'queue/tools/queue/github-credential.gitconfig'
    'queue/tools/queue/Get-QueueApiKey.ps1'
    'queue/tools/queue/Test-AgentQueue.ps1'
    'queue/Launch-AgentQueue.ps1'
)

# The queue settings (dotted paths under `queue:`) that decide who steers the queue, where it publishes,
# what a worker or a gate may reach and what is made public. Compared in the project's own
# .afkmode/config.yml, the layer a task can change; the profile, machine and local layers never come from a task.
$script:QueueSecuritySettingKeys = @(
    'TrustedAuthors', 'TitlePrefix', 'GitHubUser', 'Repository', 'DefaultBranch', 'AllowedTargetBranches', 'AllowAnyTargetBranch',
    'Engine', 'Repair', 'EvidenceUpload', 'Cloud', 'WorkerDeniedPaths', 'SecurityPaths',
    'Project.MarkerPrefix', 'Project.RefusedCommands', 'Project.RefusedGateCommands', 'Project.HumanLaunchers',
    'Project.AllowedPaths', 'Project.AgentEnvironment', 'Project.GateEnvironment', 'Project.LinkedFolders'
)

function Test-QueueSecurityMaintenance {
    <# True only for an owner-authorized security maintenance task: an issue by a trusted login whose fenced
       metadata block says `security_maintenance: true`, and that is not text the host filed itself (a
       repair, a finding or a worker's issue request; any queue marker in the body refuses it). Nothing a
       worker writes is read here: not its result, not its worktree, not the issues the host files for it. #>
    param($Issue, [string[]]$TrustedLogins = @())
    if ($null -eq $Issue -or $null -eq $Issue.PSObject.Properties['author'] -or $null -eq $Issue.author) { return $false }
    if ($TrustedLogins -notcontains [string]$Issue.author.login) { return $false }
    $body = [string]$Issue.body
    if (-not [regex]::IsMatch($body, '(?s)```ya?ml\s*\r?\n(.*?)\r?\n```')) { return $false }
    foreach ($prefix in @($script:QueueMarkerPrefix, 'agent-queue')) {
        if ($body -match ('<!--\s*' + [regex]::Escape($prefix) + '\b')) { return $false }
    }
    if ((Get-MetadataValue -Body $body -Name 'kind') -eq 'repair') { return $false }
    return ((Get-MetadataValue -Body $body -Name 'security_maintenance').ToLowerInvariant() -in @('true', 'yes'))
}

function Get-QueueSecurityProtectedPaths {
    <# The engine's protected files plus the project's SecurityPaths (repository-relative paths, folders ending
       in '/', or globs), from the host's own settings. #>
    param($Config = $null)
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($path in $script:QueueSecurityEnginePaths) { $paths.Add($path) }
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('SecurityPaths')) {
        foreach ($entry in @($Config['SecurityPaths'])) {
            $text = ([string]$entry).Replace('\', '/').Trim().TrimStart('/')
            if ($text -and $text -notmatch '(^|/)\.\.(/|$)') { $paths.Add($text) }
        }
    }
    return @($paths.ToArray() | Select-Object -Unique)
}

function Test-QueueSecurityPathMatch {
    <# True when Path (repository-relative) is a protected file, lies under a protected folder, or matches a
       protected glob. Case-insensitive, as on Windows. #>
    param([Parameter(Mandatory)][string]$Path, [string[]]$Patterns = @())
    $p = $Path.Replace('\', '/').TrimStart('/')
    foreach ($raw in @($Patterns)) {
        $pattern = ([string]$raw).Replace('\', '/').Trim().TrimStart('/')
        if (-not $pattern) { continue }
        if ($pattern.IndexOfAny([char[]]@('*', '?', '[')) -ge 0) { if ($p -like ($pattern -replace '\*\*', '*')) { return $true }; continue }
        $folder = $pattern.TrimEnd('/')
        if ($p -ieq $folder -or $p.StartsWith($folder + '/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-QueueSecurityFileText {
    <# A repository file (Path, relative with forward slashes) as UTF-8 text at Commit ('' = the working tree),
       or $null when it does not exist there. Throws when git cannot read it. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$Commit = '', [Parameter(Mandatory)][string]$Path)
    if (-not $Commit) {
        $file = Join-Path $RepoRoot $Path.Replace('/', '\')
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
        return [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
    }
    if ((Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('cat-file', '-e', "${Commit}:$Path")).ExitCode -ne 0) { return $null }
    $psi = New-Object Diagnostics.ProcessStartInfo 'git', ((@('-C', $RepoRoot, 'show', "${Commit}:$Path") | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding($false)
    $process = [Diagnostics.Process]::Start($psi)
    try {
        $err = $process.StandardError.ReadToEndAsync()
        $out = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "git show ${Commit}:$Path failed: $($err.Result.Trim())" }
        return $out
    }
    finally { $process.Dispose() }
}

function Read-QueueProjectLayerSettings {
    <# The `queue` section of the project's own .afkmode/config.yml at Commit ('' = the working tree), alone:
       afkmode resolves it in Scratch with no profile, no machine layer and no project-local layer, so two
       reads differ only where the committed project layer does. Scratch is the same folder for both sides,
       so './' paths resolve alike. @{} when the file does not exist. Reader (the self-test) replaces afkmode:
       it gets the file's text and returns the section. Throws when the settings cannot be read. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$Commit = '', [Parameter(Mandatory)][string]$Scratch, [scriptblock]$Reader = $null)
    $text = Get-QueueSecurityFileText -RepoRoot $RepoRoot -Commit $Commit -Path '.afkmode/config.yml'
    if ($null -eq $text) { return @{} }
    if ($null -ne $Reader) { return (& $Reader $text) }
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $Scratch '.afkmode'), (Join-Path $Scratch 'no-config-dir')
    [IO.File]::WriteAllText((Join-Path $Scratch '.afkmode\config.yml'), $text, [Text.UTF8Encoding]::new($false))
    $json = Invoke-QueueAfkmodeConfig -ProjectRoot $Scratch -Environment @{
        AFKMODE_PROFILE = (Join-Path $Scratch 'no-profile.yml'); AFKMODE_CONFIG_DIR = (Join-Path $Scratch 'no-config-dir'); AFKMODE_IGNORE_PROJECT_LOCAL = '1' }
    $where = if ($Commit) { $Commit } else { 'the working tree' }
    return (ConvertFrom-QueueConfigJson -Text $json -Source "The queue settings of .afkmode/config.yml at $where")
}

function Get-QueueSettingAtPath {
    <# The value at a dotted path of a settings mapping, or $null. #>
    param($Settings, [Parameter(Mandatory)][string]$Path)
    $value = $Settings
    foreach ($part in $Path.Split('.')) {
        if ($value -isnot [System.Collections.IDictionary] -or -not $value.Contains($part)) { return $null }
        $value = $value[$part]
    }
    return $value
}

function ConvertTo-QueueCanonicalText {
    <# One spelling of a settings value for comparing: mapping keys sorted, lists in order, scalars as JSON. #>
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return (ConvertTo-Json -InputObject $Value -Compress) }
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = [string[]]@($Value.Keys | ForEach-Object { [string]$_ })
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        return '{' + ((@($keys | ForEach-Object { (ConvertTo-Json -InputObject $_ -Compress) + ':' + (ConvertTo-QueueCanonicalText -Value $Value[$_]) })) -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) { return '[' + ((@($Value | ForEach-Object { ConvertTo-QueueCanonicalText -Value $_ })) -join ',') + ']' }
    return (ConvertTo-Json -InputObject $Value -Compress)
}

function Test-QueueGateRunsProtectedPath {
    <# True when a gate's Command or an argument names a protected path: the gate is one of the security
       checks, so removing or changing it is a change to the security policy. Root is the folder './' paths
       were resolved against. #>
    param($Gate, [string[]]$ProtectedPaths = @(), [string]$Root = '')
    if ($Gate -isnot [System.Collections.IDictionary]) { return $false }
    $values = @()
    foreach ($field in 'Command', 'Arguments') { if ($Gate.Contains($field)) { $values += @($Gate[$field]) } }
    $prefix = if ($Root) { [IO.Path]::GetFullPath($Root).Replace('\', '/').TrimEnd('/') + '/' } else { '' }
    foreach ($value in $values) {
        $text = ([string]$value).Trim().Trim('"', "'").Replace('\', '/')
        if ($prefix -and $text.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $text = $text.Substring($prefix.Length) }
        while ($text.StartsWith('./')) { $text = $text.Substring(2) }
        if ($text -and (Test-QueueSecurityPathMatch -Path $text -Patterns $ProtectedPaths)) { return $true }
    }
    return $false
}

function Compare-QueueSecuritySettings {
    <# The protected settings that differ between two project layers (Read-QueueProjectLayerSettings): each
       key of QueueSecuritySettingKeys, and each gate of Base that runs a protected path and is not kept
       unchanged in Head. Other settings are ordinary project configuration. #>
    param([hashtable]$Base = @{}, [hashtable]$Head = @{}, [string[]]$ProtectedPaths = @(), [string]$Root = '')
    $changed = New-Object System.Collections.Generic.List[string]
    foreach ($key in $script:QueueSecuritySettingKeys) {
        if ((ConvertTo-QueueCanonicalText -Value (Get-QueueSettingAtPath -Settings $Base -Path $key)) -cne
            (ConvertTo-QueueCanonicalText -Value (Get-QueueSettingAtPath -Settings $Head -Path $key))) { $changed.Add($key) }
    }
    $kept = @(@(Get-QueueSettingAtPath -Settings $Head -Path 'Gates') | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-QueueCanonicalText -Value $_ })
    foreach ($gate in @(Get-QueueSettingAtPath -Settings $Base -Path 'Gates')) {
        if (-not (Test-QueueGateRunsProtectedPath -Gate $gate -ProtectedPaths $ProtectedPaths -Root $Root)) { continue }
        if ($kept -cnotcontains (ConvertTo-QueueCanonicalText -Value $gate)) { $changed.Add("Gates[$([string]$gate['Name'])]") }
    }
    return @($changed.ToArray())
}

function Get-QueueSecurityPolicyChanges {
    <# What the change from Base (to Head, or to the working tree when Head is '') does to the protected
       security policy: Paths, the protected files it changed; Settings, the protected settings it changed in
       .afkmode/config.yml, or (prefixed 'defaults:') in the engine's queue.defaults.psd1 (each read only when that
       file changed). Config is the host's own settings (for
       SecurityPaths). Throws when it cannot tell. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [string]$Head = '', $Config = $null, [scriptblock]$SettingsReader = $null)
    $protected = @(Get-QueueSecurityProtectedPaths -Config $Config)
    $changed = @(Get-QueueChangedPaths -RepoRoot $RepoRoot -Base $Base -Head $Head)
    $paths = @($changed | Where-Object { Test-QueueSecurityPathMatch -Path ([string]$_) -Patterns $protected })
    $settings = @()
    if (@($changed | Where-Object { ([string]$_) -ieq '.afkmode/config.yml' }).Count -gt 0) {
        $scratch = Join-Path ([IO.Path]::GetTempPath()) ('afkmode-security-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
        $null = New-Item -ItemType Directory -Force -Path $scratch
        try {
            $before = Read-QueueProjectLayerSettings -RepoRoot $RepoRoot -Commit $Base -Scratch $scratch -Reader $SettingsReader
            $after = Read-QueueProjectLayerSettings -RepoRoot $RepoRoot -Commit $Head -Scratch $scratch -Reader $SettingsReader
            $settings = @(Compare-QueueSecuritySettings -Base $before -Head $after -ProtectedPaths $protected -Root $scratch)
        }
        finally { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
    }
    # The engine's own defaults (in the engine's repository) set the same keys for every project that leaves them out.
    $defaults = 'queue/tools/queue/queue.defaults.psd1'
    if (@($changed | Where-Object { ([string]$_) -ieq $defaults }).Count -gt 0) {
        $layers = foreach ($commit in @($Base, $Head)) {
            $text = Get-QueueSecurityFileText -RepoRoot $RepoRoot -Commit $commit -Path $defaults
            if ($null -eq $text) { , @{}; continue }
            # A data file: Import-PowerShellDataFile evaluates no code.
            $file = Join-Path ([IO.Path]::GetTempPath()) ('afkmode-security-' + [guid]::NewGuid().ToString('N').Substring(0, 12) + '.psd1')
            [IO.File]::WriteAllText($file, $text, [Text.UTF8Encoding]::new($false))
            try { , (Import-PowerShellDataFile -LiteralPath $file) } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        }
        $settings += @(Compare-QueueSecuritySettings -Base $layers[0] -Head $layers[1] -ProtectedPaths $protected | ForEach-Object { "defaults:$_" })
    }
    return [pscustomobject]@{ Paths = @($paths); Settings = @($settings); ChangedCount = $changed.Count }
}

function Get-QueueSecurityPolicyOutcome {
    <# $null when the change from Base keeps the protected security policy, or when the task is authorized
       security maintenance (Authorized, from Test-QueueSecurityMaintenance). Otherwise a failed gate outcome of
       kind security-policy (class policy: never published, parked for the owner). A change whose policy
       cannot be checked is refused the same way. Runs whatever gates, run_tests or AllowedPaths say. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [string]$Head = '', [bool]$Authorized = $false,
        $Config = $null, [scriptblock]$SettingsReader = $null)
    if ($Authorized) { return $null }
    $name = 'Security policy'
    try {
        if ($null -eq $Config) { $Config = Get-QueueConfig }
        $changes = Get-QueueSecurityPolicyChanges -RepoRoot $RepoRoot -Base $Base -Head $Head -Config $Config -SettingsReader $SettingsReader
    }
    catch {
        return (New-QueueGateOutcome -Name $name -Kind 'security-policy' -ExitCode 0 -Signature 'security-policy:unreadable' -Detail (
                "The protected security policy could not be checked, so this change is not published: $($_.Exception.Message)"))
    }
    $hits = @(@($changes.Paths) + @($changes.Settings | ForEach-Object {
                if (([string]$_).StartsWith('defaults:')) { "queue/tools/queue/queue.defaults.psd1: $(([string]$_).Substring(9))" } else { ".afkmode/config.yml: queue.$_" } }))
    if ($hits.Count -eq 0) { return $null }
    $detail = "This task changed the queue's protected security policy without the owner's authorization:`n" +
        (@($hits | Select-Object -First 20 | ForEach-Object { "  $_" }) -join "`n") +
        $(if ($hits.Count -gt 20) { "`n  ... and $($hits.Count - 20) more" } else { '' }) +
        "`nThese decide who may steer the queue and how that is enforced for every later run (README.md, `"Protected security policy`"). " +
        'Revert them, or, when the change is intended, the owner adds `security_maintenance: true` to the issue''s metadata block and returns it to `agent:ready`.'
    $signature = 'security-policy:' + ((@($hits | Sort-Object) | Select-Object -First 5) -join ';')
    return (New-QueueGateOutcome -Name $name -Kind 'security-policy' -ExitCode 0 -Signature $signature -Detail $detail)
}
