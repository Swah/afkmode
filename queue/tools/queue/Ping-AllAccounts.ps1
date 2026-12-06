[CmdletBinding()]
param(
    [Alias('NoHello')][switch]$NoPing,
    [Alias('ForceHello')][switch]$ForcePing,
    [ValidateRange(2, 30)][int]$ProbeDelaySeconds = 3,
    [string]$Account = '',
    [ValidateRange(15, 300)][int]$TimeoutSeconds = 90
)

# Start untouched Codex windows; ping Claude subscriptions and display all available quota data. Independent of the queue:
# no task is claimed and disabled accounts are included. PowerShell 7 executes the work.
# Windows PowerShell 5.1 is the default host on many Windows machines; relaunch in pwsh
# automatically so calling this .ps1 directly behaves like the double-click launcher.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($null -eq $pwsh) {
        throw 'PowerShell 7 (pwsh.exe) is required. Install PowerShell 7 or add pwsh.exe to PATH.'
    }
    $forward = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($NoPing) { $forward += '-NoPing' }
    if ($ForcePing) { $forward += '-ForcePing' }
    $forward += @('-ProbeDelaySeconds', [string]$ProbeDelaySeconds)
    if (-not [string]::IsNullOrWhiteSpace($Account)) { $forward += @('-Account', $Account) }
    $forward += @('-TimeoutSeconds', [string]$TimeoutSeconds)
    & $pwsh.Source @forward
    exit $LASTEXITCODE
}
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')
. (Join-Path $PSScriptRoot 'AccountPing.Quota.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.AgyPing.ps1')
if ($NoPing -and $ForcePing) { throw 'Choose either -NoPing or -ForcePing, not both.' }
# This standalone process must not let ambient API billing override the saved profile.
Remove-Item Env:OPENAI_API_KEY -ErrorAction SilentlyContinue

function Get-AllPingAccounts {
    param($Config)
    $list = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @(Get-QueueAccounts -Config $Config)) {
        if ($entry.Provider -notin @('codex', 'claude')) { continue }
        # The API-credits account has no login to keep warm, and a ping would spend credits.
        if (Test-QueueApiAccount $entry) { continue }
        if ($seen.Add([string]$entry.Key)) { $list.Add($entry) }
    }
    # PingAccounts: profiles that are valid logins but not part of the queue (same entry shape as Accounts).
    $extra = Get-QueueConfigValue -Config $Config -Name 'PingAccounts' -Default @()
    foreach ($entry in @(Get-QueueAccounts -Config @{ Accounts = @($extra) })) {
        if ($entry.Provider -notin @('codex', 'claude') -or (Test-QueueApiAccount $entry)) { continue }
        if ($seen.Add([string]$entry.Key)) { $list.Add($entry) }
    }
    # One official agy CLI, two current Antigravity quota groups.
    foreach ($pool in @(Get-AgyPingPoolProfiles)) {
        if ($seen.Add([string]$pool.Key)) { $list.Add($pool) }
    }
    return @($list)
}

function Invoke-AccountPingProcess {
    param([string]$Exe, [string[]]$ArgsList, [string]$Cwd, [string]$HomeKey,
          [string]$ProfileHome, [int]$Timeout)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    $psi.WorkingDirectory = $Cwd
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # The selected profile must use its saved subscription, never an ambient API key.
    foreach ($key in @('OPENAI_API_KEY', 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN',
                        'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY')) {
        $null = $psi.Environment.Remove($key)
    }
    $psi.Environment[$HomeKey] = $ProfileHome
    foreach ($arg in $ArgsList) { [void]$psi.ArgumentList.Add($arg) }
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = $psi
    try {
        if (-not $p.Start()) { throw 'Could not start CLI.' }
        $stdoutTask = $p.StandardOutput.ReadToEndAsync()
        $stderrTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($Timeout * 1000)) {
            try { $p.Kill($true) } catch { }
            throw "CLI timed out after $Timeout seconds."
        }
        $p.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $p.ExitCode
            Out = [string]$stdoutTask.GetAwaiter().GetResult()
            Err = [string]$stderrTask.GetAwaiter().GetResult()
        }
    }
    finally { $p.Dispose() }
}

