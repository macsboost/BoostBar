using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Threading;
using System.Windows.Forms;
using Timer = System.Windows.Forms.Timer;

namespace BoostBar
{
    /// The running app: monitors, the taskbar strip, the tray icon and its menu.
    class App : ApplicationContext
    {
        public static App Shared;
        public static readonly (string Label, int? Minutes)[] AwakeDurations =
            { ("Indefinitely", null), ("15 Minutes", 15), ("30 Minutes", 30), ("1 Hour", 60), ("2 Hours", 120), ("4 Hours", 240), ("8 Hours", 480) };

        public readonly NetworkMonitor Net = new NetworkMonitor();
        public readonly CpuMonitor Cpu = new CpuMonitor();
        public readonly MemoryMonitor Mem = new MemoryMonitor();
        public readonly GpuMonitor Gpu = new GpuMonitor();
        public readonly ThermalMonitor Thermal = new ThermalMonitor();
        public readonly WeatherCenter Weather = new WeatherCenter();
        readonly ProcessPeek peek = new ProcessPeek();
        public readonly AlertCenter Alerts = new AlertCenter();
        /// The memory gauge's and the extra boost gauge's needles glide to each reading.
        readonly Timer needleTimer = new Timer { Interval = 50 };
        double memShown, boostShown, boostTarget, gpuShown;
        (string Name, double Fraction, long Free)? systemDrive;
        double driveCheckedAt = -100;
        public readonly DiskMonitor Disk = new DiskMonitor();
        public readonly KeepAwake Sleep = new KeepAwake();
        public readonly ScrollReverser Scroll = new ScrollReverser();
        public readonly Updater Updater;
        readonly HotCorners corners = new HotCorners();
        readonly EyesAnimator eyes = new EyesAnimator();
        readonly StripRenderer strip = new StripRenderer();
        readonly History batteryHistory = new History(3600);
        public BatteryReading Battery;
        public bool LidDisabled;

        StripWindow window;
        readonly NotifyIcon tray;
        readonly ContextMenuStrip menu = new ContextMenuStrip();
        readonly HoverPanel hover = new HoverPanel();
        readonly Timer secondTimer = new Timer { Interval = 1000 }, cpuTimer = new Timer(), diskTimer = new Timer(), eyesTimer = new Timer { Interval = FrameMs },
                       renderTimer = new Timer(), hoverTimer = new Timer();
        readonly SynchronizationContext ui;
        bool dirty = true, menuOpen;
        /// One frame at up to 60 Hz. WinForms timers tick on the 15.6 ms system clock, so 15 ms fires every tick (~64 Hz)
        /// while 16 ms would round up to every other tick (~32 Hz). Asking for 1 ms timer resolution would cost battery.
        const int FrameMs = 15;
        double lastRender = -1;
        int eyesIdleFrames;

        /// Asks for a redraw: drawn on the next frame, no sooner than one frame after the last, and never while
        /// nothing has changed (the render timer only runs while a redraw is pending).
        void MarkDirty()
        {
            dirty = true;
            if (renderTimer.Enabled) return;
            var since = (clock.Elapsed.TotalSeconds - lastRender) * 1000;
            renderTimer.Interval = Math.Max(1, FrameMs - (int)since);
            renderTimer.Start();
        }
        HoverTarget hoverTarget, pendingHover;
        bool clipHoverAuto;          // the paperclip's hover was opened by a transfer, not the pointer
        HoverTarget.K? downSwitch;

        // CPU meter animation
        readonly Stopwatch clock = Stopwatch.StartNew();
        double cpuSince = 1, cpuLastFrame;
        double cpuShown;
        double[] cpuCoresShown = new double[0], cpuPeaks = new double[0], cpuPeakAt = new double[0];

        // click / drag on the strip
        Point? downAt; Segment? downSeg; bool dragging, reordering; Point dragLast;

        public App()
        {
            Shared = this;
            ui = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();
            Updater = new Updater();
            Prefs.RegisterDefaults();
            LightPrefs.Migrate();
            Prefs.Changed += () => ui.Post(_ => ApplySettings(), null);

            // the tray icon at the size Windows uses for small icons at this screen scale (16, 20, 24 or 32 px)
            tray = new NotifyIcon { Text = "BoostBar", Icon = AppIcon(SystemInformation.SmallIconSize.Width), Visible = true, ContextMenuStrip = menu };
            tray.MouseUp += (s, e) => { if (e.Button == MouseButtons.Left) ShowMenu(Cursor.Position); };
            menu.Opening += (s, e) => { BuildMenu(); menuOpen = true; HideHover(); };
            menu.Closed += (s, e) => menuOpen = false;
            menu.ShowItemToolTips = true;

            window = new StripWindow(Prefs.Placement == 1);
            window.MouseMoved += OnStripMove;
            window.MouseLeft += () => { if (!dragging) HoverChanged(null); };
            window.LeftDown += OnStripDown;
            window.LeftUp += OnStripUp;
            window.RightUp += p => ShowMenu(Cursor.Position);
            window.LayoutChanged += () => { MarkDirty(); };
            window.Start();

            Sleep.KeepDisplayAwake = Prefs.KeepDisplayAwake;
            Sleep.RestoreSaved();     // Keep Awake left on comes back after an update, a crash or a restart
            Sleep.OnExpire = () => { if (!EndKeepAwake()) Sleep.Prevent(null); };
            Sleep.Changed += () => { ApplySettings(); SettingsForm.RefreshOpen(); };
            corners.OnCorner += HotCorner;
            Disk.DrivesChanged += () => ui.Post(_ => { ApplySettings(); SettingsForm.RefreshOpen(); }, null);

            secondTimer.Tick += (s, e) => Tick();
            cpuTimer.Tick += (s, e) => CpuStep();
            diskTimer.Tick += (s, e) => { if (Disk.FastTick()) { strip.LitKeys = new HashSet<string>(Disk.Lit); MarkDirty(); } };
            eyesTimer.Tick += (s, e) => EyesStep();
            renderTimer.Tick += (s, e) => { renderTimer.Stop(); if (dirty) Render(); };
            hoverTimer.Tick += (s, e) => { hoverTimer.Stop(); if (pendingHover == null) HideHover(); else ShowHover(pendingHover); };
            needleTimer.Tick += (s, e) => NeedleStep();
            Alerts.Raised += (k, msg) =>
            {
                if (AlertInfo.Eyes && Prefs.ShowEyes) eyes.Trigger(AlertInfo.Emotion(k), 6, force: true);
                if (AlertInfo.Notify) Notify(k, msg);
            };
            Alerts.Changed += () => { strip.AlertBadge = AlertInfo.Badge && Alerts.Active.Count > 0; MarkDirty(); SettingsForm.RefreshOpen(); };

            Weather.OnChange = () => { RefreshContent(); SettingsForm.RefreshOpen(); RadarForm.UpdateOpen(); };
            Weather.OnStationReading = SettingsForm.RefreshOpen;
            Weather.OnHoverFrame = () =>
            {
                if (!hover.Visible || hoverTarget?.Kind != HoverTarget.K.Weather) return;
                var c = Weather.BuildHover();
                if (c != null) hover.UpdateContent(c);
            };

            // ClipBridge: the paperclip piece opens its Settings tab; its look and hover follow ClipBridge's state
            var clipBridge = ClipBridgeHost.Shared;
            clipBridge.Changed = layout => { SyncClip(); MarkDirty(); };
            clipBridge.AnchorRect = () => strip.ShowClip && !strip.ClipRect.IsEmpty ? PieceOnScreen(strip.ClipRect) : (Rectangle?)null;
            clipBridge.NoticeAbove = () => !window.TaskbarOnTop && (window.Embedded || window.ScreenBounds.Y > Screen.FromRectangle(window.ScreenBounds).Bounds.Height / 2);
            clipBridge.HoverFrame = () =>
            {
                if (!hover.Visible || hoverTarget?.Kind != HoverTarget.K.ClipBridge) return;
                var c = clipBridge.BuildHover();
                if (c != null) hover.UpdateContent(c);
            };
            // a transfer that takes a while opens the paperclip's hover with its pie (Settings ▸ ClipBridge), and lets it
            // go a moment after it ends unless the pointer is on the paperclip or the panel
            clipBridge.AutoHover = open =>
            {
                if (!strip.ShowClip || strip.ClipRect.IsEmpty) return;
                if (open)
                {
                    if (menuOpen || dragging || (hoverTarget != null && hoverTarget.Kind != HoverTarget.K.ClipBridge)) return;
                    hoverTimer.Stop(); pendingHover = null;
                    clipHoverAuto = true;
                    ShowHover(new HoverTarget { Kind = HoverTarget.K.ClipBridge });
                }
                else if (clipHoverAuto)
                {
                    clipHoverAuto = false;
                    var p = Cursor.Position;
                    var onClip = PieceOnScreen(strip.ClipRect); onClip.Inflate(4, 4);
                    if (hoverTarget?.Kind == HoverTarget.K.ClipBridge && !onClip.Contains(p) && !(hover.Visible && hover.Bounds.Contains(p))) HideHover();
                }
            };
            clipBridge.SetUp();

            SyncLid();
            if (Prefs.ReverseScroll) Scroll.Start();
            Scroll.ReverseHorizontal = Prefs.ReverseHorizontal;

            Net.Sample();
            Cpu.Sample();
            ScreenSavers.MigrateRenamed();
            ApplySettings();
            secondTimer.Start();
            diskTimer.Start();
            MarkDirty();

            // First run: one short welcome. Every later prompt waits in PromptQueue, so only one is up at a time.
            WelcomeForm.ShowIfFreshInstall();
            AboutForm.ShowAfterAFewDays();
            // the screensaver pack is its own download: offer it once (in turn), and keep an installed one at this version
            var packTimer = new Timer { Interval = 4000 };
            packTimer.Tick += (s, e) => { packTimer.Stop(); packTimer.Dispose(); SaverPack.CheckAtLaunch(); };
            packTimer.Start();
            InstallPing.SendIfNeeded();
            Updater.DeleteOldInstallers();
            if (Prefs.CheckOnLaunch)
            {
                var t = new Timer { Interval = 3000 };
                t.Tick += (s, e) => { t.Stop(); t.Dispose(); Updater.Check(false); };
                t.Start();
            }
            // Once a day while running: check for updates (BoostBar runs for weeks), and the tip jar's one showing.
            var daily = new Timer { Interval = 24 * 3600 * 1000 };
            daily.Tick += (s, e) => { if (Prefs.CheckOnLaunch) Updater.Check(false); AboutForm.ShowAfterAFewDays(); };
            daily.Start();
            Application.ApplicationExit += (s, e) => Shutdown();
        }

