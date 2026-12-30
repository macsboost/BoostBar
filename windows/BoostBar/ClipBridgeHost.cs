// ClipBridge inside BoostBar for Windows: copy on one of your machines, paste on another. The cores come unchanged from
// clipbridge/windows (see BoostBar.csproj and clipbridge/PROTOCOL.md); ClipBridgeShell.cs carries over the beta's
// clipboard listener, radar, pairing screen, speed test and paste notice. This file is the rest of the shell here: the
// paperclip piece's state, its hover (radar or transfer pie), and what the Settings tab calls. Nothing goes in the
// right-click menu.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Text;
using System.Windows.Forms;
using ClipBridge;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace BoostBar
{
    /// ClipBridge run by BoostBar. Off until it is switched on in Settings ▸ ClipBridge. Only one ClipBridge may run per
    /// login: while the standalone ClipBridge is running this one stays off, and while this one runs the beta won't
    /// start (they share the beta's one-per-login lock). It takes over the beta's identity, group and settings when the
    /// beta has run for this login, so nothing has to be paired again.
    sealed class ClipBridgeHost : IEngineUI
    {
        public static readonly ClipBridgeHost Shared = new ClipBridgeHost();

        /// Settings ▸ ClipBridge ▸ Enable ClipBridge (off by default).
        public static bool Enabled { get => Prefs.GetBool("clipBridgeEnabled", false); set => Prefs.SetBool("clipBridgeEnabled", value); }
        /// The paperclip piece on the strip (on by default once ClipBridge is).
        public static bool ShowInBar { get => Prefs.GetBool("clipBridgeShowInBar", true); set => Prefs.SetBool("clipBridgeShowInBar", value); }
        /// Settings ▸ ClipBridge ▸ Enable Bluetooth (on by default). Off: Bluetooth isn't used at all, network only.
        public static bool Bluetooth { get => Prefs.GetBool("clipBridgeBluetooth", true); set => Prefs.SetBool("clipBridgeBluetooth", value); }
        /// A transfer that takes a while opens the paperclip's hover by itself, with its progress pie (on by default).
        public static bool PopUpTransfers { get => Prefs.GetBool("clipBridgePopUpTransfers", true); set => Prefs.SetBool("clipBridgePopUpTransfers", value); }
        /// A transfer's progress bar and speed beside the paperclip on the strip (off by default).
        public static bool ProgressInBar { get => Prefs.GetBool("clipBridgeProgressInBar", false); set => Prefs.SetBool("clipBridgeProgressInBar", value); }

        static string BetaLock => @"Local\ClipBridgeBeta-" + Environment.UserName;

        public Engine Engine { get; private set; }
        ClipboardWatcher clip;
        Lan lan; Ble ble; PortMapper portmap;
        StripNoticeForm notice;
        System.Threading.Mutex lockHeld;
        Control ui;
        /// Made, then switched off: it can't be taken apart while BoostBar runs, so it goes quiet (sends nothing, stops
        /// announcing itself, drops its links) and is fully off from the next start.
        bool quiet;
        bool betaRunning;

        /// Set by the app: the piece changed (true when its size or presence did), the paperclip on screen (pixels),
        /// whether a notice goes above it, and a redraw of the open hover.
        public Action<bool> Changed;
        public Func<Rectangle?> AnchorRect;
        public Func<bool> NoticeAbove;
        public Action HoverFrame;
        /// Set by the app: open (true) or let go of (false) the paperclip's hover for a transfer that takes a while.
        public Action<bool> AutoHover;
        bool autoShown;
        bool hoverOpen;
        public bool HoverOpen { get => hoverOpen; set { if (hoverOpen != value) missedHeld = null; hoverOpen = value; if (value) { lastFrame = clock.Elapsed.TotalSeconds; anim.Start(); } else anim.Stop(); } }
        /// December 2026: why the last copy didn't go across, kept while the hover that showed it stays open (the
        /// engine forgets it once it has been seen).
        string missedHeld;
        /// December 2026: what Get answered ("Getting it from Office PC…"), shown for a few seconds where the older
        /// copy's line was.
        string olderSaid; double olderSaidAt;

        /// December 2026 (PROTOCOL.md section 9b): the menu's words for a copy older than 2 minutes that another
        /// machine still holds ("Get the copy from Office PC (6 min ago)"), or null.
        public string OlderGetText { get { var o = Running ? Engine.OlderOffer() : null; return o == null ? null : ClipArt.OlderGetText(o); } }

        /// Get was chosen: the engine asks for the copy, away from the window's thread.
        public void GetOlder()
        {
            var e = Engine; if (e == null) return;
            T.Spawn(() =>
            {
                var said = e.GetOlder();
                Post(() => { olderSaid = said; olderSaidAt = clock.Elapsed.TotalSeconds; Changed?.Invoke(false); });
            });
        }

        public bool Running => Engine != null && !quiet;

        /// Something the person did means ClipBridge is about to be used (unlocking, opening the paperclip's hover):
        /// lost links are called again at once rather than at the next 30 s round (Engine.Nudge).
        public void Nudge(string why)
        {
            if (!Running) return;
            var e = Engine;
            T.Spawn(() => e.Nudge(why));
        }
        public bool ShowsPiece => Enabled && ShowInBar;
        public bool InGroup => Running && Engine.Group != null;

        readonly Timer timer = new Timer { Interval = 100 };
        readonly Timer anim = new Timer { Interval = 33 };
        readonly Stopwatch clock = Stopwatch.StartNew();
        double lastFrame;
        readonly RadarPainter radar = new RadarPainter { CenterLabel = "this PC" };

        public void SetUp()
        {
            ui = new Control();
            var _ = ui.Handle;                      // for posting back to the UI thread
            timer.Tick += (s, a) => Tick();
            timer.Start();
            anim.Tick += (s, a) =>
            {
                double now = clock.Elapsed.TotalSeconds;
                radar.Step(Math.Min(0.1, now - lastFrame)); lastFrame = now;
                HoverFrame?.Invoke();
            };
            // after sleep every link is dead though nothing says so yet: drop them so they are made again at once
            Microsoft.Win32.SystemEvents.PowerModeChanged += (s, a) =>
            {
                if (a.Mode != Microsoft.Win32.PowerModes.Resume || !Running) return;
                var e = Engine;
                T.Spawn(() => { System.Threading.Thread.Sleep(2000); e.Woke(); });
            };
            // unlocking means a copy may be coming: call any member that isn't linked, the network first
            Microsoft.Win32.SystemEvents.SessionSwitch += (s5, a5) =>
            {
                if (a5.Reason == Microsoft.Win32.SessionSwitchReason.SessionUnlock) Nudge("unlocked");
            };
            Apply();
        }

        /// Starts, quiets or wakes ClipBridge to match the switch and whether the beta is running.
        public void Apply()
        {
            if (Enabled && Engine == null)
            {
                // take the beta's one-per-login lock: it is free unless the beta is running
                if (lockHeld == null)
                {
                    var m = new System.Threading.Mutex(true, BetaLock, out var created);
                    if (created) lockHeld = m; else m.Dispose();
                }
                betaRunning = lockHeld == null;
                if (!betaRunning) Start();
            }
            else if (Enabled && quiet)
            {
                quiet = false;
                Engine.Store.Set("enabled", true);
                var e = Engine; T.Spawn(e.Woke);
            }
            else if (!Enabled && Engine != null && !quiet)
            {
                quiet = true;
                Engine.Store.Set("enabled", false);        // no copies sent, no beacons, no Bluetooth advertising
                var e = Engine; T.Spawn(e.Woke);           // and the links it has are dropped
            }
            if (!Enabled) betaRunning = false;
            Changed?.Invoke(true);
            SettingsForm.RebuildOpen("ClipBridge");
        }

        public void SetEnabled(bool on) { Enabled = on; Apply(); }

        /// Bluetooth on or off: off, the transport stops advertising and scanning and the links are made again (network only).
        public void SetBluetooth(bool on)
        {
            Bluetooth = on;
            if (Engine == null) return;
            Engine.Store.Set("bluetooth", on);
            if (on && ble == null) ble = new Ble(Engine);
            var e = Engine; T.Spawn(e.Woke);
            Changed?.Invoke(false);
        }

        void Start()
        {
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var beta = Path.Combine(local, "ClipBridge Beta");
            var dir = File.Exists(Path.Combine(beta, "state.json")) ? beta : Path.Combine(local, "BoostBar", "ClipBridge");
            var store = new Store(dir, Environment.UserName + " on " + Environment.MachineName, "windows");
            store.Set("enabled", true);                     // BoostBar may have quit while it was switched off
            store.Set("bluetooth", Bluetooth);              // read by the Bluetooth transport: off, it advertises and scans for nothing
            // December 2026: Settings has no Pause any more (Enable ClipBridge is the on/off), so a pause left from an
            // earlier version would have no way out: it is cleared.
            var wasPaused = store.Bool("paused");
            if (wasPaused) store.Set("paused", false);
            clip = new ClipboardWatcher();
            Engine = new Engine(store, clip, this) { LogPath = Path.Combine(dir, "log.jsonl"), EchoSeconds = 15 };
            clip.Engine = Engine;
            if (wasPaused) Engine.Log(new D { ["what"] = "unpaused", ["note"] = "a pause from an earlier version was cleared: Settings has no Pause now" });
            notice = new StripNoticeForm(Engine) { AnchorRect = () => AnchorRect?.Invoke(), Above = () => NoticeAbove?.Invoke() ?? true };
            clip.OnPaste = i => { if (i.Transfer != null && PopUpTransfers) return; notice.Show(i); };   // the hover's pie shows a transfer
            Application.ApplicationExit += (s, a) => clip.FlushOnExit();
            lan = new Lan(Engine);
            ble = Bluetooth ? new Ble(Engine) : null;      // off: not even made
            portmap = new PortMapper(Engine, Engine.ListenPort);
            Engine.PortMap = portmap;
            Engine.Log(new D { ["what"] = "started", ["note"] = "ClipBridge in BoostBar " + Application.ProductVersion + ", " + Environment.OSVersion });
            // the holiday lights keep in step with the other machines of the group over these sessions (LightsSync.cs); Settings ▸ Lights turns it off
            var e = Engine;
            var sync = LightsSyncHost.Shared;
            sync.Me = () => e.MeId;
            sync.GroupId = () =>
            {
                if (!Running) return null;
                var g = e.Group;
                var id = g != null && g.TryGetValue("id", out var v) ? v as string : null;
                return string.IsNullOrEmpty(id) ? null : id;
            };
            sync.Others = () => e.Members().Select(m => m.Str("id")).Where(id => !string.IsNullOrEmpty(id)).ToList();
            sync.Linked = peer => e.HasSession(peer);
            sync.Send = (body, to) => e.SendExt(LightsSync.Ns, body, to);
            e.OnPeerUp = peer => Post(() => LightsSyncHost.Shared.PeerUp(peer));
            e.OnPeerDown = peer => Post(() => LightsSyncHost.Shared.PeerDown(peer));
            e.OnExt = (peer, ns, body) => { if (ns == LightsSync.Ns) Post(() => LightsSyncHost.Shared.Receive(peer, body)); };   // another feature's: not ours
            sync.Attach();
        }

        /// BoostBar is quitting: take the router forward away, and leave the shared state switched on for the beta.
        public void Shutdown()
        {
            if (quiet) Engine?.Store.Set("enabled", true);
            portmap?.Remove();
            lockHeld?.Dispose();
        }

        // ---- engine callbacks (any thread) -------------------------------------------------------------------
        public void StateChanged() => Post(() => Changed?.Invoke(false));
        public void TransferChanged(Transfer t) { }
        public void RemovedFromGroup() => Post(() => Info("This PC was removed from the ClipBridge group."));
        public void Log(D line) => Post(() => AppendLog(line));
        void Post(Action a) { try { ui?.BeginInvoke(a); } catch { } }

        public void JoinRequest(D peer, string sas, Action<bool> respond) => Post(() =>
        {
            var r = MessageBox.Show($"{peer.Str("name")} wants to join ClipBridge.\n\nCheck that it shows the same number:\n\n{sas.Substring(0, 3)} {sas.Substring(3)}\n\nApprove?",
                "ClipBridge", MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2, MessageBoxOptions.DefaultDesktopOnly);
            respond(r == DialogResult.Yes);
        });

        // ---- the piece ---------------------------------------------------------------------------------------

        /// "ready", "alone", "paused" or "off" (see StripRenderer.ClipState).
        public string PieceState
        {
            get
            {
                if (!Running) return "off";
                var s = Engine.Status();
                return s == "off" ? "alone" : s;
            }
        }

        public bool PieceGlow => Running && clip != null && clip.HoldsRemote;

        /// How the other machines are linked: "network" if any is by network, "bluetooth" if the only links are
        /// Bluetooth, null with none. The paperclip rests white on the network and blue on Bluetooth alone.
        public string PieceLink
        {
            get
            {
                if (!Running) return null;
                bool net = false, bt = false;
                foreach (var l in Engine.LinkKinds()) { bt |= l.Item3; net |= l.Item4; }   // (id, name, Bluetooth, network)
                return net ? "network" : bt ? "bluetooth" : null;
            }
        }

        /// The transfer that opens the hover by itself: running for more than half a second, or one that did and ended
        /// in the last 2.5 s (so its pie is seen to finish).
        Transfer PopUpTransfer()
        {
            if (!PopUpTransfers || !Running) return null;
            var t = Engine.ActiveTransfer();
            if (t != null) return T.Now() - t.Started > 0.5 ? t : null;
            return Engine.RecentTransfers().FirstOrDefault(x => x.Finished.HasValue && T.Now() - x.Finished.Value < 2.5 && x.Finished.Value - x.Started > 0.5);
        }

        /// The transfer the piece shows: one running for more than 0.3 s, or one that ended in the last second.
        public Transfer PieceTransfer()
        {
            if (!Running) return null;
            var t = Engine.ActiveTransfer();
            if (t != null) return T.Now() - t.Started > 0.3 ? t : null;
            return Engine.RecentTransfers().Where(x => x.Finished.HasValue && T.Now() - x.Finished.Value < 1.0 && x.Finished.Value - x.Started > 0.3)
                .OrderByDescending(x => x.Finished.Value).FirstOrDefault();
        }

        /// December 2026: the last copy didn't go across (Engine.NotDelivered): an amber "!" stands in the paperclip's
        /// place until its hover has been opened.
        public bool PieceMissed => Running && Engine.NotDelivered() != null;

        /// December 2026: a transfer that has run for more than 0.3 s fills the paperclip from the bottom. Not when
        /// Settings shows its bar beside the paperclip.
        public Transfer PieceFill()
        {
            if (ProgressInBar) return null;
            var t = PieceTransfer();
            return t != null && t.State == "active" ? t : null;
        }

        /// Bytes a second for the bar's speed: now while it runs, the average once it has ended.
        public static double PieceRate(Transfer t) => t.State == "active" ? t.Rate() : t.AvgRate();

        string lastLook = "", lastShown = "", lastStatus = "", lastRunning = "";
        double statusAt, betaCheckedAt;

        void Tick()
        {
            // the beta quit: start here (noticed by its lock going away)
            if (Enabled && Engine == null && betaRunning && clock.Elapsed.TotalSeconds - betaCheckedAt > 2)
            {
                betaCheckedAt = clock.Elapsed.TotalSeconds;
                if (System.Threading.Mutex.TryOpenExisting(BetaLock, out var m)) m.Dispose(); else Apply();
            }
            var pop = PopUpTransfer() != null;
            if (pop != autoShown) { autoShown = pop; AutoHover?.Invoke(pop); }
            var t = ProgressInBar ? PieceTransfer() : null;
            var shown = ShowsPiece.ToString();
            var look = shown + "|" + PieceState + "|" + PieceGlow + "|" + PieceLink + "|" + (t == null ? "" : $"{(int)(t.Fraction * 76)}|{t.Direction}|{t.State}|{(int)(PieceRate(t) / 10240)}");
            // (the clip fills over about 28 pixels: drawn again only when it has moved by one, and this runs 10 times a second)
            var fill = PieceFill();
            look += "|" + PieceMissed + "|" + (fill == null ? "" : $"{(int)(fill.Fraction * 28)}|{fill.Direction}");
            if (look != lastLook)
            {
                var layout = shown != lastShown;
                lastLook = look; lastShown = shown;
                Changed?.Invoke(layout);
            }
            var inv = Running ? Engine.InviteOpen() : null;
            if (inv != null) Note($"Invite code\n\n{inv.Code.Substring(0, 4)} {inv.Code.Substring(4)}\n\n{(int)(inv.Until - T.Now())} s left. Type it on the other machine.", "invite");
            else if (noteKey == "invite") CloseNote();
            // the Settings tab's live lines, about once a second when they change; rebuilt when the machines do
            if (clock.Elapsed.TotalSeconds - statusAt > 1)
            {
                statusAt = clock.Elapsed.TotalSeconds;
                var key = Running + "|" + MachinesKey;
                if (key != lastRunning) { lastRunning = key; SettingsForm.RebuildOpen("ClipBridge"); }
                var st = StatusText;
                if (st != lastStatus) { lastStatus = st; SettingsForm.RefreshOpen(); }
            }
        }

        // ---- the hover ---------------------------------------------------------------------------------------

        static readonly Font SmallFont = new Font("Segoe UI", 11f, GraphicsUnit.Pixel);
        static readonly Font PctFont = new Font("Segoe UI Semibold", 13f, GraphicsUnit.Pixel);
        static readonly Color Blue = Color.FromArgb(62, 194, 255);
        static readonly HoverContent.Series None = new HoverContent.Series { Label = "", Values = new double[0], Color = Color.Transparent, Format = v => "" };

        /// The transfer the hover shows: the running one, or one that ended in the last 3 s after more than 0.3 s.
        Transfer HoverTransfer()
        {
            var t = Engine.ActiveTransfer();
            if (t != null) return t;
            return Engine.RecentTransfers().Where(x => x.Finished.HasValue && T.Now() - x.Finished.Value < 3 && x.Finished.Value - x.Started > 0.3)
                .OrderByDescending(x => x.Finished.Value).FirstOrDefault();
        }

        /// The radar of the machines in range and the last transfer; during a transfer, a narrower panel with its pie.
        public HoverContent BuildHover()
        {
            if (!Running)
                return new HoverContent { Title = "ClipBridge", Lines = new[] { OffText }, Top = None, Bottom = None, Timespan = "", ShowsChart = false };
            var t = HoverTransfer();
            if (t != null)
            {
                var rows = TransferStats(t);
                return new HoverContent
                {
                    Title = TransferTitle(t), Lines = new string[0], Top = None, Bottom = None, Timespan = "", ShowsChart = false, Width = 320,
                    CustomHeight = Math.Max(72, 18 + rows.Count * 17), Custom = (g, r) => PaintCompact(g, t, rows, r),
                };
            }
            var idle = IdleStats();
            const float radarH = 190;
            radar.Engine = Engine;
            // December 2026: why the last copy didn't go across comes first. Read here, the "!" on the strip goes
            // (Engine.NotDeliveredSeen); the words stay while this hover is open.
            var nd = Engine.NotDelivered();
            var missed = nd == null ? null : ClipArt.NotDeliveredText(nd);
            if (hoverOpen)
            {
                if (missed != null) { missedHeld = missed; Engine.NotDeliveredSeen(); } else missed = missedHeld;
            }
            var lines = string.IsNullOrEmpty(missed) ? new List<string>() : ClipArt.Wrap(missed, SmallFont, 368);
            lines.Add(Subtitle());
            // December 2026: a copy older than 2 minutes that another machine still holds (the menu has Get); for a few
            // seconds after Get, what the engine answered. The clipboard and the paperclip don't change for it.
            if (olderSaid != null && clock.Elapsed.TotalSeconds - olderSaidAt < 6) lines.Add(olderSaid);
            else
            {
                olderSaid = null;
                var older = Engine.OlderOffer();
                if (older != null) lines.Add(ClipArt.OlderText(older));
            }
            return new HoverContent
            {
                Title = "ClipBridge", Lines = lines.ToArray(), Top = None, Bottom = None, Timespan = "", ShowsChart = false,
                CustomHeight = radarH + 10 + idle.Count * 17,
                Custom = (g, r) =>
                {
                    var box = new RectangleF(r.X, r.Y, r.Width, radarH);
                    var shown = clip?.ShownPreview;               // Dec 28, 2026: a copy that arrived in the last 2 minutes
                    if (shown != null) { clip.WantFirstPicture(shown); PreviewPainter.Paint(g, shown, box, Engine); } else radar.Paint(g, box);
                    float y = r.Y + radarH + 10;
                    DrawStats(g, idle, r.X, ref y, r.Width);
                },
            };
        }

        string OffText => Enabled && betaRunning ? "Off while the ClipBridge app is running. Quit it to use ClipBridge here."
            : Enabled ? "Starting..." : "Off. Switch it on in Settings ▸ ClipBridge.";

        string TransferTitle(Transfer t)
        {
            List<string> who; lock (t.Peers) who = t.Peers.Keys.Select(Engine.NameOf).OrderBy(x => x).ToList();
            var verb = t.Direction == "send" ? (t.State == "active" ? "Sending to" : "Sent to") : (t.State == "active" ? "Pasting from" : t.State == "done" ? "Pasted from" : "Paste from");
            return verb + " " + (who.Count == 0 ? "another machine" : string.Join(", ", who)) + (t.State == "failed" ? ": stopped" : t.State == "cancelled" ? ": cancelled" : "");
        }

        string Subtitle()
        {
            string s;
            var links = Engine.LinkKinds();
            switch (Engine.Status())
            {
                case "off": s = "No machines yet. Add one in Settings ▸ ClipBridge."; break;
                case "paused": s = "Paused"; break;
                default: s = ClipArt.LinkedText(links.Select(l => Tuple.Create(l.Item2, l.Item3 || l.Item4))); break;     // and who is away
            }
            var inv = Engine.InviteOpen();
            if (inv != null) s += $" · code {inv.Code.Substring(0, 4)} {inv.Code.Substring(4)}";
            return s;
        }

        List<Tuple<string, string>> TransferStats(Transfer t)
        {
            var o = new List<Tuple<string, string>>();
            List<string> paths; lock (t.Peers) paths = t.Peers.Values.Select(p => p.Path == "bluetooth" ? "Bluetooth" : "network").Distinct().OrderBy(x => x).ToList();
            var n = notice?.Current;
            o.Add(Tuple.Create("What", n != null && n.Transfer == t ? n.Title : t.Describe()));
            o.Add(Tuple.Create("Size", $"{Art.Human(t.DoneBytes)} of {Art.Human(t.TotalBytes)}"));
            if (t.State == "active")
            {
                var left = t.SecondsLeft();
                o.Add(Tuple.Create("Speed", Art.Human(t.Rate()) + "/s"));
                string waits; lock (t.Peers) waits = t.Peers.Values.Select(q => q.Note).FirstOrDefault(why => why != null && why.StartsWith("waiting"));
                    if (waits != null) o.Add(Tuple.Create("Paused", waits));
                    else o.Add(Tuple.Create("Left", left.HasValue ? (left.Value < 1 ? "almost done" : $"{Math.Round(left.Value):0} s") : "working it out"));
            }
            else
            {
                o.Add(Tuple.Create("Speed", "avg " + Art.Human(t.AvgRate()) + "/s"));
                o.Add(Tuple.Create("Took", $"{Math.Max(0.1, (t.Finished ?? T.Now()) - t.Started):0.0} s"));
            }
            o.Add(Tuple.Create("Via", paths.Count == 0 ? "network" : string.Join(" + ", paths)));
            return o;
        }

        List<Tuple<string, string>> IdleStats()
        {
            var o = new List<Tuple<string, string>>();
            var lc = Engine.Last;
            if (lc == null) { o.Add(Tuple.Create("Last transfer", "none yet")); return o; }
            var who = string.Join(", ", lc.Peers.Select(Engine.NameOf));
            double d = Math.Max(0, T.Now() - lc.At);
            var ago = d < 60 ? "just now" : d < 3600 ? $"{(int)(d / 60)} min ago" : $"{(int)(d / 3600)} h ago";
            o.Add(Tuple.Create("Last transfer", $"{(lc.Direction == "received" ? "from" : "to")} {(who.Length == 0 ? "nobody" : who)}, {ago}"));
            o.Add(Tuple.Create("What", lc.Describe()));
            if (lc.Note != "") o.Add(Tuple.Create("Clipboard", lc.Note));
            if (lc.Secs > 0)
            {
                o.Add(Tuple.Create("Took", $"{lc.Secs:0.00} s by " + string.Join(" + ", lc.Paths.Select(p => p == "bluetooth" ? "Bluetooth" : "network"))));
                o.Add(Tuple.Create("Speed", Art.Human(lc.Rate) + "/s"));
            }
            return o;
        }

        static void DrawStats(Graphics g, List<Tuple<string, string>> rows, float x, ref float y, float width)
        {
            var fmt = new StringFormat(StringFormatFlags.NoWrap) { Trimming = StringTrimming.EllipsisCharacter, Alignment = StringAlignment.Far };
            using (var lb = new SolidBrush(Color.FromArgb(115, 255, 255, 255)))
            using (var vb = new SolidBrush(Color.FromArgb(217, 255, 255, 255)))
                foreach (var row in rows)
                {
                    g.DrawString(row.Item1, SmallFont, lb, x, y);
                    float lw = g.MeasureString(row.Item1, SmallFont).Width + 10;
                    g.DrawString(row.Item2, SmallFont, vb, new RectangleF(x + lw, y, width - lw, 16), fmt);
                    y += 17;
                }
        }

        /// The transfer panel: the pie on the left, the stats beside it.
        static void PaintCompact(Graphics g, Transfer t, List<Tuple<string, string>> rows, RectangleF r)
        {
            float R = 32, cx = r.X + R + 2, cy = r.Y + r.Height / 2;
            using (var b = new SolidBrush(Color.FromArgb(31, 255, 255, 255))) g.FillEllipse(b, cx - R, cy - R, 2 * R, 2 * R);
            float f = (float)Math.Max(0, Math.Min(1, t.Fraction));
            if (f > 0)
                using (var b = new SolidBrush(t.State == "failed" || t.State == "cancelled" ? Color.IndianRed : Color.FromArgb(230, Blue)))
                    g.FillPie(b, cx - R, cy - R, 2 * R, 2 * R, -90, Math.Max(0.5f, 360 * f));
            var pct = $"{Math.Round(f * 100):0}%";
            var ps = g.MeasureString(pct, PctFont);
            g.DrawString(pct, PctFont, Brushes.White, cx - ps.Width / 2, cy - ps.Height / 2);
            float y = r.Y + Math.Max(0, (r.Height - rows.Count * 17) / 2);
            DrawStats(g, rows, r.X + 80, ref y, r.Width - 80);
        }

        // ---- the Settings tab --------------------------------------------------------------------------------

        public string StatusText
        {
            get
            {
                if (!Running)
                {
                    if (Enabled && betaRunning) return "Off while the ClipBridge app is running for this login. Quit it, and ClipBridge starts here.";
                    if (!Enabled && Engine != null) return "Off. It closes its last connections when BoostBar next starts.";
                    return "";
                }
                var e = Engine; var lines = new List<string>(); var links = e.LinkKinds();
                switch (e.Status())
                {
                    case "off": lines.Add("On, no machines yet. Press Pair to add one."); break;
                    case "paused": lines.Add("Paused: copies stay on this PC."); break;
                    default: lines.Add($"On: {links.Count(l => l.Item3 || l.Item4)} of {links.Count} {(links.Count == 1 ? "machine" : "machines")} linked."); break;
                }
                var lc = e.Last;
                if (lc != null) { var who = string.Join(", ", lc.Peers.Select(e.NameOf)); lines.Add($"Last transfer: {(lc.Direction == "received" ? "from" : "to")} {(who.Length == 0 ? "nobody" : who)}, {Art.Ago(lc.At)}."); }
                lines.Add($"Reachable from other networks: {e.ReachText}. Bluetooth: {ble?.Note ?? "off"}.");
                return string.Join("\n", lines);
            }
        }

        /// The machines in the group: id, and name with how it's linked.
        public List<Tuple<string, string>> Machines()
        {
            var o = new List<Tuple<string, string>>();
            if (!Running) return o;
            foreach (var l in Engine.LinkKinds())
            {
                var how = !(l.Item3 || l.Item4) ? "not linked" : "linked by " + string.Join(" and ", new[] { l.Item4 ? "network" : null, l.Item3 ? "Bluetooth" : null }.Where(x => x != null));
                o.Add(Tuple.Create(l.Item1, $"{l.Item2}: {how}"));
            }
            return o;
        }
        string MachinesKey => string.Join(",", Machines().Select(m => m.Item1 + "|" + m.Item2)) + "|" + (Running && Engine.Group != null);

        public void RemoveMember(string id)
        {
            if (!Running) return;
            var e = Engine;
            if (Confirm($"Remove {e.NameOf(id)} from the group?\n\nIt will be refused by every other machine from now on.")) T.Spawn(() => e.RemoveMember(id));
        }

        public void LeaveGroup()
        {
            if (!Running) return;
            var e = Engine;
            if (Confirm("Leave the group? This PC stops sharing its clipboard. The other machines keep theirs.")) T.Spawn(e.LeaveGroup);
        }

        // ---- pairing -----------------------------------------------------------------------------------------

        HoldForm holdForm;
        SpeedForm speedForm;

        /// Windows Hello when this PC has it (face, fingerprint or PIN), otherwise a plain confirmation; then `then`.
        void Verify(string why, Action then)
        {
            T.Spawn(() =>
            {
                bool? ok = null;
                try
                {
                    var v = global::Windows.Security.Credentials.UI.UserConsentVerifier.CheckAvailabilityAsync().AsTask().GetAwaiter().GetResult();
                    if (v == global::Windows.Security.Credentials.UI.UserConsentVerifierAvailability.Available)
                    {
                        var r = global::Windows.Security.Credentials.UI.UserConsentVerifier.RequestVerificationAsync(why).AsTask().GetAwaiter().GetResult();
                        ok = r == global::Windows.Security.Credentials.UI.UserConsentVerificationResult.Verified;
                    }
                }
                catch { }
                Post(() =>
                {
                    if (ok == null) ok = Confirm(why + "?");
                    if (ok == true) then();
                });
            });
        }

        /// Pair: the pairing screen (hold the same key on both machines), after Windows Hello or a confirmation.
        public void AddMachine()
        {
            if (!Running) return;
            Verify("Pair a machine with ClipBridge", () =>
            {
                if (holdForm == null || holdForm.IsDisposed)
                    holdForm = new HoldForm(Engine, () => Changed?.Invoke(false), ShowCode, TypeCode) { Text = "Pair" };
                holdForm.Show(); holdForm.Activate();
            });
        }

        /// The code fallback, from the pairing screen: show this PC's invite code (it already asked for Windows Hello).
        void ShowCode() { if (Running) { Engine.StartInvite(); Changed?.Invoke(false); } }

        /// The code fallback: type the code another machine shows.
        void TypeCode()
        {
            if (!Running) return;
            var e = Engine; var l = lan;
            using (var f = new Form { Text = "Join a group", FormBorderStyle = FormBorderStyle.FixedDialog, StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(340, 150), MaximizeBox = false, MinimizeBox = false, TopMost = true })
            {
                var lb = new Label { Text = "On a machine already in the group, press Pair and choose Show a code, then type its code here.", Left = 12, Top = 10, Width = 316, Height = 34 };
                var code = new TextBox { Left = 12, Top = 50, Width = 316 };
                var ip = new TextBox { Left = 12, Top = 80, Width = 316 };
                var ok = new Button { Text = "Join", Left = 172, Top = 112, Width = 75, DialogResult = DialogResult.OK };
                var no = new Button { Text = "Cancel", Left = 253, Top = 112, Width = 75, DialogResult = DialogResult.Cancel };
                f.Controls.AddRange(new Control[] { lb, code, ip, ok, no }); f.AcceptButton = ok; f.CancelButton = no;
                f.Shown += (s, a) => { SetCue(code, "Invite code"); SetCue(ip, "Optional: that machine's IP address"); };
                if (f.ShowDialog() != DialogResult.OK || C.NormalizeCode(code.Text).Length != 8) return;
                string c = code.Text, addr = ip.Text.Trim();
                Note("Looking for the other machine...", "join");
                T.Spawn(() =>
                {
                    Action<string, D> onSas = (sas, peer) => Post(() => Note($"Joining {peer.Str("name")}\n\n{sas.Substring(0, 3)} {sas.Substring(3)}\n\nCheck this number on that machine, then press Approve there.", "join"));
                    string res;
                    if (addr.Length > 0) { var p = l.FindInvite(C.InviteKey(c), 5, addr); res = p == null ? "not found" : e.JoinWithPipe(p, C.InviteKey(c), onSas) ? "ok" : "failed"; }
                    else res = e.Join(c, onSas);
                    Post(() =>
                    {
                        CloseNote();
                        Info(res == "ok" ? "Joined." : res == "failed" ? "Joining did not complete: it was declined, timed out, or the numbers did not match."
                            : "No machine with that code was found. If both machines are on the same network, this network may block machines from talking to each other. Try Bluetooth range or a phone hotspot.");
                        Changed?.Invoke(false);
                    });
                });
            }
        }

        public void SpeedTest()
        {
            if (!Running) return;
            if (speedForm == null || speedForm.IsDisposed) speedForm = new SpeedForm(Engine);
            speedForm.ShowNow();
        }

        [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
        static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, string l);
        static void SetCue(TextBox t, string cue) => SendMessage(t.Handle, 0x1501, (IntPtr)1, cue);

        // ---- small windows -----------------------------------------------------------------------------------

        Form note; Label noteLabel; string noteKey = "";

        void Note(string text, string key)
        {
            if (note == null)
            {
                note = new Form { Text = "ClipBridge", FormBorderStyle = FormBorderStyle.FixedToolWindow, StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(380, 170), TopMost = true, ShowInTaskbar = false };
                noteLabel = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Segoe UI", 12f) };
                note.Controls.Add(noteLabel);
                note.FormClosing += (s, a) => { a.Cancel = true; note.Hide(); if (noteKey == "invite") Engine?.CancelInvite(); noteKey = ""; };
            }
            noteKey = key;
            if (noteLabel.Text != text) noteLabel.Text = text;
            if (!note.Visible) note.Show();
        }

        void CloseNote() { noteKey = ""; note?.Hide(); }
        static void Info(string text) => MessageBox.Show(text, "ClipBridge", MessageBoxButtons.OK, MessageBoxIcon.Information, MessageBoxDefaultButton.Button1, MessageBoxOptions.DefaultDesktopOnly);
        static bool Confirm(string text) => MessageBox.Show(text, "ClipBridge", MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button1, MessageBoxOptions.DefaultDesktopOnly) == DialogResult.OK;

        // ---- the log -----------------------------------------------------------------------------------------

        Form logForm; TextBox logBox;

        static string Format(D line)
        {
            var keys = new[] { "what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "read_ms", "secs", "rate", "to", "note", "content" };
            var t = line.Str("time");
            return (t.Length > 12 ? t.Substring(t.Length - 12) : t) + "  " + string.Join("  ", keys.Where(line.ContainsKey).Select(k => $"{k}={line[k]}"));
        }

        void AppendLog(D line)
        {
            if (logBox == null || logBox.IsDisposed) return;
            logBox.AppendText(Format(line) + "\r\n");
        }

        public void ShowLog()
        {
            if (Engine == null) return;
            if (logForm == null || logForm.IsDisposed)
            {
                logForm = new Form { Text = "ClipBridge Log", ClientSize = new Size(980, 480), StartPosition = FormStartPosition.CenterScreen, Icon = App.AppIcon(32) };
                logBox = new TextBox { Multiline = true, ReadOnly = true, Dock = DockStyle.Fill, ScrollBars = ScrollBars.Both, WordWrap = false, Font = new Font("Consolas", 9f), BackColor = Color.White };
                logForm.Controls.Add(logBox);
                var sb = new StringBuilder();
                var all = Engine.LogSnapshot();
                foreach (var l in all.Skip(Math.Max(0, all.Count - 500))) sb.Append(Format(l)).Append("\r\n");
                logBox.Text = sb.ToString();
            }
            logForm.Show(); logForm.Activate();
        }

        public void ExportLog()
        {
            if (Engine == null) return;
            using (var d = new SaveFileDialog { FileName = $"clipbridge-log-{Engine.Me.Str("name").Replace(' ', '_')}-{DateTime.Now:yyyyMMdd-HHmmss}.jsonl", Filter = "Log (*.jsonl)|*.jsonl" })
                if (d.ShowDialog() == DialogResult.OK) File.WriteAllText(d.FileName, string.Join("\n", Engine.LogSnapshot().Select(global::ClipBridge.J.Write)) + "\n");
        }

        // ---- self-test ---------------------------------------------------------------------------------------

        /// BoostBar.exe --clipbridge-selftest FILE: the shared test messages and a loopback sync, as PASS/FAIL lines.
        public static int SelfTest(string outPath)
        {
            var o = new List<string>(); bool failed = false;
            try
            {
                using (var s = typeof(ClipBridgeHost).Assembly.GetManifestResourceStream("ClipBridgeVectors.json"))
                using (var r = new StreamReader(s, Encoding.UTF8))
                {
                    var bad = Vectors.Check(global::ClipBridge.J.Parse(r.ReadToEnd()));
                    o.Add(bad.Count == 0 ? "PASS vectors" : "FAIL vectors: " + string.Join(", ", bad)); failed |= bad.Count > 0;
                }
                var lb = Vectors.Loopback();
                var art = ClipArt.SelfTest();       // December 2026: the paperclip's states and the words for a copy that didn't go across
                o.Add(art.Count == 0 ? "PASS paperclip" : "FAIL paperclip: " + string.Join(", ", art)); failed |= art.Count > 0;
                var pv = PreviewPainter.SelfTest();
                o.Add(pv.Count == 0 ? "PASS previews" : "FAIL previews: " + string.Join(", ", pv)); failed |= pv.Count > 0;
                o.Add(lb.Count == 0 ? "PASS loopback" : "FAIL loopback: " + string.Join(", ", lb)); failed |= lb.Count > 0;
            }
            catch (Exception e) { o.Add("FAIL exception: " + e); failed = true; }
            if (outPath != null) File.WriteAllLines(outPath, o); else foreach (var l in o) Console.WriteLine(l);
            return failed ? 1 : 0;
        }
    }
}
