using System.Collections.Generic;
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Threading;
using System.Windows.Forms;

namespace BoostBar
{
    static class Program
    {
        const string MutexName = @"Local\MacsBoost.BoostBar";
        const string ShowSettingsEvent = @"Local\MacsBoost.BoostBar.ShowSettings";

        [STAThread]
        static int Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += (s, e) => Log(e.Exception);
            AppDomain.CurrentDomain.UnhandledException += (s, e) => Log(e.ExceptionObject as Exception);

            // the installer's "install the screensaver pack" (no window, before the single-instance check)
            var inst = Array.IndexOf(args, "--install-savers");     // optional: a local .saverpack (CI checks the one it just built)
            if (inst >= 0) return SaverPack.InstallHeadless(inst + 1 < args.Length && !args[inst + 1].StartsWith("-") ? args[inst + 1] : null);

            var st = Array.IndexOf(args, "--selftest");
            if (st >= 0) return Updater.SelfTest(st + 1 < args.Length ? args[st + 1] : null);

            // ClipBridge's shared test messages (clipbridge/vectors/v1.json) and a loopback sync between two cores
            var cbTest = Array.IndexOf(args, "--clipbridge-selftest");
            if (cbTest >= 0) return ClipBridgeHost.SelfTest(cbTest + 1 < args.Length ? args[cbTest + 1] : null);

            var selftest = Array.IndexOf(args, "--weather-selftest");
            if (selftest >= 0 && selftest + 1 < args.Length) return WeatherSelfTest.Run(args[selftest + 1]);

            var lightsTest = Array.IndexOf(args, "--lights-selftest");
            if (lightsTest >= 0 && lightsTest + 1 < args.Length) return LightsSelfTest.Run(args[lightsTest + 1]);
            var lightsSnap = Array.IndexOf(args, "--snapshot-lights");
            if (lightsSnap >= 0 && lightsSnap + 1 < args.Length) return LightsSelfTest.Snapshot(args[lightsSnap + 1]);

            var ink = Array.IndexOf(args, "--measure-ink");
            if (ink >= 0 && ink + 1 < args.Length) return InkMeasure.Run(args[ink + 1]);

            var snap = Array.IndexOf(args, "--snapshot");
            if (snap >= 0 && snap + 1 < args.Length) return Snapshot(args[snap + 1]);

            var settingsArg = Array.IndexOf(args, "--settings");
            var tab = settingsArg >= 0 && settingsArg + 1 < args.Length ? args[settingsArg + 1] : (settingsArg >= 0 ? "General" : null);

            using (var mutex = new Mutex(true, MutexName, out var first))
            using (var signal = new EventWaitHandle(false, EventResetMode.AutoReset, ShowSettingsEvent))
            {
                if (!first)
                {
                    // already running: ask it to open Settings (used by the screen saver's Settings button)
                    if (tab != null) { Prefs.SetString("pendingSettingsTab", tab); signal.Set(); }
                    return 0;
                }
                var app = new App();
                var ui = SynchronizationContext.Current;
                var waiter = new Thread(() =>
                {
                    while (signal.WaitOne())
                        ui.Post(_ => SettingsForm.ShowShared(Prefs.GetString("pendingSettingsTab", "General")), null);
                }) { IsBackground = true };
                waiter.Start();
                if (tab != null) SettingsForm.ShowShared(tab);
                Application.Run(app);
                GC.KeepAlive(mutex);
            }
            return 0;
        }

        public static string LogDir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BoostBar");

        /// Problems go to %LOCALAPPDATA%\BoostBar\BoostBar.log instead of a crash dialog. At 1 MB the log is renamed to
        /// BoostBar.old.log (replacing the one before), so the two together never pass 2 MB.
        public static void Log(Exception e)
        {
            try
            {
                Directory.CreateDirectory(LogDir);
                var log = Path.Combine(LogDir, "BoostBar.log");
                var info = new FileInfo(log);
                if (info.Exists && info.Length > 1024 * 1024)
                {
                    var old = Path.Combine(LogDir, "BoostBar.old.log");
                    if (File.Exists(old)) File.Delete(old);
                    File.Move(log, old);
                }
                File.AppendAllText(log, DateTime.Now.ToString("s") + "  " + Updater.CurrentVersion + "\r\n" + e + "\r\n\r\n");
            }
            catch { }
        }