        public static Icon AppIcon(int size)
        {
            using (var st = typeof(App).Assembly.GetManifestResourceStream("BoostBar.ico"))
                return st != null ? new Icon(st, size, size) : SystemIcons.Application;
        }

        void Shutdown()
        {
            ClipBridgeHost.Shared.Shutdown();
            tray.Visible = false;
            Scroll.Stop();
            Sleep.ReleaseForQuit();   // not Allow(): Keep Awake is remembered for the next start
            window?.Dispose();
            Disk.Dispose();
            Thermal.Dispose();
        }

        // ---------------- settings → strip ----------------

        /// Reads lid-closed mode, which outlives a restart. It is part of Keep Awake, so finding it on turns that on.
        void SyncLid()
        {
            LidDisabled = LidSleep.On;
            if (LidDisabled && !Sleep.IsPreventing) Sleep.Prevent(null);
        }

        /// Keep Awake is the main switch: turning it off ends lid-closed mode with it, so nothing keeps the PC awake while
        /// the menu says it's off. False (and still on) when Windows didn't allow the lid change.
        public bool EndKeepAwake()
        {
            if (LidSleep.On)
            {
                LidSleep.Set(false);
                LidDisabled = LidSleep.On;
                if (LidDisabled)
                {
                    ApplySettings();
                    SettingsForm.RefreshOpen();
                    Toast.Flash("Still awake: Windows didn't allow the lid change", Corner.TopRight, Screen.PrimaryScreen);
                    return false;
                }
            }
            else LidDisabled = false;
            Sleep.Allow();
            return true;
        }

        /// The bar's keep-awake mark and the bloodshot eyes, which go together: any kind of keeping awake counts (the
        /// menu, Settings, a timer, the hot corner or lid-closed mode).
        void SyncAwake()
        {
            strip.Awake = LidDisabled ? AwakeState.LidAwake : Sleep.IsPreventing ? AwakeState.KeepAwake : AwakeState.Normal;
            strip.Bloodshot = strip.Awake != AwakeState.Normal;
        }

        public void ApplySettings()
        {
            strip.Order = dragging ? strip.Order : Prefs.SegmentOrder;
            strip.ShowNetwork = Prefs.ShowNetwork;
            strip.ShowBattery = Prefs.ShowBattery;
            strip.ShowDisks = Prefs.ShowDisks;
            strip.ShowEyes = Prefs.ShowEyes;
            strip.ShowCPU = Prefs.ShowCPU;
            strip.ShowMemory = Prefs.ShowMemory; strip.MemoryStyle = Prefs.MemoryStyle;
            strip.ShowBoost = Prefs.ShowBoost; strip.BoostLabel = BoostMetrics.Label(Prefs.BoostMetric);
            SyncClip();
            strip.AlertBadge = AlertInfo.Badge && Alerts.Active.Count > 0;
            strip.ShowGPU = Prefs.ShowGPU && Gpu.Available; strip.GpuStyle = Prefs.GpuStyle;
            needleTimer.Enabled = (Prefs.ShowMemory && Prefs.MemoryStyle == 1) || Prefs.ShowBoost || (strip.ShowGPU && Prefs.GpuStyle == 1);
            strip.NetUnit = Prefs.NetUnit;
            strip.NetBits = Prefs.UseBits;
            strip.NetDisplay = Prefs.NetDisplay;
            strip.CpuStyle = Prefs.CpuStyle;
            strip.CpuBackdrop = Prefs.CpuBackdrop; strip.BackdropTint = Prefs.BackdropTint;
            strip.ShowThermal = Prefs.ShowThermal && Thermal.Available;
            strip.ShowWeather = Prefs.ShowWeather;
            strip.ShowLights = LightPrefs.Enabled || LightPrefs.SnowOwnSwitch; strip.ShowLightSwitch = LightPrefs.Enabled;
            strip.ShowSnowSwitch = LightPrefs.SnowOwnSwitch; strip.SnowOn = LightPrefs.SnowOn; strip.LightsOn = LightPrefs.On; strip.LightsDecorator = LightPrefs.SwitchStyle == 1;
            LightsController.Shared.Reading = m => Reading(m < 0 ? Prefs.BoostMetric : (BoostMetric)m);
            LightsController.Shared.WeatherSnow = () => { var c = Prefs.ShowWeather ? Weather.Current : null; return c == null ? 0 : LightPrefs.SnowFor(c.Sky == Sky.Snow, c.Sky == Sky.Sleet, c.RainRateMMH); };
            LightsController.Shared.WeatherWind = () => { var c = Prefs.ShowWeather ? Weather.Current : null; return c?.WindMS == null ? null : new[] { c.WindMS.Value, c.WindDir ?? 270, c.GustMS ?? c.WindMS.Value }; };
            LightsController.Shared.Apply();
            Weather.ApplySettings();
            strip.EyeSize = Prefs.EyeSize;
            strip.SingleEye = Prefs.SingleEye;
            strip.VerticalLabels = Prefs.VerticalLabels; strip.GaugeLabels = Prefs.GaugeLabels;
            strip.CpuBarColor = Prefs.BarColor("cpu"); strip.GpuBarColor = Prefs.BarColor("gpu"); strip.MemBarColor = Prefs.BarColor("memory");
            strip.Pirate = Prefs.Pirate; strip.Lashes = Prefs.Lashes; strip.SantaMode = Prefs.SantaHat;
            strip.LedSize = Prefs.LedSize;
            strip.UpColor = Prefs.UpColor;
            strip.DownColor = Prefs.DownColor;
            SyncAwake();
            Disk.DurationMs = Prefs.LedDurationMs;
            diskTimer.Interval = Math.Max(10, Math.Min(250, Prefs.LedDurationMs / 2));
            strip.Leds = Disk.Drives.Where(d => Prefs.DiskEnabled(d.Key))
                .Select(d => new StripRenderer.Led { Key = d.Key, Color = DiskColor(d) }).ToList();

            eyes.Googly = Prefs.Googly; eyes.Blink = Prefs.EyeBlink; eyes.AllowCrossEye = Prefs.AllowCrossEye; eyes.Lazy = Prefs.LazyEyes;
            eyes.Emotions = Prefs.EmotionsOn;
            eyesTimer.Enabled = Prefs.ShowEyes;
            SetCpuMeterRunning(Prefs.ShowCPU);
            corners.Watch(new[] { Prefs.CornerAwake, Prefs.CornerSleep, Prefs.CornerSaver });
            Scroll.ReverseHorizontal = Prefs.ReverseHorizontal;
            if (Prefs.ReverseScroll && !Scroll.IsRunning) Scroll.Start();
            if (!Prefs.ReverseScroll && Scroll.IsRunning) Scroll.Stop();
            window.SetFloating(Prefs.Placement == 1);
            RefreshContent();
        }

        public Color DiskColor(DiskMonitor.Drive d) => Palette.Resolve(Prefs.DiskColorName(d.Key, d.IsInternal), Palette.SystemGreen);

