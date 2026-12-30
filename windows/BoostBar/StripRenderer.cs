using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Linq;

namespace BoostBar
{
    enum AwakeState { Normal, KeepAwake, LidAwake }

    /// What the strip is pointing at under the mouse.
    class HoverTarget : IEquatable<HoverTarget>
    {
        public enum K { Network, Battery, Disk, Cpu, Memory, Boost, Alerts, Gpu, Thermal, Weather, LightSwitch, SnowSwitch, ClipBridge }
        public K Kind; public string Id;
        public bool Equals(HoverTarget o) => o != null && o.Kind == Kind && o.Id == Id;
        public override bool Equals(object o) => Equals(o as HoverTarget);
        public override int GetHashCode() => ((int)Kind * 397) ^ (Id?.GetHashCode() ?? 0);
    }

    /// Draws the BoostBar strip — a port of the Mac StatusGraphView — in logical units (y down).
    /// The layout band is 24 units tall; the window scales it to the taskbar.
    class StripRenderer
    {
        public const float BandHeight = 24;

        public class NetRow { public string Id; public NetLink.LinkKind Kind; public double[] Up, Down; public string UpText, DownText; }
        public class Led { public string Key; public Color Color; }

        // content
        public double[] Up = new double[30], Down = new double[30];
        public string UpText = "0.0 KB/s", DownText = "0.0 KB/s";
        public List<NetRow> NetRows = new List<NetRow>();
        public bool VerticalLabels;
        public AwakeState Awake = AwakeState.Normal;
        public BatteryReading Battery;
        public List<Led> Leds = new List<Led>();
        public HashSet<string> LitKeys = new HashSet<string>();
        public Color UpColor = Color.White, DownColor = Color.White;
        public bool ShowNetwork = true, ShowBattery, ShowDisks = true, ShowEyes, ShowCPU;
        public double Cpu; public double[] CpuCores = new double[0]; public int CpuStyle; public double[] CpuPeaks = new double[0];
        /// The plate every gauge and chart sits on, so they stand out on a busy taskbar: below 0 dark, above 0 light,
        /// 0 none; with a tint, that colour instead of plain black or white. One setting serves them all.
        public double CpuBackdrop; public Color? BackdropTint;
        /// Temperature readout: two lines ("62°" over "1.4k rpm"), warming to amber and red with `ThermalHeat` (0…1),
        /// with an optional sparkline of the last half minute (0…1 each).
        public bool ShowThermal; public string ThermalTop = "--°", ThermalBottom = "SYS"; public double ThermalHeat; public double[] ThermalSpark = new double[0];
        /// Weather tile: a glyph and one short reading ("72°", "4mi", "TOR"). The glyph always shows the worst thing
        /// happening; the dot marks that something lesser is also active; dim greys a stale reading.
        public bool ShowWeather; public WeatherGlyph WeatherGlyph = WeatherGlyph.Cloud; public string WeatherText = "--°";
        public WeatherTint WeatherTint = WeatherTint.Plain; public bool WeatherDot, WeatherDim;
        /// Memory meter: share in use over the last half minute (oldest first), coloured by load (1 normal, 2 elevated,
        /// 4 critical), with the commit charge beside it. Style 0 = chart, 1 = boost gauge, 2 = a slim bar.
        /// GPU meter: load over the last half minute (oldest first) with its memory in use beside it (0…1). Style 0 =
        /// chart, 1 = boost gauge.
        public bool ShowGPU; public double[] Gpu = new double[0]; public double GpuMemory; public int GpuStyle; public double GpuLevel;
        /// Name each boost gauge inside its dial, faintly.
        public bool GaugeLabels;
        /// The single-bar styles' colour when the user picks one (null = automatic: by load).
        public Color? CpuBarColor, GpuBarColor, MemBarColor;
        public bool ShowMemory; public double[] Memory = new double[0]; public int MemoryPressure = 1; public double MemoryCommit;
        public int MemoryStyle; public double MemoryLevel;
        /// The extra boost gauge: reads whatever the user picks (Settings ▸ Taskbar ▸ Extra Boost Gauge).
        public bool ShowBoost; public double BoostLevel; public string BoostLabel = "BST";
        /// A small red badge at the left end while an alert (Settings ▸ Alerts) is tripped.
        public bool AlertBadge;
        public int LedSize;
        public int EyeSize = 1; public bool SingleEye, Bloodshot, Pirate;
        /// Eyelashes: 0 none, 1 natural, 2 fake.
        public int Lashes;
        /// Santa hat on the eyes: 0 in December, 1 always, 2 never. The eyes keep their size: the white fur brim sits
        /// across the top of them like a hat pulled down, and the red tail hangs down beside the last eye to a pom.
        public int SantaMode = 2;
        /// Whether the hat is on (worked out at each layout, so the layout and the drawing agree).
        public bool SantaOn { get; private set; }
        /// How far the pom has swung from hanging straight down (radians, + away from the eyes). EyesAnimator swings it.
        public float SantaSwing;
        public static bool SantaWanted(int mode) => mode == 1 || (mode == 0 && DateTime.Now.Month == 12);
        /// The pom may swing this far toward the eyes (over them) and this far away (there is a neighbour that side).
        public const float SantaSwingMin = -1.3f, SantaSwingMax = 0.35f;
        /// The hat's measurements for these eyes, in the strip's own units: the brim, where the tail hangs from, how
        /// long it is and the pom's radius.
        public (RectangleF Brim, PointF Pivot, float Length, float Pom)? SantaParts()
        {
            if (!SantaOn || !ShowEyes || EyeRects.Count == 0) return null;
            var first = EyeRects[0]; var last = EyeRects[EyeRects.Count - 1];
            var pom = Math.Max(2.2f, EyeDims.Width * 0.22f); var bh = Math.Max(3f, (float)Math.Round(first.Height * 0.26f));
            var top = Math.Max(first.Y - 1, 0.5f);
            var brim = new RectangleF(first.X - 1, top, last.Right - first.X + 2, bh);
            return (brim, new PointF(last.Right + pom * 0.6f, top + bh * 0.35f), Math.Min(first.Height * 0.62f, EyesRect.Height * 0.5f), pom);
        }
        public PointF[] PupilOffsets = new PointF[0];
        public float? WheelAngle;
        public bool EyesClosed;
        /// The mood the eyes are showing (lids, slant, pupil size, props); plain by default.
        public EyeFace Face = new EyeFace();
        public Segment[] Order = Prefs.DefaultOrder;
        public Fmt.NetUnit NetUnit = Fmt.NetUnit.Auto; public bool NetBits;
        /// Network display: 0 = graph and numbers, 1 = graph only, 2 = numbers only.
        public int NetDisplay;
        public bool LightBar;
        /// No internet (Settings ▸ Network ▸ Glow red…): the network meter gets a red frame with a glow.
        public bool NoInternet;
        public Segment? Dragging;

        // layout
        const float Pad = 3, DotWidth = 6, GraphWidth = 30, LinkIconWidth = 13, IconWidth = 20, GaugeWidth = 27;
        public const float LabelWidth = 7;
        /// The space you see between neighbouring pieces, the same for every pair.
        public const float PieceGap = 4;
        static readonly float[] LedDiameters = { 7, 11, 15 };
        static readonly SizeF[] EyeSizes = { new SizeF(9, 13), new SizeF(12, 17), new SizeF(15, 20) };
        public RectangleF NetworkRect, BatteryRect, DiskRect, EyesRect, CpuRect, MemoryRect, BoostRect, AlertRect, GpuRect, ThermalRect, WeatherRect, LightsRect;
        /// The holiday lights' wall switch (see LightSwitchArt): shown, its position, and toggle or decorator.
        /// ShowLights: the piece is shown, holding the light switch (lights hung) and, with snow on its own switch, a
        /// snow switch right beside it.
        public bool ShowLights, LightsOn, LightsDecorator, ShowLightSwitch = true, ShowSnowSwitch, SnowOn;
        /// ClipBridge's paperclip: shown; "ready", "alone" (no other machine linked), "paused" or "off"; green while a
        /// copy from another machine is ready to paste; and during a transfer, how far along (filled inside the icon).
        public bool ShowClip, ClipGlow, ClipFailed; public string ClipState = "ready", ClipDirection = "send"; public double? ClipBar;
        /// How the other machines are linked: "network" (the clip rests white), "bluetooth" alone (blue), or null; and
        /// the transfer's speed (bytes a second) under its bar.
        public string ClipLink; public double ClipRate;
        /// December 2026: the last copy didn't go across (an amber "!" stands in the clip's place); and a transfer
        /// filling the clip from the bottom (null: none, or its bar is shown beside the clip), with its direction.
        public bool ClipMissed; public double? ClipFill; public string ClipFillDirection = "send";
        const float ClipBarWidth = 38, ClipBarGap = 3;
        public RectangleF ClipRect;
        public RectangleF LightSwitchRect, SnowSwitchRect;
        const float SparkWidth = 16, WeatherGlyphWidth = 15;
        const float BadgeWidth = 9;
        readonly List<(string Id, RectangleF Rect)> netRowRects = new List<(string, RectangleF)>();
        readonly List<(string Key, RectangleF Rect)> ledRects = new List<(string, RectangleF)>();
        public readonly List<RectangleF> EyeRects = new List<RectangleF>();
        readonly List<(string Text, RectangleF Rect)> labelRects = new List<(string, RectangleF)>();

        static readonly Font TextFont = new Font("Segoe UI Semibold", 9.4f, FontStyle.Regular, GraphicsUnit.Pixel);
        static readonly Font SmallHeavy = new Font("Segoe UI Black", 8.2f, FontStyle.Regular, GraphicsUnit.Pixel);
        static readonly Font LabelFont = new Font("Segoe UI Black", 6.6f, FontStyle.Regular, GraphicsUnit.Pixel);
        static readonly Font WeatherFont = new Font("Segoe UI Semibold", 11f, FontStyle.Regular, GraphicsUnit.Pixel);
        static readonly StringFormat Typo = MakeTypo();
        static StringFormat MakeTypo() { var f = (StringFormat)StringFormat.GenericTypographic.Clone(); f.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces | StringFormatFlags.NoWrap; return f; }
        static Font iconFont;
        static Font IconFont
        {
            get
            {
                if (iconFont != null) return iconFont;
                foreach (var name in new[] { "Segoe Fluent Icons", "Segoe MDL2 Assets" })
                {
                    try
                    {
                        using (var fams = new InstalledFontCollection())
                            if (fams.Families.Any(f => f.Name == name)) return iconFont = new Font(name, 9f, FontStyle.Regular, GraphicsUnit.Pixel);
                    }
                    catch { }
                }
                return iconFont = new Font("Segoe UI Symbol", 9f, FontStyle.Regular, GraphicsUnit.Pixel);
            }
        }

        static readonly Graphics Measurer = Graphics.FromImage(new Bitmap(1, 1));
        static float Measure(string s, Font f) => Measurer.MeasureString(s, f, 1000, Typo).Width;

        Color Ink => LightBar ? Color.FromArgb(235, 20, 20, 20) : Color.FromArgb(240, 255, 255, 255);
        static Color A(Color c, double a) => Color.FromArgb((int)Math.Max(0, Math.Min(255, c.A * a)), c.R, c.G, c.B);

