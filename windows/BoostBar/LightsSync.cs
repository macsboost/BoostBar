// Holiday lights in step across machines (docs/lights-sync.md, version 3: UTC time only). Every machine works the
// string out for itself from UTC time and the settings (the switch, pattern, palette, speed and intensity); there is no
// seed and no clock to share, so machines with the same settings show the same lights whether or not they have met. The
// machines of a ClipBridge group share only the settings. Its one control is Settings ▸ Lights ▸ Sync (on unless turned
// off); it runs in the background over the member sessions ClipBridge already holds (extension messages named
// "boostbar.lights", clipbridge/PROTOCOL.md section 14). A port of the Android reference (android/lights/.../Sync.kt):
// the same structure, the same sums and the same numbers; the Mac has LightsSync.swift. SyncMath, LightSettings,
// SharedString and LightsSync know nothing about the app or ClipBridge, so the self-test runs them on a pretend
// network; LightsSyncHost is the app's side.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace BoostBar
{
    /// The sums every platform shares. All 64-bit arithmetic wraps.
    static class SyncMath
    {
        public const int Bulbs = 96;
        public const long Steps = 30;               // steps a second
        public const long SlotMs = 126000;          // one full Show: 7 patterns of 18 seconds
        public const double Dt = 1.0 / 30;
        public const long LeadMs = 300;             // a change takes effect this far ahead, so every machine switches together

        /// splitmix64.
        public static long Mix(long x)
        {
            unchecked
            {
                var z = (ulong)x + 0x9E3779B97F4A7C15UL;
                z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
                z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
                return (long)(z ^ (z >> 31));
            }
        }

        /// The engine's seed for one slot of UTC time (never even). Nothing else goes in.
        public static long SlotSeed(long slot) => Mix(slot) | 1L;

        /// UTC milliseconds since 1970: the only clock.
        public static long UtcMs() => (DateTime.UtcNow.Ticks - 621355968000000000L) / 10000;

        /// Division rounding down (C#'s rounds toward zero).
        public static long FloorDiv(long a, long b)
        {
            var q = a / b;
            return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q;
        }

        /// A whole number from a message: an integer (or a number's whole part), or digits in a string; not a boolean.
        /// The JSON reader gives int, long or decimal (and 64-bit times as long, without loss).
        public static long? Num(object v)
        {
            try
            {
                switch (v)
                {
                    case null: return null;
                    case bool _: return null;
                    case string s: return long.TryParse(s, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var x) ? x : (long?)null;
                    case int i: return i;
                    case long l: return l;
                    case decimal m: return (long)decimal.Truncate(m);
                    case double d: return double.IsNaN(d) ? 0 : (long)d;
                    default: return Convert.ToInt64(v, CultureInfo.InvariantCulture);
                }
            }
            catch { return null; }
        }

        internal static object Get(Dictionary<string, object> m, string k) => m != null && m.TryGetValue(k, out var v) ? v : null;
    }

    /// The settings the machines share. Speed and intensity are whole percents (10...100) so every platform holds the
    /// same number.
    sealed class LightSettings
    {
        public long N;                  // the change number; the newest wins, then the larger machine id
        public string By = "";
        public bool On = true;
        public int Pattern;             // LightPattern, by position
        public int Palette;             // LightPalette, by position
        public int Speed = 50;
        public int Intensity = 70;
        public long At;                 // when it takes effect, UTC milliseconds
        /// The bulb's look, shared too: BulbType by position and the glow (0...100). -1 = not sent (an older build): each
        /// machine keeps its own. Placement, bulb size, spacing and the machine's own strings are never shared.
        public int Bulb = -1;
        public int Glow = -1;

        public LightSettings() { }
        public LightSettings(long n, string by, bool on = true, int pattern = 0, int palette = 0, int speed = 50, int intensity = 70, long at = 0,
            int bulb = -1, int glow = -1)
        {
            N = n; By = by; On = on; Pattern = pattern; Palette = palette; Speed = speed; Intensity = intensity; At = at; Bulb = bulb; Glow = glow;
        }

        public bool NewerThan(LightSettings o) => N > o.N || (N == o.N && string.CompareOrdinal(By, o.By) > 0);
        public bool Same(LightSettings o) => On == o.On && Pattern == o.Pattern && Palette == o.Palette && Speed == o.Speed && Intensity == o.Intensity
            && Bulb == o.Bulb && Glow == o.Glow;
        public LightSettings Copy() => new LightSettings(N, By, On, Pattern, Palette, Speed, Intensity, At, Bulb, Glow);
        public Dictionary<string, object> ToMap()
        {
            var m = new Dictionary<string, object>
            {
                ["k"] = "set", ["n"] = N, ["by"] = By, ["on"] = On, ["pattern"] = Pattern, ["palette"] = Palette,
                ["speed"] = Speed, ["intensity"] = Intensity, ["at"] = At,
            };
            if (Bulb >= 0) m["bulb"] = Bulb;
            if (Glow >= 0) m["glow"] = Glow;
            return m;
        }

        static int Clamp(long? v, long def, int lo, int hi) => (int)Math.Max(lo, Math.Min(hi, v ?? def));

        /// From a message (or what was kept); null if it isn't one.
        public static LightSettings FromMap(Dictionary<string, object> m)
        {
            if (m == null) return null;
            var n = SyncMath.Num(SyncMath.Get(m, "n"));
            var by = SyncMath.Get(m, "by") as string;
            if (n == null || by == null) return null;
            if (n < 1 || by.Length == 0) return null;
            var on = !(SyncMath.Get(m, "on") is bool b && !b);
            return new LightSettings(n.Value, by, on, Clamp(SyncMath.Num(SyncMath.Get(m, "pattern")), 0, 0, 8), Clamp(SyncMath.Num(SyncMath.Get(m, "palette")), 0, 0, 11),
                Clamp(SyncMath.Num(SyncMath.Get(m, "speed")), 50, 10, 100), Clamp(SyncMath.Num(SyncMath.Get(m, "intensity")), 70, 10, 100), SyncMath.Num(SyncMath.Get(m, "at")) ?? 0,
                SyncMath.Get(m, "bulb") == null ? -1 : Clamp(SyncMath.Num(SyncMath.Get(m, "bulb")), 0, 0, 6),
                SyncMath.Get(m, "glow") == null ? -1 : Clamp(SyncMath.Num(SyncMath.Get(m, "glow")), 70, 0, 100));
        }
    }

    /// The string every machine shows: 96 bulbs, started afresh at each slot of UTC time (or, for the rest of that slot,
    /// at the moment a change took effect) and stepped 30 times a second from there. A pure function of the time and the
    /// settings.
    sealed class SharedString
    {
        public LightEngine Engine { get; private set; } = new LightEngine(1);
        long slot = long.MinValue;
        long start;
        LightSettings held;
        long done;

        /// Bring the string to UTC time t. Returns true if it started afresh.
        public bool Advance(LightSettings s, long t)
        {
            var sl = SyncMath.FloorDiv(t, SyncMath.SlotMs);
            var slotStart = sl * SyncMath.SlotMs;
            var st = s.At > slotStart && s.At <= t ? s.At : slotStart;
            var want = (t - st) * SyncMath.Steps / 1000;
            var h = held;
            var fresh = false;
            if (h == null || sl != slot || st != start || !h.Same(s) || want < done - SyncMath.Steps)
            {
                slot = sl; start = st; held = s.Copy(); done = 0; fresh = true;
                var e = new LightEngine(unchecked((ulong)SyncMath.SlotSeed(sl)));
                e.Resize(SyncMath.Bulbs);
                e.Pattern = (LightPattern)Math.Max(0, Math.Min(8, s.Pattern));
                e.Palette = (LightPalette)Math.Max(0, Math.Min(11, s.Palette));
                e.Speed = Math.Max(10, Math.Min(100, s.Speed)) / 100.0;
                e.Intensity = Math.Max(10, Math.Min(100, s.Intensity)) / 100.0;
                Engine = e;
            }
            while (done < want) { Engine.Step(SyncMath.Dt); done++; }
            return fresh;
        }

        /// Fixed settings at fixed moments, with the numbers every platform must get.
        public static long Vector(int pattern, long at, long t)
        {
            var sh = new SharedString();
            sh.Advance(new LightSettings(1, "a", true, pattern, 0, 50, 70, at), t);
            return sh.Engine.Checksum;
        }
    }

    /// One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
    /// or to all (peer null), the UTC clock, and what to do when the shared settings change. Only settings are ever
    /// sent; nothing at all while nothing changes.
    sealed class LightsSync
    {
        public const string Ns = "boostbar.lights";

        public readonly string Me;
        public readonly SharedString Str = new SharedString();
        readonly Func<long> nowMs;
        readonly Action<string, Dictionary<string, object>> send;
        readonly Action<LightSettings> apply;
        public LightSettings Cur { get; private set; }               // in effect now (N 0: none yet)
        public LightSettings Next { get; private set; }              // waiting for its moment
        readonly HashSet<string> peers = new HashSet<string>();
        LightSettings pending;                                       // a change made here, not yet sent
        long pendingSince, pendingTouched;
        LightSettings seen;                                          // this machine's own settings when last looked at
        public bool Met { get; private set; }                        // has had another machine to keep in step with

        public LightsSync(string me, Func<long> nowMs, Action<string, Dictionary<string, object>> send, Action<LightSettings> apply, LightSettings saved = null)
        {
            Me = me; this.nowMs = nowMs; this.send = send; this.apply = apply;
            Cur = saved ?? new LightSettings();
        }

        public LightSettings Latest => Next ?? Cur;
        /// Show the shared string (rather than this machine's own)?
        public bool Active => Met && Cur.N > 0;

        /// The shared string at this moment.
        public LightEngine Engine() { Str.Advance(Cur, nowMs()); return Str.Engine; }

        public void PeerUp(string id, LightSettings mine)
        {
            if (id == Me) return;
            peers.Add(id);
            Met = true;
            if (Latest.N == 0 && mine != null) Cur = new LightSettings(1, Me, mine.On, mine.Pattern, mine.Palette, mine.Speed, mine.Intensity, nowMs(), mine.Bulb, mine.Glow);
            if (Latest.N > 0) send(id, Latest.ToMap());
        }

        public void PeerDown(string id) { peers.Remove(id); }

        public void OnMessage(string from, Dictionary<string, object> m)
        {
            // anything but settings (version 2's clock checks from an older build) is ignored
            if (from == Me || m == null || (SyncMath.Get(m, "k") as string) != "set") return;
            var s = LightSettings.FromMap(m);
            if (s == null) return;
            if (s.NewerThan(Latest))
            {
                var t = nowMs();
                pending = null;
                // its moment has come, or is so far off that a clock must be wrong: take it now (the string itself
                // still starts at that moment on every machine)
                if (s.At <= t || s.At > t + 5000) { Next = null; Take(s); } else Next = s;
            }
            else if (Latest.NewerThan(s)) send(from, Latest.ToMap());
        }

        void Take(LightSettings s) { Cur = s; if (s.By != Me) { seen = s.Copy(); apply(s); } }

        /// This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
        /// of a second (a slider being dragged sends at most three a second).
        public void Local(bool on, int pattern, int palette, int speed, int intensity, int bulb = -1, int glow = -1)
        {
            var l = new LightSettings(0, Me, on, pattern, palette, Math.Max(10, Math.Min(100, speed)), Math.Max(10, Math.Min(100, intensity)), 0, bulb, glow);
            var was = seen;
            seen = l;
            if (was == null || was.Same(l)) return;              // only a change made on this machine counts
            if (Latest.N == 0 && !Met) return;
            if (Latest.Same(l)) { pending = null; return; }
            if (pending == null) pendingSince = nowMs();
            pending = l; pendingTouched = nowMs();
        }

        /// Call often (every frame, or a few times a second).
        public void Tick()
        {
            var t = nowMs();
            var p = pending;
            if (p != null && (t - pendingTouched >= 250 || t - pendingSince >= 333))
            {
                pending = null;
                var s = new LightSettings(Latest.N + 1, Me, p.On, p.Pattern, p.Palette, p.Speed, p.Intensity, t + SyncMath.LeadMs, p.Bulb, p.Glow);
                Next = s;
                if (peers.Count > 0) send(null, s.ToMap());
            }
            var nx = Next;
            if (nx != null && t >= nx.At) { Next = null; Take(nx); }
        }
    }

    /// The app's side: makes a LightsSync for the ClipBridge group this PC is in, hands it the member sessions'
    /// messages and this PC's light settings, writes the group's settings into the lights, and shows the shared string.
    /// Everything runs on the UI thread; the ClipBridge host hands it the core's callbacks there.
    sealed class LightsSyncHost
    {
        public static readonly LightsSyncHost Shared = new LightsSyncHost();
        const string Key = "lights.syncSettings";

        /// Settings ▸ Lights ▸ Sync (LightPrefs.Sync). Looked at every tick: turned off,
        /// the sync goes at once and this PC shows its own lights; turned on, it rejoins the members already linked.
        public Func<bool> Allowed = () => LightPrefs.Sync;
        /// Set by the ClipBridge host: this PC's member id, the id of the group it is in (null when ClipBridge is not
        /// running or there is no group), the group's other members, whether one has a session up now, and a way to
        /// send a body to one member (or to all with null).
        public Func<string> Me = () => "";
        public Func<string> GroupId = () => null;
        public Func<IEnumerable<string>> Others = () => new string[0];
        public Func<string, bool> Linked = peer => false;
        public Action<Dictionary<string, object>, string> Send;

        public LightsSync Sync { get; private set; }
        string syncGroup = "", kept = "";
        System.Windows.Forms.Timer timer;

        /// Called by the ClipBridge host (on the UI thread) once it has an engine: look at things ten times a second
        /// (the overlay also ticks every frame while it draws), so changes go out while the lights are
        /// idle or off.
        public void Attach()
        {
            if (timer != null) return;
            timer = new System.Windows.Forms.Timer { Interval = 100 };
            timer.Tick += (s, a) => Tick();
            timer.Start();
        }

        /// A LightsSync for the group this PC is in now: none without a group, a new one when the group changes.
        void Refresh()
        {
            var id = Me() ?? "";
            var gid = Allowed() && id.Length > 0 ? GroupId() : null;
            if (string.IsNullOrEmpty(gid)) { Sync = null; syncGroup = ""; return; }
            if (Sync != null && Sync.Me == id && syncGroup == gid) return;
            var saved = Load(gid);
            // an incoming change is written into the lights' settings (each write re-applies them, posted)
            var s = new LightsSync(id, SyncMath.UtcMs, (peer, body) => Send?.Invoke(body, peer), ToPrefs, saved);
            // what was kept is what this PC last showed: a change made here since (while apart) counts as a change
            if (saved != null) s.Local(saved.On, saved.Pattern, saved.Palette, saved.Speed, saved.Intensity, saved.Bulb, saved.Glow);
            Sync = s; syncGroup = gid; kept = saved != null ? saved.N + "/" + saved.By : "";
            // the members already linked (the group just came, or the setting was turned back on): their sessions are
            // up, so no peer-up will come for them
            foreach (var peer in Others().ToList()) if (Linked(peer)) s.PeerUp(peer, Mine());
        }

        static LightSettings Mine() => LightPrefs.Enabled ? FromPrefs() : null;

        /// For Settings: the sync can only work with ClipBridge running in a group that has another machine in it.
        public bool HasGroup => !string.IsNullOrEmpty(GroupId()) && Others().Any();

        public void PeerUp(string peer) { Refresh(); Sync?.PeerUp(peer, Mine()); Keep(); }
        public void PeerDown(string peer) { Refresh(); Sync?.PeerDown(peer); Keep(); }
        public void Receive(string peer, Dictionary<string, object> body) { Refresh(); Sync?.OnMessage(peer, body); Keep(); }

        /// Ten times a second, and every frame the lights draw.
        public void Tick()
        {
            Refresh();
            var s = Sync;
            if (s == null) return;
            var l = FromPrefs();
            s.Local(l.On, l.Pattern, l.Palette, l.Speed, l.Intensity, l.Bulb, l.Glow);
            s.Tick();
            Keep();
        }

        /// Showing the shared string: allowed, ClipBridge running with a group, and in step with another member.
        public bool Active => Sync != null && Sync.Active;

        /// Fills the string from the shared one (bulb i shows shared bulb i mod 96). False when not in step with anybody.
        public bool Fill(Led[] leds)
        {
            var s = Sync;
            if (s == null || !s.Active) return false;
            var src = s.Engine().Leds;
            if (src.Length == 0) return false;
            for (var i = 0; i < leds.Length; i++) leds[i] = src[i % src.Length];
            return true;
        }

        /// The newest settings are kept, so the change number survives a restart.
        void Keep()
        {
            var s = Sync;
            if (s == null) return;
            var l = s.Latest;
            var k = l.N + "/" + l.By;
            if (l.N <= 0 || k == kept) return;
            kept = k;
            var b = l.ToMap();
            b["group"] = syncGroup;
            Prefs.SetString(Key, Json.Write(b));
        }

        static LightSettings Load(string gid)
        {
            var t = Prefs.GetString(Key, null);
            var b = string.IsNullOrEmpty(t) ? null : Json.Parse(t);
            return b != null && SyncMath.Get(b, "group") as string == gid ? LightSettings.FromMap(b) : null;
        }

        /// A setting of 0...100 as the whole percent the machines share.
        public static int Percent(double v) => double.IsNaN(v) || double.IsInfinity(v) ? 50 : (int)Math.Max(10, Math.Min(100, Math.Round(v, MidpointRounding.AwayFromZero)));

        public static LightSettings FromPrefs() => new LightSettings(0, "", LightPrefs.On, (int)LightPrefs.Pattern, (int)LightPrefs.Palette, Percent(LightPrefs.Speed), Percent(LightPrefs.Intensity), 0,
            (int)LightPrefs.Type, (int)Math.Max(0, Math.Min(100, Math.Round(LightPrefs.Glow))));

        /// Each setting written notifies the app, which re-applies the lights and redraws the switch; only what differs is written.
        static void ToPrefs(LightSettings s)
        {
            if (LightPrefs.On != s.On) LightPrefs.On = s.On;
            if ((int)LightPrefs.Pattern != s.Pattern) LightPrefs.Pattern = (LightPattern)Math.Max(0, Math.Min(8, s.Pattern));
            if ((int)LightPrefs.Palette != s.Palette) LightPrefs.Palette = (LightPalette)Math.Max(0, Math.Min(11, s.Palette));
            if (Percent(LightPrefs.Speed) != s.Speed) LightPrefs.Speed = s.Speed;
            if (Percent(LightPrefs.Intensity) != s.Intensity) LightPrefs.Intensity = s.Intensity;
            // the bulb's look, when the sender shares it (placement, size, spacing and own strings stay this PC's)
            if (s.Bulb >= 0 && (int)LightPrefs.Type != s.Bulb) LightPrefs.Type = (BulbType)Math.Max(0, Math.Min(6, s.Bulb));
            if (s.Glow >= 0 && (int)Math.Round(LightPrefs.Glow) != s.Glow) LightPrefs.Glow = s.Glow;
        }
    }
}
