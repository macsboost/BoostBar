using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Text;

namespace BoostBar
{
    /// `BoostBar.exe --measure-ink <file>`: draws each piece of the strip on its own and writes how much empty space it
    /// leaves inside its column on each side ("air"), then draws two sample strips and writes the space you actually see
    /// between each pair of neighbours. Exit code 1 if a gap strays from StripRenderer.PieceGap (CI checks it).
    static class InkMeasure
    {
        const float Zoom = 4;

        static StripRenderer View(Action<StripRenderer> setup)
        {
            var s = new StripRenderer
            {
                ShowNetwork = false, ShowBattery = false, ShowDisks = false, ShowEyes = false, ShowCPU = false,
                Up = Enumerable.Range(0, 30).Select(i => 2000 + 9000 * Math.Abs(Math.Sin(i * 0.4))).ToArray(),
                Down = Enumerable.Range(0, 30).Select(i => 40000 * Math.Abs(Math.Cos(i * 0.3))).ToArray(),
                UpText = "12 KB/s", DownText = "340 KB/s",
                Battery = new BatteryReading { Watts = -4.4, Direction = BatteryReading.Dir.Discharging, Percent = 70 },
                Leds = new List<StripRenderer.Led> { new StripRenderer.Led { Key = "a", Color = Palette.SystemGreen } },
                CpuCores = Enumerable.Range(0, 10).Select(i => 0.3 + 0.2 * Math.Sin(i)).ToArray(), Cpu = 0.3,
                Gpu = Enumerable.Range(0, 30).Select(i => 0.3 + 0.2 * Math.Sin(i)).ToArray(), GpuLevel = 0.4,
                Memory = Enumerable.Range(0, 30).Select(i => 0.6).ToArray(), MemoryLevel = 0.6,
                ThermalTop = "48°", ThermalBottom = "SYS", WeatherGlyph = WeatherGlyph.Cloud, WeatherText = "54°",
                BoostLevel = 0.3, BoostLabel = "CPU", SantaMode = 2,
            };
            s.CpuPeaks = s.CpuCores;
            setup(s);
            return s;
        }

        /// Ink columns of the strip at 4x on a clear background, and the columns of its pieces (in points).
        static (bool[] cols, List<(Segment seg, RectangleF r)> rects) Ink(StripRenderer s)
        {
            var w = s.Layout();
            var px = (int)Math.Ceiling(w * Zoom);
            var hpx = (int)(StripRenderer.BandHeight * Zoom);
            using (var bmp = new Bitmap(px, hpx, PixelFormat.Format32bppArgb))
            {
                using (var g = Graphics.FromImage(bmp))
                {
                    g.Clear(Color.Transparent);
                    g.ScaleTransform(Zoom, Zoom);
                    s.Draw(g);
                }
                var cols = new bool[px];
                for (var x = 0; x < px; x++)
                    for (var y = 0; y < hpx; y++)
                        if (bmp.GetPixel(x, y).A > 12) { cols[x] = true; break; }
                var rects = s.Order.Select(seg => (seg, r: s.RectOf(seg))).Where(p => !p.r.IsEmpty).OrderBy(p => p.r.Left).ToList();
                return (cols, rects);
            }
        }

