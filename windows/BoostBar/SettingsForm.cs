using System;
using System.Collections.Generic;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;

namespace BoostBar
{
    /// BoostBar ▸ Settings… — every option, grouped in tabs (the same grouping as the Mac version).
    class SettingsForm : Form
    {
        static SettingsForm shared;
        readonly TabControl tabs = new TabControl { Dock = DockStyle.Fill };
        readonly List<Action> refreshers = new List<Action>();
        readonly Dictionary<string, Action<Pane>> builders = new Dictionary<string, Action<Pane>>();
        readonly Dictionary<string, Pane> panes = new Dictionary<string, Pane>();
        bool loading;
        string saverScene = "cars";
        string diskKeys = "";
        const string DisksTab = "Network & Disks";
        /// Folds (see Pane.Fold) the user has opened; kept here so they stay open when a tab is rebuilt.
        readonly HashSet<string> openFolds = new HashSet<string>();
        /// Shows every fold open (the settings snapshots, to check what's inside them).
        static bool expandAll;

        public static void ShowShared(string tab)
        {
            // follows Windows' light or dark app mode, as the Mac's Settings follows macOS
            if (shared != null && !shared.IsDisposed && shared.dark != Theme.AppsUseDark && !shared.Visible) { shared.Dispose(); shared = null; }
            if (shared == null || shared.IsDisposed) shared = new SettingsForm();
            if (tab != null) shared.Select(tab);
            shared.RefreshAll();
            shared.Show();
            if (shared.WindowState == FormWindowState.Minimized) shared.WindowState = FormWindowState.Normal;
            shared.Activate();
        }

        public static void RefreshOpen() { if (shared != null && !shared.IsDisposed && shared.Visible) shared.RefreshAll(); }
        /// Builds a tab again (its rows change with the app's state: ClipBridge's, as it starts or machines come and go).
        public static void RebuildOpen(string tab)
        {
            if (shared == null || shared.IsDisposed || !shared.panes.ContainsKey(tab)) return;
            if (shared.IsHandleCreated) shared.BeginInvoke((Action)(() => { if (!shared.IsDisposed) shared.Rebuild(tab); }));   // not from inside one of its own controls' events
            else shared.Rebuild(tab);
        }

        public void Select(string tab)
        {
            foreach (TabPage p in tabs.TabPages) if (p.Name == tab) tabs.SelectedTab = p;
        }

        public SettingsForm(bool forSnapshot = false)
        {
            Text = "BoostBar Settings";
            Icon = App.AppIcon(32);
            AutoScaleMode = AutoScaleMode.Dpi;
            Font = new Font("Segoe UI", 9f);
            ClientSize = new Size(750, 680);   // 25% wider than 1.3.74
            MinimumSize = new Size(640, 420);
            StartPosition = FormStartPosition.CenterScreen;
            Controls.Add(tabs);
            // by what you'd go looking for: the app itself, the strip as a whole, each group of meters, then the extras
            Add("General", BuildGeneral);
            Add("Taskbar", BuildTaskbar);
            Add("CPU & GPU", BuildCpu);
            Add("System", p => { BuildMemory(p); BuildThermal(p); BuildBattery(p); });
            Add(DisksTab, p => { BuildNetwork(p); BuildDisks(p); });
            Add("Weather", BuildWeather);
            Add("Alerts", BuildAlerts);
            Add("Eyes", BuildEyes);
            Add("Lights", BuildLights);
            Add("ClipBridge", BuildClipBridge);
            Add("Screen Saver", BuildSaver);
            Add("Sleep & Scrolling", p => { BuildSleep(p); BuildScrolling(p); });
            RefreshAll();
            if (dark)
            {
                BackColor = Theme.DarkBack;
                tabs.DrawMode = TabDrawMode.OwnerDrawFixed;
                tabs.DrawItem += (s, e) =>
                {
                    var page = tabs.TabPages[e.Index];
                    var sel = e.Index == tabs.SelectedIndex;
                    using (var bg = new SolidBrush(sel ? Theme.DarkBack : Theme.DarkField)) e.Graphics.FillRectangle(bg, e.Bounds);
                    TextRenderer.DrawText(e.Graphics, page.Text, Font, e.Bounds, sel ? Color.White : Theme.DarkGray,
                        TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                };
                Theme.Darken(this);
                HandleCreated += (s, e) => Theme.TitleBar(this, true);
            }
        }

        /// Built for dark mode (Windows Settings > Personalization > Colors > app mode).
        readonly bool dark = Theme.AppsUseDark;

        void Add(string title, Action<Pane> build)
        {
            var page = new TabPage(title.Replace("&", "&&")) { Name = title, BackColor = SystemColors.Window, Padding = new Padding(0) };
            var pane = new Pane(this, page);
            builders[title] = p => { build(p); p.EndFold(); };
            panes[title] = pane;
            builders[title](pane);
            tabs.TabPages.Add(page);
        }

        void Rebuild(string title)
        {
            var p = panes[title];
            p.Clear();
            builders[title](p);
            if (dark) Theme.Darken(p.Flow);
            RefreshAll();
        }

        void RefreshAll()
        {
            var keys = string.Join(",", App.Shared?.Disk.Drives.Select(d => d.Key) ?? new string[0]);
            if (keys != diskKeys && panes.ContainsKey(DisksTab)) { diskKeys = keys; var p = panes[DisksTab]; p.Clear(); builders[DisksTab](p); if (dark) Theme.Darken(p.Flow); }
            loading = true;
            try { foreach (var p in panes.Values) foreach (var r in p.Refreshers) r(); }
            finally { loading = false; }
        }

        // ------------------------------------------------------------------ pane builder

        class Pane
        {
            readonly SettingsForm form;
            public readonly FlowLayoutPanel Flow;
            public readonly List<Action> Refreshers = new List<Action>();
            const int Width = 675;

            public Pane(SettingsForm f, TabPage page)
            {
                form = f;
                Flow = new FlowLayoutPanel
                {
                    Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true,
                    Padding = new Padding(18, 10, 18, 18), BackColor = SystemColors.Window,
                };
                page.Controls.Add(Flow);
            }

            public void Clear() { Flow.Controls.Clear(); Refreshers.Clear(); foldLabel = null; HasFolds = false; }
            bool Loading => form.loading;

            Label foldLabel; string foldText; int foldStart;
            public bool HasFolds;

            /// Everything added from here to the next header (or the end of the tab) stays folded away under this title
            /// until the title is clicked: for the options that are rarely changed, as on the Mac.
            public void Fold(string text)
            {
                EndFold();
                foldLabel = new Label
                {
                    AutoSize = true, UseMnemonic = false, Cursor = Cursors.Hand, ForeColor = SystemColors.GrayText,
                    Font = new Font("Segoe UI Semibold", 9.5f), Margin = new Padding(0, 8, 0, 2),
                };
                Flow.Controls.Add(foldLabel);
                foldText = text; foldStart = Flow.Controls.Count; HasFolds = true;
            }

            public void EndFold()
            {
                if (foldLabel == null) return;
                var label = foldLabel; var text = foldText; var f = form;
                var members = new List<Control>();
                for (var i = foldStart; i < Flow.Controls.Count; i++) members.Add(Flow.Controls[i]);
                foldLabel = null;
                Action apply = () =>
                {
                    var open = expandAll || f.openFolds.Contains(text);
                    label.Text = (open ? "▾ " : "▸ ") + text;
                    foreach (var m in members) m.Visible = open;
                };
                label.Click += (s, e) => { if (!f.openFolds.Remove(text)) f.openFolds.Add(text); apply(); };
                apply();
                Refreshers.Add(apply);
            }

            public void Header(string text)
            {
                EndFold();
                Flow.Controls.Add(new Label
                {
                    Text = text, AutoSize = true, Font = new Font("Segoe UI Semibold", 10.5f),
                    Margin = new Padding(0, Flow.Controls.Count == 0 ? 4 : 16, 0, 4),
                });
            }

            public void Note(string text, bool small = false)
            {
                Flow.Controls.Add(new Label
                {
                    Text = text, AutoSize = true, MaximumSize = new Size(Width, 0), ForeColor = SystemColors.GrayText, UseMnemonic = false,
                    Font = small ? new Font("Segoe UI", 8.5f) : null, Margin = new Padding(2, 2, 0, 6),
                });
            }

            public Label Dynamic(Func<string> text)
            {
                var l = new Label { AutoSize = true, MaximumSize = new Size(Width, 0), ForeColor = SystemColors.GrayText, UseMnemonic = false, Margin = new Padding(2, 2, 0, 6) };
                Flow.Controls.Add(l);
                Refreshers.Add(() => l.Text = text());
                return l;
            }

            public CheckBox Check(string text, Func<bool> get, Action<bool> set, bool indent = false, Func<bool> enabled = null)
            {
                var c = new CheckBox { Text = text, AutoSize = true, MaximumSize = new Size(Width, 0), Margin = new Padding(indent ? 22 : 2, 3, 0, 3) };
                c.CheckedChanged += (s, e) => { if (!Loading) { set(c.Checked); form.RefreshAll(); } };
                Flow.Controls.Add(c);
                Refreshers.Add(() => { c.Checked = get(); if (enabled != null) c.Enabled = enabled(); });
                return c;
            }

            Panel Row(string label, Control control, int labelWidth = 200)
            {
                var row = new Panel { Width = Width, Height = Math.Max(28, control.Height + 6), Margin = new Padding(0, 2, 0, 2) };
                var l = new Label { Text = label, AutoSize = false, Width = labelWidth, Height = row.Height, TextAlign = ContentAlignment.MiddleLeft, Left = 2 };
                control.Left = labelWidth + 6;
                control.Top = (row.Height - control.Height) / 2;
                row.Controls.Add(l); row.Controls.Add(control);
                Flow.Controls.Add(row);
                return row;
            }

            public ComboBox Popup(string label, string[] items, Func<int> get, Action<int> set, Func<bool> enabled = null)
            {
                var c = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 320 };
                c.Items.AddRange(items);
                c.SelectedIndexChanged += (s, e) => { if (!Loading && c.SelectedIndex >= 0) { set(c.SelectedIndex); form.RefreshAll(); } };
                Row(label, c);
                Refreshers.Add(() => { var i = get(); if (i >= 0 && i < c.Items.Count) c.SelectedIndex = i; if (enabled != null) c.Enabled = enabled(); });
                return c;
            }

            /// A slider from `min` to `max` (optionally logarithmic), with a live value label.
            public void Slider(string label, double min, double max, Func<double> get, Action<double> set, Func<double, string> fmt, bool log = false)
            {
                var host = new Panel { Width = 420, Height = 32 };
                var t = new TrackBar { Minimum = 0, Maximum = 1000, TickStyle = TickStyle.None, Width = 320, Left = 0, Top = 0, AutoSize = false, Height = 30 };
                var v = new Label { AutoSize = false, Width = 90, Left = 326, Top = 6, Height = 20 };
                host.Controls.Add(t); host.Controls.Add(v);
                double ToVal(int p) => log ? Math.Exp(Math.Log(min) + (Math.Log(max) - Math.Log(min)) * p / 1000.0) : min + (max - min) * p / 1000.0;
                int ToPos(double x) => (int)Math.Round(Math.Max(0, Math.Min(1000, log ? (Math.Log(x) - Math.Log(min)) / (Math.Log(max) - Math.Log(min)) * 1000 : (x - min) / (max - min) * 1000)));
                t.ValueChanged += (s, e) => { v.Text = fmt(ToVal(t.Value)); if (!Loading) set(ToVal(t.Value)); };
                Row(label, host);
                Refreshers.Add(() => { t.Value = ToPos(get()); v.Text = fmt(get()); });
            }

            /// A labelled one-line text box; `set` runs when editing ends (Enter, Tab, or a click elsewhere).
            public TextBox Text(string label, string placeholder, Func<string> get, Action<string> set, int width = 320)
            {
                var t = new TextBox { Width = width };
                string shown = null;
                void Commit() { var v = t.Text.Trim(); if (v == shown) return; shown = v; set(v); form.RefreshAll(); }
                t.Leave += (s, e) => Commit();
                t.KeyDown += (s, e) => { if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; Commit(); } };
                Row(label, t);
                if (!string.IsNullOrEmpty(placeholder))
                    Flow.Controls.Add(new Label { Text = placeholder, AutoSize = true, MaximumSize = new Size(Width, 0), ForeColor = SystemColors.GrayText, UseMnemonic = false,
                                                  Font = new Font("Segoe UI", 8.5f), Margin = new Padding(208, 0, 0, 4) });
                Refreshers.Add(() => { if (!t.Focused) { shown = get(); t.Text = shown; } });      // never yank text from under the cursor
                return t;
            }