        bool ShowsAwakeDot =>
            Awake != AwakeState.Normal && !ShowEyes   /* the bloodshot eyes already say it */;
        bool ShowsBattery => ShowBattery && Battery != null;
        bool ShowsDisks => ShowDisks && Leds.Count > 0;
        bool ShowsAnything => ShowNetwork || ShowsBattery || ShowsDisks || ShowEyes || ShowCPU || ShowGPU || ShowMemory || ShowBoost || ShowThermal || ShowWeather || ShowLights || ShowClip;
        SizeF EyeDims => EyeSizes[Math.Min(Math.Max(EyeSize, 0), 2)];
        float PupilRadius => EyeDims.Width * 0.27f;
        public SizeF PupilTravel => new SizeF(EyeDims.Width / 2 - PupilRadius - 1, EyeDims.Height / 2 - PupilRadius - 1);

        float NetTextWidth
        {
            get
            {
                var u = NetBits ? "b/s" : "B/s";
                var sample = NetUnit == Fmt.NetUnit.Mega ? "88.88 M" + u : "888 K" + u;
                return (float)Math.Ceiling(TriangleWidth + 3 + Measure(sample, TextFont));
            }
        }
        const float TriangleWidth = 6;
        bool NetShowsGraph => NetDisplay == 0 || NetDisplay == 1;
        bool NetShowsText => NetDisplay == 0 || NetDisplay == 2;
        bool NetSlim => NetDisplay == 3;
        /// Width of one network block: the graph, the numbers, or both with a gap between (or one slim bar).
        float NetBlockWidth => NetSlim ? 6 : (NetShowsGraph ? GraphWidth : 0) + (NetShowsGraph && NetShowsText ? 4 : 0) + (NetShowsText ? NetTextWidth : 0);

        float BatteryTextWidth
        {
            get
            {
                if (Battery == null) return 28;
                var (top, bottom, _) = BatteryTexts(Battery);
                return (float)Math.Ceiling(Math.Max(Measure(top, TextFont), Measure(bottom, SmallHeavy))) + 1;
            }
        }

        static float CpuBarPitch(int cores) => cores > 12 ? 2 : cores > 8 ? 3 : 4;

        /// How much each piece leaves empty inside its own column on the left and right, as it is drawn now (negative:
        /// a backdrop or a gauge's dome reaches past it). Measured with `BoostBar.exe --measure-ink`, which CI runs on
        /// every build and which fails if a gap in its sample strips strays from PieceGap.
        (float L, float R) Air(Segment seg)
        {
            (float L, float R) a;
            // the backdrop sits behind every meter: the gauges' domes and the charts' panels reach past their columns
            var gauge = CpuBackdrop != 0 ? (-1.25f, -1.25f) : (0.5f, 0.5f);
            var chart = CpuBackdrop != 0 ? (-1.5f, -1.5f) : (0.5f, 1.5f);
            switch (seg)
            {
                case Segment.Eyes: a = SantaWanted(SantaMode) ? (-1.5f, 3f) : (0f, 0f); break;   // the pom keeps a little room to swing
                case Segment.Network: a = NetDisplay == 3 ? (0.5f, 0.5f) : NetDisplay == 1 ? (0f, 0f) : (0f, 0.25f); break;
                case Segment.Battery: a = (1f, 0.75f); break;
                case Segment.Disks: a = (0.25f, 1.25f); break;
                case Segment.Cpu: a = CpuStyle == 2 ? (0.5f, 0.5f) : CpuStyle == 1 ? chart : gauge; break;
                case Segment.Gpu: a = GpuStyle == 2 ? (0.5f, 0.5f) : GpuStyle == 1 ? gauge : chart; break;
                case Segment.Memory: a = MemoryStyle == 2 ? (0.5f, 0.5f) : MemoryStyle == 1 ? gauge : chart; break;
                case Segment.Thermal: a = (0.75f, 0.75f); break;
                case Segment.Boost: a = (0.5f, 0.5f); break;
                case Segment.Weather: a = (1f, 2f); break;
                case Segment.ClipBridge: a = (0.25f, ClipBar.HasValue ? 0f : 0.25f); break;
                case Segment.Lights: a = (0.5f, 0.5f); break;
                default: a = (0f, 0f); break;
            }
            if (VerticalLabels && seg != Segment.Eyes && seg != Segment.Lights) a.L = LabelAir(LabelOf(seg));   // the stacked label comes first
            return a;
        }

        string LabelOf(Segment seg)
        {
            switch (seg)
            {
                case Segment.Network: return "NET";
                case Segment.Battery: return "BAT";
                case Segment.Disks: return "HDD";
                case Segment.Cpu: return "CPU";
                case Segment.Gpu: return "GPU";
                case Segment.Memory: return "MEM";
                case Segment.Thermal: return "TMP";
                case Segment.Weather: return "WX";
                case Segment.ClipBridge: return "CLP";
                case Segment.Boost: return BoostLabel;
                default: return "";
            }
        }

        /// The air beside a stacked label, as measured: its widest letter sets it (W and M fill the column).
        static float LabelAir(string text)
        {
            switch (text)
            {
                case "CPU": case "CLP": return 1.25f;
                case "NET": case "HDD": case "BAT": return 1f;
                case "MEM": case "TMP": return 0.25f;
                case "WX": return 0f;
                default: return text.IndexOfAny(new[] { 'W', 'M' }) >= 0 ? 0f : 0.75f;    // the boost gauge's own labels
            }
        }

        /// Lays out the segments and returns the total width needed.
        public float Layout()
        {
            const float h = BandHeight;
            float x = Pad;
            NetworkRect = BatteryRect = DiskRect = EyesRect = CpuRect = MemoryRect = BoostRect = AlertRect = GpuRect = ThermalRect = WeatherRect = LightsRect = LightSwitchRect = SnowSwitchRect = ClipRect = RectangleF.Empty;
            if (AlertBadge) { AlertRect = new RectangleF(x, 0, BadgeWidth, h); x += BadgeWidth + 1; }
            if (ShowsAwakeDot || !ShowsAnything) x += DotWidth;
            netRowRects.Clear(); labelRects.Clear(); ledRects.Clear(); EyeRects.Clear();
            if (!ShowsAnything) return x + IconWidth + Pad;

            var first = true;
            Segment? prev = null;
            // every pair of neighbours gets the same space you can see (PieceGap), whatever each piece leaves empty
            // inside its own column (see Air); each piece starts on a whole point, so it stays sharp
            void Gap(Segment seg)
            {
                if (!first && prev.HasValue) x = (float)Math.Round(x + Math.Max(-4, PieceGap - Air(prev.Value).R - Air(seg).L));   // a column with a lot of air can overlap its neighbour's
                first = false;
            }
            void Label(string text)
            {
                if (!VerticalLabels) return;
                labelRects.Add((text, new RectangleF(x, 0, LabelWidth, h)));
                x += LabelWidth + 2;
            }

            foreach (var seg in Order)
            {
                var before = x;
                switch (seg)
                {
                    case Segment.Eyes:
                        if (!ShowEyes) break;
                        Gap(Segment.Eyes);
                        var e = EyeDims;
                        // lashes need a little room: beside the outer corners, and above (the eyes sit a touch lower and shorter)
                        var lp = Lashes == 0 ? 0f : (float)Math.Ceiling(e.Width * (Lashes == 2 ? 0.36f : 0.2f));
                        var lv = Lashes == 0 ? 0f : (Lashes == 2 ? 3f : 2f);
                        var eh = Math.Min(e.Height, h - 2 - lv);
                        var count = SingleEye ? 1 : 2;
                        for (var i = 0; i < count; i++) EyeRects.Add(new RectangleF(x + lp + i * (e.Width + 1), (h - eh) / 2 + lv / 2, e.Width, eh));
                        EyesRect = new RectangleF(x, 0, count * e.Width + (count - 1) + lp * 2, h);
                        // the Santa hat's tail and pom hang beside the last eye: room for them, and for the pom to swing out a little
                        SantaOn = SantaWanted(SantaMode);
                        var sp = SantaParts();
                        if (sp.HasValue)
                        {
                            var sr = Math.Max(0f, (float)Math.Ceiling(sp.Value.Pom * 0.6f + sp.Value.Length * Math.Sin(SantaSwingMax) + sp.Value.Pom + 0.5f) - lp);
                            EyesRect = new RectangleF(x, 0, EyesRect.Width + sr, h);
                        }
                        x = EyesRect.Right;
                        break;
                    case Segment.Network:
                        if (!ShowNetwork) break;
                        Gap(Segment.Network); Label("NET");
                        if (NetRows.Count >= 2)
                        {
                            var start = x;
                            for (var i = 0; i < NetRows.Count; i++)
                            {
                                // slim bars stand side by side without the link icons (hovering says which is which)
                                if (i > 0) x += NetSlim ? 2 : 5;
                                var r = new RectangleF(x, 0, (NetSlim ? 0 : LinkIconWidth) + NetBlockWidth, h);
                                netRowRects.Add((NetRows[i].Id, r));
                                x = r.Right;
                            }
                            NetworkRect = new RectangleF(start, 0, x - start, h);
                        }
                        else
                        {
                            NetworkRect = new RectangleF(x, 0, NetBlockWidth, h);
                            x = NetworkRect.Right;
                        }
                        break;
                    case Segment.Battery:
                        if (!ShowsBattery) break;
                        Gap(Segment.Battery); Label("BAT");
                        BatteryRect = new RectangleF(x, 0, BatteryTextWidth, h);
                        x = BatteryRect.Right;
                        break;
                    case Segment.Cpu:
                        if (!ShowCPU) break;
                        Gap(Segment.Cpu); Label("CPU");
                        var n = Math.Max(CpuCores.Length, 1);
                        var w = CpuStyle == 1 ? n * CpuBarPitch(n) + 1 : CpuStyle == 2 ? 6 : GaugeWidth;
                        CpuRect = new RectangleF(x, 0, w, h);
                        x = CpuRect.Right;
                        break;
                    case Segment.Gpu:
                        if (!ShowGPU) break;
                        Gap(Segment.Gpu); Label("GPU");
                        var gn = Math.Max(CpuCores.Length, Environment.ProcessorCount);
                        GpuRect = new RectangleF(x, 0, GpuStyle == 1 ? GaugeWidth : GpuStyle == 2 ? 6 : Math.Max(24, gn * CpuBarPitch(gn) + 1), h);
                        x = GpuRect.Right;
                        break;
                    case Segment.Memory:
                        if (!ShowMemory) break;
                        Gap(Segment.Memory); Label("MEM");
                        var cn = Math.Max(CpuCores.Length, Environment.ProcessorCount);
                        var mw = MemoryStyle == 1 ? GaugeWidth : MemoryStyle == 2 ? 6 : Math.Max(24, cn * CpuBarPitch(cn) + 1);
                        MemoryRect = new RectangleF(x, 0, mw, h);
                        x = MemoryRect.Right;
                        break;
                    case Segment.Thermal:
                        if (!ShowThermal) break;
                        Gap(Segment.Thermal); Label("TMP");
                        var tw = Math.Max(Math.Max(Measure(ThermalTop, TextFont), Measure(ThermalBottom, SmallHeavy)), Measure("88°", TextFont));
                        ThermalRect = new RectangleF(x, 0, (ThermalSpark.Length > 0 ? SparkWidth + 3 : 0) + (float)Math.Ceiling(tw) + 1, h);
                        x = ThermalRect.Right;
                        break;
                    case Segment.Lights:
                        if (!ShowLights) break;
                        Gap(Segment.Lights);
                        {
                            // the two plates sit shoulder to shoulder (each plate is narrower than its column)
                            var sw = LightSwitchArt.Width;
                            LightSwitchRect = ShowLightSwitch ? new RectangleF(x, 0, sw, h) : RectangleF.Empty;
                            var sx = ShowLightSwitch ? x + sw - 1 : x;
                            SnowSwitchRect = ShowSnowSwitch ? new RectangleF(sx, 0, sw, h) : RectangleF.Empty;
                            LightsRect = LightSwitchRect.IsEmpty ? SnowSwitchRect : SnowSwitchRect.IsEmpty ? LightSwitchRect : RectangleF.Union(LightSwitchRect, SnowSwitchRect);
                            x = LightsRect.Right;
                        }
                        break;
                    case Segment.ClipBridge:
                        if (!ShowClip) break;
                        Gap(Segment.ClipBridge); Label("CLP");
                        ClipRect = new RectangleF(x, 0, 8 + (ClipBar.HasValue ? ClipBarGap + ClipBarWidth : 0), h);   // the clip's ink is 8 wide; a transfer's bar sits beside it
                        x = ClipRect.Right;
                        break;
                    case Segment.Weather:
                        if (!ShowWeather) break;
                        Gap(Segment.Weather); Label("WX");
                        var ww = Math.Max(Measure(WeatherText, WeatherFont), Measure("88°", WeatherFont));
                        WeatherRect = new RectangleF(x, 0, WeatherGlyphWidth + 2 + (float)Math.Ceiling(ww) + 1, h);
                        x = WeatherRect.Right;
                        break;
                    case Segment.Boost:
                        if (!ShowBoost) break;
                        Gap(Segment.Boost); Label(BoostLabel);
                        BoostRect = new RectangleF(x, 0, GaugeWidth, h);
                        x = BoostRect.Right;
                        break;
                    case Segment.Disks:
                        if (!ShowsDisks) break;
                        Gap(Segment.Disks); Label("HDD");
                        var dia = LedDiameters[Math.Min(Math.Max(LedSize, 0), 2)];
                        var cell = dia + 2;
                        var rows = LedSize == 0 && Leds.Count > 1 ? 2 : 1;
                        var cols = (int)Math.Ceiling(Leds.Count / (double)rows);
                        DiskRect = new RectangleF(x, 0, cols * cell, h);
                        for (var i = 0; i < Leds.Count; i++)
                        {
                            int col = i / rows, row = i % rows;
                            var cy = rows == 1 ? h / 2 : (row == 0 ? h / 2 - 4.5f : h / 2 + 4.5f);
                            ledRects.Add((Leds[i].Key, new RectangleF(x + col * cell + 0.5f, cy - dia / 2, dia, dia)));
                        }
                        x = DiskRect.Right;
                        break;
                }
                if (x != before) prev = seg;
            }
            return x + Pad;
        }

