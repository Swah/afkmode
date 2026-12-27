Set-StrictMode -Version Latest

# The Antigravity CLI (agy) as an opt-in queue worker: quota reading, the per-run session settings and
# the per-run guard hook. Invoke-AgentRunner.ps1 runs it; queue/README.md ("Antigravity workers") has the
# setup and docs/antigravity-worker-policy.md the policy basis.

. (Join-Path $PSScriptRoot 'AgentQueue.AgyPing.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Browser.ps1')   # Remove-QueueBrowserFolder

# The workspace hook file agy loads from the project root (https://antigravity.google/docs/hooks).
$script:AgyWorkerHooksRelative = '.agents/hooks.json'
# The workspace plugin manifest the runner writes to exclude every plugin folder for the session.
$script:AgyWorkerPluginsRelative = '.agents/plugins.json'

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
    <# Refuses a profile or workspace that could run startup code before the queue's guard hook: custom hooks,
       a plugins.json manifest, top-level MCP servers or a workspace personal-customization directory. Plugin
       folders are allowed because the runner excludes each of them for the session (New-AgyWorkerPluginsJson)
       and checks with `agy -p "/plugin list"` that none loads (Assert-AgyWorkerPluginsExcluded). Returns the
       plugin directory names to exclude. #>
    param([string]$Cli, [string]$WorkingDirectory)
    $profile = Get-AgyWorkerGeminiRoot
    $account = Get-AgyPingEnvironment -ExeOverride $Cli -ProfileRoot $profile
    if (-not $account.Ok) { throw $account.Reason }

    # Startup code can run before any PreToolUse hook or terminal permission check.
    $customizationRoots = @((Join-Path $profile 'config'))
    $customizationRoots += @('.agents', '.agent', '_agents', '_agent' | ForEach-Object { Join-Path $WorkingDirectory $_ })
    # A repository's .gemini/config.json can add a personal customization directory with its own hooks.
    if (Test-Path -LiteralPath (Join-Path $WorkingDirectory '.gemini\config.json') -ErrorAction Stop) {
        throw 'Antigravity worker refuses a workspace .gemini/config.json (it can add customization directories).'
    }
    $plugins = [Collections.Generic.List[string]]::new()
    foreach ($root in $customizationRoots) {
        foreach ($relative in @('hooks.json', 'plugins.json')) {
            if (Test-Path -LiteralPath (Join-Path $root $relative) -ErrorAction Stop) {
                throw "Antigravity worker requires a profile and workspace without custom hooks or plugin manifests ($relative in $root)."
            }
        }
        $pluginRoot = Join-Path $root 'plugins'
        if (Test-Path -LiteralPath $pluginRoot -ErrorAction Stop) {
            if (-not (Test-Path -LiteralPath $pluginRoot -PathType Container)) { throw "Antigravity worker refuses a plugins path that is not a folder ($pluginRoot)." }
            foreach ($folder in @(Get-ChildItem -LiteralPath $pluginRoot -Directory -Force -ErrorAction Stop)) {
                if (-not $plugins.Contains($folder.Name)) { $plugins.Add($folder.Name) }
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
        catch { throw "Antigravity worker refuses unreadable MCP settings or MCP server definitions outside plugins ($mcpPath)." }
    }
    return @($plugins | Sort-Object)
}

function New-AgyWorkerPluginsJson {
    <# The workspace plugin manifest the runner writes for one session: it skips every listed plugin folder in
       every location, the personal profile included (https://antigravity.google/docs/customization-discovery). #>
    param([AllowEmptyCollection()][string[]]$Exclude)
    return ('{"exclude":' + (ConvertTo-Json -Compress -InputObject @($Exclude)) + '}')
}

function Assert-AgyWorkerPluginsExcluded {
    <# After the manifest is written: asks the CLI which plugins this workspace loads (a slash command, no model
       turn) and refuses unless each one is disabled or ships with the CLI itself. #>
    param([Parameter(Mandatory)][string]$Cli, [Parameter(Mandatory)][string]$WorkingDirectory, [Parameter(Mandatory)][string]$SettingsPath)
    $reply = Invoke-AgyCliProcess -Exe $Cli -ArgsList @('-p', '/plugin list', '--output-format', 'json', '--settings', $SettingsPath) -Cwd $WorkingDirectory -Timeout 90
    try { $doc = $reply.Out | ConvertFrom-Json -ErrorAction Stop } catch { $doc = $null }
    $command = Get-AgyJsonProperty -Object $doc -Name 'command'
    if ($reply.ExitCode -ne 0 -or [string](Get-AgyJsonProperty -Object $doc -Name 'status') -cne 'SUCCESS' -or
        [string](Get-AgyJsonProperty -Object $command -Name 'name') -cne 'plugin' -or [int](Get-AgyJsonProperty -Object $doc -Name 'num_turns') -ne 0) {
        throw 'Antigravity worker could not confirm which plugins the session loads (agy -p "/plugin list" gave no plugin list).'
    }
    $builtin = ((Join-Path (Get-AgyWorkerGeminiRoot) 'antigravity-cli\builtin\plugins') -replace '\\', '/').TrimEnd('/').ToLowerInvariant() + '/'
    foreach ($plugin in @(Get-AgyJsonProperty -Object (Get-AgyJsonProperty -Object $command -Name 'data') -Name 'plugins')) {
        if ($null -eq $plugin) { continue }
        if ((Get-AgyJsonProperty -Object $plugin -Name 'enabled') -eq $false) { continue }
        $path = ([string](Get-AgyJsonProperty -Object $plugin -Name 'path') -replace '\\', '/').ToLowerInvariant()
        if ($path -and $path.StartsWith($builtin) -and $path -notmatch '(^|/)\.\.(/|$)') { continue }
        throw ("Antigravity worker refused: plugin '{0}' would load in the worker session." -f [string](Get-AgyJsonProperty -Object $plugin -Name 'name'))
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
    <# `agy usage --json` -> @{ FiveHour; Weekly; Source = 'agy' } for one quota group (the Gemini one by
       default), or $null when the reply has no complete pair of windows (unavailable, never exhausted). #>
    param([AllowEmptyString()][string]$Text, [string]$Group = 'gemini')
    try { $doc = $Text | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    $data = Get-AgyJsonProperty -Object (Get-AgyJsonProperty -Object $doc -Name 'command') -Name 'data'
    # Not $group: PowerShell names are case-insensitive, so that is the [string]$Group parameter.
    $found = @(@(Get-AgyJsonProperty -Object $data -Name 'groups') | Where-Object {
            $null -ne $_ -and ([string](Get-AgyJsonProperty -Object $_ -Name 'name')) -match ('^(?i){0}\b' -f [regex]::Escape($Group)) }) | Select-Object -First 1
    if ($null -eq $found) { return $null }
    $windows = @{}
    foreach ($bucket in @(Get-AgyJsonProperty -Object $found -Name 'buckets')) {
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
    # `agy usage` makes no model turn and loads no plugins, so the plugin folders need no exclusion here.
    $null = Assert-AgyWorkerProfile -Cli $cli -WorkingDirectory $WorkingDirectory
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
    $protectedFiles = @('.git', $script:AgyWorkerHooksRelative, $script:AgyWorkerPluginsRelative) | ForEach-Object {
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
    <# The workspace hooks file: the mandatory queue guard (godot-launch-hook.js) before every tool call and,
       with RefinementStatePath, the live-refinement hook before every model call and when the agent stops. #>
    param([Parameter(Mandatory)][string]$GuardScript, [string]$RefinementScript = '', [string]$RefinementStatePath = '')
    $command = 'node "{0}" --antigravity' -f $GuardScript.Replace('\', '/')
    $hooks = [ordered]@{ 'afkmode-queue-guard' = [ordered]@{ PreToolUse = @([ordered]@{ matcher = '*'; hooks = @([ordered]@{ type = 'command'; command = $command; timeout = 10 }) }) } }
    if ($RefinementStatePath) {
        $live = { param($Mode) [ordered]@{ type = 'command'; command = ('node "{0}" {1} "{2}" --antigravity' -f $RefinementScript.Replace('\', '/'), $Mode, $RefinementStatePath.Replace('\', '/')); timeout = 10 } }
        $hooks['afkmode-queue-refinement'] = [ordered]@{ PreInvocation = @(& $live 'pre'); Stop = @(& $live 'stop') }
    }
    return ($hooks | ConvertTo-Json -Depth 8 -Compress)
}

function Test-AgyWorkerPluginsJsonText {
    <# Whether a file's text is exactly a manifest New-AgyWorkerPluginsJson writes (the queue's own). #>
    param([AllowEmptyString()][string]$Text)
    try { $doc = $Text | ConvertFrom-Json -ErrorAction Stop } catch { return $false }
    if ($doc -isnot [pscustomobject] -or @($doc.PSObject.Properties.Name) -join ',' -cne 'exclude') { return $false }
    $names = @($doc.exclude | ForEach-Object { if ($_ -is [string]) { $_ } })
    if ($names.Count -ne @($doc.exclude).Count) { return $false }
    return ((New-AgyWorkerPluginsJson -Exclude $names) -ceq $Text)
}

function New-AgyWorkerSandboxNote {
    <# The prompt text for what agy's sandbox changes in the common worker rules: file paths and git. #>
    param([Parameter(Mandatory)][string]$Worktree)
    return @"


## Your sandbox

- Your worktree root is ``$Worktree``. Every file you create or edit must be under it. It can sit inside another checkout of the same project, so check that an absolute path starts with this whole root.
- The review evidence folder (``AGENT_QUEUE_EVIDENCE_DIR``) is outside your sandbox. Keep evidence in this worktree's ``.agent-scratch/<task>/`` and list the files under ``evidence`` in the result; the host copies them.
- Git cannot run here, not even read-only commands: its data is outside the worktree. Work from the files themselves; the host does everything that needs git.
"@
}

function New-AgyWorkerCodeMap {
    <# Puts a copy of `afkmode godot` (the code map) in <worktree>\.agent-run\afkmode and returns the prompt text
       that names it. agy's sandbox cannot read an afkmode checkout, so an editable install fails there. The copy
       is only named, never put on PATH: the worker can write to its folder, and agy starts the guard hook by
       name. '' when the worktree has no Godot project or the installed afkmode has no code map. #>
    param([Parameter(Mandatory)][string]$Worktree)
    if (-not (Get-ChildItem -LiteralPath $Worktree -Filter 'project.godot' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1)) { return '' }
    $runDir = Join-Path $Worktree '.agent-run'
    $item = Get-Item -LiteralPath $runDir -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "The worktree's .agent-run is a link; refusing to write the code map there." }
    try {
        $afkmode = Get-Command afkmode.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $folder = Join-Path $runDir 'afkmode'
        Remove-QueueBrowserFolder -Path $folder
        # Started outside the worktree, so no project configuration of the worker's is read.
        $reply = Invoke-AgyCliProcess -Exe $afkmode.Source -ArgsList @('godot', 'portable', $folder) -Cwd ([IO.Path]::GetTempPath()) -Timeout 30
        if ($reply.ExitCode -ne 0) { throw $reply.Err.Trim() }
    }
    catch {
        Write-Host "No code map for this Antigravity run: $($_.Exception.Message)"
        return ''
    }
    return @'


## Code map

Your sandbox cannot run the installed `afkmode`. Wherever instructions say `afkmode godot ...`, run `.agent-run\afkmode\afkmode.cmd godot ...` from the worktree root instead: `map` (every script and what it owns), `symbol NAME`, `callers NAME`, `signals [NAME]`, `deps PATH_OR_CLASS`. It is always current and answers with exact `path:line`; use it before searching or opening files.
'@
}

function Remove-QueueAgyWorkerPlugins {
    # The queue's own plugin manifest, after the run or on recovery; a file of any other content is left.
    param([Parameter(Mandatory)][string]$Worktree, [switch]$RequireMatch)
    $path = Join-Path $Worktree $script:AgyWorkerPluginsRelative
    $parent = Get-Item -LiteralPath (Split-Path -Parent $path) -Force -ErrorAction SilentlyContinue
    if ($null -ne $parent -and $parent.PSIsContainer -and -not ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($null -ne $file -and -not $file.PSIsContainer -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            $file.Length -le 65536 -and (Test-AgyWorkerPluginsJsonText -Text ([IO.File]::ReadAllText($path)))) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            return
        }
    }
    if ($RequireMatch) { throw 'Antigravity worker plugin manifest was changed or removed during the run.' }
}

function Remove-QueueAgyWorkerHook {
    # On interruption the runner's finally may never execute. Only remove the queue's own hook and manifest.
    param([Parameter(Mandatory)][string]$Worktree, [switch]$RequireMatch)
    if (-not $RequireMatch) { Remove-QueueAgyWorkerPlugins -Worktree $Worktree }
    $path = Join-Path $Worktree $script:AgyWorkerHooksRelative
    $parent = Get-Item -LiteralPath (Split-Path -Parent $path) -Force -ErrorAction SilentlyContinue
    if ($null -ne $parent -and $parent.PSIsContainer -and -not ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($null -ne $file -and -not $file.PSIsContainer -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            # The queue's own hook as any engine wrote it: the guard path names the engine folder, which differs
            # once the watcher has updated since the run started (a hand-over or a restored recovery branch).
            $shapes = @((New-AgyWorkerHooksJson -GuardScript 'ANY-PATH/godot-launch-hook.js'),
                (New-AgyWorkerHooksJson -GuardScript 'ANY-PATH/godot-launch-hook.js' -RefinementScript 'ANY-PATH/live-refinement-hook.js' -RefinementStatePath 'ANY-PATH.json') |
                ForEach-Object { [regex]::Escape($_).Replace('ANY-PATH', '[^"\\]+') })
            if ($file.Length -le 4096 -and [IO.File]::ReadAllText($path) -cmatch "^($($shapes -join '|'))$") {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
                return
            }
        }
    }
    if ($RequireMatch) { throw 'Antigravity worker guard was changed or removed during the run.' }
}
