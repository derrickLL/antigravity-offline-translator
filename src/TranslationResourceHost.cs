using System;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

internal static class TranslationResourceHost
{
    private const uint CpuRate = 2500; // 25.0% hard CPU cap across logical processors
    private const uint KillOnClose = 0x2000;
    private const uint JobMemoryLimit = 0x200;
    private const uint CreateNoWindowSuspendedBelowNormal = 0x08000004 | 0x00004000;

    private static void TryMakeInheritable(IntPtr handle)
    {
        if (handle == IntPtr.Zero || handle == new IntPtr(-1)) return;
        // File type 2 is FILE_TYPE_CHAR (console); ignore non-inheritable/invalid handles gracefully.
        SetHandleInformation(handle, 1, 1);
    }

    private static int Main(string[] args)
    {
        if (args.Length == 0) return 2;
        IntPtr job = IntPtr.Zero;
        PROCESS_INFORMATION child = new PROCESS_INFORMATION();
        bool childResumed = false;
        BlockingCollection<string> stderrQueue = new BlockingCollection<string>(8);
        Thread stderrWriter = new Thread(() =>
        {
            try
            {
                foreach (string line in stderrQueue.GetConsumingEnumerable())
                {
                    try { Console.Error.WriteLine(line); } catch { break; }
                }
            }
            catch { }
        });
        stderrWriter.IsBackground = true;
        stderrWriter.Start();

        try
        {
            MEMORYSTATUSEX memory = new MEMORYSTATUSEX();
            memory.Length = (uint)Marshal.SizeOf(memory);
            Check(GlobalMemoryStatusEx(ref memory));
            ulong memoryLimit = Math.Max(memory.TotalPhysical / 20, 800UL * 1024 * 1024);
            job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new Win32Exception();
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            limits.BasicLimitInformation.LimitFlags = KillOnClose | JobMemoryLimit;
            limits.JobMemoryLimit = new UIntPtr(memoryLimit);
            SetJobInfo(job, 9, limits);
            JOBOBJECT_CPU_RATE_CONTROL_INFORMATION cpu = new JOBOBJECT_CPU_RATE_CONTROL_INFORMATION();
            cpu.ControlFlags = 1 | 4;
            cpu.CpuRate = CpuRate;
            SetJobInfo(job, 15, cpu);

            STARTUPINFO startup = new STARTUPINFO();
            startup.Size = Marshal.SizeOf(startup);
            startup.Flags = 0x100;
            startup.Input = GetStdHandle(-10);
            startup.Output = GetStdHandle(-11);
            startup.Error = GetStdHandle(-12);
            TryMakeInheritable(startup.Input);
            TryMakeInheritable(startup.Output);
            TryMakeInheritable(startup.Error);
            StringBuilder command = new StringBuilder();
            foreach (string arg in args)
            {
                if (command.Length > 0) command.Append(' ');
                command.Append(QuoteArg(arg));
            }
            Check(CreateProcess(args[0], command, IntPtr.Zero, IntPtr.Zero, true,
                CreateNoWindowSuspendedBelowNormal, IntPtr.Zero, null, ref startup, out child));
            // Assign ONLY the worker child (not this .NET CLR host) to the JobObject so the host's own
            // memory does not consume the worker's budget and nested Job restrictions do not fail.
            // KILL_ON_JOB_CLOSE still guarantees 100% worker termination if this host exits or is killed.
            Check(AssignProcessToJobObject(job, child.Process));
            stderrQueue.TryAdd("{\"type\":\"limits\",\"cpuPercent\":25.0,\"memoryBytes\":" + memoryLimit + ",\"workerPid\":" + child.ProcessId + "}");
            if (ResumeThread(child.Thread) == UInt32.MaxValue) throw new Win32Exception();
            childResumed = true;
            Stopwatch clock = Stopwatch.StartNew();
            JOBOBJECT_BASIC_ACCOUNTING_INFORMATION initial = GetJobInfo<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>(job, 1);
            long previousCpu = initial.TotalKernelTime + initial.TotalUserTime;
            long previousMilliseconds = clock.ElapsedMilliseconds;
            while (WaitForSingleObject(child.Process, 1500) == 258)
            {
                try
                {
                    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting = GetJobInfo<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>(job, 1);
                    long cpuTime = accounting.TotalKernelTime + accounting.TotalUserTime;
                    long milliseconds = clock.ElapsedMilliseconds;
                    double percent = (cpuTime - previousCpu) / (double)(Math.Max(1L, milliseconds - previousMilliseconds) * 10000L * Environment.ProcessorCount) * 100;
                    previousCpu = cpuTime;
                    previousMilliseconds = milliseconds;
                    JOBOBJECT_EXTENDED_LIMIT_INFORMATION usage = GetJobInfo<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>(job, 9);
                    // Non-blocking TryAdd: if caller ignores stderr and fills the 4KB OS pipe buffer,
                    // usage telemetry is dropped instead of deadlocking the host/worker lifecycle.
                    stderrQueue.TryAdd("{\"type\":\"usage\",\"cpuPercent\":" + percent.ToString("F3", System.Globalization.CultureInfo.InvariantCulture) +
                        ",\"workingSetBytes\":" + WorkingSet(job) + ",\"peakCommitBytes\":" + usage.PeakJobMemoryUsed.ToUInt64() + "}");
                }
                catch { }
            }
            uint code;
            Check(GetExitCodeProcess(child.Process, out code));
            return (int)code;
        }
        catch (Exception error)
        {
            if (child.Process != IntPtr.Zero && !childResumed)
            {
                try { TerminateProcess(child.Process, 2); } catch { }
            }
            stderrQueue.TryAdd("Resource host: " + error.Message);
            return 2;
        }
        finally
        {
            try { stderrQueue.CompleteAdding(); stderrWriter.Join(200); } catch { }
            if (child.Thread != IntPtr.Zero) CloseHandle(child.Thread);
            if (child.Process != IntPtr.Zero) CloseHandle(child.Process);
            if (job != IntPtr.Zero) CloseHandle(job);
        }
    }

