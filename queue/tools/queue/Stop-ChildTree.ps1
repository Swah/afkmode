param([Parameter(Mandatory)][int]$RootId)
# Stops one process and everything it started, children first. For run-godot.js inside Codex's Windows sandbox,
# where taskkill and WMI are refused but a process may still list and stop its own descendants.
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class QueueProcessSnapshot {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Entry {
        public uint Size, Usage, Id; public IntPtr Heap; public uint Module, Threads, ParentId; public int Priority; public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint id);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32FirstW")] static extern bool First(IntPtr snapshot, ref Entry entry);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32NextW")] static extern bool Next(IntPtr snapshot, ref Entry entry);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    public static List<int[]> Pairs() {
        var pairs = new List<int[]>();
        IntPtr snapshot = CreateToolhelp32Snapshot(2, 0);
        var entry = new Entry(); entry.Size = (uint)Marshal.SizeOf(typeof(Entry));
        for (bool more = First(snapshot, ref entry); more; more = Next(snapshot, ref entry)) pairs.Add(new[] { (int)entry.Id, (int)entry.ParentId });
        CloseHandle(snapshot);
        return pairs;
    }
}
'@
$pairs = [QueueProcessSnapshot]::Pairs()
function Stop-Tree([Diagnostics.Process]$Process) {
    foreach ($pair in $pairs) {
        if ($pair[1] -ne $Process.Id -or $pair[0] -eq $Process.Id) { continue }
        $child = Get-Process -Id $pair[0] -ErrorAction SilentlyContinue
        # Windows reuses ids: a real child is never older than its parent.
        if ($child -and $child.StartTime -ge $Process.StartTime) { Stop-Tree $child }
    }
    Stop-Process -Id $Process.Id -Force -Confirm:$false -ErrorAction SilentlyContinue
}
$root = Get-Process -Id $RootId -ErrorAction SilentlyContinue
if ($root) { Stop-Tree $root }
