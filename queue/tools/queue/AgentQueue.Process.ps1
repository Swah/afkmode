# Starting an agent CLI so that it, and everything it starts, can always be stopped.
#
# Why: an agent's test runs can outlive the shell that started them (a rendered Godot replay that
# never quits, a local web server). On Windows such a leftover keeps a copy of the agent's output
# pipe, so the agent either never exits (Codex waits on it) or its output never ends, and the
# host waits forever on a task that is already finished. Every agent process therefore runs in a
# Windows job object: anything it starts belongs to the job even after its own parent is gone, and
# the job is closed when the agent is done.
#
# Windows PowerShell 5.1 compatible (the host runs under it).

if (-not ('AgentQueueHost.AgentJob4' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace AgentQueueHost {
    public sealed class AgentJob4 : IDisposable {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimit {
            public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
            public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters {
            public ulong ReadOperationCount; public ulong WriteOperationCount; public ulong OtherOperationCount;
            public ulong ReadTransferCount; public ulong WriteTransferCount; public ulong OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimit {
            public BasicLimit BasicLimitInformation; public IoCounters IoInfo;
            public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct Accounting {
            public long TotalUserTime; public long TotalKernelTime; public long ThisPeriodTotalUserTime;
            public long ThisPeriodTotalKernelTime; public uint TotalPageFaultCount; public uint TotalProcesses;
            public uint ActiveProcesses; public uint TotalTerminatedProcesses;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimit info, int length);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool QueryInformationJobObject(IntPtr job, int infoClass, out Accounting info, int length, IntPtr returned);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool TerminateJobObject(IntPtr job, uint exitCode);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool CloseHandle(IntPtr handle);

        IntPtr handle;

        public AgentJob4() {
            handle = CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
            // KILL_ON_JOB_CLOSE: if the host itself dies, the agent and its leftovers die with it.
            // PRIORITY_CLASS: everything the agent starts (Godot gates, exports, headless
            // browsers) runs below normal, so the owner's own work stays smooth.
            ExtendedLimit info = new ExtendedLimit();
            info.BasicLimitInformation.LimitFlags = 0x2000 | 0x20;
            info.BasicLimitInformation.PriorityClass = 0x4000;
            if (!SetInformationJobObject(handle, 9, ref info, Marshal.SizeOf(typeof(ExtendedLimit))))
                throw new System.ComponentModel.Win32Exception();
        }

        public void Add(IntPtr process) {
            if (!AssignProcessToJobObject(handle, process)) throw new System.ComponentModel.Win32Exception();
        }

        public bool Contains(IntPtr process) {
            bool result;
            return IsProcessInJob(process, handle, out result) && result;
        }

        public int ActiveProcesses {
            get {
                Accounting info;
                if (!QueryInformationJobObject(handle, 1, out info, Marshal.SizeOf(typeof(Accounting)), IntPtr.Zero)) return -1;
                return (int)info.ActiveProcesses;
            }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int length, IntPtr returned);

        // The ids of the processes still in the job (JobObjectBasicProcessIdList).
        public int[] ProcessIds {
            get {
                const int capacity = 1024;
                int size = 8 + IntPtr.Size * capacity;
                IntPtr buffer = Marshal.AllocHGlobal(size);
                try {
                    if (!QueryInformationJobObject(handle, 3, buffer, size, IntPtr.Zero)) return new int[0];
                    int count = Marshal.ReadInt32(buffer, 4);
                    int[] ids = new int[count];
                    for (int i = 0; i < count; i++) ids[i] = (int)Marshal.ReadIntPtr(buffer, 8 + i * IntPtr.Size).ToInt64();
                    return ids;
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
        }

        public void Terminate() { if (handle != IntPtr.Zero) TerminateJobObject(handle, 1); }

        // Drops KILL_ON_JOB_CLOSE, so closing the job leaves whatever is still in it alone (a
        // browser the agent happened to start, which the owner may be using by now).
        public void Release() {
            if (handle == IntPtr.Zero) return;
            ExtendedLimit info = new ExtendedLimit();
            SetInformationJobObject(handle, 9, ref info, Marshal.SizeOf(typeof(ExtendedLimit)));
        }

        public void Dispose() {
            if (handle == IntPtr.Zero) return;
            CloseHandle(handle);
            handle = IntPtr.Zero;
        }
    }
}
'@
}

# A run's heartbeat: a status file written by a timer thread, so it keeps updating even when the
# host's own loop is stuck, and then says where (the phase and since when).
if (-not ('AgentQueueHost.RunHeartbeat' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading;

namespace AgentQueueHost {
    public sealed class RunHeartbeat : IDisposable {
        readonly string path;
        readonly int agentPid;
        readonly DateTime started = DateTime.UtcNow;
        readonly object gate = new object();
        Timer timer;
        string phase = "starting";
        DateTime phaseSince = DateTime.UtcNow;
        long lines;
        DateTime lastLine = DateTime.MinValue;
        string tracked = "";

        public RunHeartbeat(string path, int agentPid, int intervalMs) {
            this.path = path;
            this.agentPid = agentPid;
            Write();
            timer = new Timer(_ => Write(), null, intervalMs, intervalMs);
        }

        public void SetPhase(string value) {
            lock (gate) { if (phase != value) { phase = value; phaseSince = DateTime.UtcNow; } }
        }
        public void Line() { lock (gate) { lines++; lastLine = DateTime.UtcNow; } }
        public void SetTracked(string value) { lock (gate) { tracked = value ?? ""; } }

        static string Iso(DateTime t) { return t == DateTime.MinValue ? "" : t.ToLocalTime().ToString("yyyy-MM-ddTHH:mm:ss"); }
        static string Esc(string s) { return s.Replace("\\", "\\\\").Replace("\"", "\\\""); }

        public void Write() {
            try {
                bool alive = false;
                try { alive = !System.Diagnostics.Process.GetProcessById(agentPid).HasExited; } catch { }
                string json;
                lock (gate) {
                    DateTime now = DateTime.UtcNow;
                    json = "{\n" +
                        "  \"updated\": \"" + Iso(now) + "\",\n" +
                        "  \"started\": \"" + Iso(started) + "\",\n" +
                        "  \"agent_pid\": " + agentPid + ",\n" +
                        "  \"agent_alive\": " + (alive ? "true" : "false") + ",\n" +
                        "  \"host_phase\": \"" + Esc(phase) + "\",\n" +
                        "  \"host_phase_since\": \"" + Iso(phaseSince) + "\",\n" +
                        "  \"host_phase_seconds\": " + (int)(now - phaseSince).TotalSeconds + ",\n" +
                        "  \"output_lines\": " + lines + ",\n" +
                        "  \"last_output\": \"" + Iso(lastLine) + "\",\n" +
                        "  \"run_processes\": \"" + Esc(tracked) + "\"\n" +
                        "}\n";
                }
                string temp = path + ".tmp";
                File.WriteAllText(temp, json, new UTF8Encoding(false));
                File.Copy(temp, path, true);
                File.Delete(temp);
            }
            catch { }
        }

        public void Dispose() {
            Timer t = Interlocked.Exchange(ref timer, null);
            if (t != null) { t.Dispose(); }
            Write();
        }
    }
}
'@
}

# Process identity, ownership marker and closing, by handle. Everything that stops a process goes
# through here: the handle pins the process, so a recycled id is never hit (the creation time must
# match what was recorded), and a process is first asked to close its windows before it is ended.
# The class name carries a version because a running host keeps the first definition it loaded.
if (-not ('AgentQueueHost.ProcessControl2' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace AgentQueueHost {
    public static class ProcessControl2 {
        const uint PROCESS_TERMINATE = 0x0001, PROCESS_VM_READ = 0x0010, PROCESS_QUERY_INFORMATION = 0x0400,
            PROCESS_QUERY_LIMITED_INFORMATION = 0x1000, SYNCHRONIZE = 0x00100000;

        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetProcessTimes(IntPtr handle, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr handle, uint code);
        [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr handle, IntPtr address, byte[] buffer, IntPtr size, out IntPtr read);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsWow64Process(IntPtr handle, out bool wow64);
        [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr handle, int infoClass, ref BasicInfo info, int size, out int length);
        [StructLayout(LayoutKind.Sequential)]
        struct BasicInfo { public IntPtr ExitStatus; public IntPtr PebBaseAddress; public IntPtr Affinity; public IntPtr BasePriority; public IntPtr UniqueProcessId; public IntPtr InheritedFrom; }

        delegate bool WindowCallback(IntPtr window, IntPtr data);
        [DllImport("user32.dll")] static extern bool EnumWindows(WindowCallback callback, IntPtr data);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out int pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr window, uint command);
        [DllImport("user32.dll", SetLastError = true)] static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);

        // Creation time as UTC ticks, or -1 when the process cannot be opened (gone, or not ours to see).
        public static long CreationUtcTicks(int pid) {
            IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) return -1;
            try {
                long creation, exit, kernel, user;
                if (!GetProcessTimes(h, out creation, out exit, out kernel, out user)) return -1;
                return DateTime.FromFileTimeUtc(creation).Ticks;
            }
            finally { CloseHandle(h); }
        }

        // Restricted Windows workers can query their own processes without access to WMI.
        // Read metadata from one limited-query handle so pid reuse cannot mix two identities.
        [DllImport("ntdll.dll", EntryPoint = "NtQueryInformationProcess")]
        static extern int QueryProcessBuffer(IntPtr handle, int infoClass, IntPtr buffer, int size, out int needed);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern bool QueryFullProcessImageName(IntPtr h, int flags, StringBuilder path, ref int size);
        [StructLayout(LayoutKind.Sequential)]
        struct UnicodeString { public ushort Length, MaximumLength; public IntPtr Buffer; }
        public sealed class Row {
            public int Id, Parent;
            public DateTime Created;
            public string Name, Path, Command;
        }
        public static Row Inspect(int pid) {
            IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) return null;
            try {
                long created, exit, kernel, user;
                if (!GetProcessTimes(h, out created, out exit, out kernel, out user)) return null;
                BasicInfo info = new BasicInfo();
                int needed;
                if (NtQueryInformationProcess(h, 0, ref info, Marshal.SizeOf(typeof(BasicInfo)), out needed) != 0) return null;
                int size = 32768;
                StringBuilder path = new StringBuilder(size);
                if (!QueryFullProcessImageName(h, 0, path, ref size)) return null;
                string command = "";
                // ProcessCommandLineInformation returns a UNICODE_STRING inside the supplied buffer.
                QueryProcessBuffer(h, 60, IntPtr.Zero, 0, out needed);
                if (needed > 0 && needed <= 131072) {
                    IntPtr buf = Marshal.AllocHGlobal(needed);
                    try {
                        int used;
                        if (QueryProcessBuffer(h, 60, buf, needed, out used) == 0) {
                            UnicodeString line = (UnicodeString)Marshal.PtrToStructure(buf, typeof(UnicodeString));
                            long offset = line.Buffer.ToInt64() - buf.ToInt64();
                            if (offset >= 0 && offset + line.Length <= needed)
                                command = Marshal.PtrToStringUni(line.Buffer, line.Length / 2);
                        }
                    } finally { Marshal.FreeHGlobal(buf); }
                }
                string image = path.ToString();
                return new Row { Id = pid, Parent = info.InheritedFrom.ToInt32(), Created = DateTime.FromFileTimeUtc(created),
                    Path = image, Name = System.IO.Path.GetFileName(image), Command = command };
            } finally { CloseHandle(h); }
        }

        static long ReadPointer(IntPtr h, long address) {
            byte[] buffer = new byte[8];
            IntPtr read;
            if (!ReadProcessMemory(h, new IntPtr(address), buffer, new IntPtr(8), out read) || read.ToInt64() != 8) throw new Win32Exception();
            return BitConverter.ToInt64(buffer, 0);
        }

        // The process's current environment block, read from its PEB (x64 layout). Throws when it
        // cannot be read (access denied, a 32-bit process, a process still starting up).
        public static string[] ReadEnvironment(int pid) {
            if (IntPtr.Size != 8) throw new NotSupportedException("reading another process's environment needs a 64-bit host");
            IntPtr h = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, false, pid);
            if (h == IntPtr.Zero) h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, false, pid);
            if (h == IntPtr.Zero) throw new Win32Exception();
            try {
                bool wow64;
                if (IsWow64Process(h, out wow64) && wow64) throw new NotSupportedException("32-bit process");
                BasicInfo info = new BasicInfo();
                int length;
                int status = NtQueryInformationProcess(h, 0, ref info, Marshal.SizeOf(typeof(BasicInfo)), out length);
                if (status != 0) throw new InvalidOperationException("NtQueryInformationProcess failed: 0x" + status.ToString("x8"));
                long parameters = ReadPointer(h, info.PebBaseAddress.ToInt64() + 0x20);
                if (parameters == 0) throw new InvalidOperationException("process parameters not set up yet");
                long environment = ReadPointer(h, parameters + 0x80);
                long size = ReadPointer(h, parameters + 0x3F0);
                if (environment == 0) throw new InvalidOperationException("no environment block yet");
                if (size <= 0 || size > (4L << 20)) size = 0;
                List<byte> bytes = new List<byte>();
                if (size > 0) {
                    byte[] block = new byte[size];
                    IntPtr read;
                    if (!ReadProcessMemory(h, new IntPtr(environment), block, new IntPtr(size), out read)) throw new Win32Exception();
                    for (long i = 0; i < read.ToInt64(); i++) bytes.Add(block[i]);
                }
                else {
                    // Older layouts: read page by page up to the terminating double NUL.
                    for (int offset = 0; offset < (1 << 20); offset += 4096) {
                        byte[] page = new byte[4096];
                        IntPtr read;
                        if (!ReadProcessMemory(h, new IntPtr(environment + offset), page, new IntPtr(4096), out read) || read.ToInt64() == 0) break;
                        bytes.AddRange(page);
                        if (Encoding.Unicode.GetString(bytes.ToArray()).Contains("\0\0")) break;
                    }
                }
                string text = Encoding.Unicode.GetString(bytes.ToArray());
                int end = text.IndexOf("\0\0", StringComparison.Ordinal);
                if (end >= 0) text = text.Substring(0, end);
                return text.Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
            }
            finally { CloseHandle(h); }
        }

        // Asks every visible top-level window of the process to close (WM_CLOSE), as its close
        // button would. Returns how many windows were asked.
        public static int CloseWindows(int pid, long expectedUtcTicks, long toleranceTicks) {
            IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) return 0;
            try {
            if (!SameProcess(h, expectedUtcTicks, toleranceTicks) || WaitForSingleObject(h, 0) == 0) return 0;
            List<IntPtr> windows = new List<IntPtr>();
            WindowCallback callback = (window, data) => {
                int owner;
                GetWindowThreadProcessId(window, out owner);
                if (owner == pid && IsWindowVisible(window) && GetWindow(window, 4) == IntPtr.Zero) windows.Add(window);
                return true;
            };
            EnumWindows(callback, IntPtr.Zero);
            GC.KeepAlive(callback);
            int asked = 0;
            foreach (IntPtr window in windows) {
                // Keep the original process handle open and recheck the window owner before posting.
                int owner;
                GetWindowThreadProcessId(window, out owner);
                if (owner == pid && WaitForSingleObject(h, 0) != 0 && PostMessage(window, 0x0010, IntPtr.Zero, IntPtr.Zero)) asked++;
            }
            return asked;
            }
            finally { CloseHandle(h); }
        }

        static bool SameProcess(IntPtr h, long expectedUtcTicks, long toleranceTicks) {
            long creation, exit, kernel, user;
            if (!GetProcessTimes(h, out creation, out exit, out kernel, out user)) return false;
            return Math.Abs(DateTime.FromFileTimeUtc(creation).Ticks - expectedUtcTicks) <= toleranceTicks;
        }

        // Whether the process with this id is still the one recorded and still running (an exited
        // process whose handle someone still holds is not).
        public static bool IsRunning(int pid, long expectedUtcTicks, long toleranceTicks) {
            IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) return false;
            try { return SameProcess(h, expectedUtcTicks, toleranceTicks) && WaitForSingleObject(h, 0) != 0; }
            finally { CloseHandle(h); }
        }

        // Waits up to ms for the process to end. True when it has ended, is gone, or the id now
        // belongs to another process (the one we knew has ended).
        public static bool WaitExit(int pid, long expectedUtcTicks, long toleranceTicks, int ms) {
            IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) return Marshal.GetLastWin32Error() == 87;
            try {
                if (!SameProcess(h, expectedUtcTicks, toleranceTicks)) return true;
                return WaitForSingleObject(h, (uint)Math.Max(0, ms)) == 0;
            }
            finally { CloseHandle(h); }
        }

        // Ends the process if it is still the one recorded. Returns terminated | exited | gone |
        // identity-mismatch | denied (win32 n) | terminate-failed (win32 n) | still-running.
        public static string Terminate(int pid, long expectedUtcTicks, long toleranceTicks, int waitMs) {
            IntPtr h = OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h == IntPtr.Zero) {
                int error = Marshal.GetLastWin32Error();
                return error == 87 ? "gone" : "denied (win32 " + error + ")";
            }
            try {
                if (!SameProcess(h, expectedUtcTicks, toleranceTicks)) return "identity-mismatch";
                if (WaitForSingleObject(h, 0) == 0) return "exited";
                if (!TerminateProcess(h, 1)) {
                    int error = Marshal.GetLastWin32Error();
                    if (WaitForSingleObject(h, 0) == 0) return "exited";
                    return "terminate-failed (win32 " + error + ")";
                }
                return WaitForSingleObject(h, (uint)Math.Max(0, waitMs)) == 0 ? "terminated" : "still-running";
            }
            finally { CloseHandle(h); }
        }
    }
}
'@
}