function Get-AccountPingError {
    param($Reply)

    # Claude exits nonzero with structured JSON on stdout; the actual explanation is
    # in "result" or "error", not in the beginning of the object. Codex usually puts
    # the actionable message at the *end* of verbose stderr, after its session banner.
    $message = ''
    $data = $null
    try { $data = $Reply.Out | ConvertFrom-Json -ErrorAction Stop } catch { }
    if ($null -ne $data) {
        foreach ($property in @('error', 'result', 'message', 'subtype')) {
            $value = $data.PSObject.Properties[$property]
            if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value.Value)) {
                $message = [string]$value.Value
                break
            }
        }
    }
    if (-not $message) {
        $raw = @([string]$Reply.Err, [string]$Reply.Out) -join "`n"
        $lines = @($raw -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $interesting = @($lines | Where-Object {
            $_ -match '(?i)(error|failed|unauthori[sz]ed|token|login|log in|not supported|not available|not found|model_not_found|quota|rate limit|usage limit|\b401\b|\b429\b)'
        })
        if ($interesting.Count -gt 0) {
            $message = (@($interesting | Select-Object -Last 3) -join ' | ')
        }
        elseif ($lines.Count -gt 0) {
            $message = [string]$lines[-1]
        }
    }
    $message = $message -replace '(?i)Bearer\s+\S+', 'Bearer [redacted]'
    $message = $message -replace '(?i)sk-[a-z0-9_-]{12,}', '[redacted]'
    $message = $message -replace '(?i)(access_token|refresh_token|id_token)["'':=\s]+[a-z0-9_.-]{16,}', '$1=[redacted]'
    $message = ($message -replace '\s+', ' ').Trim()
    if ($message.Length -gt 600) { $message = $message.Substring(0, 600) + '...' }
    if (-not $message) { $message = 'No diagnostic output.' }
    return ("exit {0}: {1}" -f $Reply.ExitCode, $message)
}

function Invoke-CodexAccountPing {
    param($Profile, [string]$Exe, [string]$Cwd, [int]$Timeout)

    # An account entry may list PingModels to try first (a model verified on that login); every profile
    # then falls back to the cheaper Luna models.
    $preferred = if ($null -ne $Profile.PSObject.Properties['PingModels']) { @($Profile.PingModels) } else { @() }
    $models = @($preferred + @('gpt-6-luna', 'gpt-5.6-luna') | Select-Object -Unique)
    for ($i = 0; $i -lt $models.Count; $i++) {
        $model = $models[$i]
        # Match the known-good isolated preflight: user config and repo hooks must
        # not interfere with a one-line subscription ping.
        $argsList = @('exec', '--skip-git-repo-check', '--ignore-user-config',
                      '--ephemeral', '--json', '--sandbox', 'read-only',
                      '--cd', $Cwd, '--model', $model,
                      '--config', "model_reasoning_effort='low'",
                      '--config', 'features.hooks=false')
        if ($env:OS -eq 'Windows_NT') { $argsList += @('--config', ('windows.sandbox="{0}"' -f $Profile.WindowsSandbox)) }
        $argsList += 'Reply exactly OK.'
        $reply = Invoke-AccountPingProcess -Exe $Exe -ArgsList $argsList -Cwd $Cwd -HomeKey 'CODEX_HOME' -ProfileHome $Profile.Home -Timeout $Timeout
        if ($reply.ExitCode -eq 0) {
            # The exit status indicates a completed Codex request. Avoid treating
            # auth/quota errors (exit 1) as success, even if they print text.
            return "OK ($model)"
        }
        $reason = Get-AccountPingError $reply
        $modelUnsupported = $reason -match '(?i)(model_not_found|model.{0,100}(?:not supported|not available|not found|unsupported|no access|does not exist)|unknown model)'
        if ($i -lt ($models.Count - 1) -and $modelUnsupported) { continue }
        throw $reason
    }
    throw 'No compatible Codex ping model was accepted.'
}

