Set-StrictMode -Version Latest

# Helpers for manually pinging Antigravity's two subscription quota groups
# (antigravity:gemini, antigravity:claude-gpt) via one official agy CLI.
# 2026-11-30: Flash and standalone Argon retired; Carbon shares Gemini quota.
# See https://antigravity.google/docs/models.
# The ping never adds Antigravity to AutoOrder (workers are opt-in: AgentQueue.Antigravity.ps1) and
# never uses paid AI Credits / GCP / API keys.

$script:AgyBillingEnvironment = @(
    'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_APPLICATION_CREDENTIALS', 'AGY_ADC_AUTH',
    'GOOGLE_CLOUD_PROJECT', 'GOOGLE_CLOUD_QUOTA_PROJECT', 'GOOGLE_CLOUD_LOCATION',
    'GOOGLE_GENAI_USE_VERTEXAI', 'GOOGLE_GENAI_USE_GCA', 'GOOGLE_GENAI_USE_ENTERPRISE'
)

function Get-AgyPingPoolProfiles {
    return @(
        [pscustomobject]@{
            Provider = 'antigravity'; Name = 'gemini'; Key = 'antigravity:gemini'
            PoolLabel = 'Gemini Hydrogen/Neon/Carbon (shared pool)'; Home = ''
        },
        [pscustomobject]@{
            Provider = 'antigravity'; Name = 'claude-gpt'; Key = 'antigravity:claude-gpt'
            PoolLabel = 'Claude Sonnet/Opus (shared pool)'; Home = ''
        }
    )
}

function Test-AgyPingSettingsSafe {
    <# Verifies subscription-only Antigravity settings: useG1Credits off, no alternate API/GCP project. #>
    param([Parameter(Mandatory)]$Settings)
    if ($Settings -isnot [pscustomobject]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'Antigravity settings.json is not a JSON object.' }
    }
    $credits = $Settings.PSObject.Properties['useG1Credits']
    if ($credits -and (-not ($credits.Value -is [bool]) -or $credits.Value)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'Antigravity useG1Credits is enabled or has an unknown value; paid-credit fallback must be off.' }
    }
    $provider = $Settings.PSObject.Properties['modelProvider']
    if ($provider -and -not [string]::IsNullOrWhiteSpace([string]$provider.Value)) {
        return [pscustomobject]@{ Ok = $false; Reason = "Antigravity modelProvider is set ('$($provider.Value)'); subscription routing is unverified." }
    }
    $gcp = $Settings.PSObject.Properties['gcp']
    if ($gcp -and $gcp.Value -and $gcp.Value.PSObject.Properties['project'] -and
        -not [string]::IsNullOrWhiteSpace([string]$gcp.Value.project)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'Antigravity gcp.project is configured; paid GCP/Vertex billing must be off.' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Get-AgyPingEnvironment {
    <# Checks that agy.exe is installed and ~/.gemini/antigravity-cli/settings.json has paid credits disabled. #>
    param(
        [string]$ProfileRoot = '',
        [string]$ExeOverride = ''
    )
    $exe = $ExeOverride
    if (-not $exe) {
        $cmd = Get-Command agy.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) {
            return [pscustomobject]@{ Ok = $false; Exe = ''; Reason = 'agy.exe is not installed or missing from PATH.' }
        }
        $exe = $cmd.Source
    }
    $geminiRoot = if ($ProfileRoot) { $ProfileRoot } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini' }
    $settingsPath = Join-Path $geminiRoot 'antigravity-cli\settings.json'
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Exe = $exe; Reason = 'Antigravity CLI settings.json is missing (run agy once to create it).' }
    }
    try {
        $settings = [IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Exe = $exe; Reason = 'Antigravity settings.json is unreadable.' }
    }
    $check = Test-AgyPingSettingsSafe -Settings $settings
    if (-not $check.Ok) {
        return [pscustomobject]@{ Ok = $false; Exe = $exe; Reason = $check.Reason }
    }
    return [pscustomobject]@{ Ok = $true; Exe = $exe; Reason = '' }
}

function ConvertFrom-AgyModelsOutput {
    <# Parses `agy models` output (`<slug>\t<Display Name>`) into ordered objects. #>
    param([AllowEmptyString()][string]$Text)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in @([string]$Text -split "`r?`n")) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed -like 'Fetching *') { continue }
        $parts = $trimmed -split "`t", 2
        $slug = $parts[0].Trim()
        if ($slug -notmatch '^[a-z0-9][a-z0-9._-]*$') { continue }
        $display = if ($parts.Count -gt 1) { $parts[1].Trim() } else { $slug }
        [void]$list.Add([pscustomobject]@{ Slug = $slug; DisplayName = $display })
    }
    return @($list.ToArray())
}

