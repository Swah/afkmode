Set-StrictMode -Version Latest

# Read-only usage windows for Codex and Claude accounts, plus the scoring used to rank accounts.
# Codex and Claude rate-limit readers and the capacity window model.
#
# Neither reader starts a model turn, so comparing accounts costs nothing from any of them:
#   Codex  -> `codex app-server` JSON-RPC `account/rateLimits/read`
#   Claude -> `claude -p /usage` text, parsed
# Both return @{ FiveHour = @{ UsedPercent; ResetsAt (unix s) }; Weekly = @{ ... } } ($null parts allowed).
# Everything must run under Windows PowerShell 5.1 (no ProcessStartInfo.ArgumentList, no ConvertFrom-Json -Depth).

# ---- Codex ------------------------------------------------------------------------------------

function Get-CodexRateLimitProperty {
    param([AllowNull()]$Object, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-CodexRateLimitExecutable {
    $configured = [string]$env:CODEX_CLI_PATH
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if (-not (Test-Path -LiteralPath $configured -PathType Leaf)) { throw "CODEX_CLI_PATH does not point at an existing file: $configured" }
        return [IO.Path]::GetFullPath($configured)
    }
    $command = Get-Command codex.exe -ErrorAction SilentlyContinue
    if ($null -eq $command) { $command = Get-Command codex -ErrorAction SilentlyContinue }
    if ($null -eq $command) { throw 'No Codex CLI was found. Install it or set CODEX_CLI_PATH.' }
    return [string]$command.Source
}

function Read-CodexRateLimitAppServerResponse {
    param([Parameter(Mandatory)]$Client, [Parameter(Mandatory)][int]$RequestId, [Parameter(Mandatory)][string]$Method)
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $Client.TimeoutSeconds) {
        if ($Client.Process.HasExited) {
            $stderr = ''
            try { if ($Client.StderrTask.IsCompleted) { $stderr = [string]$Client.StderrTask.GetAwaiter().GetResult() } } catch { }
            throw "Codex app-server exited while waiting for '$Method' (exit $($Client.Process.ExitCode)). $stderr"
        }
        $remainingMs = [Math]::Max(1, [int](($Client.TimeoutSeconds * 1000) - $stopwatch.ElapsedMilliseconds))
        $readTask = $Client.StandardOutput.ReadLineAsync()
        if (-not $readTask.Wait($remainingMs)) { throw "Timed out waiting for Codex app-server '$Method'." }
        $line = $readTask.GetAwaiter().GetResult()
        if ($null -eq $line) { throw "Codex app-server closed stdout while waiting for '$Method'." }
        if ([string]::IsNullOrWhiteSpace([string]$line)) { continue }
        try { $message = $line | ConvertFrom-Json } catch { continue }
        $incomingMethod = Get-CodexRateLimitProperty -Object $message -Name 'method'
        $incomingId = Get-CodexRateLimitProperty -Object $message -Name 'id'
        if (-not [string]::IsNullOrWhiteSpace([string]$incomingMethod) -and $null -ne $incomingId) {
            throw "Codex app-server requested unsupported client callback '$incomingMethod'. Re-login this profile with 'codex login'."
        }
        if ($null -eq $incomingId -or [int]$incomingId -ne $RequestId) { continue }
        $err = Get-CodexRateLimitProperty -Object $message -Name 'error'
        if ($null -ne $err) { throw "Codex app-server '$Method' failed: $($err | ConvertTo-Json -Compress -Depth 10)" }
        return (Get-CodexRateLimitProperty -Object $message -Name 'result')
    }
    throw "Timed out waiting for Codex app-server '$Method'."
}

function Invoke-CodexRateLimitAppServerRequest {
    param([Parameter(Mandatory)]$Client, [Parameter(Mandatory)][string]$Method, [AllowNull()]$Params = $null)
    $requestId = [int]$Client.NextId
    $Client.NextId = $requestId + 1
    $message = [ordered]@{ id = $requestId; method = $Method }
    if ($null -ne $Params) { $message.params = $Params }
    $Client.StandardInput.WriteLine(($message | ConvertTo-Json -Compress -Depth 30))
    $Client.StandardInput.Flush()
    return (Read-CodexRateLimitAppServerResponse -Client $Client -RequestId $requestId -Method $Method)
}