. (Join-Path $PSScriptRoot 'AgentQueue.NativeArguments.ps1')

# ---- Which processes are the run's ------------------------------------------------------------
# A process is the run's only on evidence that ties it to this run, never because of what it is or
# where its executable lives (the owner may open the checkout's own Godot while a task runs):
#   job     a member of the run's job object (Windows puts every descendant there);
#   tree    below the agent (or a gate) in the process tree, sampled every few seconds while it
#           runs, the child never older than its parent;
#   marker  carries this run's AGENT_QUEUE_RUN environment variable. The host sets it on the
#           agent and on every gate; every process they start inherits it, including the ones
#           Codex's Windows sandbox starts outside the job. It names the run, the host process (id
#           and creation time) and the checkout, so another worker's processes and a recycled id
#           are told apart. The host reads it from the process's own environment block.
# A Godot process without the marker, with another live run's marker, or whose environment cannot
# be read, is listed in the task's processes.log and left alone.

function Get-QueueProcessSnapshot {
    <# Every process (id, parent, creation, name, path, command line). TimeoutSeconds > 0 bounds the
       WMI query (a busy WMI service can hold Get-CimInstance for minutes; it then throws). #>
    param([int]$TimeoutSeconds = 0)
    $cim = @{ ClassName = 'Win32_Process'; ErrorAction = 'Stop' }
    if ($TimeoutSeconds -gt 0) { $cim['OperationTimeoutSec'] = $TimeoutSeconds }
    try { $rows = Get-CimInstance @cim }
    catch [Microsoft.Management.Infrastructure.CimException] {
        if ($_.Exception.NativeErrorCode -ne 'AccessDenied') { throw }
        foreach ($process in [Diagnostics.Process]::GetProcesses()) {
            try {
                $row = [AgentQueueHost.ProcessControl2]::Inspect($process.Id)
                if ($null -ne $row) { $row }
            } finally { $process.Dispose() }
        }
        return
    }
    return @($rows | ForEach-Object {
            [pscustomobject]@{ Id = [int]$_.ProcessId; Parent = [int]$_.ParentProcessId; Created = $_.CreationDate
                Name = [string]$_.Name; Path = [string]$_.ExecutablePath; Command = [string]$_.CommandLine }
        })
}