    private static string QuoteArg(string arg)
    {
        StringBuilder quoted = new StringBuilder("\"");
        int slashes = 0;
        foreach (char ch in arg)
        {
            if (ch == '\\') { slashes++; continue; }
            if (ch == '"') { quoted.Append('\\', slashes * 2 + 1); quoted.Append('"'); }
            else { quoted.Append('\\', slashes); quoted.Append(ch); }
            slashes = 0;
        }
        quoted.Append('\\', slashes * 2);
        return quoted.Append('"').ToString();
    }

    private static void SetJobInfo<T>(IntPtr job, int kind, T value)
    {
        int size = Marshal.SizeOf(value);
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(value, buffer, false);
            Check(SetInformationJobObject(job, kind, buffer, (uint)size));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static void Check(bool success)
    {
        if (!success) throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    private static T GetJobInfo<T>(IntPtr job, int kind)
    {
        int size = Marshal.SizeOf(typeof(T));
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            Check(QueryInformationJobObject(job, kind, buffer, (uint)size, IntPtr.Zero));
            return (T)Marshal.PtrToStructure(buffer, typeof(T));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static long WorkingSet(IntPtr job)
    {
        IntPtr buffer = Marshal.AllocHGlobal(4096);
        try
        {
            Check(QueryInformationJobObject(job, 3, buffer, 4096, IntPtr.Zero));
            int count = Marshal.ReadInt32(buffer, 4);
            long total = 0;
            for (int index = 0; index < count; index++)
            {
                int pid = (int)Marshal.ReadIntPtr(buffer, 8 + index * IntPtr.Size).ToInt64();
                try { using (Process process = Process.GetProcessById(pid)) total += process.WorkingSet64; }
                catch { }
            }
            return total;
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    [StructLayout(LayoutKind.Sequential)] private struct MEMORYSTATUSEX
    {
        public uint Length, Load;
        public ulong TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile;
        public ulong TotalVirtual, AvailableVirtual, AvailableExtendedVirtual;
    }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] private struct IO_COUNTERS
    {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_CPU_RATE_CONTROL_INFORMATION
    {
        public uint ControlFlags, CpuRate;
    }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
    {
        public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
        public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] private struct STARTUPINFO
    {
        public int Size;
        public string Reserved, Desktop, Title;
        public uint X, Y, XSize, YSize, XCountChars, YCountChars, FillAttribute, Flags;
        public ushort ShowWindow, ReservedSize;
        public IntPtr ReservedData, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)] private struct PROCESS_INFORMATION
    {
        public IntPtr Process, Thread;
        public uint ProcessId, ThreadId;
    }
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX status);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr job, int kind, IntPtr info, uint length);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool QueryInformationJobObject(IntPtr job, int kind, IntPtr info, uint length, IntPtr returnedLength);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool assigned);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr GetStdHandle(int kind);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcess(string app, StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref STARTUPINFO startup, out PROCESS_INFORMATION process);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")] private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(IntPtr process, uint exitCode);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
}