        void RefreshContent()
        {
            var bits = Prefs.UseBits; var unit = Prefs.NetUnit;
            Battery = BatteryMonitor.HasBattery ? BatteryMonitor.Read() : null;
            strip.Battery = Battery;
            InternetCheck.Tick(Prefs.NetInternetGlow && Prefs.ShowNetwork);
            strip.NoInternet = Prefs.NetInternetGlow && InternetCheck.NoInternet;
            strip.Up = Net.Up.Values; strip.Down = Net.Down.Values;
            strip.UpText = Fmt.Rate(Net.CurrentUp, bits, unit);
            strip.DownText = Fmt.Rate(Net.CurrentDown, bits, unit);
            var links = Prefs.NetSplit ? Net.ActiveLinks : new List<NetLink>();
            strip.NetRows = links.Count >= 2
                ? links.Select(l => new StripRenderer.NetRow { Id = l.Id, Kind = l.Kind, Up = l.Up.Values, Down = l.Down.Values,
                    UpText = Fmt.Rate(l.CurrentUp, bits, unit), DownText = Fmt.Rate(l.CurrentDown, bits, unit) }).ToList()
                : new List<StripRenderer.NetRow>();
            strip.LitKeys = new HashSet<string>(Disk.Lit);
            strip.LightBar = window.Embedded ? Theme.TaskbarIsLight : false;
            var total = (double)Math.Max(1, Mem.Total);
            strip.Memory = Mem.History.Suffix(30).Select(v => v / total).ToArray();
            strip.MemoryPressure = Mem.Pressure;
            strip.MemoryCommit = Mem.CommitFraction;
            if (!(Prefs.ShowMemory && Prefs.MemoryStyle == 1)) memShown = Mem.UsedFraction;
            strip.MemoryLevel = memShown;
            strip.Gpu = Gpu.History.Suffix(30);
            strip.GpuMemory = Gpu.MemoryUsed / (double)Math.Max(1, Math.Max(Gpu.MemoryTotal, Gpu.MemoryUsed));
            if (!(strip.ShowGPU && Prefs.GpuStyle == 1)) gpuShown = Gpu.Utilization;
            strip.GpuLevel = gpuShown;
            var hot = Thermal.Hottest;
            strip.ThermalTop = hot.HasValue ? Deg(hot.Value) : "--°";
            if (Prefs.ThermalSecond == 0 && Thermal.FanRpm.HasValue)
            {
                var rpm = Thermal.FanRpm.Value;
                strip.ThermalBottom = rpm < 50 ? "FAN OFF" : rpm < 1000 ? rpm.ToString("0") + " rpm" : (rpm / 1000).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + "k rpm";
            }
            else if (Prefs.ThermalSecond == 1 && Thermal.Gpu.HasValue && Thermal.Sys.HasValue) strip.ThermalBottom = "GPU " + Deg(Thermal.Gpu.Value);
            else strip.ThermalBottom = Thermal.Sys.HasValue ? "SYS" : "GPU";
            strip.ThermalHeat = hot.HasValue ? Math.Min(1, Math.Max(0, (hot.Value - 70) / 30)) : 0;
            strip.ThermalSpark = Prefs.ThermalSpark ? (Thermal.Sys.HasValue ? Thermal.SystemHistory : Thermal.GpuHistory).Suffix(30).Select(v => Math.Min(1, Math.Max(0, (v - 30) / 75))).ToArray() : new double[0];
            var tile = Weather.Tile;
            strip.WeatherGlyph = tile.Glyph; strip.WeatherText = tile.Text; strip.WeatherTint = tile.Tint; strip.WeatherDot = tile.Dot; strip.WeatherDim = tile.Dim;
            boostTarget = BoostReading();
            if (!Prefs.ShowBoost) boostShown = boostTarget;
            strip.BoostLevel = boostShown;
            MarkDirty();
        }

        /// The extra boost gauge's reading, 0…1.
        double BoostReading() => Reading(Prefs.BoostMetric);

        /// Any of the meters as 0…1 (the boost gauge reads one of them; the holiday lights can follow any).
        public double Reading(BoostMetric metric)
        {
            var net = Math.Min(1, Math.Max(0, Math.Log10(Math.Max(Net.CurrentUp + Net.CurrentDown, 1000) / 1000) / 6));
            switch (metric)
            {
                case BoostMetric.Memory: return Mem.UsedFraction;
                case BoostMetric.Network: return net;
                case BoostMetric.Download: return Math.Min(1, Math.Max(0, Math.Log10(Math.Max(Net.CurrentDown, 1000) / 1000) / 6));
                case BoostMetric.Battery: return Math.Min(1, Math.Abs(Battery?.Watts ?? 0) / 100);
                case BoostMetric.Cpu: return Cpu.Total;
                case BoostMetric.Gpu: return Gpu.Utilization;
                case BoostMetric.Temperature: return Thermal.Hottest.HasValue ? Math.Min(1, Math.Max(0, (Thermal.Hottest.Value - 30) / 75)) : 0;
                case BoostMetric.Fan: return Math.Min(1, (Thermal.FanRpm ?? 0) / 3000);
                default: return Math.Min(1, 0.12 + 0.85 * Math.Max(Math.Max(Cpu.Total, net), Disk.Lit.Count > 0 ? 0.55 : 0));
            }
        }

        /// "62°" in the user's unit.
        public static string Deg(double celsius) => (Prefs.Fahrenheit ? celsius * 9 / 5 + 32 : celsius).ToString("0") + "°";

        bool NeedsThermal => Prefs.ShowThermal || hoverTarget?.Kind == HoverTarget.K.Thermal ||
                             (Prefs.ShowBoost && (Prefs.BoostMetric == BoostMetric.Temperature || Prefs.BoostMetric == BoostMetric.Fan));

        public string ThermalSummary
        {
            get
            {
                if (!Thermal.Searched) return "Looking for this PC's temperature readings…";
                if (!Thermal.Available) return "This PC doesn't share a temperature without admin rights (no ACPI thermal zone, and no graphics card that reports one).";
                var parts = new List<string>();
                if (Thermal.Sys.HasValue) parts.Add("system " + Deg(Thermal.Sys.Value));
                if (Thermal.Gpu.HasValue) parts.Add("GPU " + Deg(Thermal.Gpu.Value));
                if (Thermal.FanRpm.HasValue) parts.Add("GPU fan " + (Thermal.FanRpm.Value < 50 ? "off" : Thermal.FanRpm.Value.ToString("0") + " rpm"));
                return "Reading: " + string.Join(", ", parts) + ".";
            }
        }

        void NeedleStep()
        {
            var moved = false;
            if (strip.ShowGPU && Prefs.GpuStyle == 1)
            {
                var d = Gpu.Utilization - gpuShown;
                if (Math.Abs(d) > 0.002) { gpuShown += d * 0.14; strip.GpuLevel = gpuShown; moved = true; }
            }
            if (strip.ShowMemory && Prefs.MemoryStyle == 1)
            {
                var d = Mem.UsedFraction - memShown;
                if (Math.Abs(d) > 0.002) { memShown += d * 0.14; strip.MemoryLevel = memShown; moved = true; }
            }
            if (strip.ShowBoost)
            {
                var target = boostTarget;
                var show = Prefs.BoostMetric == BoostMetric.Show;
                if (show) { var t = clock.Elapsed.TotalSeconds; target = Math.Min(1, target + 0.025 * Math.Sin(t * 7.3) + 0.015 * Math.Sin(t * 2.1)); }
                var d = target - boostShown;
                if (Math.Abs(d) > 0.002) { boostShown += d * (show ? 0.22 : 0.14); strip.BoostLevel = boostShown; moved = true; }
            }
            if (moved) MarkDirty();
        }

