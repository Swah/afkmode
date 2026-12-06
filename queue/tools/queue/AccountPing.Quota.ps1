# Account-ping-only helpers (Codex weekly-window starter logic)
# Start-CodexWeeklyQuotas.ps1, Start-AccountQuotas.ps1 and ClaudeRateLimits.ps1.
# Reuse the queue app-server reader; do not alter queue admission/ranking.
# The non-secret starter record is shared by every dashboard that uses the same login.

function Get-QuotaObservation {
    param(
        [Parameter(Mandatory)]$Client,
        [Parameter(Mandatory)][int]$WindowDurationMins
    )

    try {
        $rateLimits = Invoke-CodexRateLimitAppServerRequest -Client $Client -Method "account/rateLimits/read"
        return [pscustomobject]@{
            CapturedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            Window = Find-CodexRateLimitWindow -RateLimitResponse $rateLimits -WindowDurationMins $WindowDurationMins
            Error = $null
        }
    }
    catch {
        return [pscustomobject]@{
            CapturedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            Window = $null
            Error = $_.Exception.Message
        }
    }
}

function Measure-QuotaState {
    param(
        [Parameter(Mandatory)]$Client,
        [Parameter(Mandatory)][int]$DelaySeconds,
        [Parameter(Mandatory)][int]$WindowDurationMins,
        [Parameter(Mandatory)][string]$WindowName
    )

    $first = Get-QuotaObservation -Client $Client -WindowDurationMins $WindowDurationMins
    if ($null -ne $first.Window -and $null -ne $first.Window.UsedPercent -and $first.Window.UsedPercent -gt 0) {
        return [pscustomobject]@{
            State = "Active"
            Reason = "$WindowName usage is above 0%"
            Window = $first.Window
            Error = $first.Error
        }
    }

    Start-Sleep -Seconds $DelaySeconds
    $second = Get-QuotaObservation -Client $Client -WindowDurationMins $WindowDurationMins
    if ($null -ne $second.Window -and $null -ne $second.Window.UsedPercent -and $second.Window.UsedPercent -gt 0) {
        return [pscustomobject]@{
            State = "Active"
            Reason = "$WindowName usage is above 0%"
            Window = $second.Window
            Error = $second.Error
        }
    }

    if ($null -ne $first.Window -and $null -ne $second.Window -and
        $null -ne $first.Window.ResetsAt -and $null -ne $second.Window.ResetsAt) {
        $elapsed = [Math]::Max(1L, [long]($second.CapturedAt - $first.CapturedAt))
        $resetMovement = [long]($second.Window.ResetsAt - $first.Window.ResetsAt)

        if ([Math]::Abs($resetMovement) -le 1) {
            return [pscustomobject]@{
                State = "Active"
                Reason = "$WindowName reset anchor is fixed"
                Window = $second.Window
                Error = $null
            }
        }

        $slidingTolerance = [Math]::Max(2L, [long][Math]::Ceiling($elapsed / 2.0))
        if ([Math]::Abs($resetMovement - $elapsed) -le $slidingTolerance) {
            return [pscustomobject]@{
                State = "NotStarted"
                Reason = "$WindowName reset anchor slides forward with observation time"
                Window = $second.Window
                Error = $null
            }
        }

        return [pscustomobject]@{
            State = "Unknown"
            Reason = "$WindowName reset anchor moved unexpectedly"
            Window = $second.Window
            Error = $null
        }
    }

    $errors = @($first.Error, $second.Error) | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    }
    $reason = if ($null -eq $first.Window -and $null -eq $second.Window) {
        "$WindowName quota window was not exposed"
    }
    else {
        "$WindowName quota window did not expose a usable reset anchor"
    }
    return [pscustomobject]@{
        State = "Unknown"
        Reason = $reason
        Window = if ($null -ne $second.Window) { $second.Window } else { $first.Window }
        Error = ($errors -join " | ")
    }
}

