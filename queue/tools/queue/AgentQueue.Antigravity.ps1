Set-StrictMode -Version Latest

# The Antigravity CLI (agy) as an opt-in queue worker: quota reading, the per-run session settings and
# the per-run guard hook. Invoke-AgentRunner.ps1 runs it; queue/README.md ("Antigravity workers") has the
# setup and docs/antigravity-worker-policy.md the policy basis.

. (Join-Path $PSScriptRoot 'AgentQueue.AgyPing.ps1')

# The workspace hook file agy loads from the project root (https://antigravity.google/docs/hooks).
$script:AgyWorkerHooksRelative = '.agents/hooks.json'

# Windows matches literal command rules exactly. Use regex rules for git and gh commands with
# arguments, backed by the same checks in the PreToolUse guard.
$script:AgyWorkerDeniedGit = @('add', 'commit', 'push', 'pull', 'reset', 'rebase', 'merge', 'checkout', 'switch', 'restore', 'stash', 'cherry-pick', 'clean')
$script:AgyWorkerDeniedRules = @(
    ('command(regex:(?i)(^|.*[\s"''(&;|\\/])git(\.exe)?["'']?(\s+(-[Cc]\s+\S+|--?[\w-]+(=\S+)?))*\s+({0})([\s"'';|&)].*)?$)' -f ($script:AgyWorkerDeniedGit -join '|')),
    'command(regex:(?i)(^|.*[\s"''(&;|\\/])gh(\.exe)?["'']?\s+(issue|pr)([\s"'';|&)].*)?$)'
)

function Test-AgyWorkerModel {
    <# An explicit Gemini model slug (`agy models`): the Gemini quota group the account's usage reading covers.
       Claude models run under Anthropic's terms with telemetry required, so the worker does not use them. #>
    param([AllowEmptyString()][string]$Model)
    return ($Model -cmatch '^gemini-[a-z0-9][a-z0-9.-]*$')
}

