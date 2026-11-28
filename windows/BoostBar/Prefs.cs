using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq;
using Microsoft.Win32;

namespace BoostBar
{
    enum Segment { Eyes, Network, Battery, Disks, Cpu, Memory, Boost, Gpu }
    enum Corner { None = 0, TopLeft, TopRight, BottomLeft, BottomRight }

    /// What the extra boost gauge reads (same numbers as the Mac's; temperature and fan aren't readable on Windows).
    enum BoostMetric { Memory = 0, Network = 1, Battery = 2, Temperature = 3, Fan = 4, Cpu = 5, Gpu = 6, Show = 7 }

    static class BoostMetrics
    {
        public static readonly BoostMetric[] Offered = { BoostMetric.Memory, BoostMetric.Network, BoostMetric.Battery, BoostMetric.Cpu, BoostMetric.Gpu, BoostMetric.Show };
        public static string Title(BoostMetric m)
        {
            switch (m)
            {
                case BoostMetric.Memory: return "Memory in use";
                case BoostMetric.Network: return "Network (upload + download, 1 KB/s … 1 GB/s)";
                case BoostMetric.Battery: return "Battery power in or out (0 … 100 W)";
                case BoostMetric.Cpu: return "CPU load";
                case BoostMetric.Gpu: return "GPU load";
                default: return "Just for show (MacsBoost revs with everything)";
            }
        }
        public static string Label(BoostMetric m)
        {
            switch (m)
            {
                case BoostMetric.Memory: return "MEM";
                case BoostMetric.Network: return "NET";
                case BoostMetric.Battery: return "PWR";
                case BoostMetric.Cpu: return "CPU";
                case BoostMetric.Gpu: return "GPU";
                default: return "BST";
            }
        }
    }

    /// All user settings, kept in HKCU\Software\MacsBoost\BoostBar (same names and defaults as the Mac version).
    static class Prefs
    {
        public const string KeyPath = @"Software\MacsBoost\BoostBar";
        public static event Action Changed;
        static readonly CultureInfo C = CultureInfo.InvariantCulture;

        static object Raw(string k)
        {
            try { using (var r = Registry.CurrentUser.OpenSubKey(KeyPath)) return r?.GetValue(k); } catch { return null; }
        }

        public static bool Has(string k) => Raw(k) != null;

        static void Write(string k, object v, RegistryValueKind kind)
        {
            try { using (var r = Registry.CurrentUser.CreateSubKey(KeyPath)) r.SetValue(k, v, kind); } catch { }
        }

        public static void Notify() => Changed?.Invoke();

        public static bool GetBool(string k, bool def) { var v = Raw(k); try { return v == null ? def : Convert.ToInt32(v) != 0; } catch { return def; } }
        public static void SetBool(string k, bool v) { Write(k, v ? 1 : 0, RegistryValueKind.DWord); Notify(); }
        public static int GetInt(string k, int def) { var v = Raw(k); try { return v == null ? def : Convert.ToInt32(v); } catch { return def; } }
        public static void SetInt(string k, int v) { Write(k, v, RegistryValueKind.DWord); Notify(); }
        public static double GetDouble(string k, double def)
        {
            var v = Raw(k) as string;
            return v != null && double.TryParse(v, NumberStyles.Float, C, out var d) ? d : def;
        }
        public static void SetDouble(string k, double v) { Write(k, v.ToString("R", C), RegistryValueKind.String); Notify(); }
        public static string GetString(string k, string def) => Raw(k) as string ?? def;
        public static void SetString(string k, string v) { Write(k, v ?? "", RegistryValueKind.String); Notify(); }

        /// Fresh install: start with the googly eyes on and large, and medium disk LEDs.
        public static void RegisterDefaults()
        {
            if (!Has("supportShownOnce") && !Has("showEyes"))
            {
                Write("showEyes", 1, RegistryValueKind.DWord);
                Write("eyeSize", 2, RegistryValueKind.DWord);
                if (!Has("ledSize")) Write("ledSize", 1, RegistryValueKind.DWord);
            }
        }

        // Network
        public static bool ShowNetwork { get => GetBool("showNetwork", true); set => SetBool("showNetwork", value); }
        /// What the taskbar shows for the network: 0 = graph and numbers, 1 = graph only, 2 = numbers only.
        public static int NetDisplay { get => Math.Min(2, Math.Max(0, GetInt("networkDisplay", 0))); set => SetInt("networkDisplay", value); }
        public static bool NetSplit { get => GetBool("networkGraphPerConnection", true); set => SetBool("networkGraphPerConnection", value); }
        public static bool UseBits { get => GetBool("useBits", false); set => SetBool("useBits", value); }
        public static Fmt.NetUnit NetUnit { get => GetInt("networkUnit", 0) == 2 ? Fmt.NetUnit.Mega : Fmt.NetUnit.Auto; set => SetInt("networkUnit", (int)value); }
        public static string UpColorName { get => GetString("netUpColor", "Boost Green"); set => SetString("netUpColor", value); }
        public static string DownColorName { get => GetString("netDownColor", "Lime"); set => SetString("netDownColor", value); }
        public static Color UpColor => Palette.Resolve(UpColorName, Color.White);
        public static Color DownColor => Palette.Resolve(DownColorName, Color.White);