function Get-AgyPoolCandidateModels {
    <# Returns ordered candidate model slugs from the local catalog for one Antigravity quota pool. #>
    param(
        [Parameter(Mandatory)][ValidateSet('gemini', 'claude-gpt')][string]$Pool,
        [Parameter(Mandatory)][object[]]$Catalog
    )
    $bySlug = @{}
    foreach ($item in @($Catalog)) {
        if ($null -ne $item -and $item.Slug) { $bySlug[[string]$item.Slug] = $item }
    }
    # For a one-word ping, use only Low effort standalone models. Never
    # spend a second Gemini turn to represent the former separate Argon row.
    # Restrict fallback to currently supported families, not stale catalog aliases.
    $preferred = switch ($Pool) {
        'gemini' { @('gemini-4-hydrogen-low', 'gemini-4-neon-low', 'gemini-4-carbon-low') }
        'claude-gpt' { @('claude-sonnet-5-5-low', 'claude-opus-5-5-low') }
    }
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($slug in $preferred) {
        if ($bySlug.ContainsKey($slug)) {
            [void]$candidates.Add($bySlug[$slug])
        }
    }
    return @($candidates.ToArray())
}

function Select-AgyPoolModel {
    <# Chooses the lightest locally supported model slug for one of the two Antigravity quota groups. #>
    param(
        [Parameter(Mandatory)][ValidateSet('gemini', 'claude-gpt')][string]$Pool,
        [Parameter(Mandatory)][object[]]$Catalog
    )
    $candidates = @(Get-AgyPoolCandidateModels -Pool $Pool -Catalog $Catalog)
    if ($candidates.Count -gt 0) { return $candidates[0] }
    return $null
}

function New-AgyPingSettingsJson {
    <# Strict read-only, zero-tool, credits-off session settings for a 1-turn Antigravity ping. #>
    $settings = [ordered]@{
        useG1Credits = $false
        modelProvider = ''
        allowNonWorkspaceAccess = $false
        toolPermission = 'request-review'
        permissions = [ordered]@{
            deny = @('write_file(*)', 'read_file(*)', 'command(*)', 'read_url(*)', 'execute_url(*)', 'mcp(*)')
            allow = @()
            ask = @()
        }
    }
    return ($settings | ConvertTo-Json -Compress -Depth 6)
}

function ConvertTo-AgyErrorText {
    <# An error field may be a string or an object; keep its codes and message readable. #>
    param($Value)
    if ($Value -is [string]) { return $Value }
    return (ConvertTo-Json -InputObject $Value -Compress -Depth 6)
}

function Get-AgyPingLoginStatus {
    <# `agy login --status` (no model turn, no browser): 'signed-in', 'signed-out' or 'unknown'. #>
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$Cwd)
    try { $reply = Invoke-AgyCliProcess -Exe $Exe -ArgsList @('login', '--status') -Cwd $Cwd -Timeout 30 }
    catch { return 'unknown' }
    if ($reply.ExitCode -eq 0) { return 'signed-in' }
    # An older CLI without the flag prints usage; that says nothing about the account.
    if ($reply.ExitCode -eq 1 -and "$($reply.Out) $($reply.Err)" -notmatch '(?i)usage|unknown|not defined') { return 'signed-out' }
    return 'unknown'
}