function Stop-CodexRateLimitAppServerClient {
    param([AllowNull()]$Client)
    if ($null -eq $Client) { return }
    try { $Client.StandardInput.Close() } catch { }
    try { if (-not $Client.Process.HasExited -and -not $Client.Process.WaitForExit(1000)) { $Client.Process.Kill() } } catch { }
    try { if (-not $Client.Process.HasExited) { $null = $Client.Process.WaitForExit(1000) } } catch { }
    try { $Client.Process.Dispose() } catch { }
}

function Start-CodexRateLimitAppServerClient {
    param([Parameter(Mandatory)][string]$CodexPath, [Parameter(Mandatory)][string]$CodexHome,
        [Parameter(Mandatory)][string]$WorkingDirectory, [Parameter(Mandatory)][int]$TimeoutSeconds)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $CodexPath
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.Arguments = 'app-server --listen stdio://'
    foreach ($name in @('GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN', 'AGENT_QUEUE_GITHUB_USER')) { $psi.EnvironmentVariables.Remove($name) }
    $psi.Environment['CODEX_HOME'] = $CodexHome
    [void]$psi.Environment.Remove('CODEX_API_KEY')
    [void]$psi.Environment.Remove('OPENAI_API_KEY')
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi

    # Under Windows PowerShell 5.1 the child's stdin would get a UTF-8 BOM in front of the first
    # request, which the app-server rejects and then never answers. Own the encoding across the
    # first StandardInput access.
    $previousInputEncoding = $null
    try { $previousInputEncoding = [Console]::InputEncoding } catch { }
    try {
        if ($null -ne $previousInputEncoding) { [Console]::InputEncoding = [Text.UTF8Encoding]::new($false) }
        if (-not $process.Start()) { throw 'Failed to start Codex app-server.' }
        $standardInput = $process.StandardInput
    }
    finally {
        if ($null -ne $previousInputEncoding) { try { [Console]::InputEncoding = $previousInputEncoding } catch { } }
    }
    $client = [pscustomobject]@{
        Process = $process; StandardInput = $standardInput; StandardOutput = $process.StandardOutput
        StderrTask = $process.StandardError.ReadToEndAsync(); NextId = 1; TimeoutSeconds = $TimeoutSeconds
    }
    try {
        $null = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'initialize' -Params ([ordered]@{
                clientInfo = [ordered]@{ name = 'agent_queue_rate_limit_reader'; title = 'Agent Queue Codex Rate Limit Reader'; version = '1.0.0' }
            })
        $client.StandardInput.WriteLine(([ordered]@{ method = 'initialized' } | ConvertTo-Json -Compress))
        $client.StandardInput.Flush()
        return $client
    }
    catch { Stop-CodexRateLimitAppServerClient -Client $client; throw }
}

function Get-CodexRateLimitAllWindows {
    <# Every window the reply reports, whatever its length (a free plan has one monthly window). #>
    param([AllowNull()]$RateLimitResponse)
    $all = [Collections.Generic.List[object]]::new()
    if ($null -eq $RateLimitResponse) { return @() }
    $snapshots = [Collections.Generic.List[object]]::new()
    $byLimitId = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name 'rateLimitsByLimitId'
    if ($null -ne $byLimitId) {
        foreach ($property in $byLimitId.PSObject.Properties) { if ($null -ne $property.Value) { $snapshots.Add([pscustomobject]@{ Name = $property.Name; Snapshot = $property.Value }) } }
    }
    $legacy = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name 'rateLimits'
    if ($null -ne $legacy) { $snapshots.Add([pscustomobject]@{ Name = 'legacy'; Snapshot = $legacy }) }
    foreach ($entry in $snapshots) {
        foreach ($slot in @('primary', 'secondary')) {
            $window = Get-CodexRateLimitProperty -Object $entry.Snapshot -Name $slot
            if ($null -eq $window) { continue }
            $duration = Get-CodexRateLimitProperty -Object $window -Name 'windowDurationMins'
            $used = Get-CodexRateLimitProperty -Object $window -Name 'usedPercent'
            $resets = Get-CodexRateLimitProperty -Object $window -Name 'resetsAt'
            if ($null -eq $duration -or $null -eq $used) { continue }
            $all.Add([pscustomobject]@{
                    Source = "$($entry.Name).$slot"; WindowDurationMins = [long]$duration
                    UsedPercent = [double]$used; ResetsAt = $(if ($null -eq $resets) { $null } else { [long]$resets })
                })
        }
    }
    return @($all)
}