function Get-AccountFingerprint {
    param([Parameter(Mandatory)]$Account)

    $identityParts = @(
        [string](Get-CodexRateLimitProperty -Object $Account -Name "type")
        [string](Get-CodexRateLimitProperty -Object $Account -Name "email")
        [string](Get-CodexRateLimitProperty -Object $Account -Name "planType")
    )
    $identity = ($identityParts -join "|").ToLowerInvariant()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($identity)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash)).Replace("-", "")
    }
    finally {
        $sha.Dispose()
    }
}

function Read-StarterState {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        return Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json
    }
    catch {
        return $null
    }
}

function Test-StarterStateActive {
    param(
        [AllowNull()]$State,
        [Parameter(Mandatory)][string]$AccountFingerprint
    )

    if ($null -eq $State) { return $false }
    $fingerprint = [string](Get-CodexRateLimitProperty -Object $State -Name "accountFingerprint")
    $assumedResetAt = Get-CodexRateLimitProperty -Object $State -Name "assumedResetAt"
    if ($fingerprint -ne $AccountFingerprint -or $null -eq $assumedResetAt) { return $false }
    $epoch = 0L
    return ([long]::TryParse([string]$assumedResetAt, [ref]$epoch) -and $epoch -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
}

function Write-StarterState {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$AccountFingerprint,
        [Parameter(Mandatory)][long]$LastStarterAt,
        [Parameter(Mandatory)][long]$AssumedResetAt,
        [AllowNull()]$ConfirmedResetAt
    )

    [ordered]@{
        version = 1
        accountFingerprint = $AccountFingerprint
        lastStarterAt = $LastStarterAt
        assumedResetAt = $AssumedResetAt
        confirmedResetAt = $ConfirmedResetAt
    } | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath $Path
}


function Get-PingCodexStartDecision {
    param($Weekly, $FiveHour, [bool]$SavedStateActive, [bool]$HasOtherLongWindow, [switch]$ForcePing)
    if ($ForcePing) { return $true }
    # The once-per-week fallback applies when weekly telemetry is absent,
    # but never mistake a monthly-only plan for an untouched weekly window.
    $weeklyNeedsPing = -not $SavedStateActive -and -not $HasOtherLongWindow -and $Weekly.State -ne 'Active'
    return ($weeklyNeedsPing -or $FiveHour.State -eq 'NotStarted')
}

function ConvertFrom-ClaudeBankedResetJson {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    try { $payload = ($Text | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }

    $status = Get-CodexRateLimitProperty -Object $payload -Name "cedar_ember"
    if ($null -eq $status) { return $null }

    $eligible = Get-CodexRateLimitProperty -Object $status -Name "eligible"
    if ($null -eq $eligible -or -not [bool]$eligible) { return $null }

    $grantsProperty = $status.PSObject.Properties["grants"]
    if ($null -eq $grantsProperty) { return $null }
    $grants = @($grantsProperty.Value)

    $credits = [System.Collections.Generic.List[object]]::new()
    foreach ($grant in $grants) {
        $resetsLeftValue = Get-CodexRateLimitProperty -Object $grant -Name "resets_left"
        $resetsLeft = 0
        if ($null -eq $resetsLeftValue -or -not [int]::TryParse([string]$resetsLeftValue, [ref]$resetsLeft) -or $resetsLeft -le 0) {
            continue
        }

        $expiresAt = $null
        $endsValue = Get-CodexRateLimitProperty -Object $grant -Name "ends_at"
        $endsAt = if ($endsValue -is [datetime] -or $endsValue -is [datetimeoffset]) { $endsValue.ToString("o") } else { [string]$endsValue }
        if (-not [string]::IsNullOrWhiteSpace($endsAt)) {
            $parsed = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse(
                $endsAt,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind,
                [ref]$parsed)) {
                $expiresAt = $parsed.ToUnixTimeSeconds()
            }
        }

        for ($index = 0; $index -lt $resetsLeft; $index++) {
            $credits.Add([pscustomobject]@{ ExpiresAt = $expiresAt })
        }
    }

    return [pscustomobject]@{
        AvailableCount = $credits.Count
        Credits = @($credits)
    }
}