        /// CI layout check: renders the strip (fake readings, several looks) and every window to PNGs, then exits.
        static int Snapshot(string dir)
        {
            Directory.CreateDirectory(dir);
            var rnd = new Random(7);
            double[] Wave(double peak) => Enumerable.Range(0, 30).Select(i => Math.Max(0, peak * (0.35 + 0.65 * Math.Sin(i / 3.0) * Math.Sin(i / 7.0 + 1)) * (0.6 + rnd.NextDouble() * 0.4))).ToArray();
            StripRenderer Make(int variant, bool light)
            {
                var s = new StripRenderer
                {
                    LightBar = light, ShowEyes = true, ShowNetwork = true, ShowBattery = true, ShowCPU = true, ShowDisks = true,
                    EyeSize = 2, Up = Wave(42000), Down = Wave(1300000), UpText = "42 KB/s", DownText = "1.3 MB/s",
                    Battery = new BatteryReading { Watts = -8.4, Direction = BatteryReading.Dir.Discharging, Percent = 76 },
                    CpuCores = Enumerable.Range(0, 12).Select(i => 0.08 + 0.85 * Math.Abs(Math.Sin(i * 1.7))).ToArray(),
                    CpuStyle = 1, CpuBackdrop = -0.6, Cpu = 0.47, LedSize = 1,
                    Leds = new[] { new StripRenderer.Led { Key = "a", Color = Palette.SystemGreen }, new StripRenderer.Led { Key = "b", Color = Color.FromArgb(0, 122, 255) } }.ToList(),
                    PupilOffsets = new[] { new PointF(2, 2.5f), new PointF(-1.5f, 3) },
                };
                s.CpuPeaks = s.CpuCores.Select(v => Math.Min(1, v + 0.12)).ToArray();
                s.ShowGPU = true; s.GpuStyle = variant; s.GaugeLabels = variant != 0; s.GpuLevel = 0.55; s.GpuMemory = 0.35;
                s.Gpu = Enumerable.Range(0, 30).Select(i => Math.Max(0, Math.Min(1, 0.3 + 0.25 * Math.Sin(i * 0.5) + 0.1 * variant))).ToArray();
                s.ShowMemory = true; s.MemoryStyle = variant; s.MemoryPressure = new[] { 1, 2, 4 }[variant]; s.MemoryCommit = new[] { 0.25, 0.5, 0.85 }[variant];
                s.Memory = Enumerable.Range(0, 30).Select(i => Math.Min(1, 0.4 + 0.25 * variant + 0.05 * Math.Sin(i * 0.4))).ToArray();
                s.MemoryLevel = s.Memory[29];
                s.ShowBoost = variant == 1; s.BoostLevel = 0.4; s.BoostLabel = "NET";
                // the temperature readout and the weather tile on three rungs of its ladder: plain, lightning (tinted, with a dot), a warning
                s.ShowThermal = true; s.ThermalTop = new[] { "48°", "84°", "99°" }[variant]; s.ThermalBottom = new[] { "SYS", "1.4k rpm", "GPU 71°" }[variant];
                s.ThermalHeat = new[] { 0, 0.47, 0.97 }[variant];
                if (variant == 1) s.ThermalSpark = Enumerable.Range(0, 30).Select(i => 0.5 + 0.3 * Math.Sin(i * 0.3)).ToArray();
                s.ShowWeather = true; s.WeatherGlyph = new[] { light ? WeatherGlyph.CloudSun : WeatherGlyph.CloudMoon, WeatherGlyph.Bolt, WeatherGlyph.Tornado }[variant];
                s.WeatherText = new[] { "72°", "4mi", "TOR" }[variant];
                s.WeatherTint = new[] { WeatherTint.Plain, WeatherTint.Yellow, WeatherTint.Red }[variant]; s.WeatherDot = variant == 1;
                if (variant == 1) s.BackdropTint = Color.FromArgb(31, 107, 255);
                s.AlertBadge = variant == 2;
                if (variant == 2 && !light) { s.CpuStyle = 2; s.GpuBarColor = Color.FromArgb(10, 132, 255); s.MemBarColor = Color.FromArgb(191, 90, 242); }
                s.LitKeys.Add("a");
                s.ShowClip = true; s.ShowLights = true;                 // the paperclip (mid-transfer in the second) and the light switch
                if (variant == 1) { s.ClipBar = 0.45; s.ClipDirection = "recv"; s.ClipRate = 2400000; }
                if (variant == 0) s.ClipLink = "bluetooth";
                if (variant == 2) s.ClipState = "paused";
                if (variant < 2) { s.SantaMode = 1; s.SantaSwing = variant == 1 ? -0.9f : 0; }   // the Santa hat on the eyes: at rest, and with the pom swung over them
                if (variant == 1)
                {
                    s.CpuStyle = 0; s.Bloodshot = true; s.Awake = AwakeState.KeepAwake;
                    s.Battery = new BatteryReading { Watts = 42, Direction = BatteryReading.Dir.Charging, Percent = 51, ExternalConnected = true };
                    s.UpColor = Palette.Resolve("Boost Green", Color.White); s.DownColor = Palette.Resolve("Lime", Color.White);
                    s.NetDisplay = 3; s.BoostLabel = "DWN";     // the network as one slim bar; the boost gauge on download only
                }
                if (variant == 2)
                {
                    s.VerticalLabels = true; s.Pirate = true; s.CpuBackdrop = 0; s.EyesClosed = false; s.NetUnit = Fmt.NetUnit.Mega;
                    s.NetRows = new[]
                    {
                        new StripRenderer.NetRow { Id = "1", Kind = NetLink.LinkKind.Ethernet, Up = Wave(900000), Down = Wave(23000000), UpText = "0.90 MB/s", DownText = "23.4 MB/s" },
                        new StripRenderer.NetRow { Id = "2", Kind = NetLink.LinkKind.WiFi, Up = Wave(3000), Down = Wave(80000), UpText = "0.00 MB/s", DownText = "0.08 MB/s" },
                    }.ToList();
                    s.Battery = new BatteryReading { Direction = BatteryReading.Dir.Idle, Percent = 100, ExternalConnected = true, FullyCharged = true };
                    if (light) s.NetDisplay = 3;   // a slim bar for each connection
                }
                return s;
            }
            foreach (var (name, h, zoom) in new[] { ("win11_100", 48, 1.4f), ("win10_100", 40, 1.4f), ("win11_150", 72, 2.1f) })
                foreach (var light in new[] { false, true })
                    for (var v = 0; v < 3; v++)
                    {
                        var s = Make(v, light);
                        var w = (int)Math.Ceiling(s.Layout() * zoom);
                        using (var strip = StripWindow.RenderBitmap(s, zoom, w, h))
                        using (var bg = new Bitmap(w + 40, h))
                        using (var g = Graphics.FromImage(bg))
                        {
                            g.Clear(light ? Color.FromArgb(238, 238, 238) : Color.FromArgb(32, 32, 32));
                            g.DrawImage(strip, 20, 0, w, h);
                            bg.Save(Path.Combine(dir, $"strip_{name}_{(light ? "light" : "dark")}_{v}.png"), ImageFormat.Png);
                        }
                    }
            // every emotion, large eyes, on a dark and a light taskbar
            for (var lash = 0; lash <= 2; lash++)
            foreach (var light in new[] { false, true })
            {
                var faces = new List<(string, EyeFace)> { ("plain", new EyeFace()) };
                foreach (var e in Emotions.All)
                {
                    var f = EyeFace.Pose(e, 0.7f);
                    faces.Add((Emotions.Key(e), f));
                    if (e == Emotion.Hearts) { var d = f.Clone(); d.Symbol = 2; faces.Add(("dollar", d)); }
                }
                const float zoom = 3f; const int cell = 48 * 3, hh = 66;
                using (var bg = new Bitmap(cell * faces.Count, hh))
                using (var g = Graphics.FromImage(bg))
                {
                    g.Clear(light ? Color.FromArgb(238, 238, 238) : Color.FromArgb(32, 32, 32));
                    for (var k = 0; k < faces.Count; k++)
                    {
                        var s = new StripRenderer { LightBar = light, ShowEyes = true, ShowNetwork = false, ShowBattery = false, ShowCPU = false, ShowDisks = false, EyeSize = 2, Lashes = lash };
                        s.Face = faces[k].Item2;
                        var down = faces[k].Item1 == "sad" || faces[k].Item1 == "sleepy";
                        s.PupilOffsets = new[] { new PointF(1, down ? 2.5f : 0), new PointF(1, down ? 2.5f : 0) };
                        var w = (int)Math.Ceiling(s.Layout() * zoom);
                        using (var strip = StripWindow.RenderBitmap(s, zoom, w, hh)) g.DrawImage(strip, k * cell + (cell - w) / 2, 0, w, hh);
                    }
                    bg.Save(Path.Combine(dir, $"eyes_emotions{(lash == 0 ? "" : lash == 1 ? "_natural" : "_fake")}_{(light ? "light" : "dark")}.png"), ImageFormat.Png);
                }
            }
            // every weather glyph, large, on a dark and a light taskbar
            try
            {
                var glyphs = (WeatherGlyph[])Enum.GetValues(typeof(WeatherGlyph));
                const float gz = 4f; const int cellW = 22;
                using (var bg = new Bitmap((int)(cellW * glyphs.Length * gz), (int)(48 * gz)))
                using (var g = Graphics.FromImage(bg))
                {
                    g.Clear(Color.FromArgb(32, 32, 32));
                    using (var lightHalf = new SolidBrush(Color.FromArgb(238, 238, 238))) g.FillRectangle(lightHalf, 0, bg.Height / 2, bg.Width, bg.Height / 2);
                    g.ScaleTransform(gz, gz);
                    for (var k = 0; k < glyphs.Length; k++)
                    {
                        WeatherGlyphs.Draw(g, glyphs[k], k * cellW + cellW / 2f, 12, Color.FromArgb(240, 255, 255, 255));
                        WeatherGlyphs.Draw(g, glyphs[k], k * cellW + cellW / 2f, 36, Color.FromArgb(235, 20, 20, 20));
                    }
                    bg.Save(Path.Combine(dir, "weather_glyphs.png"), ImageFormat.Png);
                }
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "glyphs_error.txt"), e.ToString()); }
            // what the live services and this PC's sensors answer (reported, not judged: a build machine may have no network or sensors)
            try
            {
                var report = new System.Text.StringBuilder();
                void Try(string name, Func<System.Threading.Tasks.Task<string>> job)
                {
                    try
                    {
                        var t = System.Threading.Tasks.Task.Run(job);
                        report.AppendLine(name + ": " + (t.Wait(25000) ? t.Result : "no answer in 25 s"));
                    }
                    catch (Exception e) { report.AppendLine(name + ": FAILED " + (e.InnerException ?? e).Message); }
                }
                string Describe(WeatherReport r) => new WFormat(WeatherUnits.US).Temp(r.Now.TempC ?? double.NaN) + " " + r.Now.Sky + ", wind " + r.Now.WindMS + " m/s, " + r.Hours.Count + " hours" +
                    (r.Hours.Count > 0 ? " from " + r.Hours[0].Time.ToString("u") + " pop " + r.Hours[0].Pop : "") + ", place " + r.Place + ", rain in " + r.MinutesToRain;
                Try("National Weather Service, Myrtle Beach", async () => Describe(await new NwsProvider().Fetch(33.69, -78.89)));
                Try("National Weather Service alerts", async () => (await NwsProvider.Alerts(33.69, -78.89)).Count + " active");
                Try("Open-Meteo, London", async () => Describe(await new OpenMeteoProvider().Fetch(51.5, -0.12)));
                Try("place search, 29577", async () => { var h = await WeatherGeocoder.Find("29577"); return h.HasValue ? h.Value.Place + " " + h.Value.Lat + ", " + h.Value.Lon : "not found"; });
                Try("place search, Cornelius, NC", async () => { var h = await WeatherGeocoder.Find("Cornelius, NC"); return h.HasValue ? h.Value.Place + " " + h.Value.Lat + ", " + h.Value.Lon : "not found"; });
                var thermal = new ThermalMonitor();
                var wait = DateTime.UtcNow.AddSeconds(15);
                while (!thermal.Searched && DateTime.UtcNow < wait) Thread.Sleep(100);
                report.AppendLine("temperature: searched " + thermal.Searched + ", system " + thermal.Sys + " (" + thermal.Zone + "), GPU " + thermal.Gpu + ", fan " + thermal.FanRpm);
                thermal.Dispose();
                try { using (var w = new System.Device.Location.GeoCoordinateWatcher()) report.AppendLine("location service: " + w.Status + ", permission " + w.Permission); }
                catch (Exception e) { report.AppendLine("location service: FAILED " + e.Message); }
                File.WriteAllText(Path.Combine(dir, "live.txt"), report.ToString());
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "live_error.txt"), e.ToString()); }
            // the weather hover panel: a made-up storm over the real radar for Myrtle Beach (when the network allows)
            try
            {
                var radar = new WeatherRadar();
                var load = radar.RefreshIfNeeded(33.69, -78.89, 420000);
                var until = DateTime.UtcNow.AddSeconds(40);
                while (!load.IsCompleted && DateTime.UtcNow < until) { Application.DoEvents(); Thread.Sleep(50); }
                File.WriteAllText(Path.Combine(dir, "radar.txt"), "radar frames: " + radar.FrameCount + (radar.Failed ? " (failed)" : "") + (load.IsFaulted ? " " + load.Exception : ""));
                using (var hp = new HoverPanel())
                {
                    hp.ShowFor(WeatherCenter.SampleHover(radar), new Rectangle(600, 900, 60, 40), true, 1);
                    Application.DoEvents();
                    using (var bmp = new Bitmap(hp.Width, hp.Height)) { hp.DrawToBitmap(bmp, new Rectangle(0, 0, hp.Width, hp.Height)); bmp.Save(Path.Combine(dir, "weather_hover.png")); }
                    hp.Close();
                }
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "weather_hover_error.txt"), e.ToString()); }
            try
            {
                // ClipBridge's radar sweep, with no machines: the beam and its wake
                var rp = new global::ClipBridge.RadarPainter { Angle = -0.9 };
                using (var bmp = new Bitmap(480, 480))
                using (var g = Graphics.FromImage(bmp))
                {
                    g.Clear(Color.FromArgb(32, 32, 32));
                    g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                    g.ScaleTransform(2, 2);
                    rp.Paint(g, new RectangleF(0, 0, 240, 240));
                    bmp.Save(Path.Combine(dir, "radar_sweep.png"), ImageFormat.Png);
                }
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "radar_sweep_error.txt"), e.ToString()); }
            try { global::ClipBridge.PreviewPainter.Snapshot(dir); } catch (Exception e) { File.WriteAllText(Path.Combine(dir, "preview_error.txt"), e.ToString()); }
            foreach (var zoom in new[] { 1f, 1.5f })       // the pairing screen, at 100% and 150%
                try
                {
                    using (var h = new global::ClipBridge.HoldForm(null, () => { }, () => { }, () => { }, zoom) { Text = "Pair" })
                    {
                        h.Demo(); h.Show(); Application.DoEvents();
                        using (var bmp = new Bitmap(h.Width, h.Height)) { h.DrawToBitmap(bmp, new Rectangle(0, 0, h.Width, h.Height)); bmp.Save(Path.Combine(dir, $"pair_{(int)(zoom * 100)}.png")); }
                        h.Close();
                    }
                }
                catch (Exception e) { File.WriteAllText(Path.Combine(dir, "pair_error.txt"), e.ToString()); }
            try
            {
                using (var u = new UpdatePrompt("1.3.175", "The radar window's right column: the next 24 hours of temperature and rain chance always, and your weather station's live readings in place of Now while it's reporting. The paperclip stands upright on Windows and Linux, like the Mac's."))
                {
                    u.Show(); Application.DoEvents();
                    using (var bmp = new Bitmap(u.Width, u.Height)) { u.DrawToBitmap(bmp, new Rectangle(0, 0, u.Width, u.Height)); bmp.Save(Path.Combine(dir, "update.png")); }
                }
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "update_error.txt"), e.ToString()); }
            try { using (var f = new SettingsForm(true)) f.Snapshot(dir); } catch (Exception e) { File.WriteAllText(Path.Combine(dir, "settings_error.txt"), e.ToString()); }
            try
            {
                using (var a = new AboutForm())
                {
                    a.Show(); Application.DoEvents();
                    using (var bmp = new Bitmap(a.Width, a.Height)) { a.DrawToBitmap(bmp, new Rectangle(0, 0, a.Width, a.Height)); bmp.Save(Path.Combine(dir, "about.png")); }
                }
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "about_error.txt"), e.ToString()); }
            try
            {
                var hp = new HoverPanel();
                var c = new HoverContent
                {
                    Title = "Network", Lines = new[] { "Network: MacsBoost-5G", "Upload 42 KB/s  ·  Download 1.3 MB/s", "Last 5 min: 12 MB sent · 380 MB received" }, Timespan = "last 5 min",
                    Top = new HoverContent.Series { Label = "Upload", Values = Enumerable.Range(0, 300).Select(i => 40000 + 30000 * Math.Sin(i / 9.0)).ToArray(), Color = Color.White, Format = x => Fmt.Rate(x, false) },
                    Bottom = new HoverContent.Series { Label = "Download", Values = Enumerable.Range(0, 300).Select(i => 1e6 + 9e5 * Math.Sin(i / 13.0)).ToArray(), Color = Color.FromArgb(0, 122, 255), Format = x => Fmt.Rate(x, false) },
                };
                hp.ShowFor(c, new Rectangle(600, 900, 60, 40), true, 1);
                Application.DoEvents();
                using (var bmp = new Bitmap(hp.Width, hp.Height)) { hp.DrawToBitmap(bmp, new Rectangle(0, 0, hp.Width, hp.Height)); bmp.Save(Path.Combine(dir, "hover.png")); }
                hp.Close();
            }
            catch (Exception e) { File.WriteAllText(Path.Combine(dir, "hover_error.txt"), e.ToString()); }
            return 0;
        }
    }
}