function Find-CodexRateLimitWindow {
    param([AllowNull()]$RateLimitResponse, [Parameter(Mandatory)][long]$WindowDurationMins)
    if ($null -eq $RateLimitResponse) { return $null }
    $snapshots = [Collections.Generic.List[object]]::new()
    $byLimitId = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name 'rateLimitsByLimitId'
    if ($null -ne $byLimitId) {
        $codexProperty = $byLimitId.PSObject.Properties['codex']
        if ($null -ne $codexProperty -and $null -ne $codexProperty.Value) { $snapshots.Add([pscustomobject]@{ Name = 'codex'; Snapshot = $codexProperty.Value }) }
        foreach ($property in $byLimitId.PSObject.Properties) {
            if ($property.Name -eq 'codex' -or $null -eq $property.Value) { continue }
            $snapshots.Add([pscustomobject]@{ Name = $property.Name; Snapshot = $property.Value })
        }
    }
    $legacy = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name 'rateLimits'
    if ($null -ne $legacy) { $snapshots.Add([pscustomobject]@{ Name = 'legacy'; Snapshot = $legacy }) }
    foreach ($entry in $snapshots) {
        foreach ($slot in @('primary', 'secondary')) {
            $window = Get-CodexRateLimitProperty -Object $entry.Snapshot -Name $slot
            if ($null -eq $window) { continue }
            $duration = Get-CodexRateLimitProperty -Object $window -Name 'windowDurationMins'
            if ($null -eq $duration -or [long]$duration -ne $WindowDurationMins) { continue }
            $used = Get-CodexRateLimitProperty -Object $window -Name 'usedPercent'
            $resets = Get-CodexRateLimitProperty -Object $window -Name 'resetsAt'
            return [pscustomobject]@{
                Source = "$($entry.Name).$slot"
                UsedPercent = $(if ($null -eq $used) { $null } else { [double]$used })
                ResetsAt = $(if ($null -eq $resets) { $null } else { [long]$resets })
            }
        }
    }
    return $null
}

function ConvertTo-CodexUsageWindows {
    <# Reply of account/rateLimits/read -> @{ FiveHour; Weekly }. Not every plan has both windows (a free
       plan reports one monthly window), so use what exists: the longest reported window stands in for a
       missing weekly one, and whichever of the two we end up with covers the other. The ranking then
       sees real usage instead of nothing. #>
    param([AllowNull()]$RateLimitResponse)
    $five = Find-CodexRateLimitWindow -RateLimitResponse $RateLimitResponse -WindowDurationMins 300
    $week = Find-CodexRateLimitWindow -RateLimitResponse $RateLimitResponse -WindowDurationMins 10080
    if ($null -eq $week) {
        $longest = @(Get-CodexRateLimitAllWindows -RateLimitResponse $RateLimitResponse | Sort-Object -Property WindowDurationMins -Descending | Select-Object -First 1)
        if ($longest.Count -gt 0 -and ($null -eq $five -or $longest[0].WindowDurationMins -gt 300)) { $week = $longest[0] }
    }
    if ($null -eq $five -and $null -ne $week) { $five = $week }
    if ($null -eq $week -and $null -ne $five) { $week = $five }
    return [pscustomobject]@{ FiveHour = $five; Weekly = $week }
}

function Get-CodexRateLimitWindows {
    param([Parameter(Mandatory)][string]$CodexPath, [Parameter(Mandatory)][string]$CodexHome,
        [Parameter(Mandatory)][string]$WorkingDirectory, [ValidateRange(1, 300)][int]$TimeoutSeconds = 30)
    $client = $null
    try {
        $client = Start-CodexRateLimitAppServerClient -CodexPath $CodexPath -CodexHome $CodexHome -WorkingDirectory $WorkingDirectory -TimeoutSeconds $TimeoutSeconds
        $rateLimits = Invoke-CodexRateLimitAppServerRequest -Client $client -Method 'account/rateLimits/read'
        return (ConvertTo-CodexUsageWindows -RateLimitResponse $rateLimits)
    }
    finally { Stop-CodexRateLimitAppServerClient -Client $client }
}