function Get-QueueDescendantIds {
    param([object[]]$Snapshot, [int[]]$Roots)
    $children = @{}
    $byId = @{}
    foreach ($p in $Snapshot) {
        $byId[$p.Id] = $p
        if ($p.Id -eq $p.Parent) { continue }
        if (-not $children.ContainsKey($p.Parent)) { $children[$p.Parent] = New-Object System.Collections.ArrayList }
        [void]$children[$p.Parent].Add($p)
    }
    $found = @{}
    $queue = New-Object System.Collections.Queue
    foreach ($root in $Roots) { $queue.Enqueue($root) }
    while ($queue.Count -gt 0) {
        $id = $queue.Dequeue()
        if (-not $children.ContainsKey($id)) { continue }
        $parent = $byId[$id]
        foreach ($child in $children[$id]) {
            # A child cannot predate its parent; an older one is an unrelated process reusing the id.
            if ($null -ne $parent -and $null -ne $parent.Created -and $child.Created -lt $parent.Created) { continue }
            if ($found.ContainsKey($child.Id)) { continue }
            $found[$child.Id] = $child
            $queue.Enqueue($child.Id)
        }
    }
    return @($found.Values)
}

# What may be stopped. Only the run's own tooling: Godot, servers, scripts, headless browsers.
# Never the owner's apps. An ordinary browser is never stopped (the agent opening a page can
# start the owner's main browser, and every tab is its child); a browser counts as tooling
# only when it, or the browser process it belongs to, was started for automation. Nor is a
# process whose parent is still alive and predates the run: it belongs to something older.
$script:QueueBrowserNames = @('firefox.exe', 'chrome.exe', 'msedge.exe', 'brave.exe', 'opera.exe', 'iexplore.exe',
    'crashhelper.exe', 'crashreporter.exe', 'chrome_crashpad_handler.exe', 'msedgewebview2.exe')
$script:QueueNeverStop = @('explorer.exe', 'claude.exe', 'code.exe', 'devenv.exe', 'notepad++.exe', 'windowsterminal.exe',
    'openconsole.exe', 'dwm.exe', 'svchost.exe', 'csrss.exe', 'winlogon.exe', 'searchhost.exe')