        void CheckAlerts()
        {
            var now = clock.Elapsed.TotalSeconds;
            if (now - driveCheckedAt > 30)
            {
                driveCheckedAt = now;
                try
                {
                    var root = System.IO.Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.System));
                    var d = new System.IO.DriveInfo(root);
                    if (d.IsReady && d.TotalSize > 0)
                        systemDrive = ((string.IsNullOrEmpty(d.VolumeLabel) ? "System drive" : d.VolumeLabel) + " (" + root.TrimEnd('\\') + ")",
                                       d.AvailableFreeSpace / (double)d.TotalSize, d.AvailableFreeSpace);
                    if (Prefs.AlertOtherDrives)
                    {
                        // the other drives too (USB and external ones included): the fullest of them all is the one the
                        // alert speaks for. Not network or optical drives, or anything under a gigabyte.
                        foreach (var o in System.IO.DriveInfo.GetDrives())
                        {
                            try
                            {
                                if (!o.IsReady || o.TotalSize < 1_000_000_000L || string.Equals(o.Name, root, StringComparison.OrdinalIgnoreCase)) continue;
                                if (o.DriveType != System.IO.DriveType.Fixed && o.DriveType != System.IO.DriveType.Removable) continue;
                                var f = o.AvailableFreeSpace / (double)o.TotalSize;
                                if (!systemDrive.HasValue || f < systemDrive.Value.Fraction)
                                    systemDrive = ((string.IsNullOrEmpty(o.VolumeLabel) ? "Drive" : o.VolumeLabel) + " (" + o.Name.TrimEnd('\\') + ")", f, o.AvailableFreeSpace);
                            }
                            catch { }
                        }
                    }
                }
                catch { }
            }
            Alerts.Evaluate(new AlertInputs
            {
                Cpu = Cpu.Total, MemoryPressure = Mem.Pressure, BatteryPercent = Battery?.Percent, OnCharger = Battery?.ExternalConnected ?? true,
                DiskName = systemDrive?.Name, DiskFreeFraction = systemDrive?.Fraction, DiskFree = systemDrive?.Free ?? 0,
                NetBytesPerSecond = Net.CurrentUp + Net.CurrentDown,
            });
        }

        readonly Dictionary<AlertKind, double> notifiedAt = new Dictionary<AlertKind, double>();
        void Notify(AlertKind k, string msg)
        {
            var now = clock.Elapsed.TotalSeconds;
            if (notifiedAt.TryGetValue(k, out var t) && now - t < 15 * 60) return;
            notifiedAt[k] = now;
            try { tray.ShowBalloonTip(8000, "BoostBar: " + AlertInfo.Title(k), msg, ToolTipIcon.Warning); } catch { }
        }

        void Tick()
        {
            Net.Sample();
            if (BatteryMonitor.HasBattery) { var b = BatteryMonitor.Read(); if (b != null) batteryHistory.Append(b.Watts); }
            if (!Prefs.ShowCPU) Cpu.Sample();                  // the meter's own clock isn't running
            Mem.Sample();
            if (NeedsThermal) Thermal.Sample();
            Weather.Tick();
            if (strip.ShowGPU != (Prefs.ShowGPU && Gpu.Available) || strip.ShowThermal != (Prefs.ShowThermal && Thermal.Available)) ApplySettings();      // the counters turned up
            if (Prefs.ShowGPU || (Prefs.ShowBoost && Prefs.BoostMetric == BoostMetric.Gpu) || (hoverTarget?.Kind == HoverTarget.K.Gpu)) Gpu.Sample();
            FeedEmotions();
            CheckAlerts();
            if (LidSleep.Available && clock.Elapsed.TotalSeconds % 10 < 1.05) SyncLid();
            SyncAwake();
            RefreshContent();
            UpdateAccessibleText();
            if (hover.Visible && hoverTarget != null) { var c = HoverContentFor(hoverTarget); if (c != null) hover.UpdateContent(c); }
        }

        /// Narrator and other screen readers read a window's name: the strip's name says what every piece shows
        /// ("BoostBar: CPU 23 percent, memory 61 percent, ..."). Updated once a second, only when it changes.
        string lastAccessibleText = "";
        void UpdateAccessibleText()
        {
            var parts = new List<string>();
            string Percent(double x) => Math.Round(x * 100).ToString("0", System.Globalization.CultureInfo.InvariantCulture) + " percent";
            string Rate(double x) => Fmt.Bytes(x) + " per second";
            if (Prefs.ShowNetwork) parts.Add("network up " + Rate(Net.CurrentUp) + ", down " + Rate(Net.CurrentDown));
            if (Prefs.ShowBattery && Battery?.Percent != null) parts.Add("battery " + Battery.Percent + " percent" + (Battery.ExternalConnected ? ", on power" : ""));
            if (Prefs.ShowCPU) parts.Add("CPU " + Percent(Cpu.Total));
            if (Prefs.ShowGPU && Gpu.Available) parts.Add("GPU " + Percent(Gpu.Utilization));
            if (Prefs.ShowMemory) parts.Add("memory " + Percent(Mem.UsedFraction));
            if (strip.ShowThermal && Thermal.Hottest.HasValue) parts.Add("temperature " + Deg(Thermal.Hottest.Value));
            if (Prefs.ShowWeather) { var t = Weather.Tile; parts.Add("weather " + t.Text + (t.Reason == "" ? "" : ", " + t.Reason)); }
            var text = "BoostBar: " + string.Join(", ", parts);
            if (text == lastAccessibleText) return;
            lastAccessibleText = text;
            window.SetAccessibleText(text);
        }

        void Render()
        {
            dirty = false;
            lastRender = clock.Elapsed.TotalSeconds;
            if (dragging) strip.Dragging = downSeg; else strip.Dragging = null;
            var w = strip.Layout();
            window.Render(strip, w);
        }

        // ---------------- CPU meter: fast clock with automatic damping ----------------

        void SetCpuMeterRunning(bool on)
        {
            if (!on) { cpuTimer.Stop(); return; }
            // animate at 20 fps, or as fast as readings come in, up to 60 fps (see FrameMs)
            var hz = Math.Min(60, Math.Max(20, Prefs.CpuRate));
            var interval = hz >= 55 ? FrameMs : (int)Math.Round(1000 / hz);
            if (cpuTimer.Enabled && cpuTimer.Interval == interval) return;
            cpuTimer.Interval = Math.Max(FrameMs, interval);
            cpuTimer.Start();
        }

        void CpuStep()
        {
            var now = clock.Elapsed.TotalSeconds;
            var dt = Math.Min(0.1, Math.Max(0.001, now - cpuLastFrame));
            var rate = Prefs.CpuRate;
            cpuLastFrame = now;
            cpuSince += dt;
            if (cpuSince >= 1 / rate - 0.004) { cpuSince = 0; Cpu.Sample(); }
            var k = 1 - Math.Exp(-dt / Math.Max(0.06, 0.65 / rate));
            var moved = Math.Abs(Cpu.Total - cpuShown) > 0.002;
            cpuShown += (Cpu.Total - cpuShown) * k;
            if (cpuCoresShown.Length != Cpu.Cores.Length) { cpuCoresShown = (double[])Cpu.Cores.Clone(); moved = true; }
            for (var i = 0; i < cpuCoresShown.Length; i++)
            {
                if (Math.Abs(Cpu.Cores[i] - cpuCoresShown[i]) > 0.004) moved = true;
                cpuCoresShown[i] += (Cpu.Cores[i] - cpuCoresShown[i]) * k;
            }
            var hold = Prefs.CpuStyle == 1 ? Prefs.CpuPeakHold : 0;
            if (hold > 0)
            {
                if (cpuPeaks.Length != cpuCoresShown.Length) { cpuPeaks = (double[])cpuCoresShown.Clone(); cpuPeakAt = Enumerable.Repeat(now, cpuCoresShown.Length).ToArray(); }
                for (var i = 0; i < cpuPeaks.Length; i++)
                {
                    if (cpuCoresShown[i] >= cpuPeaks[i]) { cpuPeaks[i] = cpuCoresShown[i]; cpuPeakAt[i] = now; }
                    else if (now - cpuPeakAt[i] > hold) { cpuPeaks[i] = Math.Max(cpuCoresShown[i], cpuPeaks[i] - 0.9 * dt); moved = true; }
                }
            }
            else if (cpuPeaks.Length > 0) { cpuPeaks = new double[0]; moved = true; }
            strip.CpuPeaks = (double[])cpuPeaks.Clone();
            if (!moved) return;
            strip.Cpu = cpuShown;
            strip.CpuCores = (double[])cpuCoresShown.Clone();
            MarkDirty();
        }

        // ---------------- eyes ----------------

        // What the eyes' emotions react to, gathered once a second.
        bool? wasOnCharger; int? knownDrives; int fastDownloadSeconds;

        void FeedEmotions()
        {
            if (!Prefs.ShowEyes) return;
            eyes.CpuLoad = Cpu.Total;
            eyes.BatteryPercent = Battery?.Percent;
            var charger = Battery?.ExternalConnected ?? true;
            eyes.OnCharger = charger;
            if (wasOnCharger == false && charger) eyes.Trigger(Emotion.Happy, 4);          // charger plugged in
            wasOnCharger = charger;
            try { eyes.NetDown = !System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable(); } catch { eyes.NetDown = false; }
            // a big download finishing: fast for a while, then quiet
            if (Net.CurrentDown > 1_000_000) fastDownloadSeconds++;
            else
            {
                if (Net.CurrentDown < 100_000 && fastDownloadSeconds >= 10) eyes.Trigger(Emotion.Happy, 4);
                if (Net.CurrentDown < 100_000) fastDownloadSeconds = 0;
            }
            var n = Disk.Drives.Count;                       // a drive plugged in
            if (knownDrives.HasValue && n > knownDrives.Value) eyes.Trigger(Emotion.Startled, 0.9);
            knownDrives = n;
        }

        /// Settings ▸ Eyes ▸ Emotions: hovering a checkbox previews that emotion until the pointer leaves it.
        public void PreviewEmotion(Emotion e, bool on)
        {
            if (on) { eyes.Trigger(e, 3600, force: true); eyesTimer.Interval = FrameMs; } else eyes.EndPreview(e);
        }

        /// A short message by the strip (screensaver pack installed or removed, a tip).
        public void Flash(string text)
        {
            var b = window.ScreenBounds;
            Toast.FlashNear(text, b, !window.TaskbarOnTop && (window.Embedded || b.Y > Screen.FromRectangle(b).Bounds.Height / 2));
        }

        /// A tip button in About was clicked: hearts (and dollar signs).
        public void Tipped()
        {
            eyes.Trigger(Emotion.Hearts, 5);
            // and a "Maximum Boost!" banner by the strip
            var b = window.ScreenBounds;
            Toast.FlashNear("⚡  Maximum Boost! Thanks", b, !window.TaskbarOnTop && (window.Embedded || b.Y > Screen.FromRectangle(b).Bounds.Height / 2));
        }

        /// MacsBoost's pages on biz-cord.com, opened in the browser: the About page with Shop at Amazon, and the Santa toy
        /// picks. The Amazon links (with the Associates tag) live on those pages, not in the app: Amazon doesn't allow them
        /// in installed software.
        public const string AboutShopPage = "https://biz-cord.com/boostbar/about.html?ref=boostbar",
                            SantaShopPage = "https://biz-cord.com/boostbar/santa.html?ref=boostbar";

        static bool Online()
        {
            try { return System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable(); } catch { return false; }
        }

        /// About, from the menu or Settings: the About window, and (online) MacsBoost's About page in the browser, where the
        /// Shop at Amazon links live. The window shown by itself a few days after install doesn't open it.
        public static void ShowAbout()
        {
            AboutForm.ShowShared();
            if (Online()) Shell.Open(AboutShopPage);
        }

        /// Clicking the eyes: online, the browser opens MacsBoost's page (the Santa toy picks while they wear the Santa
        /// hat, the About page the rest of the year); offline, the About window.
        void EyesClicked()
        {
            if (Online()) Shell.Open(StripRenderer.SantaWanted(Prefs.SantaHat) ? SantaShopPage : AboutShopPage);
            else AboutForm.ShowShared();
        }

        void EyesStep()
        {
            if (strip.EyeRects.Count == 0) return;
            var b = window.ScreenBounds;
            var z = window.Zoom;
            var yOff = (window.HeightPx / z - StripRenderer.BandHeight) / 2;
            var centers = strip.EyeRects.Select(r => new PointF(b.X + (r.X + r.Width / 2) * z, b.Y + (r.Y + r.Height / 2 + yOff) * z)).ToArray();
            eyes.Zoom = z;
            Native.GetCursorPos(out var p);
            // the Santa hat's pom, beside the eyes: swung by the pointer
            var hat = strip.SantaParts();
            var pomMoved = hat.HasValue
                ? !Theme.ReduceMotion && eyes.SwingPom(strip, new PointF(b.X + hat.Value.Pivot.X * z, b.Y + (hat.Value.Pivot.Y + yOff) * z), hat.Value.Length * z, hat.Value.Pom * z, new PointF(p.X, p.Y))
                : eyes.SwingPom(strip, null, 0, 0, new PointF(p.X, p.Y));
            if (eyes.Step(strip, centers, new PointF(p.X, p.Y)) | pomMoved)
            {
                MarkDirty();
                eyesIdleFrames = 0;
                if (eyesTimer.Interval != FrameMs) eyesTimer.Interval = FrameMs;
            }
            else
            {
                ++eyesIdleFrames;
                // still for a second: check 10 times a second (enough to catch a blink or the pointer moving); still for
                // five more: once a second, as on the Mac. The first move after that is caught within a second.
                var want = eyesTimer.Interval == 100 && eyesIdleFrames > 60 + 50 ? 1000 : eyesIdleFrames > 60 && eyesTimer.Interval == FrameMs ? 100 : eyesTimer.Interval;
                if (eyesTimer.Interval != want) eyesTimer.Interval = want;
            }
        }

        // ---------------- mouse on the strip ----------------

        PointF ToUnits(Point px)
        {
            var z = window.Zoom;
            return new PointF(px.X / z, px.Y / z - (window.HeightPx / z - StripRenderer.BandHeight) / 2);
        }

        void OnStripMove(Point px)
        {
            if (downAt.HasValue)
            {
                // a floating bar moves as a whole when dragged; hold Shift to rearrange its pieces instead
                if (!window.Embedded && !reordering && !(!dragging && downSeg.HasValue && (Control.ModifierKeys & Keys.Shift) != 0))
                {
                    Native.GetCursorPos(out var sp);
                    if (dragging || Math.Abs(sp.X - dragLast.X) + Math.Abs(sp.Y - dragLast.Y) > 3)
                    {
                        dragging = true; HideHover();
                        window.MoveFloatingBy(sp.X - dragLast.X, sp.Y - dragLast.Y);
                        dragLast = new Point(sp.X, sp.Y);
                        MarkDirty();
                    }
                    return;
                }
                if (downSeg.HasValue && (dragging || Math.Abs(px.X - downAt.Value.X) > 3 * window.Zoom))
                {
                    dragging = true; reordering = true; HideHover();
                    var p = ToUnits(px);
                    var visible = strip.Order.Where(s => !strip.RectOf(s).IsEmpty).ToList();
                    var others = visible.Where(s => s != downSeg.Value).ToList();
                    var index = others.Count(s => { var r = strip.RectOf(s); return r.X + r.Width / 2 < p.X; });
                    others.Insert(index, downSeg.Value);
                    var newOrder = others.Concat(strip.Order.Where(s => !visible.Contains(s))).ToArray();
                    if (!newOrder.SequenceEqual(strip.Order)) strip.Order = newOrder;
                    MarkDirty();
                    return;
                }
                return;
            }
            HoverChanged(strip.TargetAt(ToUnits(px)));
        }

        void OnStripDown(Point px)
        {
            downAt = px;
            downSeg = strip.SegmentAt(ToUnits(px));
            downSwitch = strip.SwitchAt(ToUnits(px));
            Native.GetCursorPos(out var sp);
            dragLast = new Point(sp.X, sp.Y);
            dragging = false; reordering = false;
            window.Capture(true);
        }

        void OnStripUp(Point px)
        {
            window.Capture(false);
            var wasDragging = dragging; var wasReordering = reordering;
            var seg = downSeg;
            downAt = null; downSeg = null; dragging = false; reordering = false;
            if (wasDragging)
            {
                if (window.Embedded || wasReordering) Prefs.SegmentOrder = strip.Order; else window.SaveFloatingPosition();
                MarkDirty();
                return;
            }
            if (seg == Segment.Eyes) { HideHover(); EyesClicked(); }
            else if (seg == Segment.Weather) { HideHover(); RadarForm.ShowFor(Weather); }      // the radar window
            else if (seg == Segment.ClipBridge) { HideHover(); SettingsForm.ShowShared("ClipBridge"); }
            else if (seg == Segment.Lights)
            {
                HideHover();
                if (downSwitch == HoverTarget.K.SnowSwitch) LightPrefs.SnowOn = !LightPrefs.SnowOn; else LightPrefs.On = !LightPrefs.On;
            }
            else ShowMenu(Cursor.Position);
        }

        // ---------------- hover ----------------

        /// What the bar's two switches say when the pointer rests on them: what a click does, and how things stand.
        static Tuple<string, string[]> SwitchHover(bool snow, int level)
        {
            const string settings = "Change these in Settings ▸ Lights.";
            var lines = new List<string>();
            if (snow)
            {
                lines.Add(LightPrefs.SnowOn ? "Click to stop the snow." : "Click to let it snow.");
                lines.Add("Snow has its own switch, so it falls whether the lights are on, off or put away.");
                if (LightPrefs.SnowOn)
                {
                    if (LightPrefs.Snow >= 4) lines.Add(level > 0 ? "Following the weather: it is snowing." : "Following the weather: it snows when the weather gauge reports snow.");
                }
                lines.Add(settings);
                var amount = new[] { "Light", "Medium", "Heavy", "Use the weather" }[Math.Max(1, Math.Min(4, LightPrefs.Snow)) - 1];
                var state = !LightPrefs.SnowOn ? "off (" + amount + " when on)" : level > 0 ? "on, falling (" + amount + ")" : "on, waiting for snow (" + amount + ")";
                return Tuple.Create("Snow: " + state, lines.ToArray());
            }
            var takes = LightPrefs.SwitchMode == 1;
            lines.Add(LightPrefs.On ? (takes ? "Click to switch the lights off and take them down." : "Click to switch the lights off.")
                                    : (takes ? "Click to hang the lights and switch them on." : "Click to switch the lights on."));
            if (!LightPrefs.SnowOwnSwitch) lines.Add(!LightPrefs.SnowOn ? "Snow is off in Settings." : LightPrefs.On ? "The snow goes off with them." : "The snow comes back with them.");
            lines.Add(settings);
            return Tuple.Create("Holiday lights: " + (LightPrefs.On ? "on" : "off"), lines.ToArray());
        }

        void HoverChanged(HoverTarget t)
        {
            if (Equals(t, hoverTarget) && (t != null || pendingHover == null)) return;
            pendingHover = t;
            hoverTimer.Stop();
            if (t == null) { hoverTimer.Interval = 200; hoverTimer.Start(); return; }
            if (hover.Visible) ShowHover(t);
            else { hoverTimer.Interval = 350; hoverTimer.Start(); }
        }

        void ShowHover(HoverTarget t)
        {
            if (menuOpen || dragging) return;
            var c = HoverContentFor(t);
            if (c == null) { HideHover(); return; }
            hoverTarget = t;
            if (t.Kind == HoverTarget.K.Weather) Weather.HoverBegan(); else Weather.HoverEnded();
            var anchor = PieceOnScreen(strip.RectFor(t));
            var z = window.Zoom; var b = window.ScreenBounds;
            var above = !window.TaskbarOnTop && (window.Embedded || b.Y > Screen.FromRectangle(b).Bounds.Height / 2);
            hover.ShowFor(c, anchor, above, z / 1.4f);
            ClipBridgeHost.Shared.HoverOpen = t.Kind == HoverTarget.K.ClipBridge;      // its radar sweeps while it is open
            if (t.Kind == HoverTarget.K.ClipBridge) ClipBridgeHost.Shared.Nudge("the paperclip was opened");
        }

        /// A piece's rect on the strip, on screen (pixels).
        Rectangle PieceOnScreen(RectangleF r)
        {
            var z = window.Zoom; var b = window.ScreenBounds;
            var yOff = (window.HeightPx / z - StripRenderer.BandHeight) / 2;
            var anchor = new Rectangle((int)(b.X + r.X * z), b.Y, Math.Max(1, (int)(r.Width * z)), b.Height);
            if (!window.Embedded) anchor = new Rectangle(anchor.X, (int)(b.Y + (r.Y + yOff) * z), anchor.Width, (int)(r.Height * z));
            return anchor;
        }

        /// ClipBridge's paperclip piece: shown, its state, the green of a copy ready to paste, and a transfer's fill.
        void SyncClip()
        {
            var cb = ClipBridgeHost.Shared;
            strip.ShowClip = cb.ShowsPiece;
            strip.ClipState = cb.PieceState;
            strip.ClipGlow = cb.PieceGlow;
            strip.ClipLink = cb.PieceLink;
            var t = ClipBridgeHost.ProgressInBar ? cb.PieceTransfer() : null;
            strip.ClipBar = t?.Fraction;
            strip.ClipRate = t == null ? 0 : ClipBridgeHost.PieceRate(t);
            strip.ClipDirection = t?.Direction ?? "send";
            strip.ClipFailed = t != null && (t.State == "failed" || t.State == "cancelled");
            // December 2026: the "!" when the last copy didn't go across; a running transfer fills the clip unless its bar is shown
            strip.ClipMissed = cb.PieceMissed;
            var fill = cb.PieceFill();
            strip.ClipFill = fill?.Fraction;
            strip.ClipFillDirection = fill?.Direction ?? "send";
        }

        void HideHover()
        {
            ClipBridgeHost.Shared.HoverOpen = false;
            peek.ResetCpu();
            Weather.HoverEnded();
            hoverTimer.Stop();
            hoverTarget = null; pendingHover = null;
            if (hover.Visible) hover.Hide();
        }

        int SpanSeconds => Prefs.HoverMinutes * 60;
        string SpanLabel => Prefs.HoverMinutes == 60 ? "last hour" : "last " + Prefs.HoverMinutes + " min";

        /// The last `seconds` of a once-a-second history, thinned to at most 360 points (each the highest in its stretch).
        double[] Span(History h, int? seconds = null)
        {
            var s = h.Suffix(seconds ?? SpanSeconds);
            const int most = 360;
            if (s.Length <= most) return s;
            var k = (int)Math.Ceiling(s.Length / (double)most);
            var outp = new List<double>();
            for (var i = 0; i < s.Length; i += k) { var m = 0.0; for (var j = i; j < Math.Min(i + k, s.Length); j++) m = Math.Max(m, s[j]); outp.Add(m); }
            return outp.ToArray();
        }

        static IEnumerable<string> AppLines(string title, List<ProcessPeek.Entry> list, Func<double, string> fmt)
        {
            if (list == null || list.Count == 0) yield break;
            var items = list.Select(e => (e.Name.Length > 22 ? e.Name.Substring(0, 21) + "…" : e.Name) + " " + fmt(e.Value)).ToList();
            yield return title + ": " + string.Join("  ·  ", items.Take(3));
            if (items.Count > 3) yield return "      " + string.Join("  ·  ", items.Skip(3));
        }

        /// The network panel's extra lines: this PC's address and VPN, the latency, and the apps with the most connections.
        static List<string> NetworkExtras()
        {
            var lines = new List<string>();
            if (Prefs.NetDetails) { lines.Add(NetAddresses.Line); lines.Add(LatencyProbe.Line); }
            if (Prefs.TopApps) lines.AddRange(NetTop.Lines);
            return lines;
        }

        HoverContent HoverContentFor(HoverTarget t)
        {
            var bits = Prefs.UseBits;
            Func<double, string> rate = v => Fmt.Rate(v, bits);
            var spanTitle = char.ToUpper(SpanLabel[0]) + SpanLabel.Substring(1);
            switch (t.Kind)
            {
                case HoverTarget.K.Network:
                {
                    var l = Net.Link(t.Id);
                    if (l != null)
                    {
                        var lines = new List<string>
                        {
                            "Upload " + rate(l.CurrentUp) + "  ·  Download " + rate(l.CurrentDown),
                            spanTitle + ": " + Fmt.Bytes(l.LongUp.Suffix(SpanSeconds).Sum()) + " sent · " + Fmt.Bytes(l.LongDown.Suffix(SpanSeconds).Sum()) + " received",
                            "All connections: ▲ " + rate(Net.CurrentUp) + "  ▼ " + rate(Net.CurrentDown),
                        };
                        if (l.Kind == NetLink.LinkKind.WiFi) { var w = NetworkMonitor.WiFiLine(); if (w != null) lines.Insert(0, w); }
                        lines.AddRange(NetworkExtras());
                        return new HoverContent
                        {
                            Title = l.Short + ": " + l.Name, Lines = lines.ToArray(), Timespan = SpanLabel,
                            Top = new HoverContent.Series { Label = "Upload", Values = Span(l.LongUp), Color = Prefs.UpColor, Format = rate },
                            Bottom = new HoverContent.Series { Label = "Download", Values = Span(l.LongDown), Color = Prefs.DownColor, Format = rate },
                        };
                    }
                    var ls = new List<string>
                    {
                        "Upload " + rate(Net.CurrentUp) + "  ·  Download " + rate(Net.CurrentDown),
                        spanTitle + ": " + Fmt.Bytes(Net.LongUp.Suffix(SpanSeconds).Sum()) + " sent · " + Fmt.Bytes(Net.LongDown.Suffix(SpanSeconds).Sum()) + " received",
                    };
                    var active = Net.ActiveLinks;
                    if (active.Any(a => a.Kind == NetLink.LinkKind.WiFi)) { var w = NetworkMonitor.WiFiLine(); if (w != null) ls.Insert(0, active.Count > 1 ? w.Replace("Network: ", "Wi‑Fi network: ") : w); }
                    if (active.Count > 1) foreach (var a in active) ls.Add(a.Short + ": ▲ " + rate(a.CurrentUp) + "  ▼ " + rate(a.CurrentDown));
                    ls.AddRange(NetworkExtras());
                    if (LidDisabled) ls.Add("Staying awake with the lid closed");
                    else if (Sleep.IsPreventing) ls.Add("Keeping PC awake");
                    return new HoverContent
                    {
                        Title = "Network", Lines = ls.ToArray(), Timespan = SpanLabel,
                        Top = new HoverContent.Series { Label = "Upload", Values = Span(Net.LongUp), Color = Prefs.UpColor, Format = rate },
                        Bottom = new HoverContent.Series { Label = "Download", Values = Span(Net.LongDown), Color = Prefs.DownColor, Format = rate },
                    };
                }
                case HoverTarget.K.Battery:
                {
                    var b = Battery ?? BatteryMonitor.Read();
                    if (b == null) return null;
                    var lines = BatteryMonitor.Describe(b).ToList();
                    var health = new List<string>();
                    if (b.CycleCount.HasValue) health.Add("Cycle count: " + b.CycleCount);
                    if (b.HealthPercent.HasValue) health.Add("Health: " + b.HealthPercent + "% of original capacity");
                    if (health.Count > 0) lines.Add(string.Join("  ·  ", health));
                    if (Prefs.BluetoothBatteries) lines.AddRange(BluetoothBatteries.Lines);
                    var secs = Prefs.HoverMinutes == 5 ? 600 : SpanSeconds;
                    var vals = Span(batteryHistory, secs);
                    Func<double, string> watts = Fmt.Watts;
                    return new HoverContent
                    {
                        Title = "Battery" + (b.Percent.HasValue ? ": " + b.Percent + "%" : ""), Lines = lines.ToArray(), Timespan = secs == 600 ? "last 10 min" : SpanLabel,
                        Top = new HoverContent.Series { Label = "Charging", Values = vals.Select(v => Math.Max(v, 0)).ToArray(), Color = Palette.SystemGreen, Format = watts },
                        Bottom = new HoverContent.Series { Label = "Discharging", Values = vals.Select(v => Math.Max(-v, 0)).ToArray(), Color = Palette.SystemOrange, Format = watts },
                    };
                }
                case HoverTarget.K.Cpu:
                {
                    Func<double, string> pct = Fmt.Pct;
                    var lines = new List<string> { "User " + pct(Cpu.User) + "  ·  System " + pct(Cpu.Sys) + "  ·  " + Cpu.Cores.Length + " logical processors" };
                    if (Cpu.Cores.Length > 0)
                    {
                        var i = Array.IndexOf(Cpu.Cores, Cpu.Cores.Max());
                        lines.Add("Busiest: #" + (i + 1) + " at " + pct(Cpu.Cores[i]));
                    }
                    if (Prefs.TopApps)
                    {
                        // 100% = one logical processor flat out
                        var top = peek.TopCpu();
                        if (top == null) lines.Add("Top apps: measuring…"); else lines.AddRange(AppLines("Top apps", top, v => (v * 100).ToString("0") + "%"));
                    }
                    return new HoverContent
                    {
                        Title = "CPU: " + pct(Cpu.Total), Lines = lines.ToArray(), Timespan = SpanLabel,
                        Top = new HoverContent.Series { Label = "User", Values = Span(Cpu.UserHistory), Color = Palette.SystemGreen, Format = pct },
                        Bottom = new HoverContent.Series { Label = "System", Values = Span(Cpu.SystemHistory), Color = Palette.SystemOrange, Format = pct },
                    };
                }
                case HoverTarget.K.Gpu:
                {
                    if (!Gpu.Available) return null;
                    Func<double, string> pct = Fmt.Pct, bytes = v => Fmt.Bytes(v);
                    var lines = new List<string> { Gpu.Name };
                    lines.Add("Memory in use: " + bytes(Gpu.Dedicated) + " dedicated" + (Gpu.MemoryTotal > 0 ? " of " + bytes(Gpu.MemoryTotal) : "") + "  ·  " + bytes(Gpu.Shared) + " shared");
                    lines.Add("Peak in the " + SpanLabel + ": " + pct(Gpu.History.Suffix(SpanSeconds).DefaultIfEmpty(0).Max()));
                    if (Prefs.TopApps) lines.AddRange(AppLines("Top apps", GpuTop.Entries, v => (v * 100).ToString("0") + "%"));
                    lines.Add("Load is the busiest engine (3D, video, copy or compute), as in Task Manager.");
                    return new HoverContent
                    {
                        Title = "GPU: " + pct(Gpu.Utilization), Lines = lines.ToArray(), Timespan = SpanLabel,
                        Top = new HoverContent.Series { Label = "Load", Values = Span(Gpu.History), Color = StripRenderer.GpuColor, Format = pct },
                        Bottom = new HoverContent.Series { Label = "Memory", Values = Span(Gpu.MemoryHistory), Color = StripRenderer.GpuMemoryColor, Format = bytes },
                    };
                }
                case HoverTarget.K.Memory:
                {
                    Func<double, string> bytes = v => Fmt.Bytes(v);
                    var lines = new List<string>
                    {
                        "Load: " + Mem.Load + "% (" + Mem.PressureName.ToLowerInvariant() + ")  ·  Available " + bytes(Mem.Available),
                        "Cached " + bytes(Mem.Cached) + "  ·  Committed " + bytes(Mem.CommitUsed) + " of " + bytes(Mem.CommitLimit),
                    };
                    if (Prefs.TopApps) lines.AddRange(AppLines("Top apps", peek.TopMemory(), bytes));
                    return new HoverContent
                    {
                        Title = "Memory: " + bytes(Mem.Used) + " of " + bytes(Mem.Total) + " in use", Lines = lines.ToArray(), Timespan = SpanLabel,
                        Top = new HoverContent.Series { Label = "In use", Values = Span(Mem.History), Color = strip.PressureColor(Mem.Pressure, false), Format = bytes },
                        Bottom = new HoverContent.Series { Label = "Committed", Values = Span(Mem.CommitHistory), Color = StripRenderer.CommitColor, Format = bytes },
                    };
                }
                case HoverTarget.K.ClipBridge:
                    return ClipBridgeHost.Shared.BuildHover();
                case HoverTarget.K.Weather:
                    return Weather.BuildHover();
                case HoverTarget.K.Thermal:
                {
                    if (!Thermal.Available) return null;
                    Func<double, string> deg = Deg, rpm = v => v.ToString("0") + " rpm";
                    var lines = new List<string>();
                    if (Thermal.Sys.HasValue) lines.Add("System: " + Deg(Thermal.Sys.Value) + "  ·  the hottest thermal zone" + (string.IsNullOrEmpty(Thermal.Zone) ? "" : " (" + Thermal.Zone.TrimStart('\\') + ")"));
                    if (Thermal.Gpu.HasValue) lines.Add("GPU: " + Deg(Thermal.Gpu.Value) + (Thermal.FanRpm.HasValue ? "  ·  its fan: " + (Thermal.FanRpm.Value < 50 ? "off" : rpm(Thermal.FanRpm.Value)) : ""));
                    lines.Add("Windows shares these without admin rights; CPU and case fan speeds it doesn't.");
                    var fanChart = Thermal.FanRpm.HasValue && !(Thermal.Sys.HasValue && Thermal.Gpu.HasValue);
                    return new HoverContent
                    {
                        Title = "Temperature" + (Thermal.Hottest.HasValue ? ": " + Deg(Thermal.Hottest.Value) : ""), Lines = lines.ToArray(), Timespan = SpanLabel,
                        Top = Thermal.Sys.HasValue ? new HoverContent.Series { Label = "System", Values = Span(Thermal.SystemHistory), Color = Palette.SystemOrange, Format = deg }
                                                   : new HoverContent.Series { Label = "GPU", Values = Span(Thermal.GpuHistory), Color = StripRenderer.GpuColor, Format = deg },
                        Bottom = fanChart ? new HoverContent.Series { Label = "GPU fan", Values = Span(Thermal.FanHistory), Color = Color.FromArgb(48, 176, 199), Format = rpm }
                                          : new HoverContent.Series { Label = Thermal.Sys.HasValue ? "GPU" : "", Values = Thermal.Sys.HasValue ? Span(Thermal.GpuHistory) : new double[0], Color = StripRenderer.GpuColor, Format = deg },
                    };
                }
                case HoverTarget.K.Boost:
                    switch (Prefs.BoostMetric)
                    {
                        case BoostMetric.Temperature:
                        case BoostMetric.Fan: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Thermal });
                        case BoostMetric.Memory: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Memory });
                        case BoostMetric.Gpu: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Gpu });
                        case BoostMetric.Network:
                        case BoostMetric.Download: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Network });
                        case BoostMetric.Battery: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Battery });
                        default: return HoverContentFor(new HoverTarget { Kind = HoverTarget.K.Cpu });
                    }
                case HoverTarget.K.LightSwitch:
                case HoverTarget.K.SnowSwitch:
                {
                    var empty = new HoverContent.Series { Label = "", Values = new double[0], Color = Color.Transparent, Format = v => "" };
                    var s = SwitchHover(t.Kind == HoverTarget.K.SnowSwitch, LightsController.Shared.SnowLevel);
                    return new HoverContent { Title = s.Item1, Lines = s.Item2, Top = empty, Bottom = empty, Timespan = "", ShowsChart = false };
                }
                case HoverTarget.K.Alerts:
                {
                    if (Alerts.Active.Count == 0) return null;
                    var empty = new HoverContent.Series { Label = "", Values = new double[0], Color = Color.Transparent, Format = v => "" };
                    return new HoverContent
                    {
                        Title = Alerts.Active.Count == 1 ? "Alert" : Alerts.Active.Count + " alerts",
                        Lines = Alerts.Active.Select(a => "⚠ " + a.Message).Concat(new[] { "Change these in Settings ▸ Alerts." }).ToArray(),
                        Top = empty, Bottom = empty, Timespan = "", ShowsChart = false,
                    };
                }
                default:
                {
                    var d = Disk.Drives.FirstOrDefault(x => x.Key == t.Id);
                    if (d == null) return null;
                    Disk.ReadHistory.TryGetValue(d.Key, out var r);
                    Disk.WriteHistory.TryGetValue(d.Key, out var w);
                    r = r ?? new History(60); w = w ?? new History(60);
                    Func<double, string> dr = v => Fmt.Rate(v, false);
                    var lines = new List<string> { "Disk " + d.Number + "  ·  " + d.Kind + "  ·  " + Fmt.Bytes(d.Size) };
                    var vols = Disk.Volumes(d);
                    if (vols.Count == 0) lines.Add("No mounted volumes");
                    foreach (var v in vols.Take(4)) lines.Add(v.Name + " (" + v.Mount + "), " + Fmt.Bytes(v.Free) + " free of " + Fmt.Bytes(v.Total));
                    lines.Add("Last second: read " + dr(r.Last) + " · write " + dr(w.Last));
                    return new HoverContent
                    {
                        Title = d.Name, Lines = lines.ToArray(), Timespan = "last 60 s",
                        Top = new HoverContent.Series { Label = "Read", Values = r.Values, Color = DiskColor(d), Format = dr },
                        Bottom = new HoverContent.Series { Label = "Write", Values = w.Values, Color = Palette.SystemPink, Format = dr },
                    };
                }
            }
        }

        /// Settings ▸ Taskbar ▸ Hover Graphs ▸ Export: the last hour, one row a second, as a CSV file.
        public void ExportHistory()
        {
            using (var dlg = new SaveFileDialog { Filter = "CSV file (*.csv)|*.csv", FileName = "BoostBar history " + DateTime.Now.ToString("yyyy-MM-dd HHmm") + ".csv" })
            {
                if (dlg.ShowDialog() != DialogResult.OK) return;
                const int n = 3600;
                double[] Col(History h) { var s = h.Suffix(n); return Enumerable.Repeat(double.NaN, n - s.Length).Concat(s).ToArray(); }
                var ci = System.Globalization.CultureInfo.InvariantCulture;
                var cols = new (string Name, double[] V, Func<double, string> F)[]
                {
                    ("cpu_percent", Col(Cpu.TotalHistory), v => (v * 100).ToString("0.0", ci)),
                    ("cpu_user_percent", Col(Cpu.UserHistory), v => (v * 100).ToString("0.0", ci)),
                    ("cpu_system_percent", Col(Cpu.SystemHistory), v => (v * 100).ToString("0.0", ci)),
                    ("memory_in_use_bytes", Col(Mem.History), v => v.ToString("0", ci)),
                    ("committed_bytes", Col(Mem.CommitHistory), v => v.ToString("0", ci)),
                    ("gpu_percent", Col(Gpu.History), v => (v * 100).ToString("0.0", ci)),
                    ("gpu_memory_bytes", Col(Gpu.MemoryHistory), v => v.ToString("0", ci)),
                    ("net_up_bytes_per_s", Col(Net.LongUp), v => v.ToString("0", ci)),
                    ("net_down_bytes_per_s", Col(Net.LongDown), v => v.ToString("0", ci)),
                    ("battery_watts", Col(batteryHistory), v => v.ToString("0.00", ci)),
                    ("system_temp_c", Col(Thermal.SystemHistory), v => v > 0 ? v.ToString("0.0", ci) : ""),
                    ("gpu_temp_c", Col(Thermal.GpuHistory), v => v > 0 ? v.ToString("0.0", ci) : ""),
                };
                var sb = new System.Text.StringBuilder("time," + string.Join(",", cols.Select(c => c.Name)) + "\n");
                var end = DateTime.Now;
                for (var i = 0; i < n; i++)
                {
                    var row = cols.Select(c => double.IsNaN(c.V[i]) ? "" : c.F(c.V[i])).ToArray();
                    if (row.All(x => x == "")) continue;
                    sb.Append(end.AddSeconds(i - n + 1).ToString("yyyy-MM-ddTHH:mm:ss", ci)).Append(',').Append(string.Join(",", row)).Append('\n');
                }
                try { System.IO.File.WriteAllText(dlg.FileName, sb.ToString()); }
                catch (Exception e) { Updater.Alert("Couldn't save the history", e.Message); }
            }
        }

        // ---------------- menu ----------------

        void ShowMenu(Point screen)
        {
            HideHover();
            // the menu needs our app in front to close properly when you click elsewhere
            var f = Form.ActiveForm;
            menu.Show(screen);
        }

        ToolStripMenuItem Item(string text, Action act, bool check = false, bool enabled = true)
        {
            var i = new ToolStripMenuItem(text) { Checked = check, Enabled = enabled };
            if (act != null) i.Click += (s, e) => act();
            return i;
        }

        ToolStripItem Info(string text)
        {
            var i = new ToolStripMenuItem(text) { Enabled = false };
            return i;
        }

        Timer menuCpuTimer;

        /// Readouts in the menu, only for what the taskbar strip isn't already showing: a gauge that's on screen
        /// doesn't need repeating here, and one that's hidden still gets a line.
        void AddReadouts()
        {
            if (!IsSegmentShown(Segment.Network))
            {
                var bits = Prefs.UseBits;
                menu.Items.Add(Info("▲ " + Fmt.Rate(Net.CurrentUp, bits, Prefs.NetUnit) + "    ▼ " + Fmt.Rate(Net.CurrentDown, bits, Prefs.NetUnit)));
            }
            if (!IsSegmentShown(Segment.Battery) && Battery != null) foreach (var l in BatteryMonitor.Describe(Battery)) menu.Items.Add(Info(l));
            if (!IsSegmentShown(Segment.Cpu))
            {
                // the meter isn't running, so take a fresh half-second reading now (kept updated while the menu is open)
                Cpu.Sample();
                var line = Info("CPU: measuring…");
                menu.Items.Add(line);
                menuCpuTimer?.Dispose();
                menuCpuTimer = new Timer { Interval = 500 };
                menuCpuTimer.Tick += (s, e) =>
                {
                    if (!menuOpen || line.IsDisposed) { menuCpuTimer.Stop(); return; }
                    Cpu.Sample();
                    line.Text = "CPU: " + Fmt.Pct(Cpu.Total) + "  ·  User " + Fmt.Pct(Cpu.User) + "  ·  System " + Fmt.Pct(Cpu.Sys);
                };
                menuCpuTimer.Start();
            }
            if (!IsSegmentShown(Segment.Gpu) && Gpu.Available)
                menu.Items.Add(Info("GPU: " + Fmt.Pct(Gpu.Utilization) + "  ·  " + Gpu.Name));
            if (!IsSegmentShown(Segment.Memory))
                menu.Items.Add(Info("Memory: " + Fmt.Bytes(Mem.Used) + " of " + Fmt.Bytes(Mem.Total) + " in use  ·  load " + Mem.Load + "%"));
            if (!IsSegmentShown(Segment.Disks))
            {
                try
                {
                    var root = System.IO.Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.System));
                    var d = new System.IO.DriveInfo(root);
                    if (d.IsReady) menu.Items.Add(Info((string.IsNullOrEmpty(d.VolumeLabel) ? "System drive" : d.VolumeLabel) + " (" + root.TrimEnd('\\') + "), " +
                                                       Fmt.Bytes(d.AvailableFreeSpace) + " free of " + Fmt.Bytes(d.TotalSize)));
                }
                catch { }
            }
        }

        void BuildMenu()
        {
            menu.Items.Clear();
            SyncLid();
            menu.Items.Add(Item("About BoostBar " + Updater.CurrentVersion + "…", ShowAbout));
            foreach (var a in Alerts.Active)
                menu.Items.Add(new ToolStripMenuItem("⚠  " + a.Message, null, (s, e) => SettingsForm.ShowShared("Alerts")) { ForeColor = Color.Firebrick });
            // December 2026: ClipBridge: a copy older than 2 minutes that another machine still holds can be fetched here
            var olderCopy = ClipBridgeHost.Shared.OlderGetText;
            if (olderCopy != null) menu.Items.Add(Item(olderCopy, ClipBridgeHost.Shared.GetOlder));
            AddReadouts();
            menu.Items.Add(new ToolStripSeparator());
            var head = new ToolStripMenuItem("KEEP AWAKE") { Enabled = false };
            head.Font = new Font(menu.Font.FontFamily, menu.Font.Size * 0.85f, FontStyle.Bold);
            menu.Items.Add(head);
            var title = "Keep PC Awake";
            if (Sleep.Until.HasValue) title += " (until " + Sleep.Until.Value.ToShortTimeString() + ")";
            menu.Items.Add(Item(title, ToggleKeepAwake, Sleep.IsPreventing));
            var forItem = new ToolStripMenuItem("Keep Awake For");
            foreach (var d in AwakeDurations.Skip(1)) { var m = d.Minutes; forItem.DropDownItems.Add(Item(d.Label, () => KeepAwakeFor(m))); }
            forItem.Enabled = Sleep.IsPreventing;      // these go with Keep PC Awake: greyed out while it's off
            menu.Items.Add(forItem);
            menu.Items.Add(Item("Keep Display On Too", () => SetKeepDisplayAwake(!Sleep.KeepDisplayAwake), Sleep.KeepDisplayAwake, Sleep.IsPreventing));
            if (LidSleep.Available) menu.Items.Add(Item("Stay Awake With Lid Closed", ToggleLidSleep, LidDisabled, Sleep.IsPreventing));
            if (LightPrefs.Enabled || LightPrefs.SnowOwnSwitch)
            {
                menu.Items.Add(new ToolStripSeparator());
                if (LightPrefs.Enabled) menu.Items.Add(Item("Holiday Lights", () => LightPrefs.On = !LightPrefs.On, LightPrefs.On));
                if (LightPrefs.SnowOwnSwitch) menu.Items.Add(Item("Snow", () => LightPrefs.SnowOn = !LightPrefs.SnowOn, LightPrefs.SnowOn));
            }
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(Item("Settings…", () => SettingsForm.ShowShared(null)));
            menu.Items.Add(Item("Check for Updates…", () => Updater.Check(true)));
            menu.Items.Add(Item("Buy Mac an Energy Drink ⚡…", ShowAbout));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(Item("Quit BoostBar", () => Application.Exit()));
        }

        // ---------------- actions ----------------

        public void ToggleKeepAwake() { if (Sleep.IsPreventing) EndKeepAwake(); else Sleep.Prevent(null); }
        public void KeepAwakeFor(int? minutes) => Sleep.Prevent(minutes.HasValue ? TimeSpan.FromMinutes(minutes.Value) : (TimeSpan?)null);
        public void SetKeepDisplayAwake(bool on) { Sleep.KeepDisplayAwake = on; Prefs.KeepDisplayAwake = on; }

        public void ToggleLidSleep()
        {
            var disable = !LidSleep.On;
            if (disable && !Prefs.GetBool("lidWarningShown", false))
            {
                var r = MessageBox.Show(
                    "This sets your power plan's “When I close the lid” action to “Do nothing”, plugged in and on battery, " +
                    "so the PC keeps running with the lid closed. It stays that way after quitting or restarting until you turn it off here " +
                    "(BoostBar then puts back your previous setting).\n\nTurning off Keep PC Awake ends this too.\n\n" +
                    "Don't put a running laptop in a bag with this on; it can overheat and drain the battery.",
                    "Stay awake with the lid closed?", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning);
                if (r != DialogResult.OK) { SettingsForm.RefreshOpen(); return; }
                Prefs.SetBool("lidWarningShown", true);
            }
            if (!LidSleep.Set(disable))
                Updater.Alert("Couldn't change the lid setting", "Windows didn't allow the change. Your power plan may be managed by your organization.");
            LidDisabled = LidSleep.On;
            ScreenSavers.MigrateRenamed();
            ApplySettings();
            SettingsForm.RefreshOpen();
        }

        public void SetPlacementFloating(bool floating) { Prefs.Placement = floating ? 1 : 0; }

        void HotCorner(Corner c, Screen screen)
        {
            if (c == Prefs.CornerSaver)
            {
                Toast.Flash("Screen saver…", c, screen);
                var t = new Timer { Interval = 500 };
                t.Tick += (s, e) => { t.Stop(); t.Dispose(); ScreenSavers.StartNow(); };
                t.Start();
                return;
            }
            if (c == Prefs.CornerSleep)
            {
                if (!EndKeepAwake()) return;
                Toast.Flash("Sleeping…", c, screen);
                var t = new Timer { Interval = 800 };
                t.Tick += (s, e) => { t.Stop(); t.Dispose(); SleepNow.Go(); };
                t.Start();
                return;
            }
            if (c == Prefs.CornerAwake)
            {
                ToggleKeepAwake();
                Toast.Flash(Sleep.IsPreventing ? "☕  Keep Awake ON" : "🌙  Keep Awake OFF", c, screen);
            }
        }

        public string NetworkSummary()
        {
            var l = Net.ActiveLinks;
            if (l.Count == 0) return "No active connections right now.";
            var list = string.Join(", ", l.Select(x => x.Short + " (" + x.Name + ")"));
            return l.Count > 1 ? "Connected now: " + list + ". Separate graphs show when two or more are connected."
                               : "Connected now: " + list + ". A second connection gets its own graph.";
        }

        public bool IsSegmentShown(Segment s)
        {
            switch (s)
            {
                case Segment.Eyes: return Prefs.ShowEyes;
                case Segment.Network: return Prefs.ShowNetwork;
                case Segment.Battery: return Prefs.ShowBattery && BatteryMonitor.HasBattery;
                case Segment.Disks: return Prefs.ShowDisks;
                case Segment.Memory: return Prefs.ShowMemory;
                case Segment.Gpu: return Prefs.ShowGPU && Gpu.Available;
                case Segment.Boost: return Prefs.ShowBoost;
                case Segment.Thermal: return Prefs.ShowThermal && Thermal.Available;
                case Segment.Weather: return Prefs.ShowWeather;
                case Segment.Lights: return LightPrefs.Enabled || LightPrefs.SnowOwnSwitch;
                case Segment.ClipBridge: return ClipBridgeHost.Shared.ShowsPiece;
                default: return Prefs.ShowCPU;
            }
        }
    }
}
