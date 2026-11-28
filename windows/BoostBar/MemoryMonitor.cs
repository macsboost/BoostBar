using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;

namespace BoostBar
{
    /// The PC's memory, as Task Manager shows it: in use, available, cached, committed, and the load (0–100%) Windows
    /// reports, which sets the meter's colour: green, then yellow from 75%, red from 90%. No permission needed.
    class MemoryMonitor
    {
        public long Total, Used, Available, Cached, CommitUsed, CommitLimit;
        public int Load;
        public readonly History History = new History(3600), CommitHistory = new History(3600);

        /// 1 = normal, 2 = elevated, 4 = critical (the Mac's pressure levels).
        public int Pressure => Load >= 90 ? 4 : Load >= 75 ? 2 : 1;
        public string PressureName => Pressure == 4 ? "Critical" : Pressure == 2 ? "Elevated" : "Normal";
        public double UsedFraction => Total > 0 ? Math.Min(1, Math.Max(0, Used / (double)Total)) : 0;
        public double CommitFraction => CommitLimit > 0 ? Math.Min(1, CommitUsed / (double)CommitLimit) : 0;

        [StructLayout(LayoutKind.Sequential)]
        struct MEMORYSTATUSEX
        {
            public uint dwLength, dwMemoryLoad;
            public ulong ullTotalPhys, ullAvailPhys, ullTotalPageFile, ullAvailPageFile, ullTotalVirtual, ullAvailVirtual, ullAvailExtendedVirtual;
        }
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX m);

        [StructLayout(LayoutKind.Sequential)]
        struct PERFORMANCE_INFORMATION
        {
            public uint cb;
            public UIntPtr CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable, SystemCache, KernelTotal, KernelPaged, KernelNonpaged, PageSize;
            public uint HandleCount, ProcessCount, ThreadCount;
        }
        [DllImport("psapi.dll", SetLastError = true)] static extern bool GetPerformanceInfo(out PERFORMANCE_INFORMATION p, uint size);

        public MemoryMonitor() { Read(); }

        /// Call once a second.
        public void Sample()
        {
            Read();
            History.Append(Used);
            CommitHistory.Append(CommitUsed);
        }

        void Read()
        {
            var m = new MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX)) };
            if (GlobalMemoryStatusEx(ref m))
            {
                Total = (long)m.ullTotalPhys; Available = (long)m.ullAvailPhys; Used = Total - Available; Load = (int)m.dwMemoryLoad;
                CommitLimit = (long)m.ullTotalPageFile; CommitUsed = (long)(m.ullTotalPageFile - m.ullAvailPageFile);
            }
            try
            {
                if (GetPerformanceInfo(out var p, (uint)Marshal.SizeOf(typeof(PERFORMANCE_INFORMATION))))
                    Cached = (long)p.SystemCache.ToUInt64() * (long)p.PageSize.ToUInt64();
            }
            catch { }
        }
    }

    /// The busiest apps, by memory or by CPU, from the kernel's process list (NtQuerySystemInformation), which needs
    /// no access to the processes themselves. Processes with the same name are counted together ("chrome", "msedge").
    /// Only sampled while a hover panel that shows them is open.
    class ProcessPeek
    {
        public struct Entry { public string Name; public double Value; }

        struct Proc { public long Pid, PrivateWS, Time; public string Name; }

        Dictionary<long, long> lastTime;
        double lastAt;
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();

        static List<Proc> Read()
        {
            var list = new List<Proc>();
            var len = 1 << 20;
            for (var attempt = 0; attempt < 5; attempt++)
            {
                var buf = Marshal.AllocHGlobal(len);
                try
                {
                    var st = Native.NtQuerySystemInformation(5, buf, len, out var need);
                    if (st == unchecked((int)0xC0000004)) { len = Math.Max(len * 2, need + 65536); continue; }   // too small
                    if (st != 0) return list;
                    var x64 = IntPtr.Size == 8;
                    var off = 0;
                    while (true)
                    {
                        var p = buf + off;
                        var next = Marshal.ReadInt32(p, 0);
                        var nameLen = Marshal.ReadInt16(p, 56);
                        var namePtr = Marshal.ReadIntPtr(p, x64 ? 64 : 60);
                        var pid = (long)Marshal.ReadIntPtr(p, x64 ? 80 : 68);
                        var name = nameLen > 0 && namePtr != IntPtr.Zero ? Marshal.PtrToStringUni(namePtr, nameLen / 2) : (pid == 0 ? "Idle" : "System");
                        if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - 4);
                        list.Add(new Proc
                        {
                            Pid = pid, Name = name,
                            PrivateWS = Marshal.ReadInt64(p, 8),
                            Time = Marshal.ReadInt64(p, 40) + Marshal.ReadInt64(p, 48),     // user + kernel, 100 ns units
                        });
                        if (next == 0) break;
                        off += next;
                    }
                    return list;
                }
                catch { return list; }
                finally { Marshal.FreeHGlobal(buf); }
            }
            return list;
        }

        /// Apps by private working set (what Task Manager's Memory column shows), biggest first.
        public List<Entry> TopMemory(int n = 5) =>
            Read().Where(p => p.Pid != 0).GroupBy(p => p.Name).Select(g => new Entry { Name = g.Key, Value = g.Sum(p => (double)p.PrivateWS) })
                .OrderByDescending(e => e.Value).Take(n).ToList();

        /// Apps by CPU since the last call (1.0 = one logical processor flat out); null on the first call.
        public List<Entry> TopCpu(int n = 5)
        {
            var now = clock.Elapsed.TotalSeconds;
            var procs = Read().Where(p => p.Pid != 0).ToList();
            var cur = procs.ToDictionary(p => p.Pid, p => p.Time);
            var prev = lastTime; var dt = now - lastAt;
            lastTime = cur; lastAt = now;
            if (prev == null || dt < 0.2) return null;
            return procs.Where(p => prev.ContainsKey(p.Pid) && p.Time >= prev[p.Pid])
                .GroupBy(p => p.Name).Select(g => new Entry { Name = g.Key, Value = g.Sum(p => (p.Time - prev[p.Pid]) / 1e7) / dt })
                .Where(e => e.Value > 0.001).OrderByDescending(e => e.Value).Take(n).ToList();
        }

        public void ResetCpu() { lastTime = null; }
    }
}