function Invoke-ClaudeAccountPing {
    param($Profile, [string]$Exe, [string]$Cwd, [int]$Timeout)
    # Plain model turn: modern Claude -p /usage only returns the zero-token local command cost.
    foreach ($model in @('haiku', '')) {
        $argsList = @('-p', 'Reply exactly OK.', '--output-format', 'json',
                      '--setting-sources', 'user', '--max-turns', '1')
        if ($model) { $argsList += @('--model', $model) }
        $reply = Invoke-AccountPingProcess -Exe $Exe -ArgsList $argsList -Cwd $Cwd -HomeKey 'CLAUDE_CONFIG_DIR' -ProfileHome $Profile.Home -Timeout $Timeout
        if ($reply.ExitCode -eq 0) {
            $data = $null
            try { $data = $reply.Out | ConvertFrom-Json -ErrorAction Stop } catch { }
            if ($null -ne $data -and $data.is_error -ne $true -and
                [string]$data.result -match '^\s*OK[.!]?\s*$') {
                if ($model) { return "OK ($model)" }
                return 'OK (default)'
            }
            throw 'Claude returned no successful model answer.'
        }
        $reason = Get-AccountPingError $reply
        if ($model -and $reason -match '(?i)(model_not_found|model.*not supported|unknown model|unsupported model)') { continue }
        throw $reason
    }
    throw 'Claude failed to complete a model turn.'
}