function ConvertFrom-AgyPingResult {
    <# Validates a stream-json Antigravity ping turn. Never treats exit 0 alone as success:
       checks init.model, ERROR step_update events, denied_actions, terminal status, and reply text. #>
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [AllowEmptyString()][string]$Stdout,
        [AllowEmptyString()][string]$Stderr,
        [Parameter(Mandatory)][string]$RequestedSlug,
        [string]$RequestedDisplayName = ''
    )
    $events = @()
    $invalidJson = $false
    try {
        $events = @(foreach ($line in ([string]$Stdout -split "`r?`n")) {
            if ($line.Trim()) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        })
    }
    catch { $invalidJson = $true }

    $initEvent = @($events | Where-Object { $_.PSObject.Properties['event'] -and $_.event -eq 'init' }) | Select-Object -First 1
    $resultEvent = @($events | Where-Object { $_.PSObject.Properties['event'] -and $_.event -eq 'result' }) | Select-Object -Last 1
    $terminal = if ($resultEvent -and $resultEvent.PSObject.Properties['result']) { $resultEvent.result } else { $null }

    $diagnostic = [string]$Stderr
    if ($terminal -and $terminal.PSObject.Properties['error'] -and $terminal.error) {
        $termErr = ConvertTo-AgyErrorText $terminal.error
        if (-not $diagnostic.Contains($termErr)) {
            $diagnostic = ($diagnostic + ' ' + $termErr).Trim()
        }
    }

    # A top-level error event carries the reason when no terminal result follows.
    foreach ($ev in @($events)) {
        if ($ev.PSObject.Properties['event'] -and $ev.event -eq 'error') {
            $text = ''
            foreach ($name in @('error', 'message')) {
                if ($ev.PSObject.Properties[$name] -and $ev.$name) { $text = ConvertTo-AgyErrorText $ev.$name; break }
            }
            if ($text -and -not $diagnostic.Contains($text)) { $diagnostic = ($diagnostic + ' ' + $text).Trim() }
        }
    }

    # Check tool-denial and ERROR step_update events even when exit code is 0.
    if ($terminal -and $terminal.PSObject.Properties['denied_actions'] -and @($terminal.denied_actions).Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = 'Antigravity reported denied_actions during ping.' }
    }
    foreach ($ev in @($events)) {
        if ($ev.PSObject.Properties['event'] -and $ev.event -eq 'step_update' -and
            $ev.PSObject.Properties['step_update'] -and $ev.step_update) {
            $su = $ev.step_update
            $st = if ($su.PSObject.Properties['state'] -and $su.state) { [string]$su.state }
                  elseif ($su.PSObject.Properties['status'] -and $su.status) { [string]$su.status }
                  else { '' }
            if ($st -ceq 'ERROR') {
                $errDetail = if ($su.PSObject.Properties['error'] -and $su.error) { ConvertTo-AgyErrorText $su.error }
                             elseif ($su.PSObject.Properties['message'] -and $su.message) { ConvertTo-AgyErrorText $su.message }
                             else { 'step_update state=ERROR' }
                return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity step error: $errDetail" }
            }
        }
    }

    if ($diagnostic -match '(?i)denied|permission|approval') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity permission refusal: $diagnostic" }
    }
    if ($diagnostic -match '(?i)\b429\b|resource_exhausted|quota|rate.limit|out of credits|exhausted') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity quota/rate limit: $diagnostic" }
    }
    if ($diagnostic -match '(?i)authenticat|\b(log|sign)(ged|ed)?[ -]?(in|out)\b|\b401\b|invalid_grant') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity authentication failed: $diagnostic" }
    }
    if ($diagnostic -match '(?i)invalid model selection|not recognized as a known model|model.*(not found|not supported|unavailable)|unknown model') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity model unavailable: $diagnostic" }
    }
    if ($ExitCode -ne 0) {
        $msg = if ($diagnostic) { $diagnostic } else { 'No diagnostic output.' }
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "exit ${ExitCode}: $msg" }
    }
    if ($invalidJson -or $null -eq $initEvent -or $null -eq $terminal) {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = 'Invalid or incomplete Antigravity stream-json output.' }
    }
    $termStatus = if ($terminal.PSObject.Properties['status']) { [string]$terminal.status } else { '' }
    if ($termStatus -cne 'SUCCESS') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Antigravity terminal status was '$termStatus' (expected SUCCESS)." }
    }
    $reportedModel = ''
    if ($initEvent.PSObject.Properties['init'] -and $initEvent.init -and $initEvent.init.PSObject.Properties['model']) {
        $reportedModel = [string]$initEvent.init.model
    }
    $allowedModels = @($RequestedSlug)
    if ($RequestedDisplayName) { $allowedModels += $RequestedDisplayName }
    if ($reportedModel -and ($allowedModels -cnotcontains $reportedModel)) {
        return [pscustomobject]@{ Ok = $false; Model = $reportedModel; Reason = "Model substituted: requested '$RequestedSlug', got '$reportedModel'." }
    }
    $replyText = ''
    if ($terminal.PSObject.Properties['response'] -and $terminal.response) {
        $replyText = [string]$terminal.response
    }
    elseif ($terminal.PSObject.Properties['output'] -and $terminal.output) {
        $replyText = [string]$terminal.output
    }
    elseif ($terminal.PSObject.Properties['text'] -and $terminal.text) {
        $replyText = [string]$terminal.text
    }
    if ($replyText -and $replyText -notmatch '(?i)\bOK\b') {
        return [pscustomobject]@{ Ok = $false; Model = $RequestedSlug; Reason = "Unexpected ping reply text: '$($replyText.Trim())'." }
    }
    return [pscustomobject]@{ Ok = $true; Model = $(if ($reportedModel) { $reportedModel } else { $RequestedSlug }); Reason = '' }
}

