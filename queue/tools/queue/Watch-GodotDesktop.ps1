[CmdletBinding()]
param([ValidateRange(1, 300)][int]$Seconds = 45, [Parameter(Mandatory)][string]$OutFile)
# Read-only observation: no activation, input, window positioning or owner text.
$ErrorActionPreference = 'Stop'
$target = [IO.Path]::GetFullPath($OutFile)
$scratch = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../.agent-scratch')) + [IO.Path]::DirectorySeparatorChar
if (-not $target.StartsWith($scratch, [StringComparison]::OrdinalIgnoreCase)) { throw 'OutFile must be inside .agent-scratch' }
[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class QueueDesktopAudit {
    public delegate void EventProc(IntPtr hook, uint ev, IntPtr hwnd, int obj, int child, uint thread, uint time);
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] public struct Message { public IntPtr hwnd; public uint message; public UIntPtr w; public IntPtr l; public uint time; public Point pt; public uint extra; }
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr module, EventProc proc, uint pid, uint thread, uint flags);
    [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr hook);
    [DllImport("user32.dll")] static extern bool PeekMessage(out Message msg, IntPtr window, uint min, uint max, uint remove);
    public static List<string> Events = new List<string>();
    static EventProc callback = OnEvent;
    static IntPtr focusHook, showHook;
    public static string Identity(IntPtr hwnd) {
        uint pid; GetWindowThreadProcessId(hwnd, out pid);
        string name = "unknown"; try { name = Process.GetProcessById((int)pid).ProcessName; } catch { }
        return "hwnd=" + hwnd.ToInt64() + " pid=" + pid + " process=" + name;
    }
    static void OnEvent(IntPtr hook, uint ev, IntPtr hwnd, int obj, int child, uint thread, uint time) {
        if (hwnd == IntPtr.Zero) return;
        if (ev != 3 && (obj != 0 || child != 0 || (ev != 0x8000 && ev != 0x8002))) return;
        string identity = Identity(hwnd);
        if (ev == 3 || (obj == 0 && identity.IndexOf("godot", StringComparison.OrdinalIgnoreCase) >= 0))
            Events.Add(DateTime.UtcNow.ToString("o") + " event=" + ev + " visible=" + IsWindowVisible(hwnd) + " " + identity);
    }
    public static void Start() {
        Events.Clear();
        focusHook = SetWinEventHook(3, 3, IntPtr.Zero, callback, 0, 0, 0);
        showHook = SetWinEventHook(0x8000, 0x8002, IntPtr.Zero, callback, 0, 0, 0);
        if (focusHook == IntPtr.Zero || showHook == IntPtr.Zero) { Stop(); throw new Exception("WinEvent observation unavailable"); }
    }
    public static void Pump() { Message msg; for (int n = 0; n < 100 && PeekMessage(out msg, IntPtr.Zero, 0, 0, 1); n++) {} }
    public static void Stop() { if (focusHook != IntPtr.Zero) UnhookWinEvent(focusHook); if (showHook != IntPtr.Zero) UnhookWinEvent(showHook); }
}
'@
$initialWindow = [QueueDesktopAudit]::GetForegroundWindow()
if ($initialWindow -eq [IntPtr]::Zero) { throw 'Foreground window unavailable; desktop safety unverified' }
$point = New-Object QueueDesktopAudit+Point
if (-not [QueueDesktopAudit]::GetCursorPos([ref]$point)) { throw 'Cursor observation unavailable' }
$initialX = $point.X; $initialY = $point.Y
$initial = [QueueDesktopAudit]::Identity($initialWindow)
$different = 0; $samples = 0
$processes = @{}
$clock = [Diagnostics.Stopwatch]::StartNew()
[QueueDesktopAudit]::Start()
try {
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        [QueueDesktopAudit]::Pump()
        if (-not [QueueDesktopAudit]::GetCursorPos([ref]$point)) { throw 'Cursor observation failed' }
        if ($point.X -ne $initialX -or $point.Y -ne $initialY) { $different++ }
        if ($samples % 10 -eq 0) {
            foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name LIKE 'Godot%'")) {
                $processes["$($p.ProcessId)|$($p.CreationDate)"] = [ordered]@{
                    pid = $p.ProcessId; parent = $p.ParentProcessId; command = $p.CommandLine
                    mode = $(if ($p.CommandLine -match '--headless') { 'headless' } else { 'native-or-wrapper' })
                }
            }
        }
        $samples++
        Start-Sleep -Milliseconds 50
    }
    [QueueDesktopAudit]::Pump()
} finally { [QueueDesktopAudit]::Stop() }
$result = [ordered]@{
    initial_foreground = $initial; final_foreground = [QueueDesktopAudit]::Identity([QueueDesktopAudit]::GetForegroundWindow())
    events = @([QueueDesktopAudit]::Events); godot_processes = @($processes.Values)
    samples = $samples; cursor_samples_different = $different
    note = 'Read-only WinEvent foreground/create/show observation plus cursor/process sampling; no owner text, screenshots or typing captured. Owner activity can change focus/cursor. Short processes may escape sampling.'
}
[IO.File]::WriteAllText($target, ($result | ConvertTo-Json -Depth 8))
Write-Output ($result | ConvertTo-Json -Depth 8)