            public Button Button(string text, Action act)
            {
                var b = new Button { Text = text, AutoSize = true, Margin = new Padding(2, 6, 0, 4), Padding = new Padding(8, 2, 8, 2) };
                b.Click += (s, e) => { act(); form.RefreshAll(); };
                Flow.Controls.Add(b);
                return b;
            }

            /// December 2026: the one button a pane wants found: large, filled blue, white bold title, darker on hover.
            public Button Prominent(string text, Action act, bool indent = false, Func<bool> enabled = null)
            {
                Color blue = Color.FromArgb(0, 103, 192), hover = Color.FromArgb(0, 84, 160), off = Color.FromArgb(160, 160, 160);
                var b = new Button
                {
                    Text = text, AutoSize = false, Width = 150, Height = 38, FlatStyle = FlatStyle.Flat, BackColor = blue, ForeColor = Color.White,
                    Font = new Font("Segoe UI Semibold", 11f), Cursor = Cursors.Hand, UseMnemonic = false,
                    Margin = new Padding(indent ? 22 : 2, 8, 0, 4),
                };
                b.FlatAppearance.BorderSize = 0;
                b.FlatAppearance.MouseOverBackColor = hover;
                b.FlatAppearance.MouseDownBackColor = hover;
                b.Click += (s, e) => { act(); form.RefreshAll(); };
                Flow.Controls.Add(b);
                if (enabled != null) Refreshers.Add(() => { b.Enabled = enabled(); b.BackColor = b.Enabled ? blue : off; });
                return b;
            }

            public void Buttons(params (string Text, Action Act)[] list)
            {
                var row = new FlowLayoutPanel { AutoSize = true, WrapContents = true, MaximumSize = new Size(Width, 0), Margin = new Padding(0, 6, 0, 4) };
                foreach (var (text, act) in list)
                {
                    var b = new Button { Text = text, AutoSize = true, Padding = new Padding(8, 2, 8, 2), Margin = new Padding(2, 0, 6, 4) };
                    b.Click += (s, e) => { act(); form.RefreshAll(); };
                    row.Controls.Add(b);
                }
                Flow.Controls.Add(row);
            }

            public void Add(Control c) { Flow.Controls.Add(c); }