function Invoke-AgyCliProcess {
    <# Runs agy.exe in a clean process with all Google/Gemini API & GCP billing env vars stripped. #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$ArgsList,
        [Parameter(Mandatory)][string]$Cwd,
        [string]$StdinText = '',
        [int]$Timeout = 90
    )
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.WorkingDirectory = $Cwd
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = ($StdinText -ne '')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8
    foreach ($key in ($script:AgyBillingEnvironment + @(
            'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN', 'AGENT_QUEUE_GITHUB_USER'))) {
        $null = $psi.EnvironmentVariables.Remove($key)
    }
    $psi.Arguments = (@($ArgsList) | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $_ }
    }) -join ' '

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try {
        if (-not $p.Start()) { throw 'Could not start agy.exe.' }
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if ($StdinText -ne '') {
            $bytes = $utf8.GetBytes($StdinText)
            $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $p.StandardInput.BaseStream.Close()
        }
        if (-not $p.WaitForExit($Timeout * 1000)) {
            try { $p.Kill() } catch { }
            throw "agy.exe timed out after $Timeout seconds."
        }
        $p.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $p.ExitCode
            Out = [string]$outTask.GetAwaiter().GetResult()
            Err = [string]$errTask.GetAwaiter().GetResult()
        }
    }
    finally { $p.Dispose() }
}

function Get-AgySupportedModels {
    <# Runs `agy models` (zero model turns) to discover locally supported model slugs. #>
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$Cwd, [int]$Timeout = 30)
    $reply = Invoke-AgyCliProcess -Exe $Exe -ArgsList @('models') -Cwd $Cwd -Timeout $Timeout
    if ($reply.ExitCode -ne 0) {
        $msg = ($reply.Err + ' ' + $reply.Out).Trim()
        throw "agy models failed (exit $($reply.ExitCode)): $msg"
    }
    return @(ConvertFrom-AgyModelsOutput -Text $reply.Out)
}

function Invoke-AgyPoolPing {
    <# Sends at most one minimal, bounded, credits-off turn for a single Antigravity pool.
       Falls back to the next candidate model only when a model is unsupported or fails to start a conversation. #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        $ModelEntry = $null,
        [object[]]$CandidateModels = @(),
        [Parameter(Mandatory)][string]$Cwd,
        [int]$Timeout = 90
    )
    $models = @($CandidateModels)
    if ($models.Count -eq 0 -and $null -ne $ModelEntry) { $models = @($ModelEntry) }
    if ($models.Count -eq 0) { throw 'No Antigravity candidate model provided.' }

    for ($i = 0; $i -lt $models.Count; $i++) {
        $entry = $models[$i]
        $settingsFile = Join-Path $Cwd ('agy-ping-settings-' + [guid]::NewGuid().ToString('N') + '.json')
        [IO.File]::WriteAllText($settingsFile, (New-AgyPingSettingsJson), (New-Object System.Text.UTF8Encoding($false)))
        try {
            $argsList = @(
                '-p', 'Reply exactly OK.',
                '--model', [string]$entry.Slug,
                '--disable-slash-commands',
                '--output-format', 'stream-json',
                '--print-timeout', ('{0}s' -f $Timeout),
                '--settings', $settingsFile
            )
            $reply = Invoke-AgyCliProcess -Exe $Exe -ArgsList $argsList -Cwd $Cwd -Timeout $Timeout
            $parsed = ConvertFrom-AgyPingResult -ExitCode $reply.ExitCode -Stdout $reply.Out -Stderr $reply.Err `
                -RequestedSlug ([string]$entry.Slug) -RequestedDisplayName ([string]$entry.DisplayName)
            if ($parsed.Ok) {
                return ("OK ({0})" -f [string]$entry.Slug)
            }
            $canFallback = $parsed.Reason -match '(?i)(empty conversation id|model unavailable|invalid model selection|not recognized as a known model|model.*(not found|not supported|unavailable)|unknown model)'
            if ($i -lt ($models.Count - 1) -and $canFallback) { continue }
            throw $parsed.Reason
        }
        finally {
            Remove-Item -LiteralPath $settingsFile -ErrorAction SilentlyContinue
        }
    }
    throw 'No compatible Antigravity ping model succeeded.'
}
