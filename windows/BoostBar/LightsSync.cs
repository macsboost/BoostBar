// Holiday lights in step across machines (docs/lights-sync.md, version 2): a steady group clock and a seed. The
// machines of a ClipBridge group share the settings (the switch, pattern, palette, speed and intensity) and one clock;
// each works the same string out for itself from the group's seed, the settings and the group's time. Nothing here has
// a control: it runs in the background over the member sessions ClipBridge already holds (extension messages named
// "boostbar.lights", clipbridge/PROTOCOL.md section 14). A port of the Android reference (android/lights/.../Sync.kt):
// the same structure, the same sums and the same numbers; the Mac has LightsSync.swift. SyncMath, LightSettings,
// SharedString, GroupClock and LightsSync know nothing about the app or ClipBridge, so the self-test runs them on a
// pretend network; LightsSyncHost is the app's side.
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

        /// The group's seed: FNV-1a (64-bit) of the ClipBridge group id's UTF-8 bytes. Never sent.
        public static long GroupSeed(string groupId)
        {
            unchecked
            {
                var h = 0xCBF29CE484222325UL;
                foreach (var b in System.Text.Encoding.UTF8.GetBytes(groupId)) { h ^= b; h *= 0x100000001B3UL; }
                return (long)h;
            }
        }

        /// The engine's seed for one slot of one set of settings (never even).
        public static long SlotSeed(long groupSeed, long slot, long n) => Mix(Mix(Mix(groupSeed) ^ slot) ^ n) | 1L;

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
        public long At;                 // when it takes effect, in milliseconds of group time

        public LightSettings() { }
        public LightSettings(long n, string by, bool on = true, int pattern = 0, int palette = 0, int speed = 50, int intensity = 70, long at = 0)
        {
            N = n; By = by; On = on; Pattern = pattern; Palette = palette; Speed = speed; Intensity = intensity; At = at;
        }

        public bool NewerThan(LightSettings o) => N > o.N || (N == o.N && string.CompareOrdinal(By, o.By) > 0);
        public bool Same(LightSettings o) => On == o.On && Pattern == o.Pattern && Palette == o.Palette && Speed == o.Speed && Intensity == o.Intensity;
        public LightSettings Copy() => new LightSettings(N, By, On, Pattern, Palette, Speed, Intensity, At);
        public Dictionary<string, object> ToMap() => new Dictionary<string, object>
        {
            ["k"] = "set", ["n"] = N, ["by"] = By, ["on"] = On, ["pattern"] = Pattern, ["palette"] = Palette,
            ["speed"] = Speed, ["intensity"] = Intensity, ["at"] = At,
        };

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
                Clamp(SyncMath.Num(SyncMath.Get(m, "speed")), 50, 10, 100), Clamp(SyncMath.Num(SyncMath.Get(m, "intensity")), 70, 10, 100), SyncMath.Num(SyncMath.Get(m, "at")) ?? 0);
        }
    }

    /// The string every machine shows: 96 bulbs, started afresh at each slot of group time (or at the moment a change
    /// takes effect, for the rest of that slot) and stepped 30 times a second from there.
    sealed class SharedString
    {
        readonly long groupSeed;
        public LightEngine Engine { get; private set; } = new LightEngine(1);
        long slot = long.MinValue;
        long start;
        LightSettings held;
        long done;

        public SharedString(long groupSeed) { this.groupSeed = groupSeed; }

        /// Bring the string to group time. Returns true if it started afresh.
        public bool Advance(LightSettings s, long groupMs)
        {
            var sl = SyncMath.FloorDiv(groupMs, SyncMath.SlotMs);
            var slotStart = sl * SyncMath.SlotMs;
            var st = s.At > slotStart && s.At <= groupMs ? s.At : slotStart;
            var want = (groupMs - st) * SyncMath.Steps / 1000;
            var h = held;
            var fresh = false;
            if (h == null || sl != slot || st != start || h.N != s.N || !h.Same(s) || want < done - SyncMath.Steps)
            {
                slot = sl; start = st; held = s.Copy(); done = 0; fresh = true;
                var e = new LightEngine(unchecked((ulong)SyncMath.SlotSeed(groupSeed, sl, s.N)));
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

        /// A fixed group and fixed moments, with the numbers every platform must get.
        public static long Vector(int pattern, long n, long at, long groupMs)
        {
            var sh = new SharedString(SyncMath.GroupSeed("00112233445566778899aabbccddeeff"));
            sh.Advance(new LightSettings(n, "a", true, pattern, 0, 50, 70, at), groupMs);
            return sh.Engine.Checksum;
        }
    }

    /// The group's clock. It starts as this machine's own clock; then the machine follows the connected member that
    /// leads back to the lowest machine id (the root), so everyone ends on the root's time. A machine that leaves takes
    /// nothing with it: the others keep their corrections, so group time never jumps.
    sealed class GroupClock
    {
        public const int MaxRank = 6;

        sealed class Peer
        {
            public readonly string Id;
            public string Root, Via = "";
            public int Rank;
            public readonly List<double[]> Samples = new List<double[]>();     // [round trip, the offset this machine would need to match it]
            public Peer(string id) { Id = id; Root = id; }
            public double? Best()
            {
                double[] b = null;
                foreach (var x in Samples) if (b == null || x[0] < b[0]) b = x;
                return b?[1];
            }
        }

        public readonly string Me;
        public double Offset { get; private set; }             // group time = this machine's clock + offset
        public string Root { get; private set; }
        public int Rank { get; private set; }
        public string Via { get; private set; } = "";
        readonly Dictionary<string, Peer> peers = new Dictionary<string, Peer>();
        double? target;
        double announced;                                       // the offset the others last heard

        public GroupClock(string me) { Me = me; Root = me; }

        /// Rounded half up, as Java's Math.round.
        public long Group(long localMs) => localMs + (long)Math.Floor(Offset + 0.5);

        /// A clock check to send. `fresh` asks a follower to measure again (this clock just moved).
        public Dictionary<string, object> Request(long localMs, bool fresh = false)
        {
            announced = Offset;
            var m = new Dictionary<string, object> { ["k"] = "time", ["a"] = localMs, ["g"] = Group(localMs), ["root"] = Root, ["rank"] = Rank, ["via"] = Via };
            if (fresh) m["new"] = true;
            return m;
        }

        static long Num(object v) => SyncMath.Num(v) ?? 0;
        static bool IsNew(Dictionary<string, object> m) => SyncMath.Get(m, "new") is bool b && b;

        void Note(string from, Dictionary<string, object> m)
        {
            if (!peers.TryGetValue(from, out var p)) peers[from] = p = new Peer(from);
            var r = SyncMath.Get(m, "root") as string;
            if (string.IsNullOrEmpty(r)) r = from;
            var v = SyncMath.Get(m, "via") as string ?? "";
            if (r != p.Root || v != p.Via || IsNew(m)) p.Samples.Clear();        // its clock may have moved
            p.Root = r; p.Rank = unchecked((int)Num(SyncMath.Get(m, "rank"))); p.Via = v;
        }

        /// A check arrived: the answer to send back. `again` says to send that member a check of our own now.
        public Dictionary<string, object> OnRequest(string from, Dictionary<string, object> m, long localMs, out bool again)
        {
            Note(from, m);
            var changed = Choose();
            var reply = new Dictionary<string, object> { ["k"] = "time_ok", ["a"] = Num(SyncMath.Get(m, "a")), ["g"] = Group(localMs), ["root"] = Root, ["rank"] = Rank, ["via"] = Via };
            again = changed || (IsNew(m) && Via == from);
            return reply;
        }

        /// An answer arrived. Returns true if who this machine follows changed (tell the others).
        public bool OnReply(string from, Dictionary<string, object> m, long localMs)
        {
            long a = Num(SyncMath.Get(m, "a")), rtt = localMs - a;
            if (rtt < 0 || rtt > 10000) return false;
            Note(from, m);
            var p = peers[from];
            p.Samples.Add(new[] { (double)rtt, Num(SyncMath.Get(m, "g")) - (a + rtt / 2.0) });
            while (p.Samples.Count > 5) p.Samples.RemoveAt(0);
            return Choose();
        }

        public void PeerUp(string id) { if (!peers.ContainsKey(id)) peers[id] = new Peer(id); }
        public bool PeerDown(string id) { peers.Remove(id); return Choose(); }

        /// Pick whom to follow. A member that follows this machine counts only as itself.
        bool Choose()
        {
            string bestRoot = Me, bestVia = ""; var bestRank = 0;
            foreach (var p in peers.Values)
            {
                var own = p.Via == Me || p.Rank + 1 > MaxRank;
                var r = own ? p.Id : p.Root;
                var k = own ? 1 : p.Rank + 1;
                if (string.CompareOrdinal(r, bestRoot) < 0 || (r == bestRoot && bestVia.Length > 0 && k < bestRank)) { bestRoot = r; bestRank = k; bestVia = p.Id; }
            }
            var changed = bestRoot != Root || bestVia != Via;
            Root = bestRoot; Rank = bestRank; Via = bestVia;
            target = Via.Length == 0 ? null : (peers.TryGetValue(Via, out var f) ? f.Best() : null);
            return changed;
        }

        /// Move toward the followed clock: corrections under a tenth of a second glide in, larger ones (machines
        /// meeting for the first time) are taken at once. Returns true when the clock has moved enough that followers
        /// should hear.
        public bool Tick(double dtMs)
        {
            var t = target;
            if (t != null)
            {
                var diff = t.Value - Offset;
                if (Math.Abs(diff) < 100) Offset += diff * Math.Min(1.0, dtMs / 1500.0); else Offset = t.Value;
                if (Math.Abs(t.Value - Offset) < 1) Offset = t.Value;
            }
            return Math.Abs(Offset - announced) > 10 && (t == null || Math.Abs(t.Value - Offset) < 1);
        }
    }

    /// One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
    /// or to all (peer null), this machine's clock, and what to do when the shared settings change.
    sealed class LightsSync
    {
        public const long CheckMs = 600000;
        public const string Ns = "boostbar.lights";

        public readonly string Me;
        public readonly GroupClock Clock;
        public readonly SharedString Str;
        readonly Func<long> nowMs;
        readonly Action<string, Dictionary<string, object>> send;
        readonly Action<LightSettings> apply;
        public LightSettings Cur { get; private set; }               // in effect now (N 0: none yet)
        public LightSettings Next { get; private set; }              // waiting for its moment
        readonly HashSet<string> peers = new HashSet<string>();
        readonly Dictionary<string, long> checks = new Dictionary<string, long>();   // member -> when the next clock check is due
        readonly Dictionary<string, int> burst = new Dictionary<string, int>();      // member -> quick checks still to send
        LightSettings pending;                                       // a change made here, not yet sent
        long pendingSince, pendingTouched;
        long lastTick;
        LightSettings seen;                                          // this machine's own settings when last looked at
        public bool Met { get; private set; }                        // has had another machine to keep in step with

        public LightsSync(string me, string groupId, Func<long> nowMs, Action<string, Dictionary<string, object>> send, Action<LightSettings> apply, LightSettings saved = null)
        {
            Me = me; this.nowMs = nowMs; this.send = send; this.apply = apply;
            Clock = new GroupClock(me);
            Str = new SharedString(SyncMath.GroupSeed(groupId));
            Cur = saved ?? new LightSettings();
        }

        public LightSettings Latest => Next ?? Cur;
        /// Show the shared string (rather than this machine's own)?
        public bool Active => Met && Cur.N > 0;
        public long GroupNow() => Clock.Group(nowMs());

        /// The shared string at this moment.
        public LightEngine Engine() { Str.Advance(Cur, GroupNow()); return Str.Engine; }

        int Burst(string id) => burst.TryGetValue(id, out var b) ? b : 0;

        public void PeerUp(string id, LightSettings mine)
        {
            if (id == Me) return;
            var first = peers.Add(id);
            Met = true;
            Clock.PeerUp(id);
            if (first || Burst(id) == 0) { burst[id] = 3; checks[id] = nowMs(); }
            if (Latest.N == 0 && mine != null) Cur = new LightSettings(1, Me, mine.On, mine.Pattern, mine.Palette, mine.Speed, mine.Intensity, GroupNow());
            if (Latest.N > 0) send(id, Latest.ToMap());
        }

        public void PeerDown(string id)
        {
            peers.Remove(id); checks.Remove(id); burst.Remove(id);
            if (Clock.PeerDown(id)) Announce();
        }

        void Announce() { var t = nowMs(); send(null, Clock.Request(t, true)); }

        public void OnMessage(string from, Dictionary<string, object> m)
        {
            if (from == Me || m == null) return;
            var k = SyncMath.Get(m, "k") as string;
            if (k == "time")
            {
                var reply = Clock.OnRequest(from, m, nowMs(), out var again);
                send(from, reply);
                if (again) { burst[from] = Math.Max(Burst(from), 2); checks[from] = nowMs(); }
            }
            else if (k == "time_ok") { if (Clock.OnReply(from, m, nowMs())) Announce(); }
            else if (k == "set")
            {
                var s = LightSettings.FromMap(m);
                if (s == null) return;
                if (s.NewerThan(Latest))
                {
                    var g = GroupNow();
                    pending = null;
                    // its moment has come, or is so far off that the clocks can't have agreed yet: take it now (the
                    // string itself still starts at that moment on every machine)
                    if (s.At <= g || s.At > g + 5000) { Next = null; Take(s); } else Next = s;
                }
                else if (Latest.NewerThan(s)) send(from, Latest.ToMap());
            }
            // anything else is a newer machine's message: ignored
        }

        void Take(LightSettings s) { Cur = s; if (s.By != Me) { seen = s.Copy(); apply(s); } }

        /// This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
        /// of a second (a slider being dragged sends at most three a second).
        public void Local(bool on, int pattern, int palette, int speed, int intensity)
        {
            var l = new LightSettings(0, Me, on, pattern, palette, Math.Max(10, Math.Min(100, speed)), Math.Max(10, Math.Min(100, intensity)), 0);
            var was = seen;
            seen = l;
            if (was == null || was.Same(l)) return;              // only a change made on this machine counts
            if (Latest.N == 0 && !Met) return;
            if (Latest.Same(l)) { pending = null; return; }
            if (pending == null) pendingSince = nowMs();
            pending = l; pendingTouched = nowMs();
        }

        /// Call often (every frame, or ten times a second).
        public void Tick()
        {
            var t = nowMs();
            var dt = lastTick == 0 ? 0.0 : (double)Math.Max(0, Math.Min(2000, t - lastTick));
            lastTick = t;
            if (Clock.Tick(dt)) Announce();
            foreach (var id in peers)
            {
                if (!checks.TryGetValue(id, out var due)) continue;
                if (t < due) continue;
                send(id, Clock.Request(t));
                var left = Burst(id) - 1;
                if (left > 0) { burst[id] = left; checks[id] = t + 1000; } else { burst[id] = 0; checks[id] = t + CheckMs; }
            }
            var p = pending;
            if (p != null && (t - pendingTouched >= 250 || t - pendingSince >= 333))
            {
                pending = null;
                var s = new LightSettings(Latest.N + 1, Me, p.On, p.Pattern, p.Palette, p.Speed, p.Intensity, GroupNow() + SyncMath.LeadMs);
                Next = s;
                if (peers.Count > 0) send(null, s.ToMap());
            }
            var nx = Next;
            if (nx != null && GroupNow() >= nx.At) { Next = null; Take(nx); }
        }
    }

    /// The app's side: makes a LightsSync for the ClipBridge group this PC is in, hands it the member sessions'
    /// messages and this PC's light settings, writes the group's settings into the lights, and shows the shared string.
    /// Everything runs on the UI thread; the ClipBridge host hands it the core's callbacks there.
    sealed class LightsSyncHost
    {
        public static readonly LightsSyncHost Shared = new LightsSyncHost();
        const string Key = "lights.syncSettings";

        /// No setting for this: a hidden default (the registry value lights.sync = 0 stops it).
        public Func<bool> Allowed = () => Prefs.GetBool("lights.sync", true);
        /// Set by the ClipBridge host: this PC's member id, the id of the group it is in (null when ClipBridge is not
        /// running or there is no group), and a way to send a body to one member (or to all with null).
        public Func<string> Me = () => "";
        public Func<string> GroupId = () => null;
        public Action<Dictionary<string, object>, string> Send;

        public LightsSync Sync { get; private set; }
        string syncGroup = "", kept = "";
        System.Windows.Forms.Timer timer;

        /// Called by the ClipBridge host (on the UI thread) once it has an engine: look at things ten times a second
        /// (the overlay also ticks every frame while it draws), so clock checks and changes go out while the lights are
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
            var s = new LightsSync(id, gid, () => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), (peer, body) => Send?.Invoke(body, peer), ToPrefs, saved);
            // what was kept is what this PC last showed: a change made here since (while apart) counts as a change
            if (saved != null) s.Local(saved.On, saved.Pattern, saved.Palette, saved.Speed, saved.Intensity);
            Sync = s; syncGroup = gid; kept = saved != null ? saved.N + "/" + saved.By : "";
        }

        public void PeerUp(string peer) { Refresh(); Sync?.PeerUp(peer, LightPrefs.Enabled ? FromPrefs() : null); Keep(); }
        public void PeerDown(string peer) { Refresh(); Sync?.PeerDown(peer); Keep(); }
        public void Receive(string peer, Dictionary<string, object> body) { Refresh(); Sync?.OnMessage(peer, body); Keep(); }

        /// Ten times a second, and every frame the lights draw.
        public void Tick()
        {
            Refresh();
            var s = Sync;
            if (s == null) return;
            var l = FromPrefs();
            s.Local(l.On, l.Pattern, l.Palette, l.Speed, l.Intensity);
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

        public static LightSettings FromPrefs() => new LightSettings(0, "", LightPrefs.On, (int)LightPrefs.Pattern, (int)LightPrefs.Palette, Percent(LightPrefs.Speed), Percent(LightPrefs.Intensity), 0);

        /// Each setting written notifies the app, which re-applies the lights and redraws the switch; only what differs is written.
        static void ToPrefs(LightSettings s)
        {
            if (LightPrefs.On != s.On) LightPrefs.On = s.On;
            if ((int)LightPrefs.Pattern != s.Pattern) LightPrefs.Pattern = (LightPattern)Math.Max(0, Math.Min(8, s.Pattern));
            if ((int)LightPrefs.Palette != s.Palette) LightPrefs.Palette = (LightPalette)Math.Max(0, Math.Min(11, s.Palette));
            if (Percent(LightPrefs.Speed) != s.Speed) LightPrefs.Speed = s.Speed;
            if (Percent(LightPrefs.Intensity) != s.Intensity) LightPrefs.Intensity = s.Intensity;
        }
    }
}
