Set-StrictMode -Version Latest

# One window per watcher. Resolve local times once and compare UTC instants from then on.
function Get-QueueNextLocalTime {
    param([string]$Text, [string]$Option, [datetime]$AfterUtc, [TimeZoneInfo]$Zone)
    if ($Text -cnotmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]\z') {
        throw "$Option needs a local time in HH:mm (24-hour) format."
    }
    $local = [TimeZoneInfo]::ConvertTimeFromUtc($AfterUtc, $Zone)
    $time = [TimeSpan]::ParseExact($Text, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    $candidate = [datetime]::SpecifyKind($local.Date.Add($time), [DateTimeKind]::Unspecified)
    if ($candidate -le $local) { $candidate = $candidate.AddDays(1) }
    if ($Zone.IsInvalidTime($candidate) -or $Zone.IsAmbiguousTime($candidate)) {
        throw "$Option resolves to $($candidate.ToString('yyyy-MM-dd HH:mm')) in $($Zone.Id), a skipped or repeated local time. Choose another time."
    }
    return [TimeZoneInfo]::ConvertTimeToUtc($candidate, $Zone)
}

function Resolve-QueueSchedule {
    param([string]$At, [string]$Until, [string]$Duration, [switch]$KeepAwake,
        [datetime]$NowUtc = [datetime]::UtcNow, [TimeZoneInfo]$Zone = [TimeZoneInfo]::Local)
    if ($Until -and $Duration) { throw 'Use /until or /for, never both.' }
    if ($At -and $At -eq $Until) { throw '/at and /until must differ. Use /for:24h for a 24-hour window.' }
    if (-not ($At -or $Until -or $Duration)) {
        if ($KeepAwake) { throw '/keep-awake needs /at, /until or /for.' }
        return $null
    }

    $startUtc = if ($At) { Get-QueueNextLocalTime $At '/at' $NowUtc $Zone } else { $NowUtc }
    $deadlineUtc = [datetime]::MinValue
    if ($Until) { $deadlineUtc = Get-QueueNextLocalTime $Until '/until' $startUtc $Zone }
    if ($Duration) {
        if ($Duration -notmatch '^([1-9][0-9]*)([smh])\z') { throw '/for needs a positive whole duration such as 6h, 90m or 30s.' }
        try {
            $unit = @{ s = 1; m = 60; h = 3600 }[$Matches[2]]
            $deadlineUtc = $startUtc.AddSeconds([double]$Matches[1] * $unit)
        }
        catch { throw '/for duration is too large.' }
    }
    return @{ StartUtc = $startUtc; DeadlineUtc = $deadlineUtc; Zone = $Zone; KeepAwake = [bool]$KeepAwake }
}

function Test-QueueScheduleDeadline {
    param([datetime]$DeadlineUtc)
    return ($DeadlineUtc -ne [datetime]::MinValue -and [datetime]::UtcNow -ge $DeadlineUtc)
}

function Wait-QueueScheduleTick {
    <# Sleeps Seconds, never past DeadlineUtc. With -WakePath it returns early when that file appears,
       changes or goes (a live /set request), so the watcher acts on it within a second or two. #>
    param([int]$Seconds, [datetime]$DeadlineUtc, [string]$WakePath = '')
    $ms = [double]$Seconds * 1000
    if ($DeadlineUtc -ne [datetime]::MinValue) { $ms = [Math]::Min($ms, ($DeadlineUtc - [datetime]::UtcNow).TotalMilliseconds) }
    if ($ms -le 0) { return }
    if (-not $WakePath) { Start-Sleep -Milliseconds ([int][Math]::Ceiling($ms)); return }
    $stamp = { if (Test-Path -LiteralPath $WakePath) { [IO.File]::GetLastWriteTimeUtc($WakePath).Ticks } else { 0 } }
    $before = & $stamp
    $end = [datetime]::UtcNow.AddMilliseconds($ms)
    while ([datetime]::UtcNow -lt $end) {
        Start-Sleep -Milliseconds ([int][Math]::Max(1, [Math]::Min(1000, ($end - [datetime]::UtcNow).TotalMilliseconds)))
        if ((& $stamp) -ne $before) { return }
    }
}

function Get-QueueScheduleStatus {
    param([string]$StateRoot)
    $record = Read-QueueJson -Path (Join-Path $StateRoot 'schedule.json')
    if ($null -eq $record) { return $null }
    try {
        if ([long]$record.pid_ticks -le 0 -or
            -not (Test-QueueProcessAlive -ProcessId ([int]$record.pid) -CreatedTicks ([long]$record.pid_ticks))) { return $null }
        if ($record.deadline -and [DateTimeOffset]$record.deadline -le [DateTimeOffset]::UtcNow) {
            $record.state = 'deadline reached (no new claims)'
        }
        return $record
    }
    catch { return $null }
}

function New-QueueSleepRequest {
    # Sleepytoken also inhibits idle sleep for the lifetime of its Windows run. Use a power request
    # handle here so PowerShell does not need to retain the native thread that made the request.
    if (-not ('AgentQueueHost.SleepRequest' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace AgentQueueHost {
    public static class SleepRequest {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ReasonContext {
            public uint Version;
            public uint Flags;
            [MarshalAs(UnmanagedType.LPWStr)] public string SimpleReason;
            // The other member of the native union has these trailing fields.
            public ushort LocalizedReasonId;
            public uint ReasonStringCount;
            public IntPtr ReasonStrings;
        }

        private const int SystemRequired = 1;
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern SafeFileHandle PowerCreateRequest(ref ReasonContext context);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PowerSetRequest(SafeFileHandle request, int type);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PowerClearRequest(SafeFileHandle request, int type);

        public static SafeFileHandle Acquire() {
            var context = new ReasonContext { Flags = 1, SimpleReason = "AFK Mode scheduled queue" };
            var request = PowerCreateRequest(ref context);
            if (!request.IsInvalid && PowerSetRequest(request, SystemRequired)) return request;
            var error = new Win32Exception(Marshal.GetLastWin32Error());
            request.Dispose();
            throw error;
        }

        public static void Release(SafeFileHandle request) {
            try { PowerClearRequest(request, SystemRequired); }
            finally { request.Dispose(); }
        }
    }
}
'@
    }
    return [AgentQueueHost.SleepRequest]::Acquire()
}