function Get-AgyWorkerGeminiRoot {
    <# Where agy keeps its settings (~/.gemini). AGENT_QUEUE_AGY_GEMINI_ROOT points elsewhere (offline tests). #>
    if ($env:AGENT_QUEUE_AGY_GEMINI_ROOT) { return $env:AGENT_QUEUE_AGY_GEMINI_ROOT }
    return (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini')
}

function Resolve-AgyWorkerCli {
    $configured = $env:AGY_CLI_PATH
    if ($configured) {
        if (-not (Test-Path -LiteralPath $configured -PathType Leaf)) { throw "AGY_CLI_PATH does not point at an existing file: $configured" }
        return [IO.Path]::GetFullPath($configured)
    }
    $command = Get-Command agy -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { throw 'The agy CLI was not found on PATH. Install it or set AGY_CLI_PATH.' }
    return [string]$command.Source
}

function Assert-AgyWorkerProfile {
    param([string]$Cli, [string]$WorkingDirectory)
    $profile = Get-AgyWorkerGeminiRoot
    $account = Get-AgyPingEnvironment -ExeOverride $Cli -ProfileRoot $profile
    if (-not $account.Ok) { throw $account.Reason }

    # Startup code can run before any PreToolUse hook or terminal permission check.
    $customizationRoots = @((Join-Path $profile 'config'))
    $customizationRoots += @('.agents', '.agent', '_agents', '_agent' | ForEach-Object { Join-Path $WorkingDirectory $_ })
    foreach ($root in $customizationRoots) {
        foreach ($relative in @('hooks.json', 'plugins', 'plugins.json')) {
            if (Test-Path -LiteralPath (Join-Path $root $relative) -ErrorAction Stop) {
                throw 'Antigravity worker requires a profile and workspace without custom hooks or plugins.'
            }
        }
        $mcpPath = Join-Path $root 'mcp_config.json'
        if (-not (Test-Path -LiteralPath $mcpPath -ErrorAction Stop)) { continue }
        try {
            $text = [IO.File]::ReadAllText($mcpPath)
            if (-not $text.Trim()) { continue }
            $mcp = $text | ConvertFrom-Json -ErrorAction Stop
            if ($mcp -isnot [pscustomobject]) { throw 'Invalid MCP settings.' }
            $servers = $mcp.PSObject.Properties['mcpServers']
            if ($servers -and ($servers.Value -isnot [pscustomobject] -or @($servers.Value.PSObject.Properties).Count)) {
                throw 'MCP servers configured.'
            }
        }
        catch { throw 'Antigravity worker refuses unreadable MCP settings or MCP server definitions.' }
    }
}

function Get-AgyJsonProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object -or $Object -isnot [pscustomobject]) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function ConvertFrom-AgyUsageJson {
    <# `agy usage --json` -> @{ FiveHour; Weekly; Source = 'agy' } for the Gemini quota group, or $null
       when the reply has no complete pair of windows (unavailable, never exhausted). #>
    param([AllowEmptyString()][string]$Text)
    try { $doc = $Text | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    $data = Get-AgyJsonProperty -Object (Get-AgyJsonProperty -Object $doc -Name 'command') -Name 'data'
    $group = @(@(Get-AgyJsonProperty -Object $data -Name 'groups') | Where-Object {
            $null -ne $_ -and ([string](Get-AgyJsonProperty -Object $_ -Name 'name')) -match '^(?i)gemini\b' }) | Select-Object -First 1
    if ($null -eq $group) { return $null }
    $windows = @{}
    foreach ($bucket in @(Get-AgyJsonProperty -Object $group -Name 'buckets')) {
        $window = [string](Get-AgyJsonProperty -Object $bucket -Name 'window')
        $name = switch ($window) { '5h' { 'FiveHour' } 'weekly' { 'Weekly' } default { '' } }
        $remaining = 0.0
        if (-not $name -or -not [double]::TryParse([string](Get-AgyJsonProperty -Object $bucket -Name 'remaining_fraction'),
                [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$remaining) -or
            [double]::IsNaN($remaining) -or $remaining -lt 0 -or $remaining -gt 1) { continue }
        $resetAt = $null
        $resetValue = Get-AgyJsonProperty -Object $bucket -Name 'reset_time'
        $parsed = [DateTimeOffset]::MinValue
        $resetText = if ($resetValue -is [datetime] -or $resetValue -is [datetimeoffset]) { ([DateTimeOffset]$resetValue).ToString('o') } else { [string]$resetValue }
        if ($resetText -and [DateTimeOffset]::TryParse($resetText, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { $resetAt = $parsed.ToUnixTimeSeconds() }
        $windows[$name] = [pscustomobject]@{ Source = "agy.$window"; UsedPercent = [Math]::Round((1.0 - $remaining) * 100.0, 2); ResetsAt = $resetAt }
    }
    if (-not $windows.ContainsKey('FiveHour') -or -not $windows.ContainsKey('Weekly')) { return $null }
    return [pscustomobject]@{ FiveHour = $windows.FiveHour; Weekly = $windows.Weekly; Source = 'agy' }
}

function Get-AntigravityUsageWindows {
    <# The selection reader for the Antigravity login: `agy usage --json` (documented for scripts; no model
       turn), in a process without Google API keys or billing variables. #>
    param([Parameter(Mandatory)][string]$WorkingDirectory, [int]$TimeoutSeconds = 30)
    $cli = Resolve-AgyWorkerCli
    Assert-AgyWorkerProfile -Cli $cli -WorkingDirectory $WorkingDirectory
    $reply = Invoke-AgyCliProcess -Exe $cli -ArgsList @('usage', '--json') -Cwd $WorkingDirectory -Timeout $TimeoutSeconds
    if ($reply.ExitCode -ne 0) {
        $detail = (($reply.Err + ' ' + $reply.Out) -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
        throw "agy usage failed (exit $($reply.ExitCode)): $detail"
    }
    $windows = ConvertFrom-AgyUsageJson -Text $reply.Out
    if ($null -eq $windows) { throw 'agy usage reported no complete Gemini quota windows.' }
    return $windows
}

function New-AgyWorkerSettingsJson {
    <# Session-only settings (--settings, never saved): no AI credits, the plan's own model routing, and the
       host's git and GitHub commands denied. #>
    param([Parameter(Mandatory)][string]$Worktree)
    $protectedFiles = @('.git', $script:AgyWorkerHooksRelative) | ForEach-Object {
        'write_file({0})' -f (Join-Path $Worktree $_).Replace('\', '/')
    }
    return ([ordered]@{
        useG1Credits = $false
        modelProvider = ''
        allowNonWorkspaceAccess = $false
        toolPermission = 'proceed-in-sandbox'
        permissions = [ordered]@{ allow = @(); deny = @($script:AgyWorkerDeniedRules) + @($protectedFiles) }
    } | ConvertTo-Json -Depth 5)
}

function New-AgyWorkerHooksJson {
    <# The workspace hooks file: the mandatory queue guard (godot-launch-hook.js) before every tool call. #>
    param([Parameter(Mandatory)][string]$GuardScript)
    $command = 'node "{0}" --antigravity' -f $GuardScript.Replace('\', '/')
    return ([ordered]@{ 'afkmode-queue-guard' = [ordered]@{ PreToolUse = @([ordered]@{ matcher = '*'; hooks = @([ordered]@{ type = 'command'; command = $command; timeout = 10 }) }) } } |
        ConvertTo-Json -Depth 8 -Compress)
}

function Remove-QueueAgyWorkerHook {
    # On interruption the runner's finally may never execute. Only remove the queue's own hook.
    param([Parameter(Mandatory)][string]$Worktree, [switch]$RequireMatch)
    $path = Join-Path $Worktree $script:AgyWorkerHooksRelative
    $parent = Get-Item -LiteralPath (Split-Path -Parent $path) -Force -ErrorAction SilentlyContinue
    if ($null -ne $parent -and $parent.PSIsContainer -and -not ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($null -ne $file -and -not $file.PSIsContainer -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            $expected = New-AgyWorkerHooksJson -GuardScript (Join-Path $PSScriptRoot 'godot-launch-hook.js')
            if ($file.Length -le 4096 -and [IO.File]::ReadAllText($path) -ceq $expected) {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
                return
            }
        }
    }
    if ($RequireMatch) { throw 'Antigravity worker guard was changed or removed during the run.' }
}