        // Battery
        public static bool ShowBattery { get => GetBool("showBattery", BatteryMonitor.HasBattery); set => SetBool("showBattery", value); }

        // CPU
        public static bool ShowCPU { get => GetBool("showCPU", true); set => SetBool("showCPU", value); }
        /// 0 = half-round boost gauge, 1 = a bar per core (spectrum analyzer)
        public static int CpuStyle { get => Math.Min(2, Math.Max(0, GetInt("cpuStyle", 1))); set => SetInt("cpuStyle", value); }
        public static double CpuRate { get => Clamp(GetDouble("cpuUpdatesPerSecond", 5), 1, 60); set => SetDouble("cpuUpdatesPerSecond", Clamp(value, 1, 60)); }
        public static double CpuBackdrop
        {
            get => Clamp(GetDouble("cpuBackdrop", -0.6), -1, 1);
            set => SetDouble("cpuBackdrop", Math.Abs(value) < 0.04 ? 0 : Clamp(value, -1, 1));
        }
        public static double CpuPeakHold { get => Clamp(GetDouble("cpuPeakHoldSeconds", 1.5), 0, 10); set => SetDouble("cpuPeakHoldSeconds", value < 0.2 ? 0 : Math.Min(10, value)); }

        // GPU
        public static bool ShowGPU { get => GetBool("showGPU", true); set => SetBool("showGPU", value); }
        /// 0 = history chart with a memory strip, 1 = boost gauge.
        public static int GpuStyle { get => Math.Min(2, Math.Max(0, GetInt("gpuStyle", 0))); set => SetInt("gpuStyle", value); }

        // Memory
        public static bool ShowMemory { get => GetBool("showMemory", true); set => SetBool("showMemory", value); }
        /// 0 = history chart with a commit strip, 1 = boost gauge, 2 = a single slim bar.
        public static int MemoryStyle { get => Math.Min(2, Math.Max(0, GetInt("memoryStyle", 0))); set => SetInt("memoryStyle", value); }

        // The extra boost gauge
        public static bool ShowBoost { get => GetBool("showBoostGauge", false); set => SetBool("showBoostGauge", value); }
        public static BoostMetric BoostMetric
        {
            get { var v = GetInt("boostGaugeReads", 0); return BoostMetrics.Offered.Contains((BoostMetric)v) ? (BoostMetric)v : BoostMetric.Memory; }
            set => SetInt("boostGaugeReads", (int)value);
        }

        // Hover graphs
        /// How far back the hover graphs reach: 5, 15 or 60 minutes (the battery's is 10 at the 5-minute setting).
        public static int HoverMinutes { get { var m = GetInt("hoverGraphMinutes", 5); return m == 15 || m == 60 ? m : 5; } set => SetInt("hoverGraphMinutes", value); }
        public static bool TopApps { get => GetBool("hoverTopApps", true); set => SetBool("hoverTopApps", value); }

        // Disks
        public static bool ShowDisks { get => GetBool("showDisks", true); set => SetBool("showDisks", value); }
        public static int LedSize { get => Math.Min(2, Math.Max(0, GetInt("ledSize", 0))); set => SetInt("ledSize", value); }
        public static int LedDurationMs { get => GetInt("ledDurationMs", 35); set => SetInt("ledDurationMs", value); }
        public static readonly int[] LedDurations = { 10, 20, 35, 50, 75, 100, 150, 250, 500 };
        public static bool DiskEnabled(string key) => GetBool("disk.on." + key, true);
        public static void SetDiskEnabled(string key, bool on) => SetBool("disk.on." + key, on);
        public static string DiskColorName(string key, bool isInternal) => GetString("disk.color." + key, isInternal ? "Green" : "Blue");
        public static void SetDiskColorName(string key, string name) => SetString("disk.color." + key, name);