function Invoke-CodexPingDashboard {
    param($Profile, [string]$Exe, [string]$Root, [string]$Scratch, [int]$Timeout, [int]$Delay,
          [switch]$Inspect, [switch]$Force)
    $client = $null
    $status = 'not pinged'
    $details = [Collections.Generic.List[string]]::new()
    $five = $null; $week = $null; $other = $null; $banked = 'unavailable'; $bankedCount = 'unavailable'
    $identity = ''; $failed = $false
    try {
        $client = Start-CodexRateLimitAppServerClient -CodexPath $Exe -CodexHome $Profile.Home -WorkingDirectory $Root -TimeoutSeconds 30
        $accountReply = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'account/read' -Params ([ordered]@{ refreshToken = $false })
        $account = Get-CodexRateLimitProperty -Object $accountReply -Name 'account'
        if ($null -eq $account) { throw 'LOGIN REQUIRED: account/read returned no account.' }
        $type = [string](Get-CodexRateLimitProperty -Object $account -Name 'type')
        if ($type -ne 'chatgpt') { throw 'Profile is not a ChatGPT subscription; no model request sent.' }
        $email = [string](Get-CodexRateLimitProperty -Object $account -Name 'email')
        $plan = [string](Get-CodexRateLimitProperty -Object $account -Name 'planType')
        $identity = "$email ($plan)"
        Write-Host "  Account: $identity"
        $expectedPlan = if ($null -ne $Profile.PSObject.Properties['ExpectedPlan']) { [string]$Profile.ExpectedPlan } else { '' }
        if ($expectedPlan -and $plan -notlike "*$expectedPlan*") {
            $details.Add("Expected plan '$expectedPlan', got '$plan'; verify the logged-in workspace.")
        }
        $fingerprint = Get-AccountFingerprint -Account $account
        # Identity-bound state shared by every dashboard that uses this profile: running one should not
        # trigger an unnecessary second weekly starter.
        $statePath = Join-Path $Profile.Home '.agentqueue-weekly-quota.json'
        $saved = Read-StarterState -Path $statePath
        $savedActive = Test-StarterStateActive -State $saved -AccountFingerprint $fingerprint
        $raw = $null
        try { $raw = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'account/rateLimits/read' }
        catch { $details.Add('Initial Codex quota read unavailable.') }
        $otherWindows = @(Get-CodexRateLimitAllWindows -RateLimitResponse $raw | Where-Object { $_.WindowDurationMins -gt 300 -and $_.WindowDurationMins -ne 10080 } | Sort-Object WindowDurationMins -Descending)
        if ($otherWindows.Count -gt 0) { $other = $otherWindows[0] }
        $weekly = Measure-QuotaState -Client $client -DelaySeconds $Delay -WindowDurationMins 10080 -WindowName 'weekly'
        $session = Measure-QuotaState -Client $client -DelaySeconds $Delay -WindowDurationMins 300 -WindowName '5-hour'
        $week = $weekly.Window; $five = $session.Window
        $banked = Format-CodexBankedResetExpiration -RateLimitResponse $raw
        $bankedCount = Get-CodexBankedResetCount -RateLimitResponse $raw
        $details.Add("5h: $($session.State); weekly: $($weekly.State)")
        if ($null -eq $week -and $savedActive) { $details.Add(('Assumed weekly reset: {0}' -f [DateTimeOffset]::FromUnixTimeSeconds([long]$saved.assumedResetAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm zzz'))) }
        $needsPing = Get-PingCodexStartDecision -Weekly $weekly -FiveHour $session -SavedStateActive $savedActive -HasOtherLongWindow ($null -ne $other -and $null -eq $week) -ForcePing:$Force
        if ($Inspect) {
            if ($needsPing) { $status = 'would ping' }
        }
        elseif ($needsPing) {
            try {
                $status = Invoke-CodexAccountPing -Profile $Profile -Exe $Exe -Cwd $Scratch -Timeout $Timeout
                $started = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                # Record a successful starter, never a failed turn. Preserve an active
                # weekly assumption on a later 5-hour-only ping instead of sliding it.
                if ($null -eq $other -or $null -ne $week) {
                    $confirmed = if ($weekly.State -eq 'Active' -and $null -ne $week) { $week.ResetsAt } else { $null }
                    $assumed = if ($null -ne $confirmed) { [long]$confirmed } elseif ($savedActive) { [long]$saved.assumedResetAt } else { $started + 604800L }
                    try { Write-StarterState -Path $statePath -AccountFingerprint $fingerprint -LastStarterAt $started -AssumedResetAt $assumed -ConfirmedResetAt $confirmed }
                    catch { $details.Add('Could not save non-secret starter state.') }
                }
            }
            catch { $status = 'FAILED'; $failed = $true; $details.Add($_.Exception.Message) }
            # Even a failed ping can leave useful quota data. Do not convert a
            # successful model turn into a failure just because telemetry is absent.
            try {
                $raw = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'account/rateLimits/read'
                $five = Find-CodexRateLimitWindow -RateLimitResponse $raw -WindowDurationMins 300
                $week = Find-CodexRateLimitWindow -RateLimitResponse $raw -WindowDurationMins 10080
                $banked = Format-CodexBankedResetExpiration -RateLimitResponse $raw
                $bankedCount = Get-CodexBankedResetCount -RateLimitResponse $raw
                $otherWindows = @(Get-CodexRateLimitAllWindows -RateLimitResponse $raw | Where-Object { $_.WindowDurationMins -gt 300 -and $_.WindowDurationMins -ne 10080 } | Sort-Object WindowDurationMins -Descending)
                $other = if ($otherWindows.Count -gt 0) { $otherWindows[0] } else { $null }
            }
            catch { $details.Add('Post-ping quota read unavailable; retaining earlier observation.') }
        }
        else { $status = if ($savedActive -and $weekly.State -ne 'Active') { 'already started (saved)' } elseif ($null -ne $other -and $null -eq $week) { 'other quota window' } else { 'already active' } }
    }
    catch { $failed = $true; $status = 'FAILED'; $details.Add('Codex account/telemetry probe failed; no additional model request sent.') }
    finally { Stop-CodexRateLimitAppServerClient -Client $client }
    return [pscustomobject]@{ Status = $status; Failed = $failed; FiveHour = $five; Weekly = $week; Other = $other; Banked = $banked; BankedCount = $bankedCount; Detail = ($details -join ' | ') }
}

function ConvertFrom-ClaudeOAuthWindow {
    param([AllowNull()]$Raw)
    if ($null -eq $Raw) { return $null }
    $used = Get-CodexRateLimitProperty -Object $Raw -Name 'utilization'
    if ($null -eq $used) { return $null }
    $percent = 0.0
    if (-not [double]::TryParse([string]$used, [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$percent)) { return $null }
    if ($percent -lt 0 -or $percent -gt 200) { return $null }
    $resetValue = Get-CodexRateLimitProperty -Object $Raw -Name 'resets_at'
    $resetText = if ($resetValue -is [datetime] -or $resetValue -is [datetimeoffset]) { $resetValue.ToString('o') } else { [string]$resetValue }
    $parsed = [DateTimeOffset]::MinValue
    $resetAt = $null
    if ([DateTimeOffset]::TryParse($resetText, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        $resetAt = $parsed.ToUnixTimeSeconds()
    }
    return [pscustomobject]@{ UsedPercent = $percent; ResetsAt = $resetAt }
}

function Get-ClaudeOAuthWindows {
    param([string]$ProfileHome, [string]$Exe)
    $file = Join-Path $ProfileHome '.credentials.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw 'Missing Claude credentials.' }
    $doc = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    $oauth = Get-CodexRateLimitProperty -Object $doc -Name 'claudeAiOauth'
    $token = [string](Get-CodexRateLimitProperty -Object $oauth -Name 'accessToken')
    if (-not $token) { throw 'Missing Claude OAuth token.' }
    $expiry = Get-CodexRateLimitProperty -Object $oauth -Name 'expiresAt'
    if ($null -ne $expiry -and [long]$expiry -le [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) { throw 'Token expired.' }
    $version = '2.1'
    try {
        $versionText = ((& $Exe --version 2>$null) | Out-String).Trim()
        $match = [regex]::Match($versionText, '\d+\.\d+\.\d+')
        if ($match.Success) { $version = $match.Value }
    }
    catch { }
    # Undocumented, read-only endpoint. No stored response, token logging or automatic retry.
    $headers = @{
        Authorization = "Bearer $token"
        'anthropic-beta' = 'oauth-2025-04-20'
        Accept = 'application/json'
    }
    $usage = Invoke-RestMethod -Method Get -Uri 'https://api.anthropic.com/api/oauth/usage' -Headers $headers -UserAgent "claude-cli/$version (external, cli)" -TimeoutSec 12 -MaximumRedirection 0
    $banked = 'unavailable'; $bankedCount = 'unavailable'
    try {
        $grantUsage = Invoke-RestMethod -Method Get -Uri 'https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1' -Headers $headers -UserAgent "claude-cli/$version (external, cli)" -TimeoutSec 12 -MaximumRedirection 0
        $grants = ConvertFrom-ClaudeBankedResetJson -Text ($grantUsage | ConvertTo-Json -Depth 20 -Compress)
        $banked = Format-ClaudeBankedResetExpiration $grants
        $bankedCount = Get-ClaudeBankedResetCount $grants
    }
    catch { } # Grant telemetry must not hide ordinary usage.
    return [pscustomobject]@{
        FiveHour = ConvertFrom-ClaudeOAuthWindow (Get-CodexRateLimitProperty -Object $usage -Name 'five_hour')
        Weekly   = ConvertFrom-ClaudeOAuthWindow (Get-CodexRateLimitProperty -Object $usage -Name 'seven_day')
        Banked = $banked
        BankedCount = $bankedCount
    }
}

function Format-WindowUsage {
    param([AllowNull()]$Window)
    if ($null -eq $Window -or $null -eq $Window.UsedPercent) { return 'unavailable' }
    return ('{0:0.#}%' -f [double]$Window.UsedPercent)
}

function Format-WindowReset {
    param([AllowNull()]$Window)
    if ($null -eq $Window -or $null -eq $Window.ResetsAt) { return 'unknown' }
    return [DateTimeOffset]::FromUnixTimeSeconds([long]$Window.ResetsAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm zzz')
}

$root = Get-QueueRepoRoot
if (-not $env:USERPROFILE) { throw 'USERPROFILE must be set.' }
$config = Get-QueueConfig -RepoRoot $root
$profiles = @(Get-AllPingAccounts $config | Where-Object { -not $Account -or $_.Name -eq $Account -or $_.Key -eq $Account })
if ($profiles.Count -eq 0) { throw "No subscription account matches '$Account'." }

$codexExe = $null
$claudeExe = $null
$agyEnv = $null
$agyCatalog = $null
$agyCatalogError = ''
$rows = [Collections.Generic.List[object]]::new()
$failed = 0
# A unique, script-owned scratch folder. No changes to the checkout or queue bookkeeping.
$scratchParent = Join-Path $root '.agent-scratch'
$scratch = Join-Path $scratchParent ('account-ping-' + [guid]::NewGuid().ToString('N'))
if (-not $NoPing) {
    if (-not (Test-Path -LiteralPath $scratchParent -PathType Container)) {
        New-Item -ItemType Directory -Path $scratchParent | Out-Null
    }
    New-Item -ItemType Directory -Path $scratch | Out-Null
    New-Item -ItemType File -Path (Join-Path $scratch '.gdignore') | Out-Null
}
try {
    foreach ($profile in $profiles) {
        Write-Host ("Checking {0}..." -f $profile.Key)
        $status = if ($NoPing) { 'not pinged' } else { 'pending' }
        $details = [Collections.Generic.List[string]]::new()
        $five = $null
        $week = $null
        $other = $null
        $banked = 'unavailable'; $bankedCount = 'unavailable'
        $canProbe = $true
        $agyModel = $null
        $agyModels = @()

        try {
            if ($profile.Provider -eq 'antigravity') {
                if ($null -eq $agyEnv) {
                    $agyEnv = Get-AgyPingEnvironment
                }
                if (-not $agyEnv.Ok) { throw $agyEnv.Reason }
                if ($null -eq $agyCatalog -and -not $agyCatalogError) {
                    try {
                        $agyCatalog = @(Get-AgySupportedModels -Exe $agyEnv.Exe -Cwd $root -Timeout 30)
                    }
                    catch {
                        $agyCatalogError = $_.Exception.Message
                    }
                }
                if ($agyCatalogError) { throw $agyCatalogError }
                $agyModels = @(Get-AgyPoolCandidateModels -Pool $profile.Name -Catalog $agyCatalog)
                if ($agyModels.Count -eq 0) {
                    throw ("No supported agy model slug found for pool '{0}' via 'agy models'." -f $profile.Name)
                }
                $agyModel = $agyModels[0]
            }
            else {
                $auth = if ($profile.Provider -eq 'codex') { 'auth.json' } else { '.credentials.json' }
                if (-not (Test-Path -LiteralPath (Join-Path $profile.Home $auth) -PathType Leaf)) {
                    throw 'LOGIN REQUIRED: profile credentials file is missing.'
                }
                if ($profile.Provider -eq 'codex') {
                    if (-not $codexExe) { $codexExe = Get-CodexRateLimitExecutable }
                }
                else {
                    if (-not $claudeExe) { $claudeExe = Get-ClaudeRateLimitExecutable }
                }
            }
        }
        catch {
            $canProbe = $false
            $status = 'FAILED'
            $failed++
            $details.Add($_.Exception.Message)
        }

        if ($canProbe -and $profile.Provider -eq 'antigravity') {
            if ($NoPing) {
                $status = ("not pinged ({0})" -f $agyModel.Slug)
            }
            else {
                try {
                    $status = Invoke-AgyPoolPing -Exe $agyEnv.Exe -CandidateModels $agyModels -Cwd $scratch -Timeout $TimeoutSeconds
                }
                catch {
                    $status = 'FAILED'
                    $failed++
                    $details.Add($_.Exception.Message)
                }
            }
            # agy CLI exposes no documented per-pool usage percentage endpoint; never guess.
            $details.Add('Antigravity CLI per-pool quota usage is unavailable (use Antigravity Desktop swarm models for live percentages).')
        }
        elseif ($canProbe -and $profile.Provider -eq 'codex') {
            $probe = Invoke-CodexPingDashboard -Profile $profile -Exe $codexExe -Root $root -Scratch $scratch -Timeout $TimeoutSeconds -Delay $ProbeDelaySeconds -Inspect:$NoPing -Force:$ForcePing
            $status = $probe.Status
            if ($probe.Failed) { $failed++ }
            $five = $probe.FiveHour; $week = $probe.Weekly; $other = $probe.Other; $banked = $probe.Banked; $bankedCount = $probe.BankedCount
            if ($probe.Detail) { $details.Add($probe.Detail) }
        }
        elseif ($canProbe) {
            # Preserve the Claude starter. Unlike Codex
            # detection, Claude does not expose the same sliding-anchor behavior.
            if (-not $NoPing) {
                try { $status = Invoke-ClaudeAccountPing -Profile $profile -Exe $claudeExe -Cwd $scratch -Timeout $TimeoutSeconds }
                catch { $status = 'FAILED'; $failed++; $details.Add($_.Exception.Message) }
            }
            try {
                $windows = Get-ClaudeOAuthWindows -ProfileHome $profile.Home -Exe $claudeExe
                $five = $windows.FiveHour; $week = $windows.Weekly; $banked = $windows.Banked; $bankedCount = $windows.BankedCount
                if ($null -eq $five -and $null -eq $week) { $details.Add('Quota windows not provided by this account.') }
            }
            catch { $details.Add('Claude quota read unavailable (OAuth endpoint/token; independent of ping).') }
        }
        if ($null -ne $other) {
            $details.Add(("Other quota ({0} min): {1}, reset {2}" -f $other.WindowDurationMins, (Format-WindowUsage $other), (Format-WindowReset $other)))
        }
        $rows.Add([pscustomobject]@{
            Account = $profile.Key; Ping = $status
            '5h used' = Format-WindowUsage $five
            '5h reset' = Format-WindowReset $five
            'Weekly used' = Format-WindowUsage $week
            'Next weekly reset' = Format-WindowReset $week
            'Banked resets' = $bankedCount
            'Banked reset expiry' = $banked
            Detail = ($details -join ' | ')
        })
    }
}
finally {
    if (-not $NoPing -and (Test-Path -LiteralPath $scratch)) {
        Remove-Item -LiteralPath $scratch -Recurse -ErrorAction SilentlyContinue
    }
}
Write-Host ''
Write-Host 'All subscription accounts'
$rows | Format-Table Account, Ping, '5h used', 'Weekly used', 'Next weekly reset' -AutoSize
Write-Host ''
Write-Host 'Banked resets (read-only)'
foreach ($row in $rows) {
    if ($row.Account -like 'antigravity:*') { continue }
    Write-Host (Format-PingBankedResetLine -Account $row.Account -Count $row.'Banked resets' -Expiry $row.'Banked reset expiry')
    Write-Host ("    5h reset: {0}" -f $row.'5h reset')
}
foreach ($row in $rows) { if ($row.Detail) { Write-Host ("  {0}: {1}" -f $row.Account, $row.Detail) } }
if ($NoPing) { Write-Host ("Inspected {0} profiles (no model requests)." -f $rows.Count) }
else {
    $pinged = @($rows | Where-Object { $_.Ping -like 'OK*' }).Count
    Write-Host ("Successful pings: {0}; skipped: {1}; failed: {2}." -f $pinged, ($rows.Count - $failed - $pinged), $failed)
}
if ($failed) { exit 1 }
exit 0