        public RectangleF RectOf(Segment s)
        {
            switch (s)
            {
                case Segment.Eyes: return EyesRect;
                case Segment.Network: return NetworkRect;
                case Segment.Battery: return BatteryRect;
                case Segment.Cpu: return CpuRect;
                case Segment.Memory: return MemoryRect;
                case Segment.Gpu: return GpuRect;
                case Segment.Boost: return BoostRect;
                case Segment.Thermal: return ThermalRect;
                case Segment.Weather: return WeatherRect;
                case Segment.Lights: return LightsRect;
                case Segment.ClipBridge: return ClipRect;
                default: return DiskRect;
            }
        }

        public Segment? SegmentAt(PointF p)
        {
            foreach (var s in Order)
            {
                var r = RectOf(s);
                if (!r.IsEmpty && p.X >= r.Left - 2 && p.X <= r.Right + 2) return s;
            }
            return null;
        }

        static bool InX(RectangleF r, PointF p, float slop) => !r.IsEmpty && p.X >= r.Left - slop && p.X <= r.Right + slop;

        public HoverTarget TargetAt(PointF p)
        {
            if (InX(NetworkRect, p, 2))
            {
                foreach (var nr in netRowRects) if (InX(nr.Rect, p, 3)) return new HoverTarget { Kind = HoverTarget.K.Network, Id = nr.Id };
                return new HoverTarget { Kind = HoverTarget.K.Network };
            }
            if (InX(BatteryRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Battery };
            if (InX(CpuRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Cpu };
            if (InX(GpuRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Gpu };
            if (InX(MemoryRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Memory };
            if (InX(BoostRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Boost };
            if (InX(ThermalRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Thermal };
            if (InX(WeatherRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Weather };
            if (InX(ClipRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.ClipBridge };
            if (InX(AlertRect, p, 2)) return new HoverTarget { Kind = HoverTarget.K.Alerts };
            var sw = SwitchAt(p);
            if (sw != null) return new HoverTarget { Kind = sw.Value };
            if (InX(DiskRect, p, 2) && ledRects.Count > 0)
            {
                var best = ledRects.OrderBy(l => Math.Pow(l.Rect.X + l.Rect.Width / 2 - p.X, 2) + Math.Pow(l.Rect.Y + l.Rect.Height / 2 - p.Y, 2)).First();
                return new HoverTarget { Kind = HoverTarget.K.Disk, Id = best.Key };
            }
            return null;
        }

        /// Which of the two switches is under the pointer (the nearer one, so the seam between them never misses).
        public HoverTarget.K? SwitchAt(PointF p)
        {
            if (!ShowLights || LightsRect.IsEmpty || !InX(LightsRect, p, 2)) return null;
            if (SnowSwitchRect.IsEmpty) return LightSwitchRect.IsEmpty ? (HoverTarget.K?)null : HoverTarget.K.LightSwitch;
            if (LightSwitchRect.IsEmpty) return HoverTarget.K.SnowSwitch;
            var ds = Math.Abs(p.X - (SnowSwitchRect.X + SnowSwitchRect.Width / 2));
            var dl = Math.Abs(p.X - (LightSwitchRect.X + LightSwitchRect.Width / 2));
            return ds < dl ? HoverTarget.K.SnowSwitch : HoverTarget.K.LightSwitch;
        }

        public RectangleF RectFor(HoverTarget t)
        {
            switch (t.Kind)
            {
                case HoverTarget.K.Network: return t.Id != null ? netRowRects.FirstOrDefault(r => r.Id == t.Id).Rect : NetworkRect;
                case HoverTarget.K.Battery: return BatteryRect;
                case HoverTarget.K.Cpu: return CpuRect;
                case HoverTarget.K.Memory: return MemoryRect;
                case HoverTarget.K.Gpu: return GpuRect;
                case HoverTarget.K.Boost: return BoostRect;
                case HoverTarget.K.Thermal: return ThermalRect;
                case HoverTarget.K.Weather: return WeatherRect;
                case HoverTarget.K.Alerts: return AlertRect;
                case HoverTarget.K.LightSwitch: return LightSwitchRect;
                case HoverTarget.K.SnowSwitch: return SnowSwitchRect;
                case HoverTarget.K.ClipBridge: return ClipRect;
                default:
                    var l = ledRects.FirstOrDefault(r => r.Key == t.Id).Rect;
                    return l.IsEmpty ? DiskRect : RectangleF.Inflate(l, 4, 8);
            }
        }

        // ---------------- drawing ----------------

        public void Draw(Graphics g)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;   // grayscale: ClearType can't do per-pixel alpha
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            const float h = BandHeight, mid = h / 2;
            var ink = Ink;

            var lead = AlertBadge ? BadgeWidth + 1 : 0;
            if (AlertBadge && !AlertRect.IsEmpty) DrawAlertBadge(g, AlertRect);
            if (ShowsAwakeDot)
                using (var b = new SolidBrush(Awake == AwakeState.LidAwake ? Palette.SystemOrange : Palette.SystemYellow))
                    g.FillEllipse(b, Pad + lead, mid - 2, 4, 4);

            if (!ShowsAnything) { DrawIdleIcon(g, Pad + lead + DotWidth, ink); return; }

            if (Dragging.HasValue)
            {
                var r = RectOf(Dragging.Value); r.Inflate(2, -1);
                using (var b = new SolidBrush(Color.FromArgb(90, 0, 120, 215))) FillRound(g, b, r, 4);
            }

            foreach (var l in labelRects) DrawVerticalLabel(g, l.Text, l.Rect, ink);
            if (ShowCPU && !CpuRect.IsEmpty) { if (CpuStyle == 1) DrawCpuBars(g, CpuRect); else if (CpuStyle == 2) DrawSingleBar(g, CpuRect, Cpu, CpuBarColor); else DrawGauge(g, CpuRect, Cpu, "CPU"); }
            if (ShowGPU && !GpuRect.IsEmpty)
            {
                if (GpuStyle == 1) DrawGauge(g, GpuRect, GpuLevel, "GPU");
                else if (GpuStyle == 2) DrawSingleBar(g, GpuRect, Gpu.Length > 0 ? Gpu[Gpu.Length - 1] : 0, GpuBarColor);
                else DrawHistoryChart(g, GpuRect, Gpu, MeterOnLight ? Color.FromArgb(194, 115, 10) : GpuColor, GpuMemory,
                                      MeterOnLight ? Color.FromArgb(15, 128, 102) : GpuMemoryColor, 0.3);
            }
            if (ShowMemory && !MemoryRect.IsEmpty)
            {
                if (MemoryStyle == 1) DrawGauge(g, MemoryRect, MemoryLevel, "MEM");
                else if (MemoryStyle == 2) DrawMemoryBar(g, MemoryRect);
                else DrawMemoryChart(g, MemoryRect);
            }
            if (ShowBoost && !BoostRect.IsEmpty) DrawGauge(g, BoostRect, BoostLevel, BoostLabel);
            if (ShowThermal && !ThermalRect.IsEmpty) DrawThermal(g, ThermalRect, ink);
            if (ShowWeather && !WeatherRect.IsEmpty) DrawWeather(g, WeatherRect, ink);
            if (ShowClip && !ClipRect.IsEmpty) DrawClip(g, ClipRect, ink);
            if (ShowLights && !LightSwitchRect.IsEmpty) LightSwitchArt.Draw(g, LightSwitchRect, LightsOn, LightsDecorator);
            if (ShowLights && !SnowSwitchRect.IsEmpty) LightSwitchArt.Draw(g, SnowSwitchRect, SnowOn, LightsDecorator, true);
            if (ShowNetwork)
            {
                if (NetSlim)
                {
                    if (netRowRects.Count == 0) DrawNetworkBar(g, NetworkRect, Up.Length > 0 ? Up[Up.Length - 1] : 0, Down.Length > 0 ? Down[Down.Length - 1] : 0);
                    else
                        for (var i = 0; i < Math.Min(NetRows.Count, netRowRects.Count); i++)
                        {
                            var row = NetRows[i];
                            DrawNetworkBar(g, netRowRects[i].Rect, row.Up.Length > 0 ? row.Up[row.Up.Length - 1] : 0, row.Down.Length > 0 ? row.Down[row.Down.Length - 1] : 0);
                        }
                }
                else if (netRowRects.Count == 0) DrawNetwork(g, NetworkRect, Up, Down, UpText, DownText, ink);
                else
                    for (var i = 0; i < Math.Min(NetRows.Count, netRowRects.Count); i++)
                    {
                        var row = NetRows[i]; var r = netRowRects[i].Rect;
                        var glyph = row.Kind == NetLink.LinkKind.WiFi ? "" : row.Kind == NetLink.LinkKind.Ethernet ? "" : "";
                        using (var b = new SolidBrush(A(ink, 0.85)))
                        {
                            var sz = g.MeasureString(glyph, IconFont, 100, Typo);
                            g.DrawString(glyph, IconFont, b, r.X + (LinkIconWidth - 2 - sz.Width) / 2, (h - sz.Height) / 2 + 0.5f, Typo);
                        }
                        var gr = new RectangleF(r.X + LinkIconWidth, r.Y, r.Width - LinkIconWidth, r.Height);
                        DrawNetwork(g, gr, row.Up, row.Down, row.UpText, row.DownText, ink);
                    }
            }
            if (ShowsBattery) DrawBattery(g, Battery, BatteryRect, ink);
            if (ShowsDisks) DrawDisks(g, ink);
            if (ShowEyes) { DrawEyes(g); DrawLashes(g); DrawEyepatch(g); DrawSantaHat(g); }
        }

        /// The Santa hat: a sliver of red crown above the brim where the strip has room, the red tail over and down
        /// beside the last eye to its pom, and the fluffy white brim across the top of the eyes.
        void DrawSantaHat(Graphics g)
        {
            var parts = SantaParts();
            if (!parts.HasValue) return;
            var s = parts.Value;
            var first = EyeRects[0]; var last = EyeRects[EyeRects.Count - 1];
            var lift = Math.Min((Face ?? new EyeFace()).Lift, first.Y);
            var brim = new RectangleF(s.Brim.X, s.Brim.Y - lift, s.Brim.Width, s.Brim.Height);
            var pivot = new PointF(s.Pivot.X, s.Pivot.Y - lift);
            var top = brim.Y;
            var red = Color.FromArgb(212, 18, 26); var dark = Color.FromArgb(115, 5, 13); var edge = Color.FromArgb(140, 90, 90, 90);
            // the crown: what shows of it over the brim
            if (top > 0.75f)
                using (var crown = new GraphicsPath())
                using (var b = new SolidBrush(red))
                {
                    crown.AddBezier(brim.X + 1, top + 1, brim.X + brim.Width * 0.2f, top - top * 2.2f, brim.Right - brim.Width * 0.1f, top - top * 2.0f, brim.Right - 0.5f, top + 1);
                    crown.CloseFigure();
                    g.FillPath(b, crown);
                }
            // the tail: from the crown, over the end of the brim and down to the pom, wherever it has swung to
            var a = Math.Max(SantaSwingMin, Math.Min(SantaSwingMax, SantaSwing));
            var c = new PointF(pivot.X + s.Length * (float)Math.Sin(a), pivot.Y + s.Length * (float)Math.Cos(a));
            var tw = Math.Max(2f, brim.Height * 0.62f);
            var p0 = new PointF(last.X + last.Width * 0.65f, top + 0.8f);
            var c1 = new PointF(pivot.X + 0.5f, Math.Max(top - 0.8f, 0.6f));
            var c2 = new PointF(pivot.X + (c.X - pivot.X) * 0.4f, pivot.Y + (c.Y - pivot.Y) * 0.4f);
            using (var outline = new Pen(dark, tw + 0.8f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
            using (var cloth = new Pen(red, tw) { StartCap = LineCap.Round, EndCap = LineCap.Round })
            {
                g.DrawBezier(outline, p0, c1, c2, c);
                g.DrawBezier(cloth, p0, c1, c2, c);
            }
            // the brim: a row of puffs
            var d = brim.Height + 0.6f; var n = Math.Max(3, (int)Math.Round(brim.Width / (brim.Height * 0.8f)));
            using (var puffs = new GraphicsPath(FillMode.Winding))
            using (var pen = new Pen(edge, 1f))
            using (var lg = new LinearGradientBrush(new RectangleF(brim.X - 1, brim.Y - 1.5f, brim.Width + 2, brim.Height + 3), Color.White, Color.FromArgb(214, 214, 214), 90f))
            {
                for (var k = 0; k < n; k++)
                {
                    var cx = brim.X + d / 2 + (brim.Width - d) * k / (n - 1);
                    puffs.AddEllipse(cx - d / 2, brim.Y + brim.Height / 2 - d / 2 - (k % 2 == 0 ? 0 : 0.35f), d, d);
                }
                g.DrawPath(pen, puffs);
                g.FillPath(lg, puffs);
            }
            // the pom
            var pr = new RectangleF(c.X - s.Pom, c.Y - s.Pom, s.Pom * 2, s.Pom * 2);
            using (var pen = new Pen(edge, 1f))
            using (var lg = new LinearGradientBrush(RectangleF.Inflate(pr, 0.5f, 0.5f), Color.White, Color.FromArgb(209, 209, 209), 90f))
            {
                g.DrawEllipse(pen, pr);
                g.FillEllipse(lg, pr);
            }
        }

        static void FillRound(Graphics g, Brush b, RectangleF r, float rad)
        {
            using (var p = RoundRect(r, rad)) g.FillPath(b, p);
        }

        static GraphicsPath RoundRect(RectangleF r, float rad)
        {
            var p = new GraphicsPath();
            var d = Math.Min(rad * 2, Math.Min(r.Width, r.Height));
            if (d <= 0.1f) { p.AddRectangle(r); return p; }
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }

        void DrawIdleIcon(Graphics g, float x, Color ink)
        {
            // a small gauge: arc and needle
            var c = new PointF(x + IconWidth / 2, BandHeight / 2 + 4);
            using (var pen = new Pen(ink, 1.8f)) g.DrawArc(pen, c.X - 7, c.Y - 7, 14, 14, 180, 180);
            using (var pen = new Pen(ink, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round }) g.DrawLine(pen, c, new PointF(c.X - 3.5f, c.Y - 4.5f));
            using (var b = new SolidBrush(ink)) g.FillEllipse(b, c.X - 1.6f, c.Y - 1.6f, 3.2f, 3.2f);
        }

        // ---- network ----
        Color TraceColor(Color c) => LightBar && c.R > 230 && c.G > 230 && c.B > 230 ? Color.FromArgb(235, 20, 20, 20) : c;
        /// A trace on the graph's plate: white turns dark when what it sits on is light.
        Color PlateTrace(Color c) => MeterOnLight && c.R > 230 && c.G > 230 && c.B > 230 ? Color.FromArgb(235, 20, 20, 20) : c;

        static void Triangle(Graphics g, Brush b, float x, float cy, bool upward)
        {
            const float w = TriangleWidth, hh = 5.2f;
            var pts = upward
                ? new[] { new PointF(x, cy + hh / 2), new PointF(x + w, cy + hh / 2), new PointF(x + w / 2, cy - hh / 2) }
                : new[] { new PointF(x, cy - hh / 2), new PointF(x + w, cy - hh / 2), new PointF(x + w / 2, cy + hh / 2) };
            g.FillPolygon(b, pts);
        }

        /// The red frame and glow around a network graph, bar or numbers. It stays within the meter's own box (the frame
        /// on the graph's edge, the glow in the 3 points above and below and 2 at the sides), so nothing moves.
        void DrawNoInternet(Graphics g, RectangleF gr)
        {
            if (!NoInternet) return;
            var red = LightBar ? Color.FromArgb(219, 13, 20) : Color.FromArgb(255, 59, 48);
            var state = g.Save();
            g.SmoothingMode = SmoothingMode.AntiAlias;
            // the glow only outside the meter, so the graph inside stays as clear as ever (most of all on the slim bar)
            g.SetClip(RectangleF.Inflate(gr, 2, 3), CombineMode.Intersect);
            g.SetClip(gr, CombineMode.Exclude);
            foreach (var (w, a) in new[] { (6f, 0.16), (4f, 0.28), (2.4f, 0.45) })
                using (var p = new Pen(A(red, a), w) { LineJoin = LineJoin.Round }) g.DrawRectangle(p, gr.X + 0.5f, gr.Y + 0.5f, gr.Width - 1, gr.Height - 1);
            g.Restore(state);
            // the red frame itself, sharp, on the meter's edge
            state = g.Save();
            g.SetClip(gr, CombineMode.Intersect);
            using (var p = new Pen(red, 1f)) g.DrawRectangle(p, gr.X + 0.5f, gr.Y + 0.5f, gr.Width - 1, gr.Height - 1);
            g.Restore(state);
        }

        void DrawNetwork(Graphics g, RectangleF r, double[] up, double[] down, string upText, string downText, Color ink)
        {
            var upC = TraceColor(UpColor); var downC = TraceColor(DownColor);
            var gr = new RectangleF(r.X, 3, GraphWidth, BandHeight - 6);
            var mid = gr.Y + gr.Height / 2;
            if (NetShowsGraph) { DrawNetworkGraph(g, gr, up, down, PlateTrace(UpColor), PlateTrace(DownColor), MeterInk); DrawNoInternet(g, gr); }
            else DrawNoInternet(g, new RectangleF(r.X, 3, r.Width, BandHeight - 6));      // numbers only
            if (!NetShowsText) return;

            var tx = NetShowsGraph ? gr.Right + 4 : r.X;
            var lineH = TextFont.GetHeight();
            using (var ub = new SolidBrush(upC)) Triangle(g, ub, tx, mid - lineH / 2 - 0.2f, true);
            using (var db = new SolidBrush(downC)) Triangle(g, db, tx, mid + lineH / 2 + 0.6f, false);
            using (var t = new SolidBrush(ink))
            {
                g.DrawString(upText, TextFont, t, tx + TriangleWidth + 3, mid - lineH - 0.2f + 0.6f, Typo);
                g.DrawString(downText, TextFont, t, tx + TriangleWidth + 3, mid + 0.6f, Typo);
            }
        }

        void DrawNetworkGraph(Graphics g, RectangleF gr, double[] up, double[] down, Color upC, Color downC, Color ink)
        {
            if (CpuBackdrop != 0) using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            using (var b = new SolidBrush(A(ink, CpuBackdrop != 0 ? 0.14 : 0.12))) FillRound(g, b, gr, 2);
            var mid = gr.Y + gr.Height / 2;
            var half = gr.Height / 2 - 0.5f;
            var n = Math.Max(up.Length, 1);
            var barW = gr.Width / n;
            const double floorScale = 2000;   // don't amplify idle noise below ~2 KB/s
            var maxUp = Math.Max(up.Length > 0 ? up.Max() : 0, floorScale);
            var maxDown = Math.Max(down.Length > 0 ? down.Max() : 0, floorScale);
            var old = g.SmoothingMode; g.SmoothingMode = SmoothingMode.None;
            using (var b = new SolidBrush(upC))
                for (var i = 0; i < up.Length; i++)
                    if (up[i] > 0) { var bh = Math.Max((float)(up[i] / maxUp) * half, 0.5f); g.FillRectangle(b, gr.X + i * barW, mid - 0.5f - bh, barW, bh); }
            using (var b = new SolidBrush(downC))
                for (var i = 0; i < down.Length; i++)
                    if (down[i] > 0) { var bh = Math.Max((float)(down[i] / maxDown) * half, 0.5f); g.FillRectangle(b, gr.X + i * barW, mid + 0.5f, barW, bh); }
            using (var b = new SolidBrush(A(ink, 0.35))) g.FillRectangle(b, gr.X, mid - 0.5f, gr.Width, 1);
            g.SmoothingMode = old;
        }

        // ---- battery ----
        static (string Top, string Bottom, int Mode) BatteryTexts(BatteryReading b)
        {
            switch (b.Direction)
            {
                case BatteryReading.Dir.Charging: return (Fmt.Watts(b.Watts), "IN", 0);
                case BatteryReading.Dir.Discharging: return (Fmt.Watts(b.Watts), "OUT", 1);
                default: return (b.Percent.HasValue ? b.Percent + "%" : "0.0W", b.ExternalConnected ? "AC" : "IDLE", 2);
            }
        }

        void DrawBattery(Graphics g, BatteryReading b, RectangleF r, Color ink)
        {
            var (top, bottom, mode) = BatteryTexts(b);
            var color = mode == 0 ? Palette.SystemGreen : mode == 1 ? Palette.SystemOrange : (b.ExternalConnected ? ink : A(ink, 0.55));
            const float mid = BandHeight / 2;
            using (var t = new SolidBrush(ink))
            {
                var w = Measure(top, TextFont);
                g.DrawString(top, TextFont, t, r.X + (r.Width - w) / 2, mid - TextFont.GetHeight() + 0.4f, Typo);
            }
            using (var c = new SolidBrush(color))
            {
                var w = Measure(bottom, SmallHeavy);
                g.DrawString(bottom, SmallHeavy, c, r.X + (r.Width - w) / 2, mid + 1.2f, Typo);
            }
        }

        // ---- CPU ----
        bool MeterOnLight => CpuBackdrop > 0.35 ? true : CpuBackdrop < -0.35 ? false : LightBar;
        Color MeterInk => MeterOnLight == LightBar ? Ink : (MeterOnLight ? Color.FromArgb(255, 26, 26, 26) : Color.FromArgb(255, 242, 242, 242));
        /// The plate's colour: black or white at the slider's strength, or — with a tint — that colour deepened on the
        /// dark side and paled on the light side, so whatever is picked the meter on it stays readable (as on the Mac).
        Color BackdropColor
        {
            get
            {
                bool dark = CpuBackdrop < 0; var strength = Math.Min(1, Math.Abs(CpuBackdrop));
                if (!BackdropTint.HasValue) return Color.FromArgb((int)(strength * 0.7 * 255), dark ? Color.Black : Color.White);
                var mixed = Mix(BackdropTint.Value, dark ? Color.Black : Color.White, dark ? 0.5 : 0.7);
                return Color.FromArgb((int)(Math.Min(1, strength * 0.7 + 0.2) * 255), mixed);
            }
        }

        /// Boost-gauge colours: green, lime, yellow, orange, red — deepened on a light background.
        Color BoostColor(double x)
        {
            var stops = new (double T, double[] C)[]
            {
                (0, new double[] { 62, 220, 64 }), (0.28, new double[] { 196, 236, 34 }), (0.45, new double[] { 250, 214, 20 }),
                (0.66, new double[] { 250, 128, 22 }), (0.82, new double[] { 236, 34, 40 }), (1, new double[] { 236, 30, 42 }),
            };
            var i = 1;
            while (i < stops.Length - 1 && stops[i].T < x) i++;
            var a = stops[i - 1]; var b = stops[i];
            var k = Math.Min(1, Math.Max(0, (x - a.T) / (b.T - a.T)));
            var c = new double[3];
            for (var j = 0; j < 3; j++) c[j] = a.C[j] + (b.C[j] - a.C[j]) * k;
            if (MeterOnLight) { c[0] *= 0.80; c[1] *= 0.66; c[2] *= 0.62; }
            return Color.FromArgb((int)c[0], (int)c[1], (int)c[2]);
        }

        void DrawGauge(Graphics g, RectangleF r, double value, string name)
        {
            var x = Math.Min(1, Math.Max(0, value));
            var c = new PointF(r.X + r.Width / 2, r.Y + r.Height / 2 + 5.5f);
            var R = Math.Min(r.Width / 2 - 0.5f, r.Height - 8);
            if (CpuBackdrop != 0)
            {
                float pr = R + 1.6f, foot = 3.4f;
                using (var p = new GraphicsPath())
                {
                    p.AddArc(c.X - pr, c.Y - pr, pr * 2, pr * 2, 180, 180);
                    p.AddLine(c.X + pr, c.Y, c.X + pr, c.Y + foot - 2);
                    p.AddArc(c.X + pr - 4, c.Y + foot - 4, 4, 4, 0, 90);
                    p.AddLine(c.X + pr - 2, c.Y + foot, c.X - pr + 2, c.Y + foot);
                    p.AddArc(c.X - pr, c.Y + foot - 4, 4, 4, 90, 90);
                    p.CloseFigure();
                    using (var b = new SolidBrush(BackdropColor)) g.FillPath(b, p);
                }
            }
            float Ang(double t) => (float)(180 * t - 180);   // GDI+ degrees, clockwise from 3 o'clock
            double[] gaps = { 0.16, 0.36, 0.56, 0.74, 0.88 };
            const int n = 60;
            for (var i = 0; i < n; i++)
            {
                double t0 = i / (double)n, t1 = (i + 1) / (double)n, tm = (t0 + t1) / 2;
                if (gaps.Any(q => Math.Abs(tm - q) < 0.02)) continue;
                var w = 1.6f + 3.4f * (float)Math.Pow(tm, 1.35);
                using (var p = new GraphicsPath())
                {
                    var a0 = Ang(t0);
                    var sweep = Math.Max(0.1f, Ang(t1) - a0 - 0.6f);
                    p.AddArc(c.X - R, c.Y - R, R * 2, R * 2, a0, sweep);
                    var ri = R - w;
                    p.AddArc(c.X - ri, c.Y - ri, ri * 2, ri * 2, a0 + sweep, -sweep);
                    p.CloseFigure();
                    var col = tm <= x + 0.002 ? BoostColor(tm) : A(MeterInk, MeterOnLight ? 0.2 : 0.24);
                    using (var b = new SolidBrush(col)) g.FillPath(b, p);
                }
            }
            if (GaugeLabels && !string.IsNullOrEmpty(name))
            {
                // what the dial reads: faint, under the arc and behind the needle
                // Drawn as an outline, in the strip's own units, so it is the same size against the dial on every
                // display. As text it was 4 points, and points follow the display's scaling on top of the strip's own
                // zoom: 5.3 units at 100% but 8 at 150% (too big); as 4-unit text it was too small to read. 5.6 sits
                // between, close to the Mac's.
                using (var path = new GraphicsPath())
                using (var family = new FontFamily("Segoe UI"))
                using (var b = new SolidBrush(A(MeterInk, MeterOnLight ? 0.2 : 0.24)))
                using (var fmt = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Far })
                {
                    path.AddString(name.Length > 3 ? name.Substring(0, 3) : name, family, (int)FontStyle.Bold, 5.6f, new RectangleF(c.X - R, c.Y - 13, R * 2, 11.5f), fmt);   // midway between the arc and the needle's hub
                    g.FillPath(b, path);
                }
            }
            var ang = Ang(x) * Math.PI / 180;
            var len = R - 1.5f;
            var tip = new PointF(c.X + (float)Math.Cos(ang) * len, c.Y + (float)Math.Sin(ang) * len);
            var side = new PointF(-(float)Math.Sin(ang) * 1.1f, (float)Math.Cos(ang) * 1.1f);
            using (var b = new SolidBrush(MeterInk))
            {
                g.FillPolygon(b, new[] { new PointF(c.X + side.X, c.Y + side.Y), tip, new PointF(c.X - side.X, c.Y - side.Y) });
                g.FillEllipse(b, c.X - 1.8f, c.Y - 1.8f, 3.6f, 3.6f);
            }
        }

        // ---- memory ----
        /// Green / yellow / red by load, deepened on a light background.
        public Color PressureColor(int level, bool onLight)
        {
            if (level >= 4) return onLight ? Color.FromArgb(204, 31, 36) : Color.FromArgb(250, 66, 61);
            if (level >= 2) return onLight ? Color.FromArgb(199, 143, 5) : Color.FromArgb(252, 204, 41);
            return onLight ? Color.FromArgb(31, 148, 56) : Color.FromArgb(84, 219, 102);
        }
        public static readonly Color CommitColor = Color.FromArgb(184, 133, 250);

        public static readonly Color GpuColor = Color.FromArgb(250, 179, 41), GpuMemoryColor = Color.FromArgb(92, 201, 166);

        void DrawMemoryChart(Graphics g, RectangleF r) =>
            DrawHistoryChart(g, r, Memory, PressureColor(MemoryPressure, MeterOnLight), MemoryCommit,
                             MeterOnLight ? Color.FromArgb(115, 64, 204) : CommitColor, 0.5);

        /// A scrolling chart of the last half minute (0…1, oldest first) with a slim strip beside it, like the CPU's
        /// spectrum analyzer in width so the plates match. Shared by the GPU and memory meters.
        void DrawHistoryChart(Graphics g, RectangleF r, double[] series, Color fill, double stripValue, Color commitInk, double areaAlpha)
        {
            var gr = new RectangleF(r.X, 3, r.Width, r.Height - 6);
            if (CpuBackdrop != 0)
                using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            var cn = Math.Max(CpuCores.Length, Environment.ProcessorCount);
            var stripW = Math.Max(2, CpuBarPitch(cn) - 1);
            var strip = new RectangleF(gr.Right - 1.5f - stripW, gr.Y, stripW, gr.Height);
            var chart = new RectangleF(gr.X + 0.5f, gr.Y, strip.X - 1 - (gr.X + 0.5f), gr.Height);
            using (var slot = new SolidBrush(A(MeterInk, 0.14))) { g.FillRectangle(slot, chart); g.FillRectangle(slot, strip); }
            const int count = 30;
            var vals = series.Skip(Math.Max(0, series.Length - count)).ToList();
            while (vals.Count < count) vals.Insert(0, vals.Count > 0 ? vals[0] : 0);
            var step = chart.Width / (count - 1);
            var pts = vals.Select((v, i) => new PointF(chart.X + i * step, chart.Bottom - 0.5f - (chart.Height - 1) * (float)Math.Min(1, Math.Max(0, v)))).ToArray();
            var oldClip = g.Clip;
            g.SetClip(chart);
            using (var path = new GraphicsPath())
            {
                path.AddLine(chart.X, chart.Bottom, pts[0].X, pts[0].Y);
                path.AddLines(pts);
                path.AddLine(pts[pts.Length - 1].X, pts[pts.Length - 1].Y, chart.Right, chart.Bottom);
                path.CloseFigure();
                using (var b = new SolidBrush(A(fill, areaAlpha))) g.FillPath(b, path);
            }
            using (var pen = new Pen(fill, 1f) { LineJoin = LineJoin.Round }) g.DrawLines(pen, pts);
            g.Clip = oldClip;
            var m = (float)Math.Min(1, Math.Max(0, stripValue));
            if (m > 0) using (var b = new SolidBrush(commitInk)) g.FillRectangle(b, strip.X, strip.Bottom - Math.Max(1, strip.Height * m), strip.Width, Math.Max(1, strip.Height * m));
        }

        /// One slim bar in the boost colours (the GPU's single-bar style), the same size as the memory meter's.
        /// The network as one slim bar: a black line across the middle, upload growing up from it and download down,
        /// each on a logarithmic scale from 1 KB/s (nothing) to 1 GB/s (the full half).
        void DrawNetworkBar(Graphics g, RectangleF r, double up, double down)
        {
            var gr = new RectangleF(r.X + 0.5f, 3, r.Width - 1, r.Height - 6);
            if (CpuBackdrop != 0)
                using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            using (var slot = new SolidBrush(A(MeterInk, 0.14))) g.FillRectangle(slot, gr);
            float Level(double v) => (float)Math.Min(1, Math.Max(0, Math.Log10(Math.Max(v, 1000) / 1000) / 6));
            var mid = gr.Y + gr.Height / 2;     // y grows downward here: upload goes above mid, download below
            var half = gr.Height / 2 - 0.5f;
            var lu = Level(up); var ld = Level(down);
            if (lu > 0)
            {
                var bh = Math.Max(1, half * lu);
                using (var b = new SolidBrush(PlateTrace(UpColor))) g.FillRectangle(b, gr.X, mid - 0.5f - bh, gr.Width, bh);
            }
            if (ld > 0)
                using (var b = new SolidBrush(PlateTrace(DownColor))) g.FillRectangle(b, gr.X, mid + 0.5f, gr.Width, Math.Max(1, half * ld));
            using (var b = new SolidBrush(Color.Black)) g.FillRectangle(b, gr.X, mid - 0.5f, gr.Width, 1);
            DrawNoInternet(g, gr);
        }

        void DrawSingleBar(Graphics g, RectangleF r, double value, Color? color)
        {
            var gr = new RectangleF(r.X + 0.5f, 3, r.Width - 1, r.Height - 6);
            if (CpuBackdrop != 0)
                using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            using (var slot = new SolidBrush(A(MeterInk, 0.14))) g.FillRectangle(slot, gr);
            var v = Math.Min(1, Math.Max(0, value));
            var hgt = Math.Max(1, gr.Height * (float)v);
            using (var b = new SolidBrush(color ?? BoostColor(v))) g.FillRectangle(b, gr.X, gr.Bottom - hgt, gr.Width, hgt);
        }

        void DrawMemoryBar(Graphics g, RectangleF r)
        {
            var gr = new RectangleF(r.X + 0.5f, 3, r.Width - 1, r.Height - 6);
            if (CpuBackdrop != 0)
                using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            using (var slot = new SolidBrush(A(MeterInk, 0.14))) g.FillRectangle(slot, gr);
            var v = (float)Math.Min(1, Math.Max(0, Memory.Length > 0 ? Memory[Memory.Length - 1] : 0));
            var hgt = Math.Max(1, gr.Height * v);
            using (var b = new SolidBrush(MemBarColor ?? PressureColor(MemoryPressure, MeterOnLight))) g.FillRectangle(b, gr.X, gr.Bottom - hgt, gr.Width, hgt);
        }

        // ---- temperature ----
        void DrawThermal(Graphics g, RectangleF r, Color ink)
        {
            // the label colour up to 70 °C-ish, then warming through amber to red
            var color = ThermalHeat <= 0 ? ink : HeatColor(0.45 + 0.55 * Math.Min(1, ThermalHeat));
            var t = r;
            if (ThermalSpark.Length > 0)
            {
                var s = new RectangleF(r.X, 4, SparkWidth, r.Height - 8);
                using (var b = new SolidBrush(A(ink, 0.12))) FillRound(g, b, RectangleF.Inflate(s, 1, 1), 2);
                var vals = ThermalSpark.Skip(Math.Max(0, ThermalSpark.Length - 30)).ToArray();
                if (vals.Length > 1)
                {
                    var step = s.Width / (vals.Length - 1);
                    var pts = vals.Select((v, i) => new PointF(s.X + i * step, s.Bottom - s.Height * (float)Math.Min(1, Math.Max(0, v)))).ToArray();
                    using (var pen = new Pen(color, 1f) { LineJoin = LineJoin.Round }) g.DrawLines(pen, pts);
                }
                t = new RectangleF(r.X + SparkWidth + 3, r.Y, r.Width - SparkWidth - 3, r.Height);
            }
            const float mid = BandHeight / 2;
            using (var b = new SolidBrush(color))
                g.DrawString(ThermalTop, TextFont, b, t.X + (t.Width - Measure(ThermalTop, TextFont)) / 2, mid - TextFont.GetHeight() + 0.4f, Typo);
            using (var b = new SolidBrush(A(ink, 0.85)))
                g.DrawString(ThermalBottom, SmallHeavy, b, t.X + (t.Width - Measure(ThermalBottom, SmallHeavy)) / 2, mid + 1.2f, Typo);
        }

        /// The boost colours against the taskbar itself (the readout has no plate).
        Color HeatColor(double x)
        {
            var keep = CpuBackdrop; CpuBackdrop = 0;
            try { return BoostColor(x); } finally { CpuBackdrop = keep; }
        }

        // ---- weather ----
        /// The colour an urgent rung tints the tile, chosen to read on a light or a dark taskbar.
        Color? WeatherColor(WeatherTint t)
        {
            switch (t)
            {
                case WeatherTint.Red: return LightBar ? Color.FromArgb(209, 20, 26) : Color.FromArgb(255, 84, 77);
                case WeatherTint.Yellow: return LightBar ? Color.FromArgb(184, 120, 0) : Color.FromArgb(255, 214, 51);
                case WeatherTint.Amber: return LightBar ? Color.FromArgb(204, 92, 0) : Color.FromArgb(255, 158, 51);
                case WeatherTint.Blue: return LightBar ? Color.FromArgb(13, 97, 217) : Color.FromArgb(115, 191, 255);
                default: return null;
            }
        }

        /// The glyph, tinted like the text; the reading beside it; a dot at the glyph's shoulder when more is going on.
        /// ClipBridge's paperclip (the beta's tray icon): green while a copy from another machine is ready to paste, dim with
        /// no machine linked, struck through while paused, and during a transfer the bar filling inside the icon.
        /// The paperclip standing upright, as on the Mac: drawn on a 24-point grid into an 18-point box whose 5 points of
        /// air on the left are left out, so the ink starts at the piece's left edge. It rests white while another machine
        /// is linked by the network, blue when the only links are Bluetooth, dim with none, green while a copy from
        /// another machine is ready to paste. With progress in the bar on, a transfer's bar sits to its right, filling
        /// left to right, with the speed under it.
        ///
        /// December 2026: the first of these shows. Paused: dim, with the slash. The last copy didn't go across: an
        /// amber "!" in the clip's place. A transfer: the dim clip fills from the bottom, green for one coming here and
        /// the bar's ink for one going out. A copy ready to paste: the heavy green clip. Then the link, as before.
        void DrawClip(Graphics g, RectangleF r, Color ink)
        {
            var dim = Color.FromArgb((int)(ink.A * 0.45), ink);
            float top = (BandHeight - 18) / 2f;
            bool paused = ClipState == "paused", missed = !paused && ClipMissed;
            bool filling = !paused && !missed && ClipFill.HasValue, heavy = !paused && !missed && !filling && ClipGlow;
            var color = paused || filling || ClipState != "ready" ? dim
                : ClipLink == "bluetooth" ? Color.FromArgb(62, 194, 255) : ink;
            var st = g.Save();
            g.TranslateTransform(r.X - 5, top);
            g.ScaleTransform(18f / 24f, 18f / 24f);
            if (missed) global::ClipBridge.ClipArt.Bang(g, global::ClipBridge.ClipArt.Amber(LightBar));
            else if (!heavy) global::ClipBridge.ClipArt.Wire(g, color);
            g.Restore(st);
            if (filling) DrawHeavyClip(g, r.X - 5, top, ClipFillDirection == "send" ? ink : global::ClipBridge.ClipArt.Green(LightBar), ClipFill.Value);
            else if (heavy) DrawHeavyClip(g, r.X - 5, top, global::ClipBridge.ClipArt.Green(LightBar), 1);
            if (ClipState == "paused")
                using (var pen = new Pen(Color.FromArgb(255, 59, 48), 1.6f))
                    g.DrawLine(pen, r.X - 1, (BandHeight - 18) / 2f + 16, r.X + 9, (BandHeight - 18) / 2f + 2);
            if (!ClipBar.HasValue) return;
            var bad = ClipFailed;
            // the bar in the upper half, the speed under it
            var f = new RectangleF(r.X + 8 + ClipBarGap, BandHeight / 2f - 7, ClipBarWidth, 6);
            using (var pen = new Pen(bad ? Color.FromArgb(255, 59, 48) : Color.FromArgb((int)(ink.A * 0.6), ink), 1))
            using (var frame = RoundRect(new RectangleF(f.X + 0.5f, f.Y + 0.5f, f.Width - 1, f.Height - 1), 2)) g.DrawPath(pen, frame);
            var w = (f.Width - 3) * (float)Math.Max(0, Math.Min(1, ClipBar.Value));
            if (w >= 1)
                using (var b = new SolidBrush(bad ? Color.FromArgb(255, 59, 48) : Color.FromArgb(0, 120, 215))) FillRound(g, b, new RectangleF(f.X + 1.5f, f.Y + 1.5f, w, f.Height - 3), 1);
            var speed = ClipRateText(ClipRate);
            using (var b = new SolidBrush(bad ? Color.FromArgb(255, 59, 48) : Color.FromArgb((int)(ink.A * 0.85), ink)))
            {
                var sz = g.MeasureString(speed, ClipSpeedFont, PointF.Empty, Typo);
                g.DrawString(speed, ClipSpeedFont, b, f.X + (f.Width - sz.Width) / 2, BandHeight / 2f, Typo);
            }
        }

        /// The heavy clip (ClipArt.Heavy) is drawn on a bitmap of its own, since its inner loop is see-through, and
        /// kept until its colour, size, fill or place between two pixels changes. (x, y) is the clip's 18-point box.
        Bitmap heavyClip; string heavyClipKey = "";
        void DrawHeavyClip(Graphics g, float x, float y, Color c, double fraction)
        {
            float[] m;
            using (var t = g.Transform) m = t.Elements;          // the strip's zoom, and where it starts, in pixels
            float zoom = m[0] > 0 ? m[0] : 1;
            float px = x * zoom + m[4], py = y * (m[3] > 0 ? m[3] : zoom) + m[5];
            int ix = (int)Math.Floor(px), iy = (int)Math.Floor(py);
            int qx = (int)((px - ix) * 8), qy = (int)((py - iy) * 8);          // where it sits between two pixels, in eighths
            float unit = zoom * 18f / 24f;                       // pixels per grid unit
            int size = (int)Math.Ceiling(18 * zoom) + 2;
            int rows = (int)Math.Round(Math.Max(0, Math.Min(1, fraction)) * 18.55 * unit);   // the fill, in whole pixel rows
            var key = c.ToArgb() + "|" + zoom + "|" + qx + "|" + qy + "|" + rows;
            if (heavyClip == null || key != heavyClipKey)
            {
                heavyClip?.Dispose();
                heavyClip = global::ClipBridge.ClipArt.Heavy(size, size, unit, qx / 8f, qy / 8f, c, fraction >= 1 ? 1 : rows / (18.55 * unit));
                heavyClipKey = key;
            }
            var st = g.Save();
            g.ResetTransform();
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.DrawImage(heavyClip, new Rectangle(ix, iy, size, size));
            g.Restore(st);
        }

        static readonly Font ClipSpeedFont = new Font("Segoe UI Semibold", 8f, GraphicsUnit.Pixel);

        /// A transfer's speed, short: "640 kB/s", "12.4 MB/s".
        public static string ClipRateText(double bytesPerSecond)
        {
            var v = Math.Max(0, bytesPerSecond);
            if (v >= 1000000) return (v / 1000000).ToString(v >= 100000000 ? "0" : "0.0", System.Globalization.CultureInfo.InvariantCulture) + " MB/s";
            return (v / 1000).ToString("0", System.Globalization.CultureInfo.InvariantCulture) + " kB/s";
        }

        void DrawWeather(Graphics g, RectangleF r, Color ink)
        {
            var color = A(WeatherColor(WeatherTint) ?? ink, WeatherDim ? 0.45 : 1);
            var gx = r.X + WeatherGlyphWidth / 2;
            WeatherGlyphs.Draw(g, WeatherGlyph, gx, BandHeight / 2, color);
            if (WeatherDot) using (var b = new SolidBrush(Palette.SystemOrange)) g.FillEllipse(b, r.X + WeatherGlyphWidth - 4, BandHeight / 2 - 8, 4, 4);
            using (var b = new SolidBrush(color))
                g.DrawString(WeatherText, WeatherFont, b, r.X + WeatherGlyphWidth + 2, (BandHeight - WeatherFont.GetHeight()) / 2 - 0.2f, Typo);
        }

        // ---- alerts ----
        void DrawAlertBadge(Graphics g, RectangleF r)
        {
            const float d = 9;
            var c = new RectangleF(r.X + (r.Width - d) / 2, r.Y + (r.Height - d) / 2, d, d);
            using (var b = new SolidBrush(Color.FromArgb(255, 59, 48))) g.FillEllipse(b, c);
            using (var w = new SolidBrush(Color.White))
            {
                g.FillRectangle(w, c.X + d / 2 - 0.65f, c.Y + 1.8f, 1.3f, 3.6f);
                g.FillEllipse(w, c.X + d / 2 - 0.75f, c.Y + 6.0f, 1.5f, 1.5f);
            }
        }

        void DrawCpuBars(Graphics g, RectangleF r)
        {
            var cores = CpuCores.Length == 0 ? new[] { Cpu } : CpuCores;
            var pitch = CpuBarPitch(cores.Length);
            var gr = new RectangleF(r.X, 3, r.Width, r.Height - 6);
            if (CpuBackdrop != 0)
                using (var b = new SolidBrush(BackdropColor)) FillRound(g, b, RectangleF.Inflate(gr, 1.5f, 1.5f), 3);
            var old = g.SmoothingMode; g.SmoothingMode = SmoothingMode.None;
            using (var slotB = new SolidBrush(A(MeterInk, 0.14)))
            using (var peakB = new SolidBrush(A(MeterInk, 0.9)))
                for (var i = 0; i < cores.Length; i++)
                {
                    var v = cores[i];
                    var slot = new RectangleF(gr.X + i * pitch + 0.5f, gr.Y, pitch - 1, gr.Height);
                    g.FillRectangle(slotB, slot);
                    var hgt = Math.Max(1, slot.Height * (float)Math.Min(1, Math.Max(0, v)));
                    using (var b = new SolidBrush(BoostColor(v))) g.FillRectangle(b, slot.X, slot.Bottom - hgt, slot.Width, hgt);
                    if (i < CpuPeaks.Length && CpuPeaks[i] > v + 0.03)
                    {
                        var py = slot.Bottom - slot.Height * (float)Math.Min(1, CpuPeaks[i]);
                        g.FillRectangle(peakB, slot.X, Math.Max(slot.Y, py), slot.Width, 1);
                    }
                }
            g.SmoothingMode = old;
        }

        void DrawVerticalLabel(Graphics g, string text, RectangleF r, Color color)
        {
            var step = Math.Min(7f, (r.Height - 1) / Math.Max(text.Length, 1));
            var top = r.Y + r.Height / 2 - step * (text.Length - 1) / 2;
            using (var b = new SolidBrush(A(color, 0.92)))
                for (var i = 0; i < text.Length; i++)
                {
                    var s = text[i].ToString();
                    var sz = g.MeasureString(s, LabelFont, 100, Typo);
                    g.DrawString(s, LabelFont, b, r.X + (r.Width - sz.Width) / 2, top + i * step - sz.Height / 2, Typo);
                }
        }

        // ---- disks ----
        void DrawDisks(Graphics g, Color ink)
        {
            for (var i = 0; i < Math.Min(ledRects.Count, Leds.Count); i++)
            {
                var led = Leds[i]; var r = ledRects[i].Rect;
                DrawDomedLed(g, r, led.Color, LitKeys.Contains(ledRects[i].Key));
            }
        }

        static Color Mix(Color a, Color b, double f, int alpha = 255) =>
            Color.FromArgb(alpha, (int)(a.R + (b.R - a.R) * f), (int)(a.G + (b.G - a.G) * f), (int)(a.B + (b.B - a.B) * f));

        /// A domed LED: lit, it's a bright lens with a hot spot and a wider glow; dark,
        /// a dim glassy dome with a small highlight.
        void DrawDomedLed(Graphics g, RectangleF r, Color color, bool on)
        {
            if (on)
            {
                using (var b = new SolidBrush(Color.FromArgb(38, color))) g.FillEllipse(b, RectangleF.Inflate(r, 3.2f, 3.2f));
                using (var b = new SolidBrush(Color.FromArgb(70, color))) g.FillEllipse(b, RectangleF.Inflate(r, 2.2f, 2.2f));
                using (var b = new SolidBrush(Color.FromArgb(120, color))) g.FillEllipse(b, RectangleF.Inflate(r, 1.1f, 1.1f));
            }
            using (var path = new GraphicsPath())
            {
                path.AddEllipse(r);
                using (var pg = new PathGradientBrush(path))
                {
                    pg.CenterPoint = new PointF(r.X + r.Width * 0.35f, r.Y + r.Height * 0.31f);      // the light comes from the upper left
                    var edge = on ? Mix(color, Color.Black, 0.3) : Mix(color, Color.Black, 0.85, 230);
                    var mid = on ? color : Mix(color, Color.Black, 0.68, 217);
                    var hot = on ? Mix(color, Color.White, 0.85) : Mix(color, Color.Black, 0.45, 217);
                    pg.InterpolationColors = new ColorBlend { Colors = new[] { edge, mid, hot }, Positions = new[] { 0f, 0.42f, 1f } };
                    g.FillEllipse(pg, r);
                }
            }
            using (var p = new Pen(Color.FromArgb(on ? 64 : 115, 0, 0, 0), 0.5f)) g.DrawEllipse(p, r);
            using (var b = new SolidBrush(Color.FromArgb(on ? 204 : 102, 255, 255, 255)))
                g.FillEllipse(b, r.X + r.Width * 0.22f, r.Y + r.Height * 0.2f, r.Width * 0.3f, r.Height * 0.2f);
        }

        // ---- eyes ----
        void DrawEyes(Graphics g)
        {
            var patched = Pirate && EyeRects.Count > 1 ? 0 : -1;
            var face = Face ?? new EyeFace();
            var pr = PupilRadius * face.PupilScale;
            for (var i = 0; i < EyeRects.Count; i++)
            {
                if (i == patched) continue;
                var r0 = EyeRects[i];
                var r = new RectangleF(r0.X, r0.Y - Math.Min(face.Lift, r0.Y), r0.Width, r0.Height);
                var er = RectangleF.Inflate(r, -0.5f, -0.5f);
                using (var eye = new GraphicsPath())
                {
                    eye.AddEllipse(er);
                    if (face.Smile && !EyesClosed)
                    {
                        // happy: closed, arched eyes
                        using (var lg = new LinearGradientBrush(new RectangleF(er.X, er.Y - 0.5f, er.Width, er.Height + 1), Color.White, Color.FromArgb(219, 219, 219), 90f))
                            g.FillPath(lg, eye);
                        var my = r.Y + r.Height / 2;
                        using (var pen = new Pen(Color.Black, Math.Max(1.4f, r.Width * 0.13f)) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                            g.DrawBezier(pen, r.X + 2, my + r.Height * 0.08f, r.X + r.Width * 0.3f, my - r.Height * 0.3f,
                                         r.Right - r.Width * 0.3f, my - r.Height * 0.3f, r.Right - 2, my + r.Height * 0.08f);
                    }
                    else if (EyesClosed)
                    {
                        using (var b = new SolidBrush(Color.FromArgb(217, 217, 217))) g.FillPath(b, eye);
                        using (var lid = new Pen(Color.Black, 1.2f))
                            g.DrawBezier(lid, r.X + 1.5f, r.Y + r.Height / 2, r.X + r.Width * 0.3f, r.Y + r.Height / 2 + r.Height * 0.18f,
                                         r.Right - r.Width * 0.3f, r.Y + r.Height / 2 + r.Height * 0.18f, r.Right - 1.5f, r.Y + r.Height / 2);
                    }
                    else
                    {
                        var top = Bloodshot ? Color.FromArgb(255, 242, 240) : Color.White;
                        var bottom = Bloodshot ? Color.FromArgb(250, 184, 184) : Color.FromArgb(209, 209, 209);
                        using (var lg = new LinearGradientBrush(new RectangleF(er.X, er.Y - 0.5f, er.Width, er.Height + 1), top, bottom, 90f))
                            g.FillPath(lg, eye);
                        if (Bloodshot) DrawVeins(g, r, eye, i);
                        void Pupil(PointF c, float squash = 1)
                        {
                            if (face.Symbol == 1)
                            {
                                // a heart
                                var s = pr * 1.25f;
                                using (var h = new GraphicsPath())
                                {
                                    h.AddBezier(c.X, c.Y + s, c.X - s * 0.5f, c.Y + s * 0.55f, c.X - s, c.Y + s * 0.15f, c.X - s, c.Y - s * 0.25f);
                                    h.AddBezier(c.X - s, c.Y - s * 0.25f, c.X - s, c.Y - s * 0.95f, c.X - s * 0.15f, c.Y - s * 0.95f, c.X, c.Y - s * 0.45f);
                                    h.AddBezier(c.X, c.Y - s * 0.45f, c.X + s * 0.15f, c.Y - s * 0.95f, c.X + s, c.Y - s * 0.95f, c.X + s, c.Y - s * 0.25f);
                                    h.AddBezier(c.X + s, c.Y - s * 0.25f, c.X + s, c.Y + s * 0.15f, c.X + s * 0.5f, c.Y + s * 0.55f, c.X, c.Y + s);
                                    using (var b = new SolidBrush(Color.FromArgb(237, 28, 61))) g.FillPath(b, h);
                                }
                                return;
                            }
                            if (face.Symbol == 2)
                            {
                                using (var f = new Font("Segoe UI", pr * 3.0f, FontStyle.Bold, GraphicsUnit.Pixel))
                                using (var b = new SolidBrush(Color.FromArgb(26, 140, 41)))
                                using (var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
                                    g.DrawString("$", f, b, new RectangleF(c.X - pr * 3, c.Y - pr * 3, pr * 6, pr * 6), sf);
                                return;
                            }
                            var w = pr * 2 * squash;
                            using (var b = new SolidBrush(Color.Black)) g.FillEllipse(b, c.X - w / 2, c.Y - pr, w, pr * 2);
                            var gl = Math.Max(pr * 0.35f, 0.8f);
                            using (var b = new SolidBrush(Color.FromArgb((int)(230 * squash), 255, 255, 255)))
                                g.FillEllipse(b, c.X - pr * 0.45f * squash, c.Y - pr * 0.15f - gl, gl * squash, gl);
                        }
                        if (WheelAngle.HasValue)
                        {
                            var state = g.Save();
                            g.SetClip(eye);
                            var span = EyesRect.Width / 2 + 1;
                            for (var k = 0; k < 4; k++)
                            {
                                var a = WheelAngle.Value + k * Math.PI / 2;
                                var depth = Math.Cos(a);
                                if (depth <= 0) continue;
                                var x = EyesRect.X + EyesRect.Width / 2 + span * (float)Math.Sin(a);
                                Pupil(new PointF(x, r.Y + r.Height / 2 + pr * 0.15f), (float)Math.Max(0.35, depth));
                            }
                            g.Restore(state);
                        }
                        else
                        {
                            var off = i < PupilOffsets.Length ? PupilOffsets[i] : PointF.Empty;
                            if (face.Symbol != 0) off = PointF.Empty;
                            Pupil(new PointF(r.X + r.Width / 2 + off.X, r.Y + r.Height / 2 + off.Y));
                        }
                        // lids: the upper one can slant (toward the middle when angry, toward the outside when sad);
                        // a one-eye squint (skeptical) closes this eye's lids further
                        var sq = EyeRects.Count > 1 ? (i == 0 ? face.SquintL : face.SquintR) : Math.Max(face.SquintL, face.SquintR);
                        var lt = Math.Max(face.LidTop, sq * 0.62f); var lb = Math.Max(face.LidBottom, sq * 0.42f);
                        if (lt > 0.01f || lb > 0.01f)
                        {
                            var st = g.Save();
                            g.SetClip(eye);
                            var lidFill = Bloodshot ? Color.FromArgb(189, 189, 189) : Color.FromArgb(199, 199, 199);
                            if (lt > 0.01f)
                            {
                                var innerIsRight = EyeRects.Count > 1 ? i == 0 : true;
                                var slant = EyeRects.Count > 1 ? face.Slant : 0;
                                float inner = Math.Max(0, lt + slant), outer = Math.Max(0, lt - slant * 0.6f);
                                var yL = r.Y + r.Height * (innerIsRight ? outer : inner);
                                var yR = r.Y + r.Height * (innerIsRight ? inner : outer);
                                using (var lid = new GraphicsPath())
                                {
                                    lid.AddPolygon(new[] { new PointF(r.X - 1, r.Y - 1), new PointF(r.Right + 1, r.Y - 1), new PointF(r.Right + 1, yR), new PointF(r.X - 1, yL) });
                                    using (var b = new SolidBrush(lidFill)) g.FillPath(b, lid);
                                }
                                using (var pen = new Pen(Color.Black, Math.Abs(slant) > 0.05f ? 1.5f : 1f)) g.DrawLine(pen, r.X - 1, yL, r.Right + 1, yR);
                            }
                            if (lb > 0.01f)
                            {
                                var y = r.Bottom - r.Height * lb;
                                using (var b = new SolidBrush(lidFill)) g.FillRectangle(b, r.X - 1, y, r.Width + 2, r.Bottom - y + 1);
                                using (var pen = new Pen(Color.Black, 1f)) g.DrawLine(pen, r.X - 1, y, r.Right + 1, y);
                            }
                            g.Restore(st);
                        }
                    }
                    var rim = Bloodshot && !EyesClosed ? Color.FromArgb(153, 13, 20) : Color.FromArgb(217, 0, 0, 0);
                    using (var p = new Pen(rim, 1f)) g.DrawPath(p, eye);
                }
            }
            if (face.Sweat >= 0 && EyeRects.Count > 0)
            {
                // a sweat drop sliding down beside the eye
                var r = EyeRects[EyeRects.Count - 1];
                var w = Math.Max(2.6f, r.Width * 0.26f); var hgt = w * 1.5f;
                var x = r.Right - w * 0.55f; var y = r.Y - hgt * 0.4f + face.Sweat * r.Height * 0.45f;
                using (var d = new GraphicsPath())
                {
                    d.AddBezier(x + w / 2, y, x + w * 1.25f, y + hgt * 0.65f, x + w, y + hgt, x + w / 2, y + hgt);
                    d.AddBezier(x + w / 2, y + hgt, x, y + hgt, x - w * 0.25f, y + hgt * 0.65f, x + w / 2, y);
                    var alpha = (int)(255 * (1 - Math.Max(0, face.Sweat - 0.7f) / 0.3f));
                    using (var b = new SolidBrush(Color.FromArgb(alpha, 89, 184, 255))) g.FillPath(b, d);
                    using (var p = new Pen(Color.FromArgb((int)(alpha * 0.8), 26, 89, 191), 0.5f)) g.DrawPath(p, d);
                }
            }
        }

        /// Eyelashes fanning off each eye's outer corner. They ride on the upper lid: lower with a drooping lid, sweep
        /// down on a blink. Natural is three short ones; fake is five long curled ones on a heavier liner.
        void DrawLashes(Graphics g)
        {
            if (Lashes <= 0) return;
            var fake = Lashes == 2;
            var patched = Pirate && EyeRects.Count > 1 ? 0 : -1;
            var face = Face ?? new EyeFace();
            for (var i = 0; i < EyeRects.Count; i++)
            {
                if (i == patched) continue;
                var r0 = EyeRects[i];
                var r = new RectangleF(r0.X, r0.Y - Math.Min(face.Lift, r0.Y), r0.Width, r0.Height);
                double rx = r.Width / 2 - 0.5, ry = r.Height / 2 - 0.5, cx = r.X + r.Width / 2, cy = r.Y + r.Height / 2;
                var sides = EyeRects.Count > 1 ? new[] { i == 0 ? -1.0 : 1.0 } : new[] { -1.0, 1.0 };
                double sq = EyeRects.Count > 1 ? (i == 0 ? face.SquintL : face.SquintR) : Math.Max(face.SquintL, face.SquintR);
                var top = Math.Max(face.LidTop, sq * 0.62);
                double slant = EyeRects.Count > 1 ? face.Slant : 0;
                var lid = top > 0.01 ? Math.Max(0, top - slant * 0.6) : 0;      // how far the lid is down at the outer corner
                // where the lashes root, in degrees round the rim from the top toward the outer side
                double lo, hi, curl, tilt = 0; var n = fake ? 5 : 3; var liner = fake;
                if (EyesClosed) { lo = 100; hi = 142; curl = -0.4; n = 3; liner = false; }
                else if (face.Smile) { lo = 72; hi = 104; curl = 0.35; n = 3; liner = false; }
                else if (lid > 0.02)
                {
                    var tc = Math.Acos(Math.Max(-0.99, Math.Min(0.99, 1 - 2 * lid))) * 180 / Math.PI;
                    // they stay put until the lid comes down to them, then ride it
                    hi = Math.Max(tc, fake ? 90 : 80); lo = hi - (fake ? 64 : 40); curl = fake ? 0.45 : 0.4; tilt = -30 * lid;
                }
                else { lo = fake ? 26 : 40; hi = fake ? 90 : 80; curl = fake ? 0.45 : 0.4; }
                var length = rx * (fake ? 0.8 : 0.42);
                foreach (var side in sides)
                {
                    PointF Rim(double deg, double k = 1)
                    {
                        var a = deg * Math.PI / 180;
                        return new PointF((float)(cx + side * Math.Sin(a) * rx * k), (float)(cy - Math.Cos(a) * ry * k));
                    }
                    if (liner)
                    {
                        var pts = new PointF[13];
                        for (var s = 0; s <= 12; s++) pts[s] = Rim(lo - 8 + (hi - lo + 12) * s / 12.0, 1.04);
                        using (var pen = new Pen(Ink, (float)Math.Max(1.0, rx * 0.15)) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                            g.DrawLines(pen, pts);
                    }
                    using (var pen = new Pen(Ink, (float)(fake ? Math.Max(0.9, rx * 0.16) : Math.Max(0.7, rx * 0.11))) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                        for (var k = 0; k < n; k++)
                        {
                            var deg = lo + (hi - lo) * k / (n - 1);
                            var root = Rim(deg);
                            var dir = (90 - deg + tilt) * Math.PI / 180;
                            var pts = new PointF[9];
                            pts[0] = root;
                            for (var s = 1; s <= 8; s++)
                            {
                                var t = s / 8.0; var a = dir + curl * t;
                                pts[s] = new PointF((float)(root.X + side * Math.Cos(a) * length * t), (float)(root.Y - Math.Sin(a) * length * t));
                            }
                            g.DrawLines(pen, pts);
                        }
                }
            }
        }

        void DrawEyepatch(Graphics g)
        {
            if (!Pirate || EyeRects.Count < 2) return;
            var r = EyeRects[0]; var other = EyeRects[EyeRects.Count - 1];
            using (var strap = new Pen(Color.Black, Math.Max(1, r.Width * 0.1f)) { StartCap = LineCap.Round, EndCap = LineCap.Round })
            {
                g.DrawLine(strap, r.X - 2, r.Bottom - r.Height * 0.15f, r.X + r.Width / 2, r.Y + r.Height / 2);
                g.DrawBezier(strap, r.X + r.Width / 2, r.Y + r.Height / 2, r.Right + 1, r.Y + 1, other.X + other.Width / 2, other.Y - 1, other.Right + 2, other.Y - 1);
            }
            var patch = RectangleF.Inflate(r, 0.5f, -r.Height * 0.06f);
            using (var lg = new LinearGradientBrush(new RectangleF(patch.X, patch.Y - 0.5f, patch.Width, patch.Height + 1), Color.FromArgb(56, 56, 56), Color.FromArgb(5, 5, 5), 90f))
                g.FillEllipse(lg, patch);
            using (var p = new Pen(Color.FromArgb(153, 140, 140, 140), 0.6f)) g.DrawEllipse(p, patch);
        }

        static void DrawVeins(Graphics g, RectangleF r, GraphicsPath clip, int seed)
        {
            var state = g.Save();
            g.SetClip(clip);
            var angles = seed % 2 == 0 ? new[] { 0.25, 1.9, 3.3, 4.6, 5.6 } : new[] { 0.9, 2.6, 3.9, 5.0, 6.0 };
            var c = new PointF(r.X + r.Width / 2, r.Y + r.Height / 2);
            using (var pen = new Pen(Color.FromArgb(217, 217, 18, 26), 0.6f))
            using (var fork = new Pen(Color.FromArgb(217, 217, 18, 26), 0.45f))
                for (var k = 0; k < angles.Length; k++)
                {
                    var a = angles[k];
                    float cos = (float)Math.Cos(a), sin = (float)Math.Sin(a);
                    var edge = new PointF(c.X + cos * r.Width / 2, c.Y + sin * r.Height / 2);
                    var inner = new PointF(c.X + cos * r.Width * 0.17f, c.Y + sin * r.Height * 0.17f);
                    var wig = (k % 2 == 0 ? 1 : -1) * r.Width * 0.12f;
                    g.DrawBezier(pen, edge,
                        new PointF((edge.X * 2 + inner.X) / 3 - sin * wig, (edge.Y * 2 + inner.Y) / 3 + cos * wig),
                        new PointF((edge.X + inner.X * 2) / 3 + sin * wig, (edge.Y + inner.Y * 2) / 3 - cos * wig), inner);
                    if (k % 2 == 0)
                    {
                        var m = new PointF((edge.X + inner.X) / 2, (edge.Y + inner.Y) / 2);
                        g.DrawLine(fork, m, new PointF(m.X + (float)Math.Cos(a + 0.9) * r.Width * 0.14f, m.Y + (float)Math.Sin(a + 0.9) * r.Height * 0.14f));
                    }
                }
            g.Restore(state);
        }
    }
}
