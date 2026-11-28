using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using Microsoft.Win32;

namespace BoostBar
{
    /// The GPU, read the way Task Manager reads it, from Windows' "GPU Engine" and "GPU Adapter Memory" performance
    /// counters (Windows 10 1709 and later; no admin rights). Load is the busiest engine — 3D, video, copy, compute —
    /// with every process's share added up; memory is the dedicated plus shared memory in use. On a PC without those
    /// counters (older Windows, some virtual machines) Available stays false and the meter stays hidden.
    class GpuMonitor
    {
        public bool Available { get; private set; }
        public double Utilization;                 // 0…1
        public long MemoryUsed, Dedicated, Shared;
        public long MemoryTotal;                   // dedicated VRAM, when Windows says
        public string Name = "GPU";
        public readonly History History = new History(3600), MemoryHistory = new History(3600);

        PerformanceCounterCategory engines, memory;
        Dictionary<string, CounterSample> last = new Dictionary<string, CounterSample>();

        public GpuMonitor()
        {
            // finding the counters can take a moment the first time, so not on the way to showing the strip
            System.Threading.Tasks.Task.Run(() =>
            {
                ReadName();
                try
                {
                    if (PerformanceCounterCategory.Exists("GPU Engine"))
                    {
                        if (PerformanceCounterCategory.Exists("GPU Adapter Memory")) memory = new PerformanceCounterCategory("GPU Adapter Memory");
                        engines = new PerformanceCounterCategory("GPU Engine");
                        Available = true;
                        Ready?.Invoke();
                    }
                }
                catch { Available = false; }
            });
        }

        /// Raised (on a worker thread) once the counters are found.
        public event Action Ready;

        /// The display adapter's name and dedicated memory, from its driver's registry entry (the first one with real VRAM,
        /// so a laptop's discrete GPU wins over its integrated one).
        void ReadName()
        {
            try
            {
                using (var cls = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"))
                {
                    if (cls == null) return;
                    long best = -1;
                    foreach (var sub in cls.GetSubKeyNames().Where(n => n.Length == 4 && n.All(char.IsDigit)))
                        using (var k = cls.OpenSubKey(sub))
                        {
                            var desc = k?.GetValue("DriverDesc") as string;
                            if (string.IsNullOrEmpty(desc) || desc.Contains("Basic Display") || desc.Contains("Remote Display")) continue;
                            long mem = 0;
                            var q = k.GetValue("HardwareInformation.qwMemorySize");
                            if (q is long l) mem = l; else if (q is byte[] b && b.Length >= 8) mem = BitConverter.ToInt64(b, 0);
                            else if (k.GetValue("HardwareInformation.MemorySize") is int i) mem = (uint)i;
                            else if (k.GetValue("HardwareInformation.MemorySize") is byte[] b4 && b4.Length >= 4) mem = BitConverter.ToUInt32(b4, 0);
                            if (mem > best) { best = mem; Name = desc; MemoryTotal = mem; }
                        }
                }
            }
            catch { }
        }

        /// Call once a second.
        public void Sample()
        {
            if (!Available || engines == null) return;
            try
            {
                var data = engines.ReadCategory()["Utilization Percentage"];
                var now = new Dictionary<string, CounterSample>();
                var perEngine = new Dictionary<string, double>();
                if (data != null)
                    foreach (InstanceData d in data.Values)
                    {
                        now[d.InstanceName] = d.Sample;
                        if (!last.TryGetValue(d.InstanceName, out var prev)) continue;
                        var v = CounterSample.Calculate(prev, d.Sample);
                        if (float.IsNaN(v) || v <= 0) continue;
                        // "pid_1234_luid_0x…_phys_0_eng_3_engtype_3D": add up every process on the same engine
                        var name = d.InstanceName;
                        var at = name.IndexOf("luid_", StringComparison.Ordinal);
                        var engine = at >= 0 ? name.Substring(at) : name;
                        perEngine.TryGetValue(engine, out var sum);
                        perEngine[engine] = sum + v;
                    }
                last = now;
                Utilization = perEngine.Count == 0 ? 0 : Math.Min(1, perEngine.Values.Max() / 100.0);
            }
            catch { }
            try
            {
                if (memory != null)
                {
                    var all = memory.ReadCategory();
                    long Sum(string counter)
                    {
                        var c = all[counter];
                        if (c == null) return 0;
                        long s = 0;
                        foreach (InstanceData d in c.Values) s += d.RawValue;
                        return s;
                    }
                    Dedicated = Sum("Dedicated Usage");
                    Shared = Sum("Shared Usage");
                    MemoryUsed = Dedicated + Shared;
                }
            }
            catch { }
            History.Append(Utilization);
            MemoryHistory.Append(MemoryUsed);
        }
    }
}