        public static int Run(string file)
        {
            var o = new StringBuilder();
            var cases = new (string, Action<StripRenderer>)[]
            {
                ("eyes", s => { s.ShowEyes = true; }),
                ("eyes+santa", s => { s.ShowEyes = true; s.SantaMode = 1; }),
                ("network graph", s => { s.ShowNetwork = true; }),
                ("network slim", s => { s.ShowNetwork = true; s.NetDisplay = 3; }),
                ("network numbers", s => { s.ShowNetwork = true; s.NetDisplay = 2; }),
                ("network graph only", s => { s.ShowNetwork = true; s.NetDisplay = 1; }),
                ("battery", s => { s.ShowBattery = true; }),
                ("disk small", s => { s.ShowDisks = true; s.LedSize = 0; }),
                ("disk medium", s => { s.ShowDisks = true; s.LedSize = 1; }),
                ("disk large", s => { s.ShowDisks = true; s.LedSize = 2; }),
                ("cpu gauge", s => { s.ShowCPU = true; s.CpuStyle = 0; }),
                ("cpu bars", s => { s.ShowCPU = true; s.CpuStyle = 1; }),
                ("cpu bars backdrop", s => { s.ShowCPU = true; s.CpuStyle = 1; s.CpuBackdrop = -0.6; }),
                ("cpu gauge backdrop", s => { s.ShowCPU = true; s.CpuStyle = 0; s.CpuBackdrop = -0.6; }),
                ("cpu slim", s => { s.ShowCPU = true; s.CpuStyle = 2; }),
                ("gpu chart", s => { s.ShowGPU = true; s.GpuStyle = 0; }),
                ("gpu gauge", s => { s.ShowGPU = true; s.GpuStyle = 1; }),
                ("gpu gauge backdrop", s => { s.ShowGPU = true; s.GpuStyle = 1; s.CpuBackdrop = -0.6; }),
                ("memory chart backdrop", s => { s.ShowMemory = true; s.MemoryStyle = 0; s.CpuBackdrop = -0.6; }),
                ("gpu slim", s => { s.ShowGPU = true; s.GpuStyle = 2; }),
                ("memory chart", s => { s.ShowMemory = true; s.MemoryStyle = 0; }),
                ("memory gauge", s => { s.ShowMemory = true; s.MemoryStyle = 1; }),
                ("memory slim", s => { s.ShowMemory = true; s.MemoryStyle = 2; }),
                ("thermal", s => { s.ShowThermal = true; }),
                ("boost", s => { s.ShowBoost = true; }),
                ("weather cloud", s => { s.ShowWeather = true; }),
                ("weather sun", s => { s.ShowWeather = true; s.WeatherGlyph = WeatherGlyph.Sun; s.WeatherText = "72°"; }),
                ("clipbridge", s => { s.ShowClip = true; }),
                ("clipbridge sending", s => { s.ShowClip = true; s.ClipBar = 0.45; s.ClipRate = 2400000; }),
                ("lights", s => { s.ShowLights = true; }),
                ("lights+snow", s => { s.ShowLights = true; s.ShowSnowSwitch = true; }),
                ("label cpu gauge", s => { s.ShowCPU = true; s.VerticalLabels = true; }),
                ("label memory", s => { s.ShowMemory = true; s.VerticalLabels = true; }),
                ("label weather", s => { s.ShowWeather = true; s.VerticalLabels = true; }),
                ("label disks", s => { s.ShowDisks = true; s.VerticalLabels = true; }),
                ("label thermal", s => { s.ShowThermal = true; s.VerticalLabels = true; }),
                ("label network", s => { s.ShowNetwork = true; s.VerticalLabels = true; }),
                ("label clipbridge", s => { s.ShowClip = true; s.VerticalLabels = true; }),
                ("label battery", s => { s.ShowBattery = true; s.VerticalLabels = true; }),
            };
            o.AppendLine("AIR piece: column start..end, ink start..end, air left / right (points)");
            foreach (var (name, setup) in cases)
            {
                var s = View(setup);
                var (cols, rects) = Ink(s);
                var a = Array.IndexOf(cols, true); var b = Array.LastIndexOf(cols, true);
                if (rects.Count == 0 || a < 0) { o.AppendLine($"AIR {name}: nothing drawn"); continue; }
                // with a stacked label the label's column comes first: the piece's column runs from where the label starts
                float start = rects[0].r.Left - (s.VerticalLabels ? StripRenderer.LabelWidth + 2 : 0), end = rects[0].r.Right;
                float il = a / Zoom, ir = (b + 1) / Zoom;
                o.AppendLine($"AIR {name}: {start:0.00}..{end:0.00} ink {il:0.00}..{ir:0.00} air {il - start:0.00} / {end - ir:0.00}");
            }
            var bars = new[]
            {
                View(s =>
                {
                    s.ShowEyes = true; s.SantaMode = 1; s.ShowNetwork = true; s.ShowBattery = true; s.ShowWeather = true;
                    s.ShowClip = true; s.ShowDisks = true; s.LedSize = 1; s.ShowBoost = true; s.ShowMemory = true; s.MemoryStyle = 2;
                    s.ShowGPU = true; s.GpuStyle = 2; s.ShowLights = true; s.ShowSnowSwitch = true;
                    s.Order = new[] { Segment.Eyes, Segment.Network, Segment.Gpu, Segment.Memory, Segment.Battery, Segment.Weather, Segment.ClipBridge, Segment.Disks, Segment.Boost, Segment.Lights };
                }),
                View(s =>
                {
                    s.VerticalLabels = true; s.ShowNetwork = true; s.ShowCPU = true; s.CpuStyle = 1; s.CpuBackdrop = -0.6; s.ShowDisks = true;
                    s.ShowThermal = true; s.ShowClip = true; s.ShowLights = true; s.ShowWeather = true; s.ShowMemory = true; s.MemoryStyle = 1;
                    s.Order = new[] { Segment.Network, Segment.Disks, Segment.Cpu, Segment.Memory, Segment.Thermal, Segment.ClipBridge, Segment.Weather, Segment.Lights };
                }),
            };
            var failed = false;
            foreach (var bar in bars)
            {
                var (cols, rects) = Ink(bar);
                var gaps = new List<string>();
                for (var i = 0; i + 1 < rects.Count; i++)
                {
                    var p = rects[i]; var n = rects[i + 1];
                    // the label belongs to the piece after it: the boundary is where the label starts
                    var nStart = n.r.Left - (bar.VerticalLabels && n.seg != Segment.Eyes && n.seg != Segment.Lights ? StripRenderer.LabelWidth + 2 : 0);
                    var mid = (int)((p.r.Right + nStart) / 2 * Zoom);
                    int x = mid, y = mid;
                    while (x > 0 && cols[x]) x--;          // land in the empty run first, if the middle is inked
                    while (x > 0 && !cols[x]) x--;
                    y = x + 1;
                    while (y < cols.Length - 1 && !cols[y]) y++;
                    var g = (y - x - 1) / Zoom;
                    gaps.Add($"{p.seg}|{n.seg} {g:0.00}");
                    if (p.seg != Segment.Eyes && Math.Abs(g - StripRenderer.PieceGap) > 0.75) failed = true;
                }
                o.AppendLine("GAPS " + string.Join(", ", gaps));
            }
            o.AppendLine(failed ? "FAIL spacing" : "PASS spacing");
            File.WriteAllText(file, o.ToString());
            return failed ? 1 : 0;
        }
    }
}