# ---- Claude -----------------------------------------------------------------------------------

function Get-ClaudeRateLimitExecutable {
    $configured = [string]$env:CLAUDE_CLI_PATH
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        if (-not (Test-Path -LiteralPath $configured -PathType Leaf)) { throw "CLAUDE_CLI_PATH does not point at an existing file: $configured" }
        return [IO.Path]::GetFullPath($configured)
    }
    $command = Get-Command 'claude' -ErrorAction SilentlyContinue
    if ($null -eq $command) { throw 'No Claude Code CLI was found. Install it or set CLAUDE_CLI_PATH.' }
    return [string]$command.Source
}

function Invoke-ClaudeRateLimitUsageText {
    param([Parameter(Mandatory)][string]$ClaudePath, [Parameter(Mandatory)][string]$ClaudeConfigDir,
        [ValidateRange(5, 600)][int]$TimeoutSeconds = 60)
    # `--setting-sources user` keeps a checkout's hooks, permissions and MCP servers out of the probe.
    $arguments = '-p /usage --output-format json --setting-sources user'
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $extension = [IO.Path]::GetExtension($ClaudePath)
    if ($extension -ieq '.exe' -or $extension -ieq '.com') { $psi.FileName = $ClaudePath; $psi.Arguments = $arguments }
    else {
        # npm installs Claude Code as a .cmd shim, which CreateProcess cannot start directly.
        $psi.FileName = Join-Path ([string]$env:SystemRoot) 'System32\cmd.exe'
        $psi.Arguments = ('/c ""{0}" {1}"' -f $ClaudePath, $arguments)
    }
    $psi.WorkingDirectory = [IO.Path]::GetTempPath()
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($name in @('GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN', 'AGENT_QUEUE_GITHUB_USER')) { $psi.EnvironmentVariables.Remove($name) }
    $psi.Environment['CLAUDE_CONFIG_DIR'] = $ClaudeConfigDir
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw 'Failed to start the Claude CLI for usage inspection.' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            throw "Claude usage inspection timed out after $TimeoutSeconds seconds."
        }
        $process.WaitForExit()
        $stdout = [string]$stdoutTask.GetAwaiter().GetResult()
        $stderr = [string]$stderrTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw "Claude usage inspection exited with code $($process.ExitCode). $stderr $stdout" }
        $json = $null
        try { $json = $stdout | ConvertFrom-Json -ErrorAction Stop }
        catch {
            # A CLI update notice can precede the result object: fall back to the last line that parses.
            $lines = @($stdout -split "`r?`n")
            for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
                try { $json = $lines[$i] | ConvertFrom-Json -ErrorAction Stop; break } catch { }
            }
        }
        if ($null -eq $json) { throw 'Claude did not return a JSON usage result.' }
        $resultProperty = $json.PSObject.Properties['result']
        $resultText = if ($null -eq $resultProperty) { '' } else { [string]$resultProperty.Value }
        if ([string]::IsNullOrWhiteSpace($resultText)) { throw "Claude reported success without a usage result. Re-login this account with 'claude auth login'." }
        return $resultText
    }
    finally { try { $process.Dispose() } catch { } }
}