        // Eyes
        public static bool ShowEyes { get => GetBool("showEyes", false); set => SetBool("showEyes", value); }
        public static int EyeSize { get => Math.Min(2, Math.Max(0, GetInt("eyeSize", 1))); set => SetInt("eyeSize", value); }
        public static bool SingleEye { get => GetBool("singleEye", false); set => SetBool("singleEye", value); }
        public static bool Googly { get => GetBool("googlyEyes", true); set => SetBool("googlyEyes", value); }
        public static bool LazyEyes { get => GetBool("lazyEyes", false); set => SetBool("lazyEyes", value); }
        /// Eye emotions are all on unless switched off here (stored as the list of the ones turned off).
        public static HashSet<Emotion> EmotionsOff
        {
            get
            {
                var keys = new HashSet<string>(GetString("eyeEmotionsOff", "").Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(k => k.Trim()));
                return new HashSet<Emotion>(Emotions.All.Where(e => keys.Contains(Emotions.Key(e))));
            }
            set => SetString("eyeEmotionsOff", string.Join(",", value.Select(Emotions.Key).OrderBy(x => x)));
        }
        public static HashSet<Emotion> EmotionsOn { get { var on = new HashSet<Emotion>(Emotions.All); on.ExceptWith(EmotionsOff); return on; } }
        public static bool EyeBlink { get => GetBool("eyeBlink", true); set => SetBool("eyeBlink", value); }
        public static bool AllowCrossEye { get => GetBool("allowCrossEye", true); set => SetBool("allowCrossEye", value); }
        public static bool Bloodshot { get => GetBool("bloodshotEyes", false); set => SetBool("bloodshotEyes", value); }
        public static bool BloodshotAwake { get => GetBool("bloodshotWhenAwake", true); set => SetBool("bloodshotWhenAwake", value); }
        /// Eyelashes: 0 none, 1 natural, 2 fake.
        public static int Lashes { get => Math.Min(2, Math.Max(0, GetInt("eyeLashes", 0))); set => SetInt("eyeLashes", value); }
        public static bool Pirate { get => GetBool("pirateEyes", false); set => SetBool("pirateEyes", value); }
        public static readonly string[] SizeNames = { "Small", "Medium", "Large" };

        // Layout
        /// The single-bar style's own colour for a meter ("cpu", "gpu", "memory"), by name; "" = automatic.
        public static string BarColorName(string meter) => GetString(meter + "BarColor", "");
        public static void SetBarColorName(string meter, string name) => SetString(meter + "BarColor", name ?? "");
        public static Color? BarColor(string meter) { var n = BarColorName(meter); return n == "" ? (Color?)null : Palette.Resolve(n, Color.White); }
        public static bool GaugeLabels { get => GetBool("gaugeLabels", false); set => SetBool("gaugeLabels", value); }
        public static bool Led3D { get => GetBool("led3D", false); set => SetBool("led3D", value); }
        public static bool VerticalLabels { get => GetBool("verticalLabels", false); set => SetBool("verticalLabels", value); }
        /// 0 = on the taskbar, 1 = a floating bar
        public static int Placement { get => GetInt("placement", 0); set => SetInt("placement", value); }
        public static int FloatX { get => GetInt("floatX", int.MinValue); set => SetInt("floatX", value); }
        public static int FloatY { get => GetInt("floatY", int.MinValue); set => SetInt("floatY", value); }

        public static readonly Segment[] DefaultOrder = { Segment.Eyes, Segment.Network, Segment.Battery, Segment.Cpu, Segment.Gpu, Segment.Memory, Segment.Boost, Segment.Disks };
        public static Segment[] SegmentOrder
        {
            get
            {
                var saved = GetString("segmentOrder", "").Split(',')
                    .Select(s => Enum.TryParse<Segment>(s, true, out var g) ? (Segment?)g : null).Where(s => s.HasValue).Select(s => s.Value);
                var outp = new List<Segment>();
                foreach (var s in saved) if (!outp.Contains(s)) outp.Add(s);
                for (var i = 0; i < DefaultOrder.Length; i++)
                {
                    var s = DefaultOrder[i];
                    if (outp.Contains(s)) continue;
                    var at = i + 1 < DefaultOrder.Length ? outp.IndexOf(DefaultOrder[i + 1]) : -1;
                    if (at >= 0) outp.Insert(at, s); else outp.Add(s);
                }
                return outp.ToArray();
            }
            set => SetString("segmentOrder", string.Join(",", value.Select(s => s.ToString().ToLowerInvariant())));
        }

        // Sleep
        public static bool KeepDisplayAwake { get => GetBool("keepDisplayAwake", false); set => SetBool("keepDisplayAwake", value); }
        public static Corner CornerAwake { get => (Corner)GetInt("hotCornerKeepAwake", 0); set => SetInt("hotCornerKeepAwake", (int)value); }
        public static Corner CornerSleep { get => (Corner)GetInt("hotCornerSleepNow", 0); set => SetInt("hotCornerSleepNow", (int)value); }
        public static Corner CornerSaver { get => (Corner)GetInt("hotCornerScreenSaver", 0); set => SetInt("hotCornerScreenSaver", (int)value); }

        // Scrolling
        public static bool ReverseScroll { get => GetBool("reverseScroll", false); set => SetBool("reverseScroll", value); }
        public static bool ReverseHorizontal { get => GetBool("reverseHorizontal", false); set => SetBool("reverseHorizontal", value); }

        // Updates & privacy
        public static bool CheckOnLaunch { get => GetBool("checkUpdatesOnLaunch", true); set => SetBool("checkUpdatesOnLaunch", value); }
        public static bool AutoUpdate { get => GetBool("installUpdatesAutomatically", false); set => SetBool("installUpdatesAutomatically", value); }
        public static bool ShareInstallCount { get => GetBool("shareInstallCount", true); set => SetBool("shareInstallCount", value); }

        static double Clamp(double v, double lo, double hi) => Math.Min(hi, Math.Max(lo, v));
    }
}
