// Holiday lights in step across machines. The machines of a ClipBridge group send each other the recipe (the switch,
// pattern, palette, speed and intensity, a seed and the moment the pattern started) and keep a shared clock; each
// works the same string out for itself. Nothing here has a control: it runs in the background over the member
// sessions ClipBridge already holds (extension messages named "boostbar.lights", clipbridge/PROTOCOL.md section 14).
// A port of the Mac's LightsSync.swift (and Android's lights/Shared.kt); the self-test's numbers must agree on all three.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace BoostBar
{
    /// The lights a group of machines share: the recipe, not the bulbs.
    sealed class LightsState
    {
        public long N;                  // the change number; the newest change wins, then the larger machine id
        public string By = "";          // the machine that made the change; its clock is the group's clock
        public bool On = true;          // the light switch
        public int Pattern;             // LightPattern, by position
        public int Palette;             // LightPalette, by position
        public double Speed = 0.5;      // 0.1 ... 1
        public double Intensity = 0.7;  // 0.1 ... 1
        public long Seed = 1;           // below 2^48, so it survives any JSON reader
        public long T0;                 // when the pattern started, in milliseconds on the group's clock

        public bool NewerThan(LightsState o) => N > o.N || (N == o.N && string.CompareOrdinal(By, o.By) > 0);
        /// The same settings (what a machine shows), whoever made them and whatever the seed.
        public bool Same(LightsState o) => On == o.On && Pattern == o.Pattern && Palette == o.Palette && Math.Abs(Speed - o.Speed) < 0.005 && Math.Abs(Intensity - o.Intensity) < 0.005;
        /// Every field the same.
        public bool Equal(LightsState o) => o != null && N == o.N && By == o.By && Same(o) && Speed == o.Speed && Intensity == o.Intensity && Seed == o.Seed && T0 == o.T0;
        /// What the bulbs depend on.
        public string Recipe => Seed + "/" + T0 + "/" + Pattern + "/" + Palette + "/" + Speed.ToString("R", CultureInfo.InvariantCulture) + "/" + Intensity.ToString("R", CultureInfo.InvariantCulture);
        public LightsState Copy() => (LightsState)MemberwiseClone();

        public Dictionary<string, object> Body() => new Dictionary<string, object>
        {
            ["k"] = "state", ["n"] = N, ["by"] = By, ["on"] = On, ["pattern"] = Pattern, ["palette"] = Palette,
            ["speed"] = Speed, ["intensity"] = Intensity, ["seed"] = Seed, ["t0"] = T0,
        };

        /// From a message body (or what was saved); null if it isn't one.
        public static LightsState From(Dictionary<string, object> b)
        {
            if (b == null) return null;
            var n = LightsSync.Long(b, "n"); var p = LightsSync.Long(b, "pattern"); var c = LightsSync.Long(b, "palette");
            var sp = LightsSync.Dbl(b, "speed"); var i = LightsSync.Dbl(b, "intensity"); var seed = LightsSync.Long(b, "seed"); var t0 = LightsSync.Long(b, "t0");
            object by, on;
            b.TryGetValue("by", out by); b.TryGetValue("on", out on);
            if (n == null || n <= 0 || !(by is string) || !(on is bool) || p == null || c == null || sp == null || i == null || seed == null || t0 == null) return null;
            return new LightsState
            {
                N = n.Value, By = (string)by, On = (bool)on,
                Pattern = (int)Math.Max(0, Math.Min(8, p.Value)), Palette = (int)Math.Max(0, Math.Min(11, c.Value)),
                Speed = Math.Max(0.1, Math.Min(1, sp.Value)), Intensity = Math.Max(0.1, Math.Min(1, i.Value)), Seed = seed.Value, T0 = t0.Value,
            };
        }
    }

    /// The shared string: always Bulbs bulbs, stepped Steps times a second from the moment the pattern started, and
    /// started afresh with a new seed every EpochMs, so a machine that joins late never has far to catch up.
    sealed class SharedString
    {
        public const int Bulbs = 96;
        public const long Steps = 30, EpochMs = 600000;
        public const double Dt = 1.0 / 30;

        public LightEngine Engine { get; private set; } = new LightEngine(1);
        string key = "";
        long epoch = -1, done;

        /// Bring the string to the group's time. True if it started afresh (a new recipe or a new ten minutes).
        public bool Advance(LightsState s, long groupNowMs)
        {
            var elapsed = Math.Max(0, groupNowMs - s.T0);
            var e = elapsed / EpochMs;
            var want = (elapsed - e * EpochMs) * Steps / 1000;
            var k = s.Recipe;
            var fresh = false;
            if (k != key || e != epoch || want < done - Steps)          // also if the clock was set back by over a second
            {
                key = k; epoch = e; done = 0; fresh = true;
                var en = new LightEngine(SeedFor(s.Seed, e));
                en.Resize(Bulbs);
                en.Pattern = (LightPattern)Math.Max(0, Math.Min(8, s.Pattern));
                en.Palette = (LightPalette)Math.Max(0, Math.Min(11, s.Palette));
                en.Speed = Math.Max(0.1, Math.Min(1, s.Speed)); en.Intensity = Math.Max(0.1, Math.Min(1, s.Intensity));
                Engine = en;
            }
            while (done < want) { Engine.Step(Dt); done++; }
            return fresh;
        }

        /// The seed for the e-th ten minutes of a recipe (arithmetic wraps at 64 bits, and the seed is never even).
        public static ulong SeedFor(long seed, long e) { unchecked { return ((ulong)seed + (ulong)e * 0x9E3779B97F4A7C15UL) | 1UL; } }

        /// A fixed recipe at fixed moments, with the numbers every platform must get.
        public static long Vector(int pattern, long afterMs)
        {
            var s = new LightsState { N = 1, By = "a", Pattern = pattern, Palette = 0, Speed = 0.5, Intensity = 0.7, Seed = 42, T0 = 1000000 };
            var sh = new SharedString(); sh.Advance(s, s.T0 + afterMs);
            return sh.Engine.Checksum;
        }
    }

    /// Keeps this PC's lights in step with the other machines of its ClipBridge group. Everything runs on the UI
    /// thread; the ClipBridge host hands it the member sessions' messages there.
    sealed class LightsSync
    {
        public static readonly LightsSync Shared = new LightsSync();
        public const string Ns = "boostbar.lights";

        /// No setting for this: a hidden default (the registry value lights.sync = 0 stops it).
        public Func<bool> Allowed = () => Prefs.GetBool("lights.sync", true);
        /// Set by the ClipBridge host: send a body to one member (or to all with null), this PC's member id, and
        /// whether ClipBridge is running here.
        public Action<Dictionary<string, object>, string> Send;
        public Func<string> Me = () => "";
        public Func<bool> Linked = () => false;
        /// An incoming change was written into the lights' settings (writing them already re-applies everything).
        public Action OnApplied;
        /// The lights' settings, and where the held state is kept (the self-test puts its own in).
        public Func<LightsState> Read = FromPrefs;
        public Action<LightsState> Write = ToPrefs;
        public Func<bool> HasLights = () => LightPrefs.Enabled;
        public Func<string> Load = () => Prefs.GetString("lights.syncState", null);
        public Action<string> Save = t => Prefs.SetString("lights.syncState", t);
        public Func<long> Clock = () => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        public LightsState Held { get; private set; } = new LightsState { N = 0 };
        bool loaded;
        readonly Dictionary<string, List<long[]>> samples = new Dictionary<string, List<long[]>>();   // peer -> [rtt, offset]
        readonly Dictionary<string, int> pingsDue = new Dictionary<string, int>();
        long pingedAllAt;
        System.Windows.Forms.Timer timer;
        readonly SharedString str = new SharedString();
        static readonly Random Rng = new Random();

        /// Showing the shared string: allowed, ClipBridge running, and a state held (made or received once a member came up).
        public bool Active => Allowed() && Linked() && Held.N > 0;

        /// Called by the ClipBridge host (on the UI thread) once it has an engine: load the held state and tick once a second.
        public void Attach()
        {
            LoadHeld();
            if (timer != null) return;
            timer = new System.Windows.Forms.Timer { Interval = 1000 };
            timer.Tick += (s, a) => Tick();
            timer.Start();
        }

        public void LoadHeld()
        {
            if (loaded) return;
            loaded = true;
            var t = Load();
            var s = string.IsNullOrEmpty(t) ? null : LightsState.From(Json.Parse(t));
            if (s != null) Held = s;
        }

        void Keep(LightsState s)
        {
            Held = s;
            Save(Json.Write(s.Body()));
        }

        // ---- the messages ----

        /// A member's session is up: tell it what we hold, and set the clocks.
        public void PeerUp(string peer)
        {
            if (!Allowed()) return;
            LoadHeld();
            if (Held.N == 0 && HasLights())          // the first member to come up: our own lights become the group's
            {
                var s = Read().Copy(); s.N = 1; s.By = Me(); s.Seed = NewSeed(); s.T0 = Clock();
                Keep(s);
            }
            if (Held.N > 0) Send?.Invoke(Held.Body(), peer);
            if (!pingsDue.TryGetValue(peer, out var due) || due == 0) { Ping(peer); pingsDue[peer] = 2; }   // three pings, about a second apart
        }

        public void Receive(string peer, Dictionary<string, object> b)
        {
            if (!Allowed() || b == null) return;
            LoadHeld();
            var k = b.TryGetValue("k", out var kv) ? kv as string : null;
            if (k == "state")
            {
                var s = LightsState.From(b);
                if (s == null) return;
                if (s.NewerThan(Held))
                {
                    Keep(s);
                    if (!Read().Same(s)) Write(s);
                    OnApplied?.Invoke();
                }
                else if (Held.N > 0 && Held.NewerThan(s)) Send?.Invoke(Held.Body(), peer);    // it has an older one: ours
            }
            else if (k == "ping")
            {
                var a = Long(b, "a");
                if (a != null) Send?.Invoke(new Dictionary<string, object> { ["k"] = "pong", ["a"] = a.Value, ["b"] = Clock() }, peer);
            }
            else if (k == "pong")
            {
                long? a = Long(b, "a"), t = Long(b, "b");
                if (a == null || t == null) return;
                long now = Clock(), rtt = now - a.Value;
                if (rtt < 0 || rtt >= 10000) return;
                if (!samples.TryGetValue(peer, out var l)) samples[peer] = l = new List<long[]>();
                l.Add(new[] { rtt, t.Value - (a.Value + now) / 2 });
                if (l.Count > 6) l.RemoveAt(0);
            }
            // anything else is a newer machine's message: ignored
        }

        void Ping(string peer) => Send?.Invoke(new Dictionary<string, object> { ["k"] = "ping", ["a"] = Clock() }, peer);

        /// Once a second: the pings still due, one to everybody every five minutes, and any change made here.
        public void Tick()
        {
            if (!Allowed() || !Linked()) return;
            foreach (var p in pingsDue.Keys.ToList()) if (pingsDue[p] > 0) { Ping(p); pingsDue[p]--; }
            var now = Clock();
            if (now - pingedAllAt > 300000) { pingedAllAt = now; Ping(null); }
            Check();
        }

        /// The lights' settings changed here (not by an incoming state): a new state, sent to everybody.
        public void Check()
        {
            if (!Allowed() || Held.N == 0) return;
            var cur = Read();
            if (cur.Same(Held)) return;
            var s = cur.Copy(); s.N = Held.N + 1; s.By = Me(); s.Seed = NewSeed(); s.T0 = Clock();
            Keep(s);
            Send?.Invoke(s.Body(), null);
        }

        // ---- the clock and the string ----

        /// How far a member's clock is ahead of ours, from the exchange with the smallest round trip of the last few.
        public long Offset(string peer)
        {
            if (peer == Me()) return 0;
            return samples.TryGetValue(peer, out var l) && l.Count > 0 ? l.OrderBy(x => x[0]).First()[1] : 0;
        }

        /// Now on the clock of the machine that made the held state.
        public long GroupNow => Clock() + Offset(Held.By);

        /// Fills the string from the shared one (bulb i shows shared bulb i mod 96). False when not in step with anybody.
        public bool Fill(Led[] leds)
        {
            if (!Active) return false;
            str.Advance(Held, GroupNow);
            var src = str.Engine.Leds;
            if (src.Length == 0) return false;
            for (var i = 0; i < leds.Length; i++) leds[i] = src[i % src.Length];
            return true;
        }

        /// The shared string's bulbs now (for the self-test).
        public long SharedChecksum() { str.Advance(Held, GroupNow); return str.Engine.Checksum; }

        static long NewSeed() { lock (Rng) return Math.Max(1, ((long)Rng.Next(1 << 24) << 24) | (long)Rng.Next(1 << 24)); }

        internal static long? Long(Dictionary<string, object> d, string k)
        {
            if (d == null || !d.TryGetValue(k, out var v) || v == null || v is bool || v is string) return null;
            try { return Convert.ToInt64(v, CultureInfo.InvariantCulture); } catch { return null; }
        }

        internal static double? Dbl(Dictionary<string, object> d, string k)
        {
            if (d == null || !d.TryGetValue(k, out var v) || v == null || v is bool || v is string) return null;
            // the JSON reader gives "0.37" as a decimal: read its digits as a double, so every platform gets the same number
            if (v is decimal m) return double.TryParse(m.ToString(CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture, out var x) ? x : (double?)null;
            try { return Convert.ToDouble(v, CultureInfo.InvariantCulture); } catch { return null; }
        }

        static LightsState FromPrefs() => new LightsState
        {
            On = LightPrefs.On, Pattern = (int)LightPrefs.Pattern, Palette = (int)LightPrefs.Palette,
            Speed = Math.Max(0.1, Math.Min(1, LightPrefs.Speed / 100)), Intensity = Math.Max(0.1, Math.Min(1, LightPrefs.Intensity / 100)),
        };

        /// Each setting written notifies the app, which re-applies the lights and redraws the switch; only what differs is written.
        static void ToPrefs(LightsState s)
        {
            if (LightPrefs.On != s.On) LightPrefs.On = s.On;
            if ((int)LightPrefs.Pattern != s.Pattern) LightPrefs.Pattern = (LightPattern)Math.Max(0, Math.Min(8, s.Pattern));
            if ((int)LightPrefs.Palette != s.Palette) LightPrefs.Palette = (LightPalette)Math.Max(0, Math.Min(11, s.Palette));
            if (Math.Abs(LightPrefs.Speed - s.Speed * 100) > 0.01) LightPrefs.Speed = s.Speed * 100;
            if (Math.Abs(LightPrefs.Intensity - s.Intensity * 100) > 0.01) LightPrefs.Intensity = s.Intensity * 100;
        }
    }
}