function Format-ClaudeBankedResetExpiration {
    param([AllowNull()]$ResetCredits)

    if ($null -eq $ResetCredits) { return "unavailable" }
    if ($null -eq $ResetCredits.AvailableCount) { return "unavailable" }
    if ([long]$ResetCredits.AvailableCount -le 0) { return "none" }

    $expiries = [System.Collections.Generic.List[long]]::new()
    $hasNonExpiring = $false
    foreach ($credit in @($ResetCredits.Credits)) {
        if ($null -eq $credit.ExpiresAt) {
            $hasNonExpiring = $true
            continue
        }
        $expiries.Add([long]$credit.ExpiresAt)
    }

    if ($expiries.Count -gt 0) {
        $nextExpiry = ($expiries | Measure-Object -Minimum).Minimum
        return [DateTimeOffset]::FromUnixTimeSeconds([long]$nextExpiry).ToLocalTime().ToString("yyyy-MM-dd HH:mm zzz")
    }
    if ($hasNonExpiring) { return "no expiry" }
    return "expiry unavailable"
}

function Format-CodexBankedResetExpiration {
    param([AllowNull()]$RateLimitResponse)

    if ($null -eq $RateLimitResponse) { return "unavailable" }

    $summary = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name "rateLimitResetCredits"
    if ($null -eq $summary) { return "unavailable" }

    $availableCount = Get-CodexRateLimitProperty -Object $summary -Name "availableCount"
    if ($null -eq $availableCount) { return "unavailable" }
    if ([long]$availableCount -le 0) { return "none" }

    $credits = Get-CodexRateLimitProperty -Object $summary -Name "credits"
    if ($null -eq $credits) { return "expiry unavailable" }

    $expiries = [System.Collections.Generic.List[long]]::new()
    $hasNonExpiring = $false
    foreach ($credit in @($credits)) {
        $status = [string](Get-CodexRateLimitProperty -Object $credit -Name "status")
        if (-not [string]::IsNullOrWhiteSpace($status) -and $status -ne "available") { continue }

        $expiresAt = Get-CodexRateLimitProperty -Object $credit -Name "expiresAt"
        if ($null -eq $expiresAt) {
            $hasNonExpiring = $true
            continue
        }
        $expiries.Add([long]$expiresAt)
    }

    if ($expiries.Count -gt 0) {
        $nextExpiry = ($expiries | Measure-Object -Minimum).Minimum
        return [DateTimeOffset]::FromUnixTimeSeconds([long]$nextExpiry).ToLocalTime().ToString("yyyy-MM-dd HH:mm zzz")
    }
    if ($hasNonExpiring) { return "no expiry" }
    return "expiry unavailable"
}

# Preserve the provider's available count independently of the expiry. Missing
# telemetry is not zero, and an expiry is not the date a future grant arrives.
function Get-CodexBankedResetCount {
    param([AllowNull()]$RateLimitResponse)
    $summary = Get-CodexRateLimitProperty -Object $RateLimitResponse -Name 'rateLimitResetCredits'
    $count = Get-CodexRateLimitProperty -Object $summary -Name 'availableCount'
    $parsed = 0L
    if ($null -eq $count -or -not [long]::TryParse([string]$count, [ref]$parsed) -or $parsed -lt 0) { return 'unavailable' }
    return [string]$parsed
}

function Get-ClaudeBankedResetCount {
    param([AllowNull()]$ResetCredits)
    if ($null -eq $ResetCredits) { return 'unavailable' }
    return [string]$ResetCredits.AvailableCount
}

function Format-PingBankedResetLine {
    param([string]$Account, [string]$Count, [string]$Expiry)
    return ("  {0}: available {1}; next banked reset expires {2}" -f $Account, $Count, $Expiry)
}