            /// Checkboxes in a grid (two columns by default), each with a tooltip; one refresher for all of them.
            public void CheckGrid((string Text, string Tip, Func<bool> Get, Action<bool> Set)[] items, int cols = 2, Func<bool> enabled = null, Action<int, bool> hover = null)
            {
                var grid = new TableLayoutPanel { ColumnCount = cols, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = new Padding(0, 2, 0, 4) };
                for (var c = 0; c < cols; c++) grid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 300));
                var rows = (items.Length + cols - 1) / cols;
                var tips = new ToolTip();
                var boxes = new List<CheckBox>();
                for (var k = 0; k < items.Length; k++)
                {
                    var it = items[k];
                    var cb = new CheckBox { Text = it.Text, AutoSize = true, Margin = new Padding(2, 3, 0, 3) };
                    tips.SetToolTip(cb, it.Tip);
                    var index = k;
                    if (hover != null) { cb.MouseEnter += (s, e) => hover(index, true); cb.MouseLeave += (s, e) => hover(index, false); }
                    cb.CheckedChanged += (s, e) => { if (!Loading) { it.Set(cb.Checked); form.RefreshAll(); } };
                    grid.Controls.Add(cb, k / rows, k % rows);     // down the first column, then the second
                    boxes.Add(cb);
                }
                Flow.Controls.Add(grid);
                Refreshers.Add(() => { for (var k = 0; k < items.Length; k++) { boxes[k].Checked = items[k].Get(); if (enabled != null) boxes[k].Enabled = enabled(); } });
            }
        }

        static string[] ColorNames => Palette.Named.Select(n => n.Name).ToArray();
        static int ColorIndex(string name) { var i = Array.FindIndex(Palette.Named, n => n.Name == name); return i < 0 ? 0 : i; }
        static string[] CornerNames => HotCorners.Names.Select(n => n.Name).ToArray();

        // ------------------------------------------------------------------ tabs

        /// ClipBridge: copy on one machine, paste on another (see ClipBridgeHost.cs). Every setting is here; none in the
        /// menu. Built again as ClipBridge starts and as machines come and go.
        void BuildClipBridge(Pane p)
        {
            var cb = ClipBridgeHost.Shared;
            p.Header("ClipBridge");
            p.Check("Enable ClipBridge", () => ClipBridgeHost.Enabled, on => cb.SetEnabled(on));
            p.Note("Copy on one of your machines and paste on another: Windows PCs, Macs and Linux machines running ClipBridge. Copies go straight between your own machines, over your network or by Bluetooth, encrypted. No server carries them.");
            p.Check("Show the paperclip on the taskbar", () => ClipBridgeHost.ShowInBar, on => { ClipBridgeHost.ShowInBar = on; cb.Apply(); }, indent: true, enabled: () => ClipBridgeHost.Enabled);
            // December 2026: Pair is the one thing to find here, so it sits in the top block, big and blue. No pause:
            // Enable ClipBridge is the on/off.
            p.Prominent("Pair", cb.AddMachine, indent: true, enabled: () => ClipBridgeHost.Enabled && cb.Running);
            p.Note("Put the other machine next to this one and press Pair on both.");
            if (!cb.Running) { p.Dynamic(() => cb.StatusText); return; }
            var e = cb.Engine;

            p.Header("Status");
            p.Dynamic(() => cb.StatusText);
            p.Buttons(("Speed Test…", cb.SpeedTest));

            p.Header("Machines");
            var machines = cb.Machines();
            if (machines.Count == 0) p.Note(cb.InGroup ? "No other machines in the group yet." : "No machines yet. Press Pair above.");
            foreach (var m in machines)
            {
                var id = m.Item1;
                var row = new FlowLayoutPanel { FlowDirection = FlowDirection.LeftToRight, WrapContents = false, AutoSize = true, Margin = new Padding(0, 2, 0, 2) };
                row.Controls.Add(new Label { Text = m.Item2, AutoSize = false, Width = 420, Height = 26, TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true, UseMnemonic = false });
                var remove = new Button { Text = "Remove…", AutoSize = true, Padding = new Padding(8, 2, 8, 2) };
                remove.Click += (s, a) => cb.RemoveMember(id);
                row.Controls.Add(remove);
                p.Add(row);
            }
            if (cb.InGroup) p.Button("Leave Group…", cb.LeaveGroup);

            p.Header("Copying");
            p.Check("Send formatting with text", () => !e.PlainOnly, on => e.Store.Set("plain_only", !on));
            var keeps = new[] { 120, 300, 900 };
            p.Popup("Keep copies for", new[] { "2 minutes (like Apple's own sync)", "5 minutes", "15 minutes" },
                    () => Math.Max(0, Array.IndexOf(keeps, (int)e.KeepSeconds)), i => e.Store.Set("keep_time", keeps[i]));
            var notices = new[] { "every", "slow", "off" };
            p.Popup("Notice", new[] { "Every copy and paste", "Only transfers over 1 second", "Off" },
                    () => Math.Max(0, Array.IndexOf(notices, e.PasteNotice)), i => e.Store.Set("paste_notice", notices[i]));
            p.Note("The paperclip rests white while another machine is linked by the network, and blue when the only links are Bluetooth. A copy from another machine turns it green while it's ready to paste, and for 2 minutes its hover shows the copy in the radar's place.");

            p.Header("Transfers");
            p.Check("Pop up a transfer's progress", () => ClipBridgeHost.PopUpTransfers, on => ClipBridgeHost.PopUpTransfers = on);
            p.Note("A transfer that takes more than a moment opens the paperclip's hover by itself, with a pie of its progress, its speed and the time left. It closes a couple of seconds after the transfer ends.");
            p.Check("Show transfer progress on the taskbar", () => ClipBridgeHost.ProgressInBar, on => { ClipBridgeHost.ProgressInBar = on; cb.Apply(); });
            p.Note("A small bar beside the paperclip, filling left to right, with the speed under it.");

            p.Header("Big Files");
            p.Check("No size limit for files sent when pasted", () => e.UnlimitedFiles, on => e.Store.Set("unlimited_files", on));
            p.Note("Small copies travel as soon as you copy: text, a picture up to 32 MB, files up to 8 MB. Bigger pictures and files wait on this PC until you paste them on another machine.");

            p.Header("Connection");
            p.Check("Enable Bluetooth", () => ClipBridgeHost.Bluetooth, on => cb.SetBluetooth(on));
            p.Note("Off: ClipBridge doesn't use Bluetooth at all, and copies go over the network only.");
            var routes = new[] { "auto", "network", "bluetooth" };
            p.Popup("Send by", new[] { "Fastest connection", "Network only", "Bluetooth only" },
                    () => Math.Max(0, Array.IndexOf(routes, e.RouteMode)), i => e.Store.Set("route_mode", routes[i]));
            p.Check("Reachable from other networks", () => e.ReachableEnabled, on => e.SetReachable(on));
            p.Note("Asks your router to forward a port to this PC, so your other machines can reach it from another network.");

            p.Header("Troubleshooting");
            p.Buttons(("Show Log…", cb.ShowLog), ("Export Log…", cb.ExportLog));
            p.Check("Show content in the log", () => e.ShowContent, on => e.ShowContent = on);
            p.Check("Watch only (log copies, send nothing)", () => e.WatchOnly, on => e.WatchOnly = on);
            p.Check("Bluetooth trace for 5 minutes", () => e.Tracing, on => e.TraceToggle());
        }

        void BuildLights(Pane p)
        {
            string Pct(double v) => v.ToString("0") + "%";
            p.Header("Holiday Lights");
            p.Check("Hang holiday lights across the desktop (adds a light switch to the bar)", () => LightPrefs.Enabled, v => LightPrefs.Enabled = v);
            p.Note("Clicks pass straight through the lights. Click the switch in the bar to work them.");
            p.Check("In December, hang the lights without being asked", () => LightPrefs.DecemberAuto, v => LightPrefs.DecemberAuto = v);
            p.Popup("Switch look", new[] { "Toggle", "Decorator" }, () => LightPrefs.SwitchStyle, i => LightPrefs.SwitchStyle = i);
            p.Popup("Switch does", new[] { "Turns the lights on and off", "Hangs the lights and takes them down" }, () => LightPrefs.SwitchMode, i => LightPrefs.SwitchMode = i);
            // in step with the other machines of the ClipBridge group (LightsSync.cs): read every tick, so no restart
            p.Check("Sync", () => LightPrefs.Sync, v => LightPrefs.Sync = v);
            p.Dynamic(() =>
            {
                const string what = "Same lights at the same moment on the machines in your ClipBridge group.";
                return LightsSyncHost.Shared.HasGroup ? what : what + " Needs ClipBridge and another machine in its group.";
            });
            p.Header("Snow");
            p.Check("Snow", () => LightPrefs.SnowOn, v => LightPrefs.SnowOn = v);
            p.Popup("Amount", new[] { "Light", "Medium", "Heavy", "Use the weather" }, () => Math.Max(1, Math.Min(4, LightPrefs.Snow)) - 1, i => LightPrefs.Snow = i + 1);
            p.Note("Use the weather: it snows on the desktop when the weather gauge reports snow (light, medium or heavy by how fast it is falling; light for sleet), and stops when it stops. The weather gauge has to be on.", true);
            p.Check("Give snow its own switch", () => LightPrefs.SnowOwnSwitch, v => LightPrefs.SnowOwnSwitch = v);
            p.Note("Off: snow falls while the lights are on, and the light switch turns both off; untick Snow to keep the lights without it. On: the Snow tick is also a switch in the bar and the menu, and snow can fall without the lights.", true);
            p.Check("The weather's wind blows the snow (needs the weather gauge on)", () => LightPrefs.SnowWind, v => LightPrefs.SnowWind = v);
            p.Check("The pointer stirs the snow (near flakes more than far ones)", () => LightPrefs.SnowWisps, v => LightPrefs.SnowWisps = v);
            p.Check("Snow piles up above the taskbar", () => LightPrefs.SnowPiles, v => LightPrefs.SnowPiles = v);
            p.Header("Bulbs");
            var bulbBox = p.Popup("Bulbs", LightNames.Bulbs, () => (int)LightPrefs.Type, i => LightPrefs.Type = (BulbType)i);
            var drip = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 120, Left = bulbBox.Right + 12, Top = bulbBox.Top };
            drip.Items.AddRange(new object[] { "Drip: Off", "Drip: Low", "Drip: Medium", "Drip: High" });
            drip.SelectedIndexChanged += (s, e) => { if (!loading && drip.SelectedIndex >= 0) { LightPrefs.DripSpeed = drip.SelectedIndex; RefreshAll(); } };
            bulbBox.Parent.Controls.Add(drip);
            p.Refreshers.Add(() => { drip.SelectedIndex = LightPrefs.DripSpeed; drip.Visible = LightPrefs.Type == BulbType.Icicle; });
            p.Popup("Style", new[] { "Realistic", "8-bit retro" }, () => LightPrefs.Retro ? 1 : 0, i => LightPrefs.Retro = i == 1);
            p.Popup("Colors", LightNames.Palettes, () => (int)LightPrefs.Palette, i => LightPrefs.Palette = (LightPalette)i);
            p.Check("Warm-white bulbs (a fourth, warm white light inside each bulb makes the white)", () => LightPrefs.Rgbw, v => LightPrefs.Rgbw = v);
            p.Slider("Bulb glass", 0, 100, () => LightPrefs.Glass, v => LightPrefs.Glass = v, Pct);
            p.Note("Lower lets the desktop show through the bulbs.", true);
            p.Slider("Transparency", 0, 90, () => LightPrefs.Transparency, v => LightPrefs.Transparency = v, Pct);
            p.Slider("Glow", 0, 100, () => LightPrefs.Glow, v => LightPrefs.Glow = v, Pct);
            p.Slider("Bulb size", 60, 160, () => LightPrefs.Size, v => LightPrefs.Size = v, Pct);
            p.Slider("Spacing", 60, 200, () => LightPrefs.Spacing, v => LightPrefs.Spacing = v, Pct);
            p.Slider("Droop between hooks", 0, 30, () => LightPrefs.Swag, v => LightPrefs.Swag = v, v => v.ToString("0") + " pt");
            p.Slider("Filament glow", 0, 1, () => LightPrefs.Filament, v => LightPrefs.Filament = v, v => v < 0.01 ? "Off" : v.ToString("0.00") + " s");
            p.Note("How long a bulb glows on after it goes off, fading and reddening like a real filament; it lights a third as fast. LED bulbs and the LED tape switch at once.", true);
            var edgeBox = p.Popup("Screen edge", new[] { "No lights on the screen edge", "Along the top of the screen", "Around the whole screen" }, () => LightPrefs.Edge, i => LightPrefs.Edge = i);
            var fore = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 120, Left = edgeBox.Right + 12, Top = edgeBox.Top };
            fore.Items.AddRange(new object[] { "Foreground", "Mid", "Background" });
            fore.SelectedIndexChanged += (s, e) => { if (!loading && fore.SelectedIndex >= 0) { LightPrefs.Layer = fore.SelectedIndex; RefreshAll(); } };
            edgeBox.Parent.Controls.Add(fore);
            p.Refreshers.Add(() => { fore.SelectedIndex = LightPrefs.Layer; fore.Visible = LightPrefs.Edge != 0; });
            p.Note("Foreground hangs the screen's string and the strings you hang yourself over everything. Mid and Background both hang them behind every app window (on Windows they are the same). Strings on app windows always hang on the window.", true);
            p.Check("Along the top of each app window too", () => LightPrefs.OnWindows, v => LightPrefs.OnWindows = v);
            p.Check("The bulbs swing (dragging a window, the pointer brushing past)", () => LightPrefs.Physics, v => LightPrefs.Physics = v);
            p.Check("Hide the wires (only the bulbs poke in, flush with the edge)", () => LightPrefs.Flush, v => LightPrefs.Flush = v);
            p.Buttons(("Hang Your Own Strings…", () => { LightPrefs.Enabled = true; LightStringEditor.Open(); }), ("Take Down My Strings", () =>
            {
                var n = LightPrefs.Strings.Count;
                if (n == 0) return;
                if (MessageBox.Show("Take down " + (n == 1 ? "the string" : "all " + n + " strings") + " you hung by hand? This can't be undone.", "BoostBar",
                        MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.OK)
                    LightPrefs.Strings = new List<LightString>();
            }));
            p.Note("Drag across the screen to hang a string anywhere, then drag its ends to move them. Your strings show alongside the choice above.", true);
            p.Header("What the Lights Show");
            p.Popup("Driven by", LightNames.Sources, () => (int)LightPrefs.Source, i => LightPrefs.Source = (LightSource)i);
            p.Popup("Pattern", LightNames.Patterns, () => (int)LightPrefs.Pattern, i => LightPrefs.Pattern = (LightPattern)i);
            p.Slider("Intensity", 10, 100, () => LightPrefs.Intensity, v => LightPrefs.Intensity = v, Pct);
            p.Slider("Speed", 10, 100, () => LightPrefs.Speed, v => LightPrefs.Speed = v, Pct);
            var metrics = BoostMetrics.Offered;
            p.Popup("Gauge", new[] { "Whatever the boost gauge reads" }.Concat(metrics.Select(BoostMetrics.Title)).ToArray(),
                    () => LightPrefs.GaugeMetric < 0 ? 0 : Math.Max(0, Array.IndexOf(metrics, (BoostMetric)LightPrefs.GaugeMetric)) + 1,
                    i => LightPrefs.GaugeMetric = i == 0 ? -1 : (int)metrics[i - 1]);
            p.Popup("Shown as", LightNames.GaugeModes, () => (int)LightPrefs.GaugeMode, i => LightPrefs.GaugeMode = (GaugeMode)i);
            p.Fold("Advanced: Light Stream, DMX and OpenRGB");
            p.Note(LightsController.Shared.AddressLine, true);
            p.Note("Light stream (Plummer-compatible): BoostBar listens the way a NightDriverStrip does, so NightDriverServer or any sender written for Dave Plummer's strips can drive the string. After five seconds without frames the pattern above takes over again.");
            p.Text("Port", "49152", () => LightPrefs.StreamPort.ToString(), v => LightPrefs.StreamPort = int.TryParse(v.Trim(), out var n) ? Math.Max(1, Math.Min(65535, n)) : 49152, 90);
            p.Check("Accept senders on the local network (off: this computer only)", () => LightPrefs.StreamLAN, v => LightPrefs.StreamLAN = v);
            p.Check("Big-endian byte order (off: little-endian, what NightDriver senders use)", () => LightPrefs.StreamBigEndian, v => LightPrefs.StreamBigEndian = v);
            p.Check("Stretch a stream with a different bulb count to fit the string", () => LightPrefs.StreamStretch, v => LightPrefs.StreamStretch = v);
            p.Note("DMX over IP: Art-Net on UDP port 6454 and sACN (E1.31) on 5568. Three channels a bulb, red, green, blue, so 170 bulbs to a universe; the next universe carries on. Uses the local-network choice above.");
            p.Text("First universe", "lowest heard", () => LightPrefs.DmxUniverse < 0 ? "" : LightPrefs.DmxUniverse.ToString(), v => LightPrefs.DmxUniverse = int.TryParse(v.Trim(), out var n) ? Math.Max(0, Math.Min(63999, n)) : -1, 110);
            p.Check("Four channels a bulb (red, green, blue, white)", () => LightPrefs.DmxRgbw, v => LightPrefs.DmxRgbw = v);
            p.Note(LightsController.Shared.StreamStatus, true);
            p.Note("OpenRGB: BoostBar can light the computer's own RGB hardware (keyboard, fans, strips, memory) with the same colours, through the free OpenRGB app. OpenRGB has to be running with its SDK server started.");
            p.Check("Also light my RGB hardware through OpenRGB", () => LightPrefs.OpenRGB, v => LightPrefs.OpenRGB = v);
            p.Text("OpenRGB address", "127.0.0.1:6742", () => LightPrefs.OpenRGBAddress, v => LightPrefs.OpenRGBAddress = v.Trim().Length == 0 ? "127.0.0.1:6742" : v.Trim(), 160);
            p.Note(LightPrefs.OpenRGB ? LightsController.Shared.OpenRGB.Status : "", true);
            p.Header("Windows");
            p.Check("On every display", () => LightPrefs.AllDisplays, v => LightPrefs.AllDisplays = v);
            p.Check("Leave the lights out of screenshots and screen sharing", () => LightPrefs.HideFromCapture, v => LightPrefs.HideFromCapture = v);
            p.Check("Show over full-screen apps too", () => LightPrefs.OverFullScreen, v => LightPrefs.OverFullScreen = v);
            p.Note("Patterns after Dave Plummer's NightDriverStrip LED effects (Dave's Garage).", true);
        }

        void BuildGeneral(Pane p)
        {
            p.Header("Startup");
            p.Check("Start BoostBar when I sign in", () => LoginItem.IsEnabled, LoginItem.Set);
            p.Header("Updates");
            p.Check("Check for updates automatically (at start and once a day)", () => Prefs.CheckOnLaunch, v => Prefs.CheckOnLaunch = v);
            p.Check("Install updates automatically", () => Prefs.AutoUpdate, v => Prefs.AutoUpdate = v);
            p.Note("A newer version found at startup is downloaded, checked against its published SHA-256 checksum, installed and relaunched, with no prompt.");
            p.Header("Privacy");
            p.Check("Share anonymous install count", () => Prefs.ShareInstallCount, v => { Prefs.ShareInstallCount = v; if (v) InstallPing.SendIfNeeded(); });
            p.Note("Sends biz-cord.com a random ID, the BoostBar version, Windows version and CPU type, once per version. No personal info.");
            p.Header("About");
            p.Dynamic(() => "BoostBar " + Updater.CurrentVersion + " for Windows · by Mac McAlpine · MacsBoost");
            p.Buttons(("About BoostBar…", App.ShowAbout), ("Check for Updates…", () => App.Shared?.Updater.Check(true)), ("GitHub", () => Shell.Open(Updater.RepoPage)));
            p.Buttons(("Open Log Folder", () => { System.IO.Directory.CreateDirectory(Program.LogDir); Shell.Open(Program.LogDir); }));
            p.Note("BoostBar writes problems to BoostBar.log in that folder (kept under 1 MB). Attach it when you report a bug.");
        }

        void BuildTaskbar(Pane p)
        {
            p.Header("Placement");
            p.Popup("Show BoostBar", new[] { "On the taskbar", "As a floating bar" }, () => Prefs.Placement, i => Prefs.Placement = i);
            p.Note("On the taskbar it sits just left of the clock and tray icons. A floating bar can be dragged anywhere and stays on top (it hides over full-screen apps). Right-click either one for the menu. With more than one display, BoostBar sits on the main taskbar only, not on the taskbars of the other displays.");
            p.Header("Layout");
            p.Check("Label the pieces with stacked text: NET, BAT, CPU, HDD", () => Prefs.VerticalLabels, v => Prefs.VerticalLabels = v);
            p.Check("Name the boost gauges inside the dial: CPU, GPU, MEM", () => Prefs.GaugeLabels, v => Prefs.GaugeLabels = v);
            p.Note("To rearrange the pieces, drag one left or right along the taskbar itself. A floating bar moves as a whole when dragged: hold Shift while dragging to rearrange it. Each piece is switched on in its own tab.");
            p.Buttons(("Reset Order", () => Prefs.SegmentOrder = Prefs.DefaultOrder));
            p.Fold("Gauge Backdrop");
            p.Slider("Backdrop", -1, 1, () => Prefs.CpuBackdrop, v => Prefs.CpuBackdrop = v,
                v => Math.Abs(v) < 0.04 ? "Off" : (v < 0 ? "Dark " : "Light ") + (Math.Abs(v) * 100).ToString("0") + "%");
            p.Popup("Backdrop tint", new[] { "No tint" }.Concat(ColorNames).ToArray(), () => Prefs.BackdropTintName == "" ? 0 : ColorIndex(Prefs.BackdropTintName) + 1,
                i => Prefs.BackdropTintName = i == 0 ? "" : Palette.Named[i - 1].Name);
            p.Note("The plate behind every gauge and chart (CPU, GPU, memory, the extra gauge and the network graph) so they stand out on a busy taskbar: dark ← off → light, plain or tinted. One setting serves them all.", small: true);
            p.Header("Extra Boost Gauge");
            p.Check("Show an extra boost gauge", () => Prefs.ShowBoost, v => Prefs.ShowBoost = v);
            p.Popup("Reads", BoostMetrics.Offered.Select(BoostMetrics.Title).ToArray(), () => Math.Max(0, Array.IndexOf(BoostMetrics.Offered, Prefs.BoostMetric)),
                i => Prefs.BoostMetric = BoostMetrics.Offered[i]);
            p.Note("The CPU's half-round gauge, reading whatever you pick. Hover over it for that reading's graph.");
            p.Header("Hover Graphs");
            p.Popup("Reach back", new[] { "5 minutes (10 for the battery)", "15 minutes", "1 hour" }, () => Array.IndexOf(new[] { 5, 15, 60 }, Prefs.HoverMinutes),
                i => Prefs.HoverMinutes = new[] { 5, 15, 60 }[i]);
            p.Check("List the busiest apps in the CPU, GPU, memory and network panels", () => Prefs.TopApps, v => Prefs.TopApps = v);
            p.Check("List Bluetooth devices' batteries in the battery panel", () => Prefs.BluetoothBatteries, v => Prefs.BluetoothBatteries = v);
            p.Buttons(("Export the Last Hour as CSV…", () => App.Shared?.ExportHistory()));
            p.Note("Hover over any piece for its graph. BoostBar keeps the last hour of readings in memory (CPU, memory, network and battery, one a second) and writes nothing to disk unless you export it.");
        }

        void BuildSleep(Pane p)
        {
            var app = App.Shared;
            p.Header("Keep Awake");
            p.Check("Keep PC Awake", () => app?.Sleep.IsPreventing ?? false, v => { if (v) app?.KeepAwakeFor(null); else app?.EndKeepAwake(); });
            Func<bool> awake = () => app?.Sleep.IsPreventing ?? false;      // the rest go with it: greyed out while it's off
            p.Popup("Keep awake for", App.AwakeDurations.Select(d => d.Label).ToArray(), () => 0, i => app?.KeepAwakeFor(App.AwakeDurations[i].Minutes), awake);
            p.Check("Keep the display on too", () => Prefs.KeepDisplayAwake, v => app?.SetKeepDisplayAwake(v), enabled: awake);
            p.Note("Keep Awake is also in the BoostBar menu for one-click access. It ends when you turn it off, when the timer runs out, or when BoostBar quits.");
            p.Header("Lid Closed");
            if (LidSleep.Available)
            {
                p.Check("Stay awake with the lid closed", () => app?.LidDisabled ?? false, v => app?.ToggleLidSleep(), enabled: awake);
                p.Note("Goes with Keep PC Awake: turning that off ends this too. Sets the power plan's lid-close action to “Do nothing” (plugged in and on battery). Stays on after quitting or restarting until you turn it off; then your previous setting comes back. Don't bag a running laptop with this on.");
            }
            else p.Note("This PC has no lid (no battery found), so there's nothing to change here.");
            p.Header("Hot Corners");
            p.Popup("Toggle Keep Awake", CornerNames, () => (int)Prefs.CornerAwake, i => Prefs.CornerAwake = (Corner)i);
            p.Popup("Sleep now", CornerNames, () => (int)Prefs.CornerSleep, i => Prefs.CornerSleep = (Corner)i);
            p.Popup("Start screen saver", CornerNames, () => (int)Prefs.CornerSaver, i => Prefs.CornerSaver = (Corner)i);
            p.Note("Rest the pointer in the corner for a moment; give each action its own corner. A small badge confirms the action.");
        }

        void BuildNetwork(Pane p)
        {
            p.Header("Network Speed");
            p.Check("Show network speed", () => Prefs.ShowNetwork, v => Prefs.ShowNetwork = v);
            p.Popup("Display", new[] { "Graph and numbers", "Graph only", "Numbers only", "Slim bar (upload up, download down)" }, () => Prefs.NetDisplay, i => Prefs.NetDisplay = i);
            p.Popup("Smallest unit", new[] { "KB/s and up", "MB/s and up" }, () => Prefs.NetUnit == Fmt.NetUnit.Mega ? 1 : 0, i => Prefs.NetUnit = i == 1 ? Fmt.NetUnit.Mega : Fmt.NetUnit.Auto);
            p.Popup("Connections", new[] { "Separate (one each for LAN, Wi-Fi, …)", "Combined (all connections together)" }, () => Prefs.NetSplit ? 0 : 1, i => Prefs.NetSplit = i == 0);
            p.Check("Show bits per second (Kb/s, Mb/s) instead of bytes", () => Prefs.UseBits, v => Prefs.UseBits = v);
            p.Check("Show this PC's address, VPN and latency in the network panel", () => Prefs.NetDetails, v => Prefs.NetDetails = v);
            p.Popup("Latency to", LatencyTarget.Presets, () => Prefs.LatencyPreset, i => { Prefs.LatencyPreset = i; BeginInvoke((Action)(() => Rebuild(DisksTab))); });
            if (Prefs.LatencyPreset == 4) p.Text("Address", "a name or address, e.g. example.com, 192.168.1.1, myserver.local:22", () => Prefs.LatencyAddress, v => Prefs.LatencyAddress = v);
            p.Note("The latency is how long that address takes to answer a connection, checked every 5 seconds only while the panel is open. A name or address alone is tried on port 443, then 80; add a port (host:22) to use another. The no-internet check always uses biz-cord.com.", small: true);
            p.Check("Glow red when there's no internet", () => Prefs.NetInternetGlow, v => Prefs.NetInternetGlow = v);
            p.Note("A red glow around the network graph or bar while the internet can't be reached. BoostBar asks biz-cord.com for a few hundred bytes when the network changes and every 5 minutes after that (every minute while it's failing).", small: true);
            p.Dynamic(() => App.Shared?.NetworkSummary() ?? "");
            p.Note("Hover over the readout for a chart: upload above, download below, with the totals sent and received. With separate connections, each one has its own chart.");
            p.Fold("Network Colors");
            p.Popup("Preset", Palette.TracePresets.Select(t => t.Name).ToArray(),
                () => Array.FindIndex(Palette.TracePresets, t => t.Up == Prefs.UpColorName && t.Down == Prefs.DownColorName),
                i => { Prefs.UpColorName = Palette.TracePresets[i].Up; Prefs.DownColorName = Palette.TracePresets[i].Down; });
            p.Popup("Upload", ColorNames, () => ColorIndex(Prefs.UpColorName), i => Prefs.UpColorName = Palette.Named[i].Name);
            p.Popup("Download", ColorNames, () => ColorIndex(Prefs.DownColorName), i => Prefs.DownColorName = Palette.Named[i].Name);
        }

        void BuildBattery(Pane p)
        {
            p.Header("Battery");
            if (BatteryMonitor.HasBattery)
            {
                p.Check("Show battery power (watts in / out)", () => Prefs.ShowBattery, v => Prefs.ShowBattery = v);
                p.Note("Green IN = charging, orange OUT = running on battery. Hover over the readout for a power chart (charging above, discharging below) with the time to full or empty, cycle count and battery health.");
            }
            else p.Note("No battery found on this PC, so the battery readout is hidden.");
        }

        void BuildCpu(Pane p)
        {
            p.Header("CPU Meter");
            p.Check("Show CPU meter", () => Prefs.ShowCPU, v => Prefs.ShowCPU = v);
            p.Popup("Style", new[] { "Boost gauge (half-round, with a needle)", "Spectrum analyzer (a bar per core)", "Single bar (slim)" }, () => Prefs.CpuStyle, i => Prefs.CpuStyle = i);
            p.Popup("Single-bar color", new[] { "Automatic (by load)" }.Concat(ColorNames).ToArray(), () => Prefs.BarColorName("cpu") == "" ? 0 : ColorIndex(Prefs.BarColorName("cpu")) + 1,
                i => Prefs.SetBarColorName("cpu", i == 0 ? "" : Palette.Named[i - 1].Name));
            p.Slider("Update rate", 1, 60, () => Prefs.CpuRate, v => Prefs.CpuRate = v, v => v.ToString("0") + " Hz", log: true);
            p.Slider("Peak hold", 0, 10, () => Prefs.CpuPeakHold, v => Prefs.CpuPeakHold = v, v => v < 0.2 ? "Off" : v.ToString("0.0") + " s");
            p.Note("Damping is automatic: the needle and bars glide between readings, with a longer sweep at slow rates and a quicker one at fast rates. At 20 Hz and above the meter also redraws that often (up to 60 frames a second), which uses a little more power.");
            p.Note("The meter is green at idle, through yellow and orange, to red at full load. Hover over it for a chart of user and system load, with the busiest processor and the apps using the most CPU (100% = one logical processor flat out). The chart is sampled once a second whatever the update rate.");
            p.Header("GPU Meter");
            p.Check("Show GPU meter", () => Prefs.ShowGPU, v => Prefs.ShowGPU = v);
            p.Popup("Style", new[] { "History chart (with a memory strip)", "Boost gauge (half-round, with a needle)", "Single bar (slim)" }, () => Prefs.GpuStyle, i => Prefs.GpuStyle = i);
            p.Popup("Single-bar color", new[] { "Automatic (by load)" }.Concat(ColorNames).ToArray(), () => Prefs.BarColorName("gpu") == "" ? 0 : ColorIndex(Prefs.BarColorName("gpu")) + 1,
                i => Prefs.SetBarColorName("gpu", i == 0 ? "" : Palette.Named[i - 1].Name));
            p.Dynamic(() => App.Shared == null ? "" : App.Shared.Gpu.Available ? "Reading: " + App.Shared.Gpu.Name + "." :
                "This PC doesn't share GPU load (it needs Windows 10 version 1709 or later, and a graphics driver that reports it).");
            p.Note("The chart shows the last 30 seconds of GPU load (the busiest engine, 3D, video, copy or compute, as in Task Manager) with a strip beside it for the GPU memory in use. Hover over it for load and memory over time, with the adapter's name and the peak.");
        }

        void BuildMemory(Pane p)
        {
            p.Header("Memory Meter");
            p.Check("Show memory meter", () => Prefs.ShowMemory, v => Prefs.ShowMemory = v);
            p.Popup("Style", new[] { "History chart (with a commit strip)", "Boost gauge (half-round, with a needle)", "Single bar (slim)" }, () => Prefs.MemoryStyle, i => Prefs.MemoryStyle = i);
            p.Popup("Single-bar color", new[] { "Automatic (by load)" }.Concat(ColorNames).ToArray(), () => Prefs.BarColorName("memory") == "" ? 0 : ColorIndex(Prefs.BarColorName("memory")) + 1,
                i => Prefs.SetBarColorName("memory", i == 0 ? "" : Palette.Named[i - 1].Name));
            p.Note("The chart shows how much memory is in use over the last 30 seconds (green, then yellow from 75% load and red from 90%) with a purple strip beside it for the commit charge (memory promised to apps, including the page file). The gauge and the bar show memory in use right now.");
            p.Note("Hover over the meter for memory in use above and committed below, with what's available and cached, and the apps using the most (their private working set, as in Task Manager).");
        }

        void BuildThermal(Pane p)
        {
            var app = App.Shared;
            p.Header("Temperature and Fan");
            p.Check("Show temperature", () => Prefs.ShowThermal, v => Prefs.ShowThermal = v, enabled: () => app == null || app.Thermal.Available);
            p.Popup("Second line", new[] { "GPU fan speed", "GPU temperature", "Just the label" }, () => Prefs.ThermalSecond, i => Prefs.ThermalSecond = i);
            p.Check("Sparkline of the last 30 seconds", () => Prefs.ThermalSpark, v => Prefs.ThermalSpark = v);
            p.Popup("Units", new[] { "Celsius (°C)", "Fahrenheit (°F)" }, () => Prefs.Fahrenheit ? 1 : 0, i => Prefs.Fahrenheit = i == 1);
            p.Dynamic(() => app?.ThermalSummary ?? "");
            p.Note("The top line is the hottest reading Windows shares without admin rights: the PC's own thermal zone (usually at or near the CPU) or the graphics card. Amber past 70 °C, red toward 100 °C. The fan is the graphics card's; CPU and case fans aren't readable without a driver. Hover over the readout for the temperatures over time.");
        }

        void BuildWeather(Pane p)
        {
            var app = App.Shared; var w = app?.Weather;
            void Again() => BeginInvoke((Action)(() => Rebuild("Weather")));
            p.Header("Taskbar");
            p.Check("Show the weather", () => Prefs.ShowWeather, v => Prefs.ShowWeather = v);
            p.Popup("Units", new[] { "°F, mph, inches, miles", "°C, km/h, millimetres, kilometres" }, () => (int)Prefs.WeatherUnits, i => Prefs.WeatherUnits = (WeatherUnits)i);
            p.Dynamic(() => w?.Summary ?? "");
            p.Note("A glyph and one number: the sky and the temperature. When the weather turns, the glyph shows the worst thing happening and the number becomes the one worth acting on: see What Takes Over the Tile below. The tile greys out after 20 minutes without a fresh reading.");

            p.Header("Location");
            p.Popup("Weather for", new[] { "This PC's location", "A place I type in", "My Tempest station" }, () => Prefs.WeatherFollowStation ? 2 : Prefs.WeatherManual ? 1 : 0,
                i => { Prefs.WeatherManual = i == 1; Prefs.WeatherFollowStation = i == 2; Again(); });
            if (Prefs.WeatherManual && !Prefs.WeatherFollowStation) p.Text("Place", "ZIP code, town, or latitude, longitude", () => Prefs.WeatherPlaceText, v => Prefs.WeatherPlaceText = v);
            if (Prefs.WeatherFollowStation)
            {
                p.Text("Station ID", "the number in your station's page address, e.g. 12345", () => Prefs.WeatherTempestID, v => Prefs.WeatherTempestID = v);
                p.Text("Access token", "from tempestwx.com ▸ Settings ▸ Data Authorizations", () => Prefs.WeatherTempestToken, v => Prefs.WeatherTempestToken = v);
                p.Dynamic(() => Prefs.ShowWeather ? w?.StationStatus ?? "" : "");
                p.Dynamic(() => Prefs.ShowWeather ? w?.StationReadings ?? "" : "");
            }
            p.Dynamic(() => Prefs.ShowWeather ? w?.Location.Status ?? "" : "");
            p.Note("This PC's location: the weather where the PC is. If a weather station is chosen below, its readings take over while its hub is on this network, and away from it you get the weather where you are. My Tempest station: your station's weather wherever the PC is. At home it comes from the hub on your network, with no account. Away, BoostBar reads it from Tempest about once a minute, which needs the Station ID and an access token from your Tempest account (Tempest only gives a station's readings to its owner). The forecast, alerts and radar are then for the station's location. The token is kept encrypted for your Windows account.", small: true);
            p.Note("BoostBar asks Windows for this PC's location, keeps it to the nearest kilometre, and sends it to the forecast source below and nowhere else. A place you type is looked up with Open-Meteo's place search; latitude, longitude needs no lookup.");

            p.Header("Forecast");
            p.Popup("Source", new[] { "US National Weather Service (United States only)", "Open-Meteo (worldwide)" }, () => Prefs.WeatherProvider, i => { Prefs.WeatherProvider = i; Again(); });
            if (Prefs.WeatherProvider == 1) p.Text("Open-Meteo key", "optional, from an Open-Meteo subscription", () => Prefs.WeatherOpenMeteoKey, v => Prefs.WeatherOpenMeteoKey = v);
            p.Note("The Weather Service is public-domain data and needs no key. Open-Meteo covers the whole world and adds a minutes-until-rain countdown; without a key its free service is for non-commercial use only (see open-meteo.com/en/terms), and with a key from one of its subscriptions BoostBar uses your account instead. Severe-weather alerts come from US sources whichever you choose. RainViewer radar covers most of the world; NEXRAD radar covers the United States only.");

            if (!Prefs.WeatherFollowStation)
            {
                p.Header("Weather Station");
                p.Popup("Station", StationKinds.All.Select(StationKinds.Title).ToArray(), () => (int)Prefs.WeatherStation, i => { Prefs.WeatherStation = (StationKind)i; Again(); });
                if (StationKinds.NeedsHost(Prefs.WeatherStation))
                    p.Text("Address", "the station's address on your network, e.g. 192.168.1.50", () => Prefs.WeatherStationHost, v => Prefs.WeatherStationHost = v);
                p.Dynamic(() => w?.StationStatus ?? "");
                p.Dynamic(() => w?.StationReadings ?? "");
                p.Note("A station on your own network supplies what's happening right now: temperature, wind, rain and lightning (Tempest, or Ecowitt with its lightning sensor). The forecast, alerts and radar still come from the source above. If the station falls silent for three minutes the tile goes back to the forecast source. For a Tempest, Windows Firewall asks once to let BoostBar receive on your network.");
            }

            p.Header("What Takes Over the Tile");
            p.Check("Always show the temperature", () => Prefs.WeatherTempOnly, v => Prefs.WeatherTempOnly = v);
            p.Note("Otherwise the most urgent of these that is happening takes the tile, top first. Anything outranked shows as a dot on the glyph, and the hover panel lists it all.");
            foreach (var rung in Rungs.Optional)
            {
                var r = rung;
                p.Check(Rungs.Title(r), () => !Prefs.WeatherRungsOff.Contains(r), v => { var off = Prefs.WeatherRungsOff; if (v) off.Remove(r); else off.Add(r); Prefs.WeatherRungsOff = off; },
                        indent: true, enabled: () => !Prefs.WeatherTempOnly || r == WeatherRung.Advisory);
            }
            p.Fold("Thresholds");
            bool Metric() => Prefs.WeatherUnits == WeatherUnits.Metric;
            p.Slider("Gusts from", 15, 80, () => Prefs.WeatherGust, v => Prefs.WeatherGust = Math.Round(v / 5) * 5,
                v => Metric() ? (Math.Round(v / 5) * 5 * 1.609).ToString("0") + " km/h" : (Math.Round(v / 5) * 5).ToString("0") + " mph");
            p.Slider("Lightning within", 3, 25, () => Prefs.WeatherLightning, v => Prefs.WeatherLightning = Math.Round(v),
                v => Metric() ? (Math.Round(v) * 1.609).ToString("0") + " km" : Math.Round(v).ToString("0") + " mi");
            p.Slider("Rain chance from", 30, 95, () => Prefs.WeatherPop, v => Prefs.WeatherPop = Math.Round(v / 5) * 5, v => (Math.Round(v / 5) * 5).ToString("0") + "% in the hour");
            p.Check("Alternate an urgent reading with the temperature every few seconds", () => Prefs.WeatherCycle, v => Prefs.WeatherCycle = v);
            p.Note("A reading takes the tile the moment it trips and lets go only after things have stayed calm for a while (30 minutes after the last lightning strike, 10 for wind and temperature, 5 for rain), so the tile never flickers at a threshold. Heavy rain is 0.3 inches (7.6 mm) an hour; dangerous temperatures are a heat index of 100 °F, a wind chill of 20 °F, or a freeze.", small: true);

            p.Header("Hover Panel");
            p.Check("Show the radar loop", () => Prefs.WeatherRadar, v => Prefs.WeatherRadar = v);
            p.Popup("Radar", WeatherRadar.StyleTitles, () => (int)Prefs.WeatherRadarStyle, i => Prefs.WeatherRadarStyle = (RadarStyle)i);
            p.Popup("Radar zoom", WeatherRadar.Spans.Select(WeatherRadar.Title).ToArray(), () => (int)Prefs.WeatherRadarSpan, i => Prefs.WeatherRadarSpan = (RadarSpan)i);
            p.Note("Hover over the tile for why it shows what it shows, wind, humidity, pressure and rain, the next 24 hours (temperature as a line, chance of rain as bars) and the last 50 minutes of radar around you. Radar is from RainViewer, or NEXRAD from the Iowa Environmental Mesonet, over the Mesonet's state and county lines. RainViewer covers the whole world (state and county lines show in the US only); NEXRAD covers the contiguous US. It's only downloaded while the panel is open.");
        }

        void BuildAlerts(Pane p)
        {
            p.Header("When an Alert Trips");
            p.Check("Show a red badge on the strip until it clears", () => AlertInfo.Badge, v => AlertInfo.Badge = v);
            p.Check("The eyes react (each alert has its own look)", () => AlertInfo.Eyes, v => AlertInfo.Eyes = v);
            p.Check("Show a Windows notification (at most once every 15 minutes per alert)", () => AlertInfo.Notify, v => AlertInfo.Notify = v);
            p.Note("Eyes: angry at a busy CPU, alarmed by memory pressure or a full drive, sad at a low battery, startled by a network spike. Hover over the badge, or open the menu, to see what tripped.");
            p.Header("Alerts");
            p.Check(AlertInfo.Title(AlertKind.Cpu), () => AlertInfo.On(AlertKind.Cpu), v => AlertInfo.SetOn(AlertKind.Cpu, v));
            p.Slider("Above", 50, 100, () => AlertInfo.Threshold(AlertKind.Cpu), v => AlertInfo.SetThreshold(AlertKind.Cpu, Math.Round(v / 5) * 5), v => (Math.Round(v / 5) * 5).ToString("0") + "%");
            var spans = new double[] { 10, 30, 60, 120, 300 };
            p.Popup("For", new[] { "10 seconds", "30 seconds", "1 minute", "2 minutes", "5 minutes" }, () => Math.Max(0, Array.IndexOf(spans, AlertInfo.CpuSeconds)), i => AlertInfo.CpuSeconds = spans[i]);
            p.Check(AlertInfo.Title(AlertKind.Memory), () => AlertInfo.On(AlertKind.Memory), v => AlertInfo.SetOn(AlertKind.Memory, v));
            p.Popup("Level", new[] { "Elevated or critical (75% load or more)", "Critical (90% load or more)" }, () => AlertInfo.Threshold(AlertKind.Memory) < 0.5 ? 0 : 1,
                i => AlertInfo.SetThreshold(AlertKind.Memory, i));
            if (BatteryMonitor.HasBattery)
            {
                p.Check(AlertInfo.Title(AlertKind.Battery), () => AlertInfo.On(AlertKind.Battery), v => AlertInfo.SetOn(AlertKind.Battery, v));
                p.Slider("At or below", 5, 50, () => AlertInfo.Threshold(AlertKind.Battery), v => AlertInfo.SetThreshold(AlertKind.Battery, Math.Round(v)), v => Math.Round(v).ToString("0") + "% on battery");
            }
            p.Check(AlertInfo.Title(AlertKind.Disk), () => AlertInfo.On(AlertKind.Disk), v => AlertInfo.SetOn(AlertKind.Disk, v));
            p.Check("Also watch the other drives (USB and external ones too)", () => Prefs.AlertOtherDrives, v => Prefs.AlertOtherDrives = v);
            p.Slider("Free space", 2, 30, () => AlertInfo.Threshold(AlertKind.Disk), v => AlertInfo.SetThreshold(AlertKind.Disk, Math.Round(v)), v => Math.Round(v).ToString("0") + "% or less");
            p.Check(AlertInfo.Title(AlertKind.Network), () => AlertInfo.On(AlertKind.Network), v => AlertInfo.SetOn(AlertKind.Network, v));
            var rates = new double[] { 1, 5, 10, 25, 50, 100, 250, 500, 1000 };
            p.Popup("Faster than", rates.Select(r => r >= 1000 ? "1 GB/s" : r + " MB/s").ToArray(), () => Math.Max(0, Array.IndexOf(rates, AlertInfo.Threshold(AlertKind.Network))),
                i => AlertInfo.SetThreshold(AlertKind.Network, rates[i]));
            p.Note("Windows doesn't share CPU temperatures without admin rights, so there's no running-hot alert here (the Mac edition has one).", small: true);
        }

        void BuildDisks(Pane p)
        {
            p.Header("Disk Lights");
            p.Check("Show disk lights on the taskbar", () => Prefs.ShowDisks, v => Prefs.ShowDisks = v);
            p.Popup("LED size", Prefs.SizeNames, () => Prefs.LedSize, i => Prefs.LedSize = i);
            p.Popup("Blink duration", Prefs.LedDurations.Select(d => d + " ms").ToArray(), () => Math.Max(0, Array.IndexOf(Prefs.LedDurations, Prefs.LedDurationMs)), i => Prefs.LedDurationMs = Prefs.LedDurations[i]);
            var drives = App.Shared?.Disk.Drives ?? new List<DiskMonitor.Drive>();
            if (drives.Count == 0) p.Note("No drives found yet.");
            foreach (var d in drives)
            {
                var key = d.Key; var isInternal = d.IsInternal;
                var row = new Panel { Width = 675, Height = 30, Margin = new Padding(0, 1, 0, 1) };
                var c = new CheckBox { Text = d.Name + "  ·  " + d.Kind + "  ·  " + Fmt.Bytes(d.Size), AutoSize = false, Width = 470, Height = 26, Left = 2, Top = 2 };
                var col = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 180, Left = 480, Top = 3 };
                col.Items.AddRange(ColorNames);
                c.CheckedChanged += (s, e) => { if (!loading) Prefs.SetDiskEnabled(key, c.Checked); };
                col.SelectedIndexChanged += (s, e) => { if (!loading && col.SelectedIndex >= 0) Prefs.SetDiskColorName(key, Palette.Named[col.SelectedIndex].Name); };
                row.Controls.Add(c); row.Controls.Add(col);
                p.Add(row);
                p.Refreshers.Add(() => { c.Checked = Prefs.DiskEnabled(key); col.SelectedIndex = ColorIndex(Prefs.DiskColorName(key, isInternal)); });
            }
            p.Note("One light per drive you tick; USB flash drives and SD cards appear here when plugged in. Hover over a light for that drive's volumes, free space and read/write speed.");
        }

        void BuildEyes(Pane p)
        {
            p.Header("Googly Eyes");
            p.Check("Show googly eyes that follow the mouse", () => Prefs.ShowEyes, v => Prefs.ShowEyes = v);
            p.Popup("Size", Prefs.SizeNames, () => Prefs.EyeSize, i => Prefs.EyeSize = i);
            p.Check("Single eye (cyclops)", () => Prefs.SingleEye, v => Prefs.SingleEye = v);
            p.Header("Behavior");
            p.Check("Googly wobble", () => Prefs.Googly, v => Prefs.Googly = v);
            p.Check("Blink now and then", () => Prefs.EyeBlink, v => Prefs.EyeBlink = v);
            p.Check("Allow cross-eyed (each eye follows the pointer on its own)", () => Prefs.AllowCrossEye, v => Prefs.AllowCrossEye = v);
            p.Check("Lazy (they take their time following the pointer)", () => Prefs.LazyEyes, v => Prefs.LazyEyes = v);
            p.Header("Looks");
            p.Check("Pirate eyepatch", () => Prefs.Pirate, v => Prefs.Pirate = v);
            p.Popup("Lashes", new[] { "None", "Natural", "Fake" }, () => Prefs.Lashes, i => Prefs.Lashes = i);
            p.Popup("Santa hat", new[] { "Auto (in December)", "On", "Off" }, () => Prefs.SantaHat, i => Prefs.SantaHat = i);
            p.Note("A fur brim across the top of the eyes and a pom hanging beside them. Move the pointer over the pom to bat it about.", small: true);
            p.Header("Emotions");
            p.CheckGrid(Emotions.All.Select(e => (Emotions.Title(e), Emotions.When(e),
                (Func<bool>)(() => !Prefs.EmotionsOff.Contains(e)),
                (Action<bool>)(v => { var off = Prefs.EmotionsOff; if (v) off.Remove(e); else off.Add(e); Prefs.EmotionsOff = off; }))).ToArray(),
                enabled: () => Prefs.ShowEyes, hover: (i, on) => App.Shared?.PreviewEmotion(Emotions.All[i], on));   // hover a name to see the eyes do it
            p.Note("Sleepy when idle, alarmed or angry when the CPU is slammed, sweating after a minute flat out, happy on the charger, sad with no network, suspicious of a lingering pointer, a one-eye skeptical squint when you whip the pointer around, startled by a new drive, bored now and then, and hearts for a tip. Hover over a name to see the eyes do it (and when it shows).", small: true);
            p.Note("Click the eyes to open MacsBoost's page in your browser (the Santa toy picks while they wear the Santa hat), or the About window when you're offline. Circle the pointer over them two and a half times to spin them. A tribute to the classic desktop toys that kept an eye on your cursor.", small: true);
        }

        void BuildSaver(Pane p)
        {
            var scene = saverScene;
            var o = SaverConfig.Load(scene);
            void Change(Action<SaverOptions> f) { var x = SaverConfig.Load(scene); f(x); SaverConfig.Save(scene, x); }
            p.Header(SaverPack.Name);
            p.Dynamic(() => SaverPack.Status);
            p.Buttons(("Download && Install", () => SaverPack.Install(false, ok => RefreshAll())), ("Remove Screensavers from This PC", SaverPack.Remove));
            p.Note("BoostBar's four screen savers come as one separate download, so the installer stays small. Once installed they update themselves along with BoostBar.");
            p.Header("Screen Saver");
            p.Popup("Screen saver", SaverConfig.Scenes.Select(SaverConfig.Title).ToArray(), () => Array.IndexOf(SaverConfig.Scenes, saverScene),
                i => { saverScene = SaverConfig.Scenes[i]; BeginInvoke((Action)(() => Rebuild("Screen Saver"))); });
            p.Note(ScreenSavers.Blurb(scene));
            p.Dynamic(() => ScreenSavers.Status(scene));
            p.Buttons(("Preview", () => ScreenSavers.Preview(scene)), ("Use as My Screen Saver", () => ScreenSavers.Use(scene)),
                      ("Start Now", () => ScreenSavers.Run(scene)), ("Screen Saver Settings…", ScreenSavers.OpenWindowsSettings));
            p.Note("A hot corner can start your screen saver: Sleep & Scrolling ▸ Hot Corners.", small: true);
            if (scene == "jetrace")
            {
                void Choice(string label, (string Id, string Name)[] list, Func<SaverOptions, string> get, Action<SaverOptions, string> set) =>
                    p.Popup(label, list.Select(x => x.Name).ToArray(), () => JetRace.Index(list, get(SaverConfig.Load(scene))), i => Change(x => set(x, list[i].Id)));
                p.Header("Race");
                Choice("Winner", JetRace.Winners, x => x.Winner, (x, v) => x.Winner = v);
                p.Note("Random runs a fair race: any of the three can win. Pick a racer and every race is one that racer wins.", small: true);
                Choice("Winner celebration", JetRace.Celebrations, x => x.Celebration, (x, v) => x.Celebration = v);
                p.Note("After the finish the winner spins out, then celebrates. Random picks a different celebration each race.", small: true);
                Choice("Water", JetRace.Waters, x => x.Water, (x, v) => x.Water = v);
                p.Note("Mayhem is 12 ft surf breaking on the course: riders get thrown, swim back and climb on again.", small: true);
                Choice("Santa hats", JetRace.Santas, x => x.Santa, (x, v) => x.Santa = v);
                p.Note("In December the riders wear Santa hats over their helmets. On keeps them on all year.", small: true);
                p.Header("Coverage");
                Choice("Camera", JetRace.Cameras, x => x.Camera, (x, v) => x.Camera = v);
                Choice("Follow", JetRace.Follows, x => x.Follow, (x, v) => x.Follow = v);
                p.Check("Leaderboard", () => SaverConfig.Load(scene).Board, v => Change(x => x.Board = v));
                p.Check("Camera captions", () => SaverConfig.Load(scene).Captions, v => Change(x => x.Captions = v));
                p.Note("Changes apply the next time the screen saver starts, and in Preview.", small: true);
                return;
            }
            p.Header("Flight");
            p.Slider("How many", 1, scene == "starlink" ? 69 : 20, () => SaverConfig.Load(scene).Count, v => Change(x => x.Count = (int)Math.Round(v)), v => Math.Round(v).ToString("0"));
            p.Slider("Speed", 0.25, 3, () => SaverConfig.Load(scene).Speed, v => Change(x => x.Speed = Math.Round(v, 2)), v => v.ToString("0.00") + "×");
            p.Slider("Flap speed", 0.25, 3, () => SaverConfig.Load(scene).FlapSpeed, v => Change(x => x.FlapSpeed = Math.Round(v, 2)), v => v.ToString("0.00") + "×");
            p.Slider("Roll angle", -90, 90, () => SaverConfig.Load(scene).Tilt ?? SaverConfig.DefaultTilt(scene), v => Change(x => x.Tilt = Math.Round(v)), v => v.ToString("0") + "°");
            p.Slider("Flock angle", 0, 360, () => SaverConfig.Load(scene).Heading ?? SaverConfig.DefaultHeading, v => Change(x => x.Heading = Math.Round(v)), SaverConfig.HeadingText);
            if (scene != "starlink")
                p.Slider("Z-axis angle", -90, 90, () => SaverConfig.Load(scene).Approach ?? 0,
                    v => Change(x => { var a = Math.Round(v / 5) * 5; x.Approach = a == 0 ? (double?)null : a; }), SaverConfig.ApproachText);
            p.Buttons(("Default Angles", () => Change(x => { x.Tilt = null; x.Heading = null; x.Approach = null; })));
            p.Note("Roll angle: how far each craft is rolled toward you. Flock angle: the direction they fly across the screen." +
                   (scene != "starlink" ? " Z-axis angle: 0° flies sideways; + toward you, − away from you." : ""), small: true);
            p.Check("Stunts (barrel rolls, veers, climbs and dives)", () => SaverConfig.Load(scene).Stunts, v => Change(x => x.Stunts = v));
            p.Header("Scene");
            var choices = ScreenSavers.Choices(scene);
            foreach (var (id, name) in choices)
                p.Check(name, () => SaverConfig.Load(scene).Liveries.Contains(id), v => Change(x =>
                {
                    x.Liveries.Remove(id);
                    if (v) x.Liveries.Add(id);
                    if (x.Liveries.Count == 0) x.Liveries.Add(id);   // keep at least one
                }));
            if (scene == "starships")
            {
                p.Slider("Oxidation", 0, 1, () => SaverConfig.Load(scene).Oxidation, v => Change(x => x.Oxidation = Math.Round(v, 2)), v => (v * 100).ToString("0") + "%");
                p.Check("Roadster with Starman", () => SaverConfig.Load(scene).Roadster, v => Change(x => x.Roadster = v));
                p.Check("Stabilized (flies level with the ships instead of tumbling)", () => SaverConfig.Load(scene).RoadsterStable, v => Change(x => x.RoadsterStable = v), indent: true,
                        enabled: () => SaverConfig.Load(scene).Roadster);
                p.Check("Santa hat on Starman all year (in December he wears one anyway)", () => SaverConfig.Load(scene).Santa == "on", v => Change(x => x.Santa = v ? "on" : "auto"), indent: true,
                        enabled: () => SaverConfig.Load(scene).Roadster);
                p.Check("Close encounter", () => SaverConfig.Load(scene).CloseEncounter, v => Change(x => x.CloseEncounter = v));
            }
            if (scene == "starlink")
            {
                p.Check("Crossing orbits (strings of satellites in an X pattern)", () => SaverConfig.Load(scene).Crossing, v => Change(x => x.Crossing = v));
                p.Check("Laser links between nearby satellites", () => SaverConfig.Load(scene).Lasers, v => Change(x => x.Lasers = v));
            }
            if (scene == "cars") p.Check("Santa at the controls all year (in December he flies them anyway)", () => SaverConfig.Load(scene).Santa == "on", v => Change(x => x.Santa = v ? "on" : "auto"));
            if (scene == "cars") p.Check("Clouds (a blue daytime sky)", () => SaverConfig.Load(scene).Clouds, v => Change(x => x.Clouds = v));
            p.Check("Stars in the background", () => SaverConfig.Load(scene).Stars, v => Change(x => x.Stars = v));
            p.Note("Changes apply the next time the screen saver starts, and in Preview. Not affiliated with SpaceX; the X1 SkyRacer, its liveries and the Starship come from the X1 SkyRacer Flying Car Race Sim.", small: true);
        }

        void BuildScrolling(Pane p)
        {
            p.Header("Mouse Scrolling");
            p.Check("Reverse mouse scrolling", () => Prefs.ReverseScroll, v => Prefs.ReverseScroll = v);
            p.Check("Include horizontal scrolling (tilt wheel)", () => Prefs.ReverseHorizontal, v => Prefs.ReverseHorizontal = v, indent: true);
            p.Note("Flips the wheel direction in every app, with no special permission. Windows doesn't let apps reach into windows running as administrator, so scrolling there keeps its normal direction.");
            p.Note("Touchpads have their own direction setting in Windows Settings ▸ Bluetooth & devices ▸ Touchpad ▸ Scroll & zoom. If your touchpad flips along with the mouse, set its direction there.");
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; Hide(); }
            base.OnFormClosing(e);
        }

        /// Renders every tab to PNGs (run with --snapshot; used to check the layout in CI).
        public void Snapshot(string dir)
        {
            Show();
            foreach (TabPage page in tabs.TabPages)
            {
                var scenes = page.Name == "Screen Saver" ? SaverConfig.Scenes : new[] { "" };
                foreach (var s in scenes)
                {
                    if (s != "") { saverScene = s; Rebuild("Screen Saver"); }
                    tabs.SelectedTab = page;
                    var flow = (FlowLayoutPanel)page.Controls[0];
                    void Shoot(string suffix)
                    {
                        Application.DoEvents();
                        var h = Math.Max(ClientSize.Height, flow.DisplayRectangle.Height + 60);
                        var old = ClientSize;
                        ClientSize = new Size(old.Width, Math.Min(h, 1400));
                        Application.DoEvents();
                        using (var bmp = new Bitmap(Width, Height))
                        {
                            DrawToBitmap(bmp, new Rectangle(0, 0, Width, Height));
                            bmp.Save(System.IO.Path.Combine(dir, "settings_" + page.Name.Replace(" ", "").Replace("&", "") + (s != "" ? "_" + s : "") + suffix + ".png"));
                        }
                        ClientSize = old;
                    }
                    Shoot("");
                    if (panes[page.Name].HasFolds) { expandAll = true; RefreshAll(); Shoot("_open"); expandAll = false; RefreshAll(); }
                }
            }
            Hide();
        }
    }
}