function Resolve-ClaudeRateLimitTimeZone {
    param([AllowEmptyString()][string]$TimeZoneId)
    if ([string]::IsNullOrWhiteSpace($TimeZoneId)) { return $null }
    $id = $TimeZoneId.Trim()
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($id) } catch { }
    # Windows PowerShell 5.1 knows Windows zone ids; map the IANA ids Claude prints.
    $map = @{
        'America/Anchorage' = 'Alaskan Standard Time'; 'America/Chicago' = 'Central Standard Time'
        'America/Denver' = 'Mountain Standard Time'; 'America/Edmonton' = 'Mountain Standard Time'
        'America/Halifax' = 'Atlantic Standard Time'; 'America/Los_Angeles' = 'Pacific Standard Time'
        'America/Mexico_City' = 'Central Standard Time (Mexico)'; 'America/New_York' = 'Eastern Standard Time'
        'America/Phoenix' = 'US Mountain Standard Time'; 'America/Sao_Paulo' = 'E. South America Standard Time'
        'America/St_Johns' = 'Newfoundland Standard Time'; 'America/Toronto' = 'Eastern Standard Time'
        'America/Vancouver' = 'Pacific Standard Time'; 'America/Winnipeg' = 'Central Standard Time'
        'Asia/Dubai' = 'Arabian Standard Time'; 'Asia/Hong_Kong' = 'China Standard Time'
        'Asia/Kolkata' = 'India Standard Time'; 'Asia/Seoul' = 'Korea Standard Time'
        'Asia/Shanghai' = 'China Standard Time'; 'Asia/Singapore' = 'Singapore Standard Time'
        'Asia/Tokyo' = 'Tokyo Standard Time'; 'Australia/Brisbane' = 'E. Australia Standard Time'
        'Australia/Perth' = 'W. Australia Standard Time'; 'Australia/Sydney' = 'AUS Eastern Standard Time'
        'Europe/Berlin' = 'W. Europe Standard Time'; 'Europe/Dublin' = 'GMT Standard Time'
        'Europe/London' = 'GMT Standard Time'; 'Europe/Madrid' = 'Romance Standard Time'
        'Europe/Paris' = 'Romance Standard Time'; 'Europe/Rome' = 'W. Europe Standard Time'
        'Europe/Stockholm' = 'W. Europe Standard Time'; 'Europe/Zurich' = 'W. Europe Standard Time'
    }
    if (-not $map.ContainsKey($id)) { return $null }
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($map[$id]) } catch { return $null }
}

