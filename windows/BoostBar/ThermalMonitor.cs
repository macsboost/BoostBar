using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;

namespace BoostBar
{
    /// Temperatures and the fan, as far as Windows shares them without admin rights or a kernel driver:
    ///  • the system temperature: the hottest ACPI thermal zone, from the "Thermal Zone Information" performance
    ///    counters (most laptops and many desktops have one; it is the firmware's own reading, usually at or near the CPU);
    ///  • the GPU's temperature and its fan's speed, from the graphics driver (the figures Task Manager shows).
    /// CPU and case fan speeds aren't available this way, so the fan here is the graphics card's. On a PC that shares
    /// none of these, Available stays false and the readout stays hidden.
    class ThermalMonitor
    {
        public double? Sys, Gpu, FanRpm;
        public string Zone;
        public readonly History SystemHistory = new History(3600), GpuHistory = new History(3600), FanHistory = new History(3600);
        public bool Available => Sys.HasValue || Gpu.HasValue;
        public bool Searched { get; private set; }
        /// The hottest of the two (what the readout's top line and the extra boost gauge show).
        public double? Hottest => Sys.HasValue && Gpu.HasValue ? Math.Max(Sys.Value, Gpu.Value) : Sys ?? Gpu;

        PerformanceCounterCategory zones;
        string zoneCounter;
        bool gpuBroken, fanSeen;
        readonly object gate = new object();
        uint[] adapters;

        public ThermalMonitor()
        {
            // finding the counters can take a second the first time: do it off the UI thread
            ThreadPool.QueueUserWorkItem(_ =>
            {
                try
                {
                    if (PerformanceCounterCategory.Exists("Thermal Zone Information"))
                    {
                        var cat = new PerformanceCounterCategory("Thermal Zone Information");
                        var names = cat.GetInstanceNames();
                        if (names.Length > 0)
                        {
                            var counters = cat.GetCounters(names[0]).Select(c => c.CounterName).ToList();
                            // tenths of a kelvin where the PC has it, whole kelvins otherwise
                            zoneCounter = counters.Contains("High Precision Temperature") ? "High Precision Temperature" : counters.Contains("Temperature") ? "Temperature" : null;
                            if (zoneCounter != null) zones = cat;
                        }
                    }
                }
                catch { zones = null; }
                try { Sample(false); } catch { }
                Searched = true;
            });
        }

        /// Call once a second while something shows the readings.
        public void Sample(bool record = true)
        {
            double? sys = null; string zone = null;
            if (zones != null)
            {
                try
                {
                    var data = zones.ReadCategory()[zoneCounter];
                    if (data != null)
                        foreach (InstanceData d in data.Values)
                        {
                            var c = (zoneCounter == "Temperature" ? d.RawValue : d.RawValue / 10.0) - 273.15;
                            if (c <= 0 || c >= 125) continue;                   // a zone that isn't wired up reads absolute zero, or nonsense
                            if (!sys.HasValue || c > sys.Value) { sys = c; zone = d.InstanceName; }
                        }
                }
                catch { }
            }
            Sys = sys; Zone = zone;
            lock (gate) ReadGpu();
            if (!record) return;
            SystemHistory.Append(Sys ?? 0);
            GpuHistory.Append(Gpu ?? 0);
            FanHistory.Append(FanRpm ?? 0);
        }

        // ---- the graphics driver's own figures (D3DKMT, Windows 10 2004 and later) ----

        [StructLayout(LayoutKind.Sequential)] struct AdapterInfo { public uint Handle; public uint LuidLow; public int LuidHigh; public uint Sources; public int Precise; }
        [StructLayout(LayoutKind.Sequential)] struct EnumAdapters2 { public uint Count; public IntPtr Adapters; }
        [StructLayout(LayoutKind.Sequential)] struct QueryAdapterInfo { public uint Handle; public int Type; public IntPtr Data; public uint Size; }
        [StructLayout(LayoutKind.Sequential)] struct CloseAdapter { public uint Handle; }
        [StructLayout(LayoutKind.Sequential)]
        struct PerfData
        {
            public uint PhysicalAdapterIndex;
            public ulong MemoryFrequency, MaxMemoryFrequency, MaxMemoryFrequencyOC, MemoryBandwidth, PCIEBandwidth;
            public uint FanRPM, Power, Temperature;     // rpm; tenths of a percent; tenths of a degree Celsius
            public byte PowerStateOverride;
        }
        const int KMTQAITYPE_ADAPTERPERFDATA = 62;

        [DllImport("gdi32.dll")] static extern int D3DKMTEnumAdapters2(ref EnumAdapters2 e);
        [DllImport("gdi32.dll")] static extern int D3DKMTQueryAdapterInfo(ref QueryAdapterInfo q);
        [DllImport("gdi32.dll")] static extern int D3DKMTCloseAdapter(ref CloseAdapter c);

        uint[] OpenAdapters()
        {
            var e = new EnumAdapters2();
            if (D3DKMTEnumAdapters2(ref e) != 0 || e.Count == 0 || e.Count > 16) return new uint[0];
            var size = Marshal.SizeOf(typeof(AdapterInfo));
            var mem = Marshal.AllocHGlobal(size * (int)e.Count);
            try
            {
                e.Adapters = mem;
                if (D3DKMTEnumAdapters2(ref e) != 0) return new uint[0];
                var list = new List<uint>();
                for (var i = 0; i < e.Count; i++) list.Add(((AdapterInfo)Marshal.PtrToStructure(mem + i * size, typeof(AdapterInfo))).Handle);
                return list.ToArray();
            }
            finally { Marshal.FreeHGlobal(mem); }
        }

        void ReadGpu()
        {
            Gpu = null; FanRpm = null;
            if (gpuBroken) return;
            try
            {
                if (adapters == null) adapters = OpenAdapters();
                var size = Marshal.SizeOf(typeof(PerfData));
                var mem = Marshal.AllocHGlobal(size);
                try
                {
                    foreach (var h in adapters)
                    {
                        for (var i = 0; i < size; i++) Marshal.WriteByte(mem, i, 0);
                        var q = new QueryAdapterInfo { Handle = h, Type = KMTQAITYPE_ADAPTERPERFDATA, Data = mem, Size = (uint)size };
                        if (D3DKMTQueryAdapterInfo(ref q) != 0) continue;
                        var p = (PerfData)Marshal.PtrToStructure(mem, typeof(PerfData));
                        var c = p.Temperature / 10.0;
                        if (c < 5 || c > 125) continue;                         // integrated and virtual adapters report nothing
                        if (p.FanRPM > 0 && p.FanRPM < 20000) fanSeen = true;
                        // a fan that has never turned is one the driver doesn't report; one that has, and reads 0, is stopped
                        if (!Gpu.HasValue || c > Gpu.Value) { Gpu = c; FanRpm = p.FanRPM < 20000 && fanSeen ? p.FanRPM : (double?)null; }
                    }
                }
                finally { Marshal.FreeHGlobal(mem); }
            }
            catch { gpuBroken = true; }     // an older Windows without these calls
        }

        public void Dispose()
        {
            if (adapters == null) return;
            foreach (var h in adapters) { try { var c = new CloseAdapter { Handle = h }; D3DKMTCloseAdapter(ref c); } catch { } }
            adapters = null;
        }
    }
}