function Test-QueueAutomationBrowser {
    <# A browser command line that says it was started for automation, or with a throwaway
       profile under the checkout or the temp folder. #>
    param([string]$Command, [string]$OwnedPrefix = '')
    if ($Command -match '(^|\s)(--headless(=\S*)?|--remote-debugging-port=\S+|--remote-debugging-pipe|--enable-automation|-marionette|--marionette|--test-type=webdriver|-headless)(\s|$)') { return $true }
    $profile = [regex]::Match($Command, '(?i)(--user-data-dir=|-profile\s+)"?([^"]+?)"?(\s|$)')
    if ($profile.Success) {
        $dir = $profile.Groups[2].Value.Replace('/', '\')
        $temp = [IO.Path]::GetTempPath()
        if (($OwnedPrefix -and $dir.StartsWith($OwnedPrefix, [StringComparison]::OrdinalIgnoreCase)) -or
            $dir.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-QueueStoppable {
    param([Parameter(Mandatory)]$Process, [Parameter(Mandatory)][hashtable]$ById, [Parameter(Mandatory)][datetime]$Since,
        [string]$OwnedPrefix = '', [hashtable]$RunIds = @{})
    $name = $Process.Name.ToLowerInvariant()
    if ($script:QueueNeverStop -contains $name) { return $false }
    # A live parent older than the run, and not part of it, owns this process: the owner's own
    # terminal or app. System launchers (WMI, services), which is how sandboxed commands can
    # start outside the agent's tree, are not owners.
    $parent = $ById[$Process.Parent]
    if ($null -ne $parent -and $null -ne $parent.Created -and $parent.Created -lt $Since -and -not $RunIds.ContainsKey($parent.Id) -and
        $Process.Created -ge $parent.Created -and
        @('wmiprvse.exe', 'svchost.exe', 'services.exe', 'wininit.exe') -notcontains $parent.Name.ToLowerInvariant()) { return $false }
    if ($script:QueueBrowserNames -contains $name) {
        # The browser process it belongs to: itself, or the nearest browser ancestor.
        $cursor = $Process
        $seen = 0
        while ($null -ne $cursor -and $seen++ -lt 16) {
            if ($script:QueueBrowserNames -contains $cursor.Name.ToLowerInvariant() -and (Test-QueueAutomationBrowser -Command $cursor.Command -OwnedPrefix $OwnedPrefix)) { return $true }
            $next = $ById[$cursor.Parent]
            if ($null -eq $next -or $script:QueueBrowserNames -notcontains $next.Name.ToLowerInvariant()) { break }
            $cursor = $next
        }
        return $false
    }
    return $true
}

# ---- Run marker -------------------------------------------------------------------------------

$script:QueueRunMarkerName = 'AGENT_QUEUE_RUN'
# Creation times from CIM are to the microsecond, from a process handle to 100 ns.
$script:QueueIdentityToleranceTicks = 10

function Get-QueueUtcTicks {
    param($Created)
    if ($null -eq $Created) { return [long]-1 }
    return ([datetime]$Created).ToUniversalTime().Ticks
}

function Test-QueueJobMember {
    param($Job, $Process)
    if ($null -eq $Job -or $null -eq $Process.Created) { return $false }
    # Opening every process on the machine took 6-9 s per sweep (about 340 processes); a process
    # whose id is not in the job's list cannot be a member, and an emptied job has none. (The list
    # holds up to 1024 ids; a queue run's job never comes near that.)
    if (@($Job.ProcessIds) -notcontains [int]$Process.Id) { return $false }
    $live = $null
    try {
        $live = [Diagnostics.Process]::GetProcessById([int]$Process.Id)
        $handle = $live.Handle
        return (-not $live.HasExited -and
            [Math]::Abs($live.StartTime.ToUniversalTime().Ticks - (Get-QueueUtcTicks $Process.Created)) -le $script:QueueIdentityToleranceTicks -and
            $Job.Contains($handle))
    }
    catch { return $false }
    finally { if ($null -ne $live) { $live.Dispose() } }
}

function New-QueueRunMarker {
    <# The AGENT_QUEUE_RUN value for a process this host starts for run RunId. #>
    param([Parameter(Mandatory)][string]$RunId, [string]$Role = 'agent', [string]$Checkout = '')
    $hostTicks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($PID)
    if ($Checkout) { $Checkout = [IO.Path]::GetFullPath($Checkout).TrimEnd('\') }
    return ('run={0}|host={1}@{2}|role={3}|checkout={4}' -f $RunId, $PID, $hostTicks, ($Role -replace '\|', '/'), $Checkout)
}

function ConvertFrom-QueueRunMarker {
    param([AllowEmptyString()][string]$Value)
    $fields = @{}
    foreach ($part in ([string]$Value -split '\|')) {
        $i = $part.IndexOf('=')
        if ($i -gt 0) { $fields[$part.Substring(0, $i)] = $part.Substring($i + 1) }
    }
    if (-not $fields.ContainsKey('run') -or -not $fields['run']) { return $null }
    $hostPid = 0
    $hostTicks = [long]-1
    $hostMatch = [regex]::Match([string]$fields['host'], '^(\d+)@(-?\d+)$')
    if ($hostMatch.Success) { $hostPid = [int]$hostMatch.Groups[1].Value; $hostTicks = [long]$hostMatch.Groups[2].Value }
    return [pscustomobject]@{ Run = [string]$fields['run']; HostPid = $hostPid; HostTicks = $hostTicks
        Role = [string]$fields['role']; Checkout = [string]$fields['checkout']; Raw = [string]$Value }
}

function Get-QueueProcessMarker {
    <# Reads the run marker from a process's environment. State: marked | unmarked | unreadable. #>
    param([Parameter(Mandatory)][int]$Id, $Created = $null)
    try {
        $before = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($Id)
        if ($before -lt 0 -or ($null -ne $Created -and [Math]::Abs($before - (Get-QueueUtcTicks $Created)) -gt $script:QueueIdentityToleranceTicks)) {
            throw 'process identity changed before reading its marker'
        }
        $entries = [AgentQueueHost.ProcessControl2]::ReadEnvironment($Id)
        if ([AgentQueueHost.ProcessControl2]::CreationUtcTicks($Id) -ne $before) { throw 'process identity changed while reading its marker' }
    }
    catch {
        $e = $_.Exception
        while ($null -ne $e.InnerException) { $e = $e.InnerException }
        return [pscustomobject]@{ State = 'unreadable'; Marker = $null; Error = [string]$e.Message }
    }
    $prefix = $script:QueueRunMarkerName + '='
    foreach ($entry in @($entries)) {
        if (-not $entry.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $marker = ConvertFrom-QueueRunMarker -Value $entry.Substring($prefix.Length)
        if ($null -ne $marker) { return [pscustomobject]@{ State = 'marked'; Marker = $marker; Error = '' } }
    }
    return [pscustomobject]@{ State = 'unmarked'; Marker = $null; Error = '' }
}

function Test-QueueMarkerHostAlive {
    <# Whether the host process a marker names still runs (same id and creation time). #>
    param($Marker, [hashtable]$ById = @{})
    if ($null -eq $Marker -or $Marker.HostPid -le 0) { return $false }
    $known = $ById[[int]$Marker.HostPid]
    if ($null -ne $known -and $null -ne $known.Created) {
        return ([Math]::Abs((Get-QueueUtcTicks $known.Created) - $Marker.HostTicks) -le $script:QueueIdentityToleranceTicks)
    }
    return [AgentQueueHost.ProcessControl2]::IsRunning([int]$Marker.HostPid, [long]$Marker.HostTicks, $script:QueueIdentityToleranceTicks)
}

function Test-QueueSameCheckout {
    param([string]$A, [string]$B)
    if (-not $A -or -not $B) { return $false }
    return [string]::Equals([IO.Path]::GetFullPath($A).TrimEnd('\'), [IO.Path]::GetFullPath($B).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)
}

# ---- Stopping and the log ---------------------------------------------------------------------

function New-QueueProcessRecord {
    param([Parameter(Mandatory)]$Process, [Parameter(Mandatory)][string]$Disposition, [string]$Provenance = '', [bool]$Stopped = $false)
    if (-not $Provenance -and $Process.PSObject.Properties.Name -contains 'Provenance') { $Provenance = [string]$Process.Provenance }
    return [pscustomobject]@{ Id = [int]$Process.Id; Name = [string]$Process.Name; Created = $Process.Created
        Provenance = $Provenance; Disposition = $Disposition; Stopped = $Stopped; Command = [string]$Process.Command }
}

function Write-QueueProcessLog {
    <# One line per process: what it was, why it counts as the run's (or not), what happened. #>
    param([string]$Path = '', [string]$Phase = '', [object[]]$Records = @())
    if (-not $Path -or @($Records).Count -eq 0) { return }
    $lines = foreach ($r in @($Records)) {
        $created = if ($null -ne $r.Created) { ([datetime]$r.Created).ToString('yyyy-MM-ddTHH:mm:ss.ffffff') } else { '?' }
        $command = ([string]$r.Command -replace '\s+', ' ').Trim()
        if ($command.Length -gt 400) { $command = $command.Substring(0, 400) + '...' }
        '{0:yyyy-MM-ddTHH:mm:ss} [{1}] {2}: {3} pid={4} created={5} via={6} cmd={7}' -f (Get-Date), $Phase, $r.Disposition, $r.Name, $r.Id, $created,
            $(if ($r.Provenance) { $r.Provenance } else { '-' }), $command
    }
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [IO.File]::AppendAllText($Path, (($lines -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($false))
    }
    catch { Write-Warning "Could not write the process log ${Path}: $($_.Exception.Message)" }
}

function Stop-QueueOwnedProcesses {
    <# Stops processes already proven to be the run's: their windows are asked to close first (as
       the close button would), and whatever still runs after GraceSeconds is ended by handle, only
       if it is still the same process (id and creation time). Returns one record per process. #>
    param([object[]]$Items = @(), [int]$GraceSeconds = 5, [int]$TerminateWaitMs = 5000)
    $tolerance = $script:QueueIdentityToleranceTicks
    $asked = @{}
    foreach ($p in @($Items)) {
        try { $count = [AgentQueueHost.ProcessControl2]::CloseWindows([int]$p.Id, (Get-QueueUtcTicks $p.Created), $tolerance); if ($count -gt 0) { $asked[[int]$p.Id] = $count } }
        catch { Write-Warning ("Could not ask {0} ({1}) to close: {2}" -f $p.Name, $p.Id, $_.Exception.Message) }
    }
    if ($asked.Count -gt 0) {
        $deadline = (Get-Date).AddSeconds([Math]::Max(0, $GraceSeconds))
        foreach ($p in @($Items)) {
            if (-not $asked.ContainsKey([int]$p.Id)) { continue }
            $left = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
            $null = [AgentQueueHost.ProcessControl2]::WaitExit([int]$p.Id, (Get-QueueUtcTicks $p.Created), $tolerance, $left)
        }
    }
    $records = @()
    foreach ($p in @($Items)) {
        $id = [int]$p.Id
        $ticks = Get-QueueUtcTicks $p.Created
        if ($asked.ContainsKey($id) -and [AgentQueueHost.ProcessControl2]::WaitExit($id, $ticks, $tolerance, 0)) {
            $records += New-QueueProcessRecord -Process $p -Disposition 'closed (its window was asked to close)' -Stopped $true
            continue
        }
        try { $result = [AgentQueueHost.ProcessControl2]::Terminate($id, $ticks, $tolerance, $TerminateWaitMs) }
        catch { $result = 'terminate-failed (' + $_.Exception.Message + ')' }
        # A process that was already on its way out (a console host whose client just ended) can
        # refuse to be ended; only one still running afterwards is a failure.
        if ($result -notin @('terminated', 'exited', 'gone', 'identity-mismatch') -and
            [AgentQueueHost.ProcessControl2]::WaitExit($id, $ticks, $tolerance, 1000)) { $result = 'exited' }
        $disposition = switch -Regex ($result) {
            '^terminated$' { if ($asked.ContainsKey($id)) { "terminated (did not close within $GraceSeconds s)" } else { 'terminated' } }
            '^(exited|gone)$' { 'already exited' }
            '^identity-mismatch$' { 'already exited (its id now belongs to another process, left alone)' }
            default { "FAILED to stop: $result" }
        }
        $records += New-QueueProcessRecord -Process $p -Disposition $disposition -Stopped ($result -eq 'terminated')
    }
    return $records
}

function Format-QueueProcessNames {
    <# "name (id)" per record; console hosts are left out unless -All. #>
    param([object[]]$Records = @(), [switch]$All)
    return @(@($Records) | Where-Object { $All -or $_.Name -ne 'conhost.exe' } | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id })
}

# ---- While the agent runs, and when it ends ---------------------------------------------------

function Update-QueueRunProcesses {
    <# Adds this run's processes to $Tracked (key "id|created ticks"), each with its Provenance:
       below the agent (tree), carrying RunId's marker (marker), or below a tracked one (child).
       $Checked caches marker reads per process, so each new process is read once. #>
    param([Parameter(Mandatory)][hashtable]$Tracked, [Parameter(Mandatory)][int]$AgentId,
        [Parameter(Mandatory)][datetime]$Since, [string]$RunId = '', [hashtable]$Checked = $null, [object[]]$Snapshot = $null)
    if ($null -eq $Snapshot) { $Snapshot = Get-QueueProcessSnapshot }
    if ($null -eq $Checked) { $Checked = @{} }
    $add = {
        param($p, $how)
        if ($null -eq $p.Created) { return }
        $key = '{0}|{1}' -f $p.Id, $p.Created.Ticks
        if ($Tracked.ContainsKey($key)) { return }
        $Tracked[$key] = $p | Select-Object *, @{ Name = 'Provenance'; Expression = { $how } }
    }
    $agent = @($Snapshot | Where-Object { $_.Id -eq $AgentId -and $null -ne $_.Created -and
        [Math]::Abs((Get-QueueUtcTicks $_.Created) - $Since.ToUniversalTime().Ticks) -le $script:QueueIdentityToleranceTicks })
    if ($agent.Count -eq 1) {
        foreach ($p in @(Get-QueueDescendantIds -Snapshot $Snapshot -Roots @($AgentId))) { & $add $p 'tree' }
    }
    if ($RunId) {
        foreach ($p in $Snapshot) {
            if ($null -eq $p.Created -or $p.Created -lt $Since -or $p.Id -le 4 -or $p.Id -eq $PID) { continue }
            $key = '{0}|{1}' -f $p.Id, $p.Created.Ticks
            if ($Tracked.ContainsKey($key)) { continue }
            $tries = 0
            if ($Checked.ContainsKey($key)) {
                if ($Checked[$key] -isnot [int]) { continue }
                $tries = [int]$Checked[$key]
                if ($tries -ge 3) { continue }
            }
            $found = Get-QueueProcessMarker -Id $p.Id -Created $p.Created
            # An unreadable process is asked again a few times (it may have been starting up), then
            # left to the job and the process tree; the end-of-task sweep lists it if it is Godot.
            if ($found.State -eq 'unreadable') { $Checked[$key] = $tries + 1 } else { $Checked[$key] = $found.State }
            if ($found.State -eq 'marked' -and $found.Marker.Run -eq $RunId) { & $add $p ('marker (' + $found.Marker.Role + ')') }
        }
    }
    # Whatever a tracked process started belongs to the run as well.
    $currentKeys = @{}
    foreach ($p in $Snapshot) { if ($null -ne $p.Created) { $currentKeys[('{0}|{1}' -f $p.Id, $p.Created.Ticks)] = $true } }
    $ids = @($Tracked.Values | Where-Object { $currentKeys.ContainsKey(('{0}|{1}' -f $_.Id, $_.Created.Ticks)) } | ForEach-Object { $_.Id })
    if ($ids.Count -gt 0) { foreach ($p in @(Get-QueueDescendantIds -Snapshot $Snapshot -Roots $ids)) { & $add $p 'child' } }
}

function Stop-QueueRunProcesses {
    <# Stops the tracked processes still alive (same id and start time), never the host or its own
       helpers. -OutsideAgentOnly spares the agent and everything still below it: only what has left
       its tree (escaped its sandbox, or lost its parent) is stopped. Every decision goes to LogPath.
       Returns "name (id)" per stop. #>
    param([Parameter(Mandatory)][hashtable]$Tracked, [Parameter(Mandatory)][int]$AgentId,
        [Parameter(Mandatory)][datetime]$Since, [string]$OwnedPrefix = '', [string]$RunId = '', [hashtable]$Checked = $null,
        [switch]$OutsideAgentOnly, $Job = $null, [string]$LogPath = '', [string]$Phase = 'agent end', [int]$GraceSeconds = 5)
    $snapshot = Get-QueueProcessSnapshot
    Update-QueueRunProcesses -Tracked $Tracked -AgentId $AgentId -Since $Since -RunId $RunId -Checked $Checked -Snapshot $snapshot
    $protected = @{ $PID = $true }
    # The host's ancestors and its other children (the live-refinement watcher, ...).
    $cursor = $snapshot | Where-Object { $_.Id -eq $PID } | Select-Object -First 1
    while ($null -ne $cursor -and -not $protected.ContainsKey($cursor.Parent)) {
        $protected[$cursor.Parent] = $true
        $cursor = $snapshot | Where-Object { $_.Id -eq $cursor.Parent } | Select-Object -First 1
    }
    $agentTree = @{}
    foreach ($p in @(Get-QueueDescendantIds -Snapshot $snapshot -Roots @($AgentId))) { $agentTree[$p.Id] = $true }
    foreach ($p in @(Get-QueueDescendantIds -Snapshot $snapshot -Roots @($PID))) {
        if ($p.Id -ne $AgentId -and -not $agentTree.ContainsKey($p.Id)) { $protected[$p.Id] = $true }
    }
    $alive = @{}
    $byId = @{}
    foreach ($p in $snapshot) {
        $byId[$p.Id] = $p
        if ($null -ne $p.Created) { $alive[('{0}|{1}' -f $p.Id, $p.Created.Ticks)] = $p }
    }
    # The job's own members are candidates too (the agent's descendants, including ones whose
    # parent is gone), under the same rule.
    foreach ($p in $snapshot) {
        if (-not (Test-QueueJobMember -Job $Job -Process $p)) { continue }
        if ($null -eq $p -or $null -eq $p.Created) { continue }
        $key = '{0}|{1}' -f $p.Id, $p.Created.Ticks
        if (-not $Tracked.ContainsKey($key)) { $Tracked[$key] = $p | Select-Object *, @{ Name = 'Provenance'; Expression = { 'job' } } }
    }
    $runIds = @{ $AgentId = $true }
    foreach ($key in @($Tracked.Keys)) { if ($alive.ContainsKey($key)) { $runIds[$alive[$key].Id] = $true } }
    $toStop = @()
    $records = @()
    foreach ($key in @($Tracked.Keys)) {
        if (-not $alive.ContainsKey($key)) { continue }
        $p = $Tracked[$key]
        if ($protected.ContainsKey($p.Id) -or $p.Id -eq $AgentId) { continue }
        if ($OutsideAgentOnly -and $agentTree.ContainsKey($p.Id)) { continue }
        if (-not (Test-QueueStoppable -Process $alive[$key] -ById $byId -Since $Since -OwnedPrefix $OwnedPrefix -RunIds $runIds)) {
            $records += New-QueueProcessRecord -Process $p -Disposition "spared (not the run's tooling: an ordinary browser, an app or a process owned by something older than the run)"
            continue
        }
        $toStop += $p
    }
    $stopped = @(Stop-QueueOwnedProcesses -Items $toStop -GraceSeconds $GraceSeconds)
    $records += $stopped
    Write-QueueProcessLog -Path $LogPath -Phase $Phase -Records $records
    $spared = @($records | Where-Object { $_.Disposition -like 'spared*' })
    if ($spared.Count -gt 0) { Write-Host ("Left running (not the run's tooling): {0}" -f ((Format-QueueProcessNames -Records $spared) -join ', ')) }
    $failed = @($records | Where-Object { $_.Disposition -like 'FAILED*' })
    if ($failed.Count -gt 0) { Write-Warning ("Could not stop: {0}. See {1}" -f ((Format-QueueProcessNames -Records $failed -All) -join ', '), $LogPath) }
    return @(Format-QueueProcessNames -Records @($stopped | Where-Object { $_.Stopped }))
}

# ---- Sweeps: after a gate, at the end of a task, before the next one, after a test --------------

function Get-QueueTestToolingPattern {
    <# Command lines of local test tooling a cleanup may stop: `python -m http.server` always, plus the project's
       Patterns.TestProcesses (the host exports it as AGENT_QUEUE_TEST_PROCESSES so the cleanup script, which
       does not resolve settings, sees it too). #>
    $extra = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_TEST_PROCESSES')
    if ([string]::IsNullOrWhiteSpace($extra) -and (Get-Command Get-QueuePatternSetting -ErrorAction SilentlyContinue)) { $extra = [string](Get-QueuePatternSetting 'TestProcesses') }
    $pattern = '-m\s+http\.server'
    if (-not [string]::IsNullOrWhiteSpace($extra)) { $pattern = "(?:$pattern)|(?:$extra)" }
    return '(?i)' + $pattern
}

function Test-QueueTestTooling {
    <# What a per-test cleanup may stop: Godot, the local web server, a browser started for
       automation. Never the agent's shells, its tool servers or anything else it still needs. #>
    param([Parameter(Mandatory)]$Process, [hashtable]$ById = @{}, [string]$OwnedPrefix = '')
    $name = $Process.Name.ToLowerInvariant()
    if ($name -like 'godot*') { return $true }
    if ($script:QueueBrowserNames -contains $name) {
        return (Test-QueueStoppable -Process $Process -ById $ById -Since ([datetime]::MinValue) -OwnedPrefix $OwnedPrefix)
    }
    return ($name -match '^(python\d*(\.\d+)?|pythonw|py|node)\.exe$' -and [string]$Process.Command -match (Get-QueueTestToolingPattern))
}

function Invoke-QueueProcessSweep {
    <#
        Stops the processes a queue run left behind, found by their marker (and Job, the members
        of a gate's job), and lists every Godot process with what was decided about it.
        - RunId: processes carrying that run's marker (the end of a task).
        - ExactMarker: only processes carrying exactly this marker value (one gate).
        - Stale: processes of finished runs of Checkout: their host is gone, or it is this very host
          and the run is not RunId. Another live host's processes are left alone.
        - TestTooling: only Godot, the local web server and automation browsers (a per-test cleanup
          by the agent); the caller and its ancestors are always spared.
        Godot without a marker (the owner's), with another run's marker, or unreadable is logged and
        left alone. Returns the records.
    #>
    param([string]$RunId = '', [string]$ExactMarker = '', $Job = $null, [switch]$Stale, [string]$Checkout = '',
        [switch]$TestTooling, [string]$OwnedPrefix = '', [string]$LogPath = '', [string]$Phase = 'sweep',
        [int]$GraceSeconds = 5, [switch]$NoAudit, [switch]$Quiet, [int]$Pass = 0)
    $snapshot = Get-QueueProcessSnapshot
    $byId = @{}
    foreach ($p in $snapshot) { $byId[$p.Id] = $p }
    # This process and its ancestors are never candidates (the agent and its shell, for a per-test
    # cleanup; the watcher's terminal, for the host).
    $protected = @{ $PID = $true }
    $cursor = $byId[$PID]
    $hops = 0
    while ($null -ne $cursor -and $hops++ -lt 64 -and -not $protected.ContainsKey($cursor.Parent)) {
        $parent = $byId[$cursor.Parent]
        if ($null -eq $parent -or ($null -ne $parent.Created -and $null -ne $cursor.Created -and $parent.Created -gt $cursor.Created)) { break }
        $protected[$parent.Id] = $true
        $cursor = $parent
    }

    $toStop = @()
    $records = @()
    foreach ($p in $snapshot) {
        if ($p.Id -le 4 -or $protected.ContainsKey($p.Id) -or $null -eq $p.Created) { continue }
        $name = $p.Name.ToLowerInvariant()
        if ($script:QueueNeverStop -contains $name) { continue }
        $isGodot = $name -like 'godot*'
        $found = Get-QueueProcessMarker -Id $p.Id -Created $p.Created
        $marker = $found.Marker
        $owned = ''
        $reason = ''
        if (Test-QueueJobMember -Job $Job -Process $p) { $owned = 'job' }
        if ($found.State -eq 'marked') {
            $label = 'marker run={0} role={1} host={2}' -f $marker.Run, $marker.Role, $marker.HostPid
            if ($ExactMarker) {
                if ($marker.Raw -eq $ExactMarker) { $owned = $label }
                elseif (-not $owned) { $reason = "spared (another queue process: $label)" }
            }
            elseif ($Stale) {
                if (-not (Test-QueueSameCheckout -A $marker.Checkout -B $Checkout)) { $reason = "spared (another checkout's queue run: $label, checkout=$($marker.Checkout))" }
                elseif ($RunId -and $marker.Run -eq $RunId) { $reason = "spared (the current run: $label)" }
                elseif (-not (Test-QueueMarkerHostAlive -Marker $marker -ById $byId)) { $owned = "$label, finished (its host is gone)" }
                elseif ($marker.HostPid -eq $PID) { $owned = "$label, finished (an earlier run of this host)" }
                else { $reason = "spared (another live queue host runs it: $label)" }
            }
            elseif ($RunId -and $marker.Run -eq $RunId) { $owned = $label }
            # The run's host-owned browser broker (AgentQueue.Browser.ps1) ends with the run, but a worker's
            # own per-test cleanup (TestTooling) never stops it.
            elseif ($RunId -and -not $TestTooling -and $marker.Run -eq "$RunId.browser") { $owned = $label }
            elseif (-not $owned) { $reason = "spared (another queue run: $label)" }
        }
        elseif (-not $owned) {
            if ($found.State -eq 'unmarked') { $reason = "spared (no queue marker: the owner's, or started outside any queue run)" }
            else { $reason = "spared (ambiguous: its environment could not be read: $($found.Error))" }
        }
        if ($owned) {
            $item = $p | Select-Object *, @{ Name = 'Provenance'; Expression = { $owned } }
            if ($TestTooling -and -not (Test-QueueTestTooling -Process $p -ById $byId -OwnedPrefix $OwnedPrefix)) { continue }
            if (-not $TestTooling -and -not (Test-QueueStoppable -Process $p -ById $byId -Since ([datetime]::MinValue) -OwnedPrefix $OwnedPrefix)) {
                $records += New-QueueProcessRecord -Process $item -Disposition "spared (the run's, but not tooling: an ordinary browser or an app)"
                continue
            }
            $toStop += $item
            continue
        }
        # Only Godot is audited when it is not the run's; other unowned processes are none of our business.
        if ($isGodot -and -not $NoAudit) { $records += New-QueueProcessRecord -Process $p -Disposition $reason -Provenance $found.State }
    }
    $stopped = @(Stop-QueueOwnedProcesses -Items $toStop -GraceSeconds $GraceSeconds)
    $records += $stopped
    Write-QueueProcessLog -Path $LogPath -Phase $Phase -Records $records
    if (-not $Quiet) {
        $done = @($stopped | Where-Object { $_.Stopped })
        $failed = @($records | Where-Object { $_.Disposition -like 'FAILED*' })
        $sparedGodot = @($records | Where-Object { $_.Disposition -like 'spared*' -and $_.Name -like 'godot*' })
        if ($done.Count -gt 0) { Write-Host ("Process cleanup ({0}): stopped {1}." -f $Phase, ((Format-QueueProcessNames -Records $done) -join ', ')) }
        if ($failed.Count -gt 0) { Write-Warning ("Process cleanup ({0}) could not stop {1}; see {2}" -f $Phase, ((Format-QueueProcessNames -Records $failed -All) -join ', '), $LogPath) }
        if ($sparedGodot.Count -gt 0) { Write-Host ("Process cleanup ({0}): left alone, not this run's: {1}." -f $Phase, ((Format-QueueProcessNames -Records $sparedGodot) -join ', ')) }
    }
    # A closing process can spawn one last child. Re-snapshot after cleanup, bounded so a
    # malfunctioning process cannot keep the host in an infinite cleanup loop.
    if ($Pass -lt 2 -and $toStop.Count -gt 0) {
        Start-Sleep -Milliseconds 200
        $again = @{} + $PSBoundParameters
        $again.Pass = $Pass + 1
        $records += @(Invoke-QueueProcessSweep @again)
    }
    return $records
}

function Invoke-QueueAgentProcess {
    <#
        Runs one agent CLI to completion inside a job object and returns its exit code.
        - StdinText is written to its standard input (UTF-8, no BOM) while its output is already
          being read, then the input is closed.
        - Each line of standard output goes to OnLine; standard error goes to StderrPath.
          OnStderr receives this launch's captured standard error after it is logged.
          OnIdle can update the display during the wait for the next line.
        - Done is asked once a second whether the agent has delivered its final result. When it has
          and the agent then prints nothing for FinishedGraceSeconds yet does not exit, the agent is
          treated as finished but hung on something it left running, and the job is stopped.
        - When the agent exits, whatever it left running is stopped too, so output always ends.
        - MaxMinutes (0 = none) stops a run that never finishes at all.
        - RunId names the run in the AGENT_QUEUE_RUN marker the agent (and everything it
          starts) carries, which also identifies processes its sandbox started outside the job.
          Once the result is in and the agent has been silent for LeftoverGraceSeconds, those
          leftovers are stopped so the agent can exit on its own instead of waiting them out.
        - OwnedPrefix (the checkout root) is where the run's automation browsers keep profiles, and
          the checkout the marker names. It never makes a process the run's by itself.
        - ProcessLogPath gets one line per process stopped or spared, with why.
        - StatusPath (optional) gets a heartbeat every HeartbeatSeconds from a timer thread: whether
          the agent is alive, how much it has printed, and what the host loop is doing and since
          when, so a stuck run shows where it is stuck. After QuietNoticeMinutes without output the
          console says so too (repeated at that interval).
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$StdinText = '',
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$StderrPath,
        [switch]$AppendStderr,
        [scriptblock]$OnLine = { param($line) },
        [scriptblock]$OnStderr,
        [scriptblock]$Done = { $false },
        [int]$FinishedGraceSeconds = 300,
        [int]$ExitDrainSeconds = 10,
        [double]$MaxMinutes = 0,
        [string]$OwnedPrefix = '',
        [string]$RunId = '',
        [string]$ProcessLogPath = '',
        [int]$LeftoverGraceSeconds = 30,
        [int]$SampleSeconds = 5,
        [string]$StatusPath = '',
        [int]$HeartbeatSeconds = 15,
        [double]$QuietNoticeMinutes = 10,
        [scriptblock]$OnIdle
    )
    if ($OwnedPrefix) { $OwnedPrefix = [IO.Path]::GetFullPath($OwnedPrefix).TrimEnd('\') + '\' }
    if (-not $RunId) { $RunId = 'agent-' + [guid]::NewGuid().ToString('N').Substring(0, 12) }
    $tracked = @{}
    $checked = @{}
    $cleaned = $false
    $started = $null
    $utf8 = [Text.UTF8Encoding]::new($false)
    $extension = [IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    $quotedArguments = (@($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo
    if ($extension -in @('.cmd', '.bat')) {
        $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $psi.Arguments = '/d /s /c "' + (ConvertTo-NativeArgument $FilePath) + ' ' + $quotedArguments + '"'
    }
    elseif ($extension -eq '.ps1') {
        $psi.FileName = (Get-Command powershell.exe).Source
        $psi.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (ConvertTo-NativeArgument $FilePath) + ' ' + $quotedArguments
    }
    else {
        $psi.FileName = $FilePath
        $psi.Arguments = $quotedArguments
    }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8
    Remove-QueueGitHubCredential -StartInfo $psi   # issues, git and publication are the host's
    # The run marker: everything the agent starts inherits it (see "Which processes are the run's").
    $psi.EnvironmentVariables[$script:QueueRunMarkerName] = New-QueueRunMarker -RunId $RunId -Role 'agent' `
        -Checkout $(if ($OwnedPrefix) { $OwnedPrefix } else { $WorkingDirectory })

    $job = New-Object AgentQueueHost.AgentJob4
    $heartbeat = $null
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    try {
        # .NET Framework opens the child's input with the console's input encoding and writes that
        # encoding's preamble at once; a UTF-8 console would hand the agent a BOM before the prompt.
        $previousInput = $null
        try { $previousInput = [Console]::InputEncoding; [Console]::InputEncoding = $utf8 } catch { $previousInput = $null }
        try { if (-not $process.Start()) { throw "Failed to start $FilePath" } }
        finally { if ($null -ne $previousInput) { try { [Console]::InputEncoding = $previousInput } catch { } } }
        # The CLI has not started anything yet this early, so all its descendants join the job.
        try { $job.Add($process.Handle) }
        catch { Write-Warning "Could not put the agent in a job object; leftovers will not be cleaned up: $($_.Exception.Message)" }

        if ($StatusPath) {
            try { $heartbeat = New-Object AgentQueueHost.RunHeartbeat -ArgumentList $StatusPath, $process.Id, ([Math]::Max(1, $HeartbeatSeconds) * 1000) }
            catch { Write-Warning "Could not start the run heartbeat: $($_.Exception.Message)" }
        }
        $beat = { param($phase) if ($null -ne $heartbeat) { $heartbeat.SetPhase($phase) } }

        # Output is read before the prompt is written, and the prompt is written in the background:
        # a CLI that prints more than a pipe buffer (4 KB) before it reads its input, such as agy's
        # init event echoing a --json-schema, would otherwise block on its output while the host
        # blocks on the input, with no limit (MaxMinutes) able to end it.
        $errorTask = $process.StandardError.ReadToEndAsync()
        $lineTask = $process.StandardOutput.ReadLineAsync()
        $stdinBytes = $utf8.GetBytes($StdinText)
        & $beat 'writing the prompt to the agent'
        $stdinTask = $null
        $stdinOpen = $true
        try { $stdinTask = $process.StandardInput.BaseStream.WriteAsync($stdinBytes, 0, $stdinBytes.Length) }
        catch { Write-Warning "Could not write the prompt to the agent: $($_.Exception.Message)" }

        $started = $process.StartTime
        $lastLine = Get-Date
        $lastSample = [datetime]::MinValue
        $lastNotice = Get-Date
        $leftoversStopped = $false
        $exitedAt = $null
        $stopReason = ''
        while ($true) {
            # Close the input once the whole prompt is in (end of input starts or ends the agent's turn).
            if ($stdinOpen -and ($null -eq $stdinTask -or $stdinTask.IsCompleted)) {
                $stdinOpen = $false
                if ($null -ne $stdinTask -and $stdinTask.IsFaulted) {
                    Write-Warning "Could not write the prompt to the agent: $($stdinTask.Exception.GetBaseException().Message)"
                }
                try { $process.StandardInput.Close() } catch { }
            }
            if (-not $process.HasExited -and ((Get-Date) - $lastSample).TotalSeconds -ge $SampleSeconds) {
                & $beat 'listing the run processes'
                try { Update-QueueRunProcesses -Tracked $tracked -AgentId $process.Id -Since $started -RunId $RunId -Checked $checked } catch { Write-Warning "Could not list the run's processes: $($_.Exception.Message)" }
                if ($null -ne $heartbeat) {
                    $names = @($tracked.Values | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id } | Select-Object -Last 20)
                    $heartbeat.SetTracked(($names -join ', '))
                }
                $lastSample = Get-Date
            }
            & $beat $(if ($stdinOpen) { 'writing the prompt to the agent (reading its output meanwhile)' } else { 'waiting for agent output' })
            if ($lineTask.Wait(1000)) {
                $line = $lineTask.Result
                if ($null -eq $line) { break }
                $lastLine = Get-Date
                if ($null -ne $heartbeat) { $heartbeat.Line() }
                & $beat 'handling an output line (log, console)'
                & $OnLine $line
                $lineTask = $process.StandardOutput.ReadLineAsync()
                continue
            }
            $now = Get-Date
            if ($OnIdle -and -not $process.HasExited) { & $OnIdle }
            if ($QuietNoticeMinutes -gt 0 -and -not $process.HasExited -and ($now - $lastLine).TotalMinutes -ge $QuietNoticeMinutes -and
                ($now - $lastNotice).TotalMinutes -ge $QuietNoticeMinutes) {
                # Long silences are normal (a test run, a long think); this only shows the host is alive.
                $lastNotice = $now
                $running = @($tracked.Values | Where-Object { $_.Id -ne $process.Id } | ForEach-Object { $_.Name } | Select-Object -Unique)
                & $beat 'printing a quiet notice'
                Write-Host ("[{0:HH:mm}] Agent still running, no output for {1:N0} min (run {2:N0} min so far){3}." -f $now,
                    ($now - $lastLine).TotalMinutes, ($now - $started).TotalMinutes,
                    $(if ($running.Count -gt 0) { '; started: ' + ($running -join ', ') } else { '' }))
            }
            if ($process.HasExited) {
                if ($null -eq $exitedAt) { $exitedAt = $now }
                # Exited, but something it started still holds its output open.
                if (($now - $exitedAt).TotalSeconds -ge $ExitDrainSeconds) { break }
                continue
            }
            $silent = ($now - $lastLine).TotalSeconds
            if (-not $leftoversStopped -and $silent -ge $LeftoverGraceSeconds -and (& $Done)) {
                # Result delivered, agent quiet: what it left running is what keeps it from exiting.
                $leftoversStopped = $true
                $early = @(Stop-QueueRunProcesses -Tracked $tracked -AgentId $process.Id -Since $started -OwnedPrefix $OwnedPrefix -OutsideAgentOnly `
                        -RunId $RunId -Checked $checked -LogPath $ProcessLogPath -Phase 'result delivered, agent quiet')
                if ($early.Count -gt 0) { Write-Host ("The agent finished but left processes running; stopping them: {0}" -f ($early -join ', ')) }
            }
            if ($silent -ge $FinishedGraceSeconds -and (& $Done)) {
                $stopReason = "the agent delivered its result but has not exited after $FinishedGraceSeconds s of silence"
                break
            }
            if ($MaxMinutes -gt 0 -and ($now - $started).TotalMinutes -ge $MaxMinutes) {
                $stopReason = "the run exceeded the $MaxMinutes-minute limit"
                break
            }
        }

        # The agent's own process tree is read before the agent goes, so what it started is still
        # known as its descendants; then the agent itself, then whatever of the run is tooling.
        & $beat 'stopping the run'
        try { Update-QueueRunProcesses -Tracked $tracked -AgentId $process.Id -Since $started -RunId $RunId -Checked $checked } catch { Write-Warning "Could not list the run's processes: $($_.Exception.Message)" }
        if (-not $process.HasExited) {
            Write-Host ("Stopping the agent: {0}." -f $stopReason)
            try { $process.Kill() } catch { }
        }
        $null = $process.WaitForExit(15000)
        $left = @(Stop-QueueRunProcesses -Tracked $tracked -AgentId $process.Id -Since $started -OwnedPrefix $OwnedPrefix -Job $job `
                -RunId $RunId -Checked $checked -LogPath $ProcessLogPath -Phase 'agent exited')
        $cleaned = $true
        if ($left.Count -gt 0) { Write-Host ("Stopping what the agent left running: {0}" -f ($left -join ', ')) }

        # Lines written just before the end are still buffered.
        if ($null -ne $lineTask) {
            $drainUntil = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $drainUntil -and $lineTask.Wait(1000)) {
                $line = $lineTask.Result
                if ($null -eq $line) { break }
                & $OnLine $line
                $lineTask = $process.StandardOutput.ReadLineAsync()
            }
        }
        $stderrText = ''
        if ($errorTask.Wait(10000)) { $stderrText = $errorTask.Result }
        if ($AppendStderr) { [IO.File]::AppendAllText($StderrPath, $stderrText, $utf8) }
        else { [IO.File]::WriteAllText($StderrPath, $stderrText, $utf8) }
        if ($OnStderr) { & $OnStderr $stderrText }

        if (-not $process.HasExited) { return -1 }
        return [int]$process.ExitCode
    }
    finally {
        # On an error above (or Ctrl+C), the agent itself must still not outlive the run, nor what
        # it started: releasing the job without this would leave its members running.
        try { if (-not $process.HasExited) { $process.Kill() } } catch { }
        if (-not $cleaned -and $null -ne $started) {
            try {
                $left = @(Stop-QueueRunProcesses -Tracked $tracked -AgentId $process.Id -Since $started `
                        -OwnedPrefix $OwnedPrefix -Job $job -RunId $RunId -Checked $checked -LogPath $ProcessLogPath -Phase 'agent run aborted')
                if ($left.Count -gt 0) { Write-Host ("Stopping what the aborted agent left running: {0}" -f ($left -join ', ')) }
            }
            catch { Write-Warning "Could not clean up after the aborted agent run: $($_.Exception.Message)" }
        }
        if ($null -ne $heartbeat) { $heartbeat.SetPhase('finished'); $heartbeat.Dispose() }
        # Whatever is still in the job was judged not to be the run's tooling: let it live.
        $job.Release()
        $job.Dispose()
        $process.Dispose()
    }
}