function ConvertTo-ClaudeRateLimitResetEpoch {
    <# "Aug 28, 2am (Europe/Berlin)" / "in 3h 12m" / "3:30pm" -> unix seconds, or $null. #>
    param([AllowEmptyString()][string]$ResetText, [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow)
    if ([string]::IsNullOrWhiteSpace($ResetText)) { return $null }
    $text = ([string]$ResetText).Trim()
    $text = [regex]::Replace($text, '(?i)^resets?\s+(at\s+)?', '')
    $timeZoneId = ''
    $suffix = [regex]::Match($text, '(?i)\s+\((?<zone>[A-Za-z][A-Za-z0-9._+-]*(?:/[A-Za-z0-9._+-]+)+|UTC|GMT)\)\s*$')
    if ($suffix.Success) { $timeZoneId = $suffix.Groups['zone'].Value; $text = $text.Substring(0, $suffix.Index).Trim() }
    else { $text = [regex]::Replace($text, '(?i)\s*\([^)]*\)\s*$', '') }
    $timeZone = Resolve-ClaudeRateLimitTimeZone -TimeZoneId $timeZoneId
    $text = [regex]::Replace($text, '(?i)\b(\d{1,2})(st|nd|rd|th)\b', '$1')
    $text = [regex]::Replace($text, '(?i)(?<![:\d])(\d{1,2})\s*(am|pm)\b', '$1:00 $2')
    $text = [regex]::Replace($text, '(?i)^(?<date>.+?),\s*(?<time>\d{1,2}:\d{2}\s*(?:am|pm))$', '${date} ${time}')
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }

    $relative = [regex]::Match($text, '(?i)^in\s+(?<parts>(?:\d+\s*(?:d|h|m|days?|hours?|mins?|minutes?)\s*)+)$')
    if ($relative.Success) {
        $total = [TimeSpan]::Zero
        foreach ($part in [regex]::Matches($relative.Groups['parts'].Value, '(?i)(?<value>\d+)\s*(?<unit>d|h|m|days?|hours?|mins?|minutes?)')) {
            $value = [double]$part.Groups['value'].Value
            switch -Regex ($part.Groups['unit'].Value.ToLowerInvariant()) {
                '^d' { $total = $total.Add([TimeSpan]::FromDays($value)) }
                '^h' { $total = $total.Add([TimeSpan]::FromHours($value)) }
                default { $total = $total.Add([TimeSpan]::FromMinutes($value)) }
            }
        }
        if ($total -le [TimeSpan]::Zero) { return $null }
        return $NowUtc.Add($total).ToUnixTimeSeconds()
    }

    $parsed = [DateTime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AllowWhiteSpaces
    # Claude prints English month names whatever the Windows culture is; de-DE would misread "Sep 9 2:59am".
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $hasExplicitYear = [regex]::IsMatch($text, '\b\d{4}\b')
    $referenceLocal = if ($null -ne $timeZone) { [TimeZoneInfo]::ConvertTimeFromUtc($NowUtc.UtcDateTime, $timeZone) } else { $NowUtc.ToLocalTime().DateTime }
    $ok = [DateTime]::TryParse($text, $culture, $styles, [ref]$parsed)
    $withYear = [regex]::Replace($text, '(?i)^(?<date>[a-z]{3,9}\s+\d{1,2})\s+(?<time>\d{1,2}:\d{2}(?::\d{2})?\s*(?:am|pm)?)$',
        ('${date}, ' + $referenceLocal.Year + ' ${time}'))
    if (-not $hasExplicitYear -and $withYear -ne $text) {
        $withYearParsed = [DateTime]::MinValue
        if ([DateTime]::TryParse($withYear, $culture, $styles, [ref]$withYearParsed)) { $parsed = $withYearParsed; $ok = $true }
    }
    if (-not $ok) {
        if ($withYear -eq $text) { return $null }
        if (-not [DateTime]::TryParse($withYear, $culture, $styles, [ref]$parsed)) { return $null }
    }
    $hasCalendarDate = [regex]::IsMatch($text, '(?i)^(?:[a-z]{3,9}\s+\d{1,2}|\d{1,2}[/-]\d{1,2})')
    if (-not $hasCalendarDate) { $parsed = $referenceLocal.Date.Add($parsed.TimeOfDay) }
    $wallClock = [DateTime]::SpecifyKind($parsed, [DateTimeKind]::Unspecified)
    if ($null -ne $timeZone) {
        try { $moment = [DateTimeOffset]::new([TimeZoneInfo]::ConvertTimeToUtc($wallClock, $timeZone)) }
        catch { $moment = [DateTimeOffset]::new([DateTime]::SpecifyKind($wallClock, [DateTimeKind]::Local)).ToUniversalTime() }
    }
    else { $moment = [DateTimeOffset]::new([DateTime]::SpecifyKind($wallClock, [DateTimeKind]::Local)).ToUniversalTime() }
    if ($moment -lt $NowUtc) { $moment = $moment.AddDays(1) }
    if ($moment -lt $NowUtc -and -not $hasExplicitYear) { $moment = $moment.AddDays(-1).AddYears(1) }
    if ($moment -lt $NowUtc) { return $null }
    return $moment.ToUnixTimeSeconds()
}

function Find-ClaudeRateLimitWindow {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$UsageText, [Parameter(Mandatory)][ValidateSet('Session', 'Weekly')][string]$Section,
        [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow)
    $plain = [regex]::Replace([string]$UsageText, ([string][char]27) + '\[[0-9;?]*[ -/]*[@-~]', '')
    $lines = @($plain -split "`r?`n")
    $headingPattern = if ($Section -eq 'Session') { '\bCurrent session\b' } else { '\bCurrent week\s*\(all models\)' }
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ([regex]::IsMatch([string]$lines[$i], $headingPattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $start = $i; break }
    }
    if ($start -lt 0) { return $null }
    $sectionLines = [Collections.Generic.List[string]]::new()
    for ($i = $start; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ($i -gt $start -and [regex]::IsMatch($line, '\bCurrent (session|week)\b', [Text.RegularExpressions.RegexOptions]::IgnoreCase)) { break }
        $sectionLines.Add($line)
    }
    $sectionText = $sectionLines -join "`n"
    $usage = [regex]::Match($sectionText, '(?im)(\d+(?:\.\d+)?)\s*%\s*used')
    if (-not $usage.Success) { return $null }
    # The reset rides on the usage line itself ("12% used - resets Aug 28, 2am (Europe/Berlin)").
    $reset = [regex]::Match($sectionText, '(?im)\bResets?\s+(?<reset>[^\r\n]+?)\s*$')
    $resetText = if ($reset.Success) { $reset.Groups['reset'].Value.Trim() } else { '' }
    return [pscustomobject]@{
        Source = "usage.$($Section.ToLowerInvariant())"
        UsedPercent = [double]::Parse($usage.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        ResetsAt = ConvertTo-ClaudeRateLimitResetEpoch -ResetText $resetText -NowUtc $NowUtc
    }
}

function Get-ClaudeRateLimitWindows {
    param([Parameter(Mandatory)][string]$ClaudePath, [Parameter(Mandatory)][string]$ClaudeConfigDir,
        [ValidateRange(5, 600)][int]$TimeoutSeconds = 60, [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow)
    $text = Invoke-ClaudeRateLimitUsageText -ClaudePath $ClaudePath -ClaudeConfigDir $ClaudeConfigDir -TimeoutSeconds $TimeoutSeconds
    # FiveHour keeps the Codex name so one ranking pass compares both providers (Claude calls it a session).
    return [pscustomobject]@{
        FiveHour = Find-ClaudeRateLimitWindow -UsageText $text -Section Session -NowUtc $NowUtc
        Weekly = Find-ClaudeRateLimitWindow -UsageText $text -Section Weekly -NowUtc $NowUtc
    }
}

# ---- Cache for the default reader -------------------------------------------------------------

function Get-QueueAccountUsageWindows {
    <# Live windows for one account, cached for CacheSeconds so ranking before each task does not
       launch a CLI per account every time. Throws when the CLI cannot report. #>
    param([Parameter(Mandatory)]$Account, [Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)][string]$RepoRoot,
        [int]$CacheSeconds = 120)
    $cachePath = Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'usage-cache.json'
    $cache = Read-QueueJson -Path $cachePath
    $now = [DateTimeOffset]::UtcNow
    if ($null -ne $cache -and $cache.PSObject.Properties.Name -contains $Account.Key) {
        $entry = $cache.($Account.Key)
        if (($now.ToUnixTimeSeconds() - [long]$entry.at) -lt $CacheSeconds) { return $entry.windows }
    }
    $windows = switch ($Account.Provider) {
        'claude' { Get-ClaudeRateLimitWindows -ClaudePath (Get-ClaudeRateLimitExecutable) -ClaudeConfigDir $Account.Home -TimeoutSeconds 60 }
        'codex' { Get-CodexRateLimitWindows -CodexPath (Get-CodexRateLimitExecutable) -CodexHome $Account.Home -WorkingDirectory $RepoRoot -TimeoutSeconds 30 }
        default { throw "No usage reader for provider '$($Account.Provider)'." }
    }
    Set-QueueCachedUsage -RunRoot $RunRoot -Key $Account.Key -Windows $windows -ObservedAt $now
    return $windows
}

function Set-QueueCachedUsage {
    param([string]$RunRoot, [string]$Key, $Windows, [datetimeoffset]$ObservedAt = [datetimeoffset]::UtcNow)
    $path = Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'usage-cache.json'
    try {
        Invoke-QueueStateLocked -Name $path -Action {
            $cache = Read-QueueJson -Path $path
            $store = @{}
            if ($null -ne $cache) { foreach ($p in $cache.PSObject.Properties) { $store[$p.Name] = $p.Value } }
            $at = $ObservedAt.ToUnixTimeSeconds()
            if (-not $store.ContainsKey($Key) -or $store[$Key].at -le $at) {
                $store[$Key] = @{ at = $at; windows = $Windows }
                Write-QueueJson -Path $path -Value $store
            }
        }
    }
    catch { Write-Verbose "Could not cache usage for ${Key}: $($_.Exception.Message)" }
}

# ---- Scoring ----------------------------------------------------------------------------------

$script:QueueWeeklyWindowHours = 168.0
$script:QueueUnknownResetHours = 84.0
$script:QueueMinimumPerishabilityHours = 0.25

function Get-QueueAgentAccountPerishability {
    <# Headroom per hour until reset: how urgently unspent capacity will otherwise be forfeited. #>
    param([AllowNull()]$Window, [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow)
    if ($null -eq $Window) { return 0.0 }
    $headroom = 100.0 - [double]$Window.UsedPercent
    if ($headroom -le 0) { return 0.0 }
    $hours = $script:QueueUnknownResetHours
    if ($null -ne $Window.ResetsAt) {
        try { $hours = ([DateTimeOffset]::FromUnixTimeSeconds([long]$Window.ResetsAt) - $NowUtc).TotalHours } catch { $hours = $script:QueueUnknownResetHours }
    }
    if ($hours -lt $script:QueueMinimumPerishabilityHours) { $hours = $script:QueueMinimumPerishabilityHours }
    if ($hours -gt $script:QueueWeeklyWindowHours) { $hours = $script:QueueWeeklyWindowHours }
    return [Math]::Round($headroom / $hours, 4)
}

function Get-QueueAgentAccountReadiness {
    <# Whether an account still holds a whole task (headroom above the floors in both windows), when it
       will, and whether it is below the hard reserve. #>
    param([Parameter(Mandatory)]$Windows, [Parameter(Mandatory)]$Floor, [double]$ReservePercent = 10.0,
        [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow, [int]$ResetGraceSeconds = 60)
    $inspected = @(
        [pscustomobject]@{ Name = 'rolling'; Headroom = (100.0 - [double]$Windows.FiveHour.UsedPercent); Required = [double]$Floor.FiveHour; ResetsAt = $Windows.FiveHour.ResetsAt },
        [pscustomobject]@{ Name = 'weekly'; Headroom = (100.0 - [double]$Windows.Weekly.UsedPercent); Required = [double]$Floor.Weekly; ResetsAt = $Windows.Weekly.ResetsAt }
    )
    $short = [Collections.Generic.List[string]]::new()
    $shortfall = 0.0
    $readyAt = $NowUtc
    foreach ($window in $inspected) {
        if ($window.Headroom -ge $window.Required) { continue }
        $short.Add($window.Name)
        $shortfall += ($window.Required - $window.Headroom)
        $reset = $null
        if ($null -ne $window.ResetsAt) { try { $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$window.ResetsAt).AddSeconds($ResetGraceSeconds) } catch { $reset = $null } }
        if ($null -eq $reset) { $readyAt = $null; continue }   # an unknown reset promises nothing to wait for
        if ($null -ne $readyAt -and $reset -gt $readyAt) { $readyAt = $reset }
    }
    $ready = ($short.Count -eq 0)
    # A reset already past beside full usage is a stale reading, not a refilled window.
    if (-not $ready -and $null -ne $readyAt -and $readyAt -lt $NowUtc.AddMinutes(1)) { $readyAt = $NowUtc.AddMinutes(1) }

    $reserveWindows = [Collections.Generic.List[string]]::new()
    $reserveClearsAt = $NowUtc
    foreach ($window in $inspected) {
        if ($window.Headroom -ge $ReservePercent) { continue }
        $reserveWindows.Add($window.Name)
        $reset = $null
        if ($null -ne $window.ResetsAt) { try { $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$window.ResetsAt).AddSeconds($ResetGraceSeconds) } catch { $reset = $null } }
        if ($null -eq $reset) { $reserveClearsAt = $null; continue }
        if ($null -ne $reserveClearsAt -and $reset -gt $reserveClearsAt) { $reserveClearsAt = $reset }
    }
    $below = ($reserveWindows.Count -gt 0)
    if ($below -and $null -ne $reserveClearsAt -and $reserveClearsAt -lt $NowUtc.AddMinutes(1)) { $reserveClearsAt = $NowUtc.AddMinutes(1) }
    return [pscustomobject]@{
        Ready = $ready
        ReadyAtUtc = $(if ($ready) { $NowUtc } else { $readyAt })
        BelowReserve = $below
        ReserveWindows = @($reserveWindows)
        ReserveClearsAtUtc = $(if ($below) { $reserveClearsAt } else { $NowUtc })
        ShortWindows = @($short)
        Shortfall = [Math]::Round($shortfall, 3)
        FiveHourHeadroom = [Math]::Round(100.0 - [double]$Windows.FiveHour.UsedPercent, 2)
        WeeklyHeadroom = [Math]::Round(100.0 - [double]$Windows.Weekly.UsedPercent, 2)
    }
}

function Format-QueueAgentHeadroom {
    param([AllowNull()]$Readiness)
    if ($null -eq $Readiness) { return 'unknown' }
    return ('5h {0}% left, weekly {1}% left' -f $Readiness.FiveHourHeadroom, $Readiness.WeeklyHeadroom)
}
