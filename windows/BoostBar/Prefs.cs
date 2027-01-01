using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq;
using Microsoft.Win32;

namespace BoostBar
{
    enum Segment { Eyes, Network, Battery, Disks, Cpu, Memory, Boost, Gpu, Thermal, Weather, Lights, ClipBridge }
    enum Corner { None = 0, TopLeft, TopRight, BottomLeft, BottomRight }

    /// What the extra boost gauge reads (same numbers as the Mac's). Temperature and fan are offered where the PC shares them.
    enum BoostMetric { Memory = 0, Network = 1, Battery = 2, Temperature = 3, Fan = 4, Cpu = 5, Gpu = 6, Show = 7, Download = 8 }

    static class BoostMetrics
    {
        public static readonly BoostMetric[] Offered = { BoostMetric.Memory, BoostMetric.Network, BoostMetric.Download, BoostMetric.Battery, BoostMetric.Cpu, BoostMetric.Gpu, BoostMetric.Temperature, BoostMetric.Fan, BoostMetric.Show };
        public static string Title(BoostMetric m)
        {
            switch (m)
            {
                case BoostMetric.Memory: return "Memory in use";
                case BoostMetric.Network: return "Network (upload + download, 1 KB/s … 1 GB/s)";
                case BoostMetric.Download: return "Network download only (1 KB/s … 1 GB/s)";
                case BoostMetric.Battery: return "Battery power in or out (0 … 100 W)";
                case BoostMetric.Cpu: return "CPU load";
                case BoostMetric.Gpu: return "GPU load";
                case BoostMetric.Temperature: return "Temperature (30 … 105 °C)";
                case BoostMetric.Fan: return "GPU fan speed (0 … 3000 rpm)";
                default: return "Just for show (MacsBoost revs with everything)";
            }
        }
        public static string Label(BoostMetric m)
        {
            switch (m)
            {
                case BoostMetric.Memory: return "MEM";
                case BoostMetric.Network: return "NET";
                case BoostMetric.Download: return "DWN";
                case BoostMetric.Battery: return "PWR";
                case BoostMetric.Cpu: return "CPU";
                case BoostMetric.Gpu: return "GPU";
                case BoostMetric.Temperature: return "TMP";
                case BoostMetric.Fan: return "FAN";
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

        /// Fresh install (BoostBar has never run on this PC): start set up the same way as a fresh Mac install,
        /// wherever the feature exists on Windows. Existing installs keep whatever they had.
        /// Not copied from the Mac: the split bar (Mac notch only) and reverse scrolling (off on both).
        public static bool FreshInstall { get; private set; }

        public static void RegisterDefaults()
        {
            if (!Has("supportShownOnce") && !Has("showEyes"))
            {
                FreshInstall = true;
                Write("firstLaunchDate", DateTime.UtcNow.ToString("o", C), RegistryValueKind.String);
                const RegistryValueKind D = RegistryValueKind.DWord, S = RegistryValueKind.String;
                Write("showEyes", 1, D);
                Write("eyeSize", 2, D);                                  // large googly eyes
                if (!Has("ledSize")) Write("ledSize", 1, D);             // medium disk LEDs
                Write("networkDisplay", 1, D);                           // network: graph only
                Write("cpuUpdatesPerSecond", 10.0.ToString("R", C), S);  // CPU: 10 readings a second
                Write("cpuBackdrop", (-0.54).ToString("R", C), S);
                Write("gpuStyle", 2, D);                                 // GPU and memory: slim single bars
                Write("memoryStyle", 2, D);
                Write("temperatureSparkline", 1, D);
                Write("showBoostGauge", 1, D);                           // the extra boost gauge, just for show
                Write("boostGaugeReads", (int)BoostMetric.Show, D);
                Write("gaugeLabels", 1, D);
                Write("showWeather", 1, D);                              // asks Windows for the location; falls back to a ZIP code quietly
                Write("keepDisplayAwake", 1, D);
                Write("hotCornerKeepAwake", (int)Corner.TopLeft, D);
                Write("hotCornerScreenSaver", (int)Corner.TopRight, D);
            }
            // December 2026: updates install automatically by default. Every install, new or existing, is switched
            // on once; anyone who turns it off afterwards keeps it off.
            if (!Has("autoUpdateSwitchedOnOnce"))
            {
                Write("installUpdatesAutomatically", 1, RegistryValueKind.DWord);
                Write("checkUpdatesOnLaunch", 1, RegistryValueKind.DWord);
                Write("autoUpdateSwitchedOnOnce", 1, RegistryValueKind.DWord);
            }
        }

        // Network
        public static bool ShowNetwork { get => GetBool("showNetwork", true); set => SetBool("showNetwork", value); }
        /// What the taskbar shows for the network: 0 = graph and numbers, 1 = graph only, 2 = numbers only.
        /// 0 graph and numbers, 1 graph only, 2 numbers only, 3 a slim bar (upload up, download down from a middle line).
        /// A red glow around the network meter when there's no internet (off unless turned on).
        public static bool NetInternetGlow { get => GetBool("netInternetGlow", false); set => SetBool("netInternetGlow", value); }
        public static int NetDisplay { get => Math.Min(3, Math.Max(0, GetInt("networkDisplay", 0))); set => SetInt("networkDisplay", value); }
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
        /// The backdrop's tint, by colour name or hex; "" = plain black or white. One backdrop and tint serve every gauge.
        public static string BackdropTintName { get => GetString("cpuBackdropTint", ""); set => SetString("cpuBackdropTint", value ?? ""); }
        public static Color? BackdropTint { get { var n = BackdropTintName; return n == "" ? (Color?)null : Palette.Resolve(n, Color.Black); } }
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

        // Temperature and fan
        public static bool ShowThermal { get => GetBool("showTemperature", false); set => SetBool("showTemperature", value); }
        /// The readout's second line: 0 = the GPU fan's speed, 1 = the GPU's temperature, 2 = just the label.
        public static int ThermalSecond { get => Math.Min(2, Math.Max(0, GetInt("temperatureSecondLine", 0))); set => SetInt("temperatureSecondLine", value); }
        public static bool ThermalSpark { get => GetBool("temperatureSparkline", false); set => SetBool("temperatureSparkline", value); }
        public static bool Fahrenheit { get => GetBool("temperatureFahrenheit", !System.Globalization.RegionInfo.CurrentRegion.IsMetric); set => SetBool("temperatureFahrenheit", value); }

        // Weather gauge (same names as the Mac's)
        public static bool ShowWeather { get => GetBool("showWeather", false); set => SetBool("showWeather", value); }
        public static WeatherUnits WeatherUnits
        {
            get => GetInt("weatherUnits", System.Globalization.RegionInfo.CurrentRegion.IsMetric ? 1 : 0) == 1 ? WeatherUnits.Metric : WeatherUnits.US;
            set => SetInt("weatherUnits", (int)value);
        }
        /// 0 = US National Weather Service, 1 = Open-Meteo.
        public static int WeatherProvider { get => Math.Min(1, Math.Max(0, GetInt("weatherProvider", 0))); set => SetInt("weatherProvider", value); }
        public static string WeatherOpenMeteoKey { get => GetString("weatherOpenMeteoKey", ""); set => SetString("weatherOpenMeteoKey", value); }
        public static bool WeatherManual { get => GetBool("weatherLocationManual", false); set => SetBool("weatherLocationManual", value); }
        /// Weather for "My Tempest station": the station's own weather wherever this PC is (its hub at home, Tempest's
        /// online service away), with the forecast, alerts and radar for the station's location.
        public static bool WeatherFollowStation { get => GetBool("weatherFollowStation", false); set => SetBool("weatherFollowStation", value); }
        public static string WeatherTempestID { get => GetString("weatherTempestID", ""); set => SetString("weatherTempestID", (value ?? "").Trim()); }
        /// The Tempest access token, kept encrypted for this Windows account (DPAPI), not as plain text.
        public static string WeatherTempestToken
        {
            get
            {
                try
                {
                    var s = GetString("weatherTempestToken", "");
                    if (s == "") return "";
                    return System.Text.Encoding.UTF8.GetString(System.Security.Cryptography.ProtectedData.Unprotect(Convert.FromBase64String(s), null,
                        System.Security.Cryptography.DataProtectionScope.CurrentUser));
                }
                catch { return ""; }
            }
            set
            {
                var v = (value ?? "").Trim();
                try
                {
                    SetString("weatherTempestToken", v == "" ? "" : Convert.ToBase64String(System.Security.Cryptography.ProtectedData.Protect(
                        System.Text.Encoding.UTF8.GetBytes(v), null, System.Security.Cryptography.DataProtectionScope.CurrentUser)));
                }
                catch { }
            }
        }
        /// "My Tempest station" with what it takes to learn the station's place (an ID and a token). Until both are in,
        /// the weather is for where this PC is.
        public static bool WeatherStationPlace => WeatherFollowStation && WeatherTempestID.Trim() != "" && WeatherTempestToken != "";
        /// The weather is for where this PC is (not a typed place, not the station's place).
        public static bool WeatherUsesPC => !WeatherManual && !WeatherStationPlace;
        public static string WeatherPlaceText { get => GetString("weatherLocationText", ""); set => SetString("weatherLocationText", value); }
        public static string WeatherResolved => GetString("weatherLocationResolvedFrom", "");
        public static string WeatherPlace => GetString("weatherPlaceName", "");
        /// Where the weather is for, rounded to about a kilometre; null until a location is known.
        public static (double Lat, double Lon)? WeatherCoordinate
        {
            get
            {
                if (!Has("weatherLatitude") || !Has("weatherLongitude")) return null;
                double lat = GetDouble("weatherLatitude", double.NaN), lon = GetDouble("weatherLongitude", double.NaN);
                return double.IsNaN(lat) || double.IsNaN(lon) ? ((double, double)?)null : (lat, lon);
            }
        }
        /// Stores a found place in one go (one change notice, not four).
        public static void SetWeatherPlace((double Lat, double Lon) c, string place, string resolvedFrom)
        {
            Write("weatherLatitude", (Math.Round(c.Lat * 100) / 100).ToString("R", C), RegistryValueKind.String);
            Write("weatherLongitude", (Math.Round(c.Lon * 100) / 100).ToString("R", C), RegistryValueKind.String);
            Write("weatherPlaceName", place ?? "", RegistryValueKind.String);
            Write("weatherLocationResolvedFrom", resolvedFrom ?? "", RegistryValueKind.String);
        }
        public static void SetWeatherPlaceName(string place) => Write("weatherPlaceName", place ?? "", RegistryValueKind.String);
        public static StationKind WeatherStation { get { var v = GetInt("weatherStation", 0); return v >= 0 && v <= 3 ? (StationKind)v : StationKind.None; } set => SetInt("weatherStation", (int)value); }
        public static string WeatherStationHost { get => GetString("weatherStationHost", ""); set => SetString("weatherStationHost", value); }
        public static bool WeatherTempOnly { get => GetBool("weatherTemperatureOnly", false); set => SetBool("weatherTemperatureOnly", value); }
        public static bool WeatherCycle { get => GetBool("weatherCycleReadings", false); set => SetBool("weatherCycleReadings", value); }
        public static bool WeatherRadar { get => GetBool("weatherHoverRadar", true); set => SetBool("weatherHoverRadar", value); }
        /// RainViewer unless chosen otherwise. NEXRAD's standard (color band) picture was offered for a few versions;
        /// anyone who chose it gets NEXRAD's remaining one.
        public static RadarStyle WeatherRadarStyle
        {
            get { var v = GetInt("weatherRadarStyle", -1); return v >= 1 ? RadarStyle.Enhanced : v == 0 ? RadarStyle.RainViewer : GetBool("weatherRadarStandard", false) ? RadarStyle.Enhanced : RadarStyle.RainViewer; }
            set => SetInt("weatherRadarStyle", (int)value);
        }
        public static RadarSpan WeatherRadarSpan { get { var v = GetInt("weatherRadarSpan", 0); return v >= 0 && v <= 5 ? (RadarSpan)v : RadarSpan.Auto; } set => SetInt("weatherRadarSpan", (int)value); }
        /// Rungs of the weather ladder the user has switched off.
        public static HashSet<WeatherRung> WeatherRungsOff
        {
            get => new HashSet<WeatherRung>(GetString("weatherRungsOff", "").Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries)
                .Select(x => int.TryParse(x, out var v) ? v : 0).Where(v => v >= 1 && v <= 7).Select(v => (WeatherRung)v));
            set => SetString("weatherRungsOff", string.Join(",", value.Select(r => (int)r).OrderBy(v => v)));
        }
        /// Gusts at or above this take the tile (mph, 15…80).
        public static double WeatherGust { get => Clamp(GetDouble("weatherGustThresholdMph", 30), 15, 80); set => SetDouble("weatherGustThresholdMph", value); }
        /// Lightning within this many miles takes the tile (3…25).
        public static double WeatherLightning { get => Clamp(GetDouble("weatherLightningMiles", 10), 3, 25); set => SetDouble("weatherLightningMiles", value); }
        /// A chance of rain in the coming hour at or above this takes the tile (30…95%).
        public static double WeatherPop { get => Clamp(GetDouble("weatherRainChancePercent", 60), 30, 95); set => SetDouble("weatherRainChancePercent", value); }

        // Hover graphs
        /// How far back the hover graphs reach: 5, 15 or 60 minutes (the battery's is 10 at the 5-minute setting).
        public static int HoverMinutes { get { var m = GetInt("hoverGraphMinutes", 5); return m == 15 || m == 60 ? m : 5; } set => SetInt("hoverGraphMinutes", value); }
        public static bool TopApps { get => GetBool("hoverTopApps", true); set => SetBool("hoverTopApps", value); }
        /// The network panel also shows this PC's address, whether a VPN is up, and the latency to biz-cord.com.
        public static bool NetDetails { get => GetBool("netDetails", true); set => SetBool("netDetails", value); }
        /// What the latency is measured to: 0 google.com, 1 biz-cord.com, 2 this network's router, 3 1.1.1.1, 4 the typed address.
        public static int LatencyPreset { get => Math.Min(4, Math.Max(0, GetInt("latencyPreset", 0))); set => SetInt("latencyPreset", value); }
        public static string LatencyAddress { get => GetString("latencyAddress", ""); set => SetString("latencyAddress", value); }
        /// The battery panel lists Bluetooth devices' batteries.
        public static bool BluetoothBatteries { get => GetBool("bluetoothBatteries", true); set => SetBool("bluetoothBatteries", value); }
        /// The almost-full alert also watches the other drives (off unless turned on).
        public static bool AlertOtherDrives { get => GetBool("alertExternalDisks", false); set => SetBool("alertExternalDisks", value); }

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
        /// Eyelashes: 0 none, 1 natural, 2 fake.
        public static int Lashes { get => Math.Min(2, Math.Max(0, GetInt("eyeLashes", 0))); set => SetInt("eyeLashes", value); }
        public static bool Pirate { get => GetBool("pirateEyes", false); set => SetBool("pirateEyes", value); }
        /// Santa hat on the eyes: 0 in December (the default), 1 always, 2 never.
        public static int SantaHat { get => Math.Min(2, Math.Max(0, GetInt("eyesSantaHat", 0))); set => SetInt("eyesSantaHat", value); }
        public static readonly string[] SizeNames = { "Small", "Medium", "Large" };

        // Layout
        /// The single-bar style's own colour for a meter ("cpu", "gpu", "memory"), by name; "" = automatic.
        public static string BarColorName(string meter) => GetString(meter + "BarColor", "");
        public static void SetBarColorName(string meter, string name) => SetString(meter + "BarColor", name ?? "");
        public static Color? BarColor(string meter) { var n = BarColorName(meter); return n == "" ? (Color?)null : Palette.Resolve(n, Color.White); }
        public static bool GaugeLabels { get => GetBool("gaugeLabels", false); set => SetBool("gaugeLabels", value); }
        public static bool VerticalLabels { get => GetBool("verticalLabels", false); set => SetBool("verticalLabels", value); }
        /// 0 = on the taskbar, 1 = a floating bar
        public static int Placement { get => GetInt("placement", 0); set => SetInt("placement", value); }
        public static int FloatX { get => GetInt("floatX", int.MinValue); set => SetInt("floatX", value); }
        public static int FloatY { get => GetInt("floatY", int.MinValue); set => SetInt("floatY", value); }

        public static readonly Segment[] DefaultOrder = { Segment.Eyes, Segment.Network, Segment.Battery, Segment.Cpu, Segment.Gpu, Segment.Memory, Segment.Thermal, Segment.Weather, Segment.Boost, Segment.Disks, Segment.ClipBridge, Segment.Lights };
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
        /// Keep Awake as it was left, so it comes back on when BoostBar starts again (an update installing itself, a
        /// crash, a restart of the PC). Cleared when it is turned off or its time runs out.
        public static bool KeepAwakeOn => GetBool("keepAwakeOn", false);
        /// When a timed Keep Awake ends, in UTC (null: until it is turned off).
        public static DateTime? KeepAwakeUntilUtc
        {
            get { return long.TryParse(GetString("keepAwakeUntil", ""), NumberStyles.Integer, C, out var t) && t > 0 && t <= DateTime.MaxValue.Ticks ? new DateTime(t, DateTimeKind.Utc) : (DateTime?)null; }
        }
        /// Saved without telling the listeners: the bar already follows Keep Awake itself.
        public static void SaveKeepAwake(bool on, DateTime? untilUtc)
        {
            Write("keepAwakeOn", on ? 1 : 0, RegistryValueKind.DWord);
            Write("keepAwakeUntil", on && untilUtc.HasValue ? untilUtc.Value.Ticks.ToString(C) : "", RegistryValueKind.String);
        }
        public static Corner CornerAwake { get => (Corner)GetInt("hotCornerKeepAwake", 0); set => SetInt("hotCornerKeepAwake", (int)value); }
        public static Corner CornerSleep { get => (Corner)GetInt("hotCornerSleepNow", 0); set => SetInt("hotCornerSleepNow", (int)value); }
        public static Corner CornerSaver { get => (Corner)GetInt("hotCornerScreenSaver", 0); set => SetInt("hotCornerScreenSaver", (int)value); }

        // Scrolling
        public static bool ReverseScroll { get => GetBool("reverseScroll", false); set => SetBool("reverseScroll", value); }
        public static bool ReverseHorizontal { get => GetBool("reverseHorizontal", false); set => SetBool("reverseHorizontal", value); }

        // Updates & privacy
        public static bool CheckOnLaunch { get => GetBool("checkUpdatesOnLaunch", true); set => SetBool("checkUpdatesOnLaunch", value); }
        public static bool AutoUpdate { get => GetBool("installUpdatesAutomatically", true); set => SetBool("installUpdatesAutomatically", value); }
        public static bool ShareInstallCount { get => GetBool("shareInstallCount", true); set => SetBool("shareInstallCount", value); }

        static double Clamp(double v, double lo, double hi) => Math.Min(hi, Math.Max(lo, v));
    }
}
