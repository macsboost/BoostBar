using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;

namespace BoostBar
{
    // Holiday lights: the settings, the pattern engine, the gauge driver and the stream parser. A port of the Mac's
    // Lights.swift, line for line where it matters, so a seeded pattern run gives the same numbers on both.
    //
    // The patterns come from the Santa picks page on macsboost.com (santa/index.html), written for that page after the
    // effects in Dave Plummer's NightDriverStrip (Dave's Garage); none of his code is used.

    struct LRGB : IEquatable<LRGB>
    {
        public double R, G, B;       // 0...255
        public LRGB(double r, double g, double b) { R = r; G = g; B = b; }
        public static LRGB Hsv(double h, double s, double v)
        {
            double F(double n) { var k = (n + h * 6) % 6; return v - v * s * Math.Max(0, Math.Min(Math.Min(k, 4 - k), 1)); }
            return new LRGB(F(5) * 255, F(3) * 255, F(1) * 255);
        }
        /// An RGBW bulb: the part all three channels share is shown by a warm-white emitter instead.
        public LRGB Rgbw { get { var w = Math.Min(R, Math.Min(G, B)); return new LRGB(R, G - w + w * 0.77, B - w + w * 0.43); } }
        public bool Equals(LRGB o) => R == o.R && G == o.G && B == o.B;
    }

    enum LightPattern { Cycle, Twinkle, Chase, Meteor, Scroll, Stars, Flicker, Alternate, Steady }
    enum LightPalette { Classic, RedGreen, Candy, Warm, Icy, BlueSilver, MacsBoost, Rainbow, Red, Green, Blue, Cool }
    enum BulbType { C9, C7, Mini, Led, Globe, Icicle, Strip }
    enum LightSource { Pattern, Stream, Gauge, Dmx }
    enum GaugeMode { Bargraph, Vu, Intensity, Speed, Colour }

    static class LightNames
    {
        public static readonly string[] Patterns = { "Show (cycles through them all)", "Twinkle", "Marquee chase", "Meteors", "Color scroll", "Color stars", "Candle flicker", "Old-school blink", "Steady on" };
        public static readonly string[] PatternKeys = { "cycle", "twinkle", "chase", "meteor", "scroll", "stars", "flicker", "alternate", "steady" };
        public static readonly string[] Palettes = { "Classic C9 bulbs", "Red & green", "Candy cane", "Warm white", "Icy blue", "Blue & silver", "MacsBoost green", "Rainbow (RGB)", "Red", "Green", "Blue", "Cool white" };
        public static readonly string[] Bulbs = { "C9 (big outdoor bulbs)", "C7 (candle bulbs)", "Mini lights", "5 mm LEDs", "G40 globes", "Icicle lights", "LED strip" };
        public static readonly string[] Sources = { "A pattern", "A light stream over the network (Plummer-compatible)", "A gauge", "DMX over IP (Art-Net and sACN)" };
        public static readonly string[] GaugeModes = { "Bargraph along the string", "VU meter from the middle", "The pattern's intensity", "The pattern's speed", "Colour, cold blue to hot red" };

        /// null is the rainbow: a hue per bulb, drifting.
        public static LRGB[] Colors(LightPalette p)
        {
            switch (p)
            {
                case LightPalette.Classic: return new[] { new LRGB(255, 36, 36), new LRGB(40, 210, 70), new LRGB(40, 110, 255), new LRGB(255, 140, 20), new LRGB(255, 214, 40) };
                case LightPalette.RedGreen: return new[] { new LRGB(255, 30, 40), new LRGB(30, 220, 70) };
                case LightPalette.Candy: return new[] { new LRGB(255, 28, 40), new LRGB(255, 255, 255) };
                case LightPalette.Warm: return new[] { new LRGB(255, 196, 110) };
                case LightPalette.Icy: return new[] { new LRGB(150, 220, 255), new LRGB(60, 140, 255), new LRGB(230, 245, 255) };
                case LightPalette.BlueSilver: return new[] { new LRGB(40, 90, 255), new LRGB(215, 225, 240) };
                case LightPalette.MacsBoost: return new[] { new LRGB(116, 251, 76), new LRGB(86, 190, 55), new LRGB(230, 255, 220) };
                case LightPalette.Rainbow: return null;
                case LightPalette.Red: return new[] { new LRGB(255, 30, 36) };
                case LightPalette.Green: return new[] { new LRGB(30, 220, 70) };
                case LightPalette.Blue: return new[] { new LRGB(40, 100, 255) };
                default: return new[] { new LRGB(225, 238, 255) };
            }
        }
    }

    /// The lights' settings (in the registry with the rest of BoostBar's; any change re-applies them).
    static class LightPrefs
    {
        static int Clamp(int v, int n) => v < 0 || v >= n ? 0 : v;
        /// Until the user chooses, they are up in December (if DecemberAuto) and down the rest of the year.
        public static bool Enabled { get => Prefs.GetBool("lights.enabled", DecemberAuto && DateTime.Now.Month == 12); set => Prefs.SetBool("lights.enabled", value); }
        public static bool On { get => Prefs.GetBool("lights.on", true); set => Prefs.SetBool("lights.on", value); }
        /// 0 = a toggle lever, 1 = a decorator rocker.
        public static int SwitchStyle { get => Prefs.GetInt("lights.switchStyle", 0); set => Prefs.SetInt("lights.switchStyle", value); }
        /// 0 = the switch turns the lights on and off, 1 = it hangs them and takes them down.
        public static int SwitchMode { get => Prefs.GetInt("lights.switchMode", 1); set => Prefs.SetInt("lights.switchMode", value); }
        public static BulbType Type { get => (BulbType)Clamp(Prefs.GetInt("lights.type", 0), 7); set => Prefs.SetInt("lights.type", (int)value); }
        public static bool Retro { get => Prefs.GetBool("lights.retro", false); set => Prefs.SetBool("lights.retro", value); }
        public static LightPattern Pattern { get => (LightPattern)Clamp(Prefs.GetInt("lights.pattern", 0), 9); set => Prefs.SetInt("lights.pattern", (int)value); }
        public static LightPalette Palette { get => (LightPalette)Clamp(Prefs.GetInt("lights.palette", 0), 12); set => Prefs.SetInt("lights.palette", (int)value); }
        public static double Intensity { get => Prefs.GetDouble("lights.intensity", 70); set => Prefs.SetDouble("lights.intensity", value); }
        public static double Speed { get => Prefs.GetDouble("lights.speed", 50); set => Prefs.SetDouble("lights.speed", value); }
        /// How solid the glass is, 0...100 (lower lets the desktop show through the bulbs).
        public static double Glass { get => Prefs.GetDouble("lights.glass", 85); set => Prefs.SetDouble("lights.glass", value); }
        public static double Glow { get => Prefs.GetDouble("lights.glow", 70); set => Prefs.SetDouble("lights.glow", value); }
        public static bool Rgbw { get => Prefs.GetBool("lights.rgbw", false); set => Prefs.SetBool("lights.rgbw", value); }
        /// The string along the screen's own edge: 0 = none, 1 = along the top, 2 = all the way round.
        public static int Edge
        {
            get { var v = Prefs.GetInt("lights.edge", -1); return v >= 0 ? Math.Min(2, v) : new[] { 1, 2, 0 }[Clamp(Prefs.GetInt("lights.placement", Prefs.GetBool("lights.perimeter", false) ? 1 : 0), 3)]; }
            set => Prefs.SetInt("lights.edge", value);
        }
        /// A string along the top of each app window as well (on its own, or with the screen's).
        public static bool OnWindows { get => Prefs.GetBool("lights.onWindows", true); set => Prefs.SetBool("lights.onWindows", value); }
        /// Snow has its own switch (Settings and the menu) instead of following the light switch.
        public static bool SnowOwnSwitch { get => Prefs.GetBool("lights.snowOwnSwitch", false); set => Prefs.SetBool("lights.snowOwnSwitch", value); }
        /// Snow's own switch, used when SnowOwnSwitch is on.
        public static bool SnowOn { get => Prefs.GetBool("lights.snowOn", true); set => Prefs.SetBool("lights.snowOn", value); }
        /// Whether snow may fall: with its own switch, that switch alone (lights or not); otherwise the lights have to
        /// be up and switched on, so the light switch turns the snow off too.
        public static bool SnowActive => SnowOn && (SnowOwnSwitch || (Enabled && On));
        /// Keep the lights in step with the other machines of the ClipBridge group (LightsSync.cs). Read ten times a
        /// second, so a change takes effect at once.
        public static bool Sync { get => Prefs.GetBool("lights.sync", true); set => Prefs.SetBool("lights.sync", value); }
        /// Once per install: strings along the top of each app window became the default in 1.3.163, so they come on
        /// once for everyone (even where they had been turned off). After that the user's choice stands.
        /// Also once per install, the first time BoostBar runs in a December: light snow, switched on. After that the
        /// snow settings are the user's and nothing changes them again.
        public static void Migrate()
        {
            if (!Prefs.GetBool("lights.onWindowsDefaulted", false))
            {
                Prefs.SetBool("lights.onWindows", true);
                Prefs.SetBool("lights.onWindowsDefaulted", true);
            }
            // snow piling up became the default in 1.3.164: on once for everyone, then the user's choice stands
            if (!Prefs.GetBool("lights.snowPilesDefaulted", false))
            {
                Prefs.SetBool("lights.snowPiles", true);
                Prefs.SetBool("lights.snowPilesDefaulted", true);
            }
            // 1.3.165: the Snow tick is snow's off, so the amount list has no Off; an amount of Off becomes Snow unticked
            if (!Prefs.GetBool("lights.snowOffMoved", false))
            {
                if (Prefs.Has("lights.snow") && Prefs.GetInt("lights.snow", 1) == 0) { Prefs.SetBool("lights.snowOn", false); Prefs.SetInt("lights.snow", 1); }
                Prefs.SetBool("lights.snowOffMoved", true);
            }
            if (!Prefs.GetBool("lights.decemberSnowSet", false) && DateTime.Now.Month == 12)
            {
                Prefs.SetInt("lights.snow", 1);
                Prefs.SetBool("lights.snowOn", true);
                Prefs.SetBool("lights.decemberSnowSet", true);
            }
        }
        /// The screen-edge choice the way the scene takes it: 0 = top, 1 = all round, 2 = no edge string.
        public static int Placement => new[] { 2, 0, 1 }[Clamp(Edge, 3)];
        /// In December the lights go up without being asked (until the user says otherwise).
        public static bool DecemberAuto { get => Prefs.GetBool("lights.decemberAuto", true); set => Prefs.SetBool("lights.decemberAuto", value); }
        /// How see-through the whole string is, 0 (solid) to 90.
        public static double Transparency { get => Prefs.GetDouble("lights.transparency", 0); set => Prefs.SetDouble("lights.transparency", value); }
        /// No wire or sockets: just the bulbs, poking in flush from the edge.
        public static bool Flush { get => Prefs.GetBool("lights.flush", false); set => Prefs.SetBool("lights.flush", value); }
        /// The strings the user hung themselves: "display,x0,y0,x1,y1" (fractions of that display), separated by ";".
        public static List<LightString> Strings
        {
            get => Prefs.GetString("lights.strings", "").Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries).Select(LightString.Parse).Where(x => x != null).Select(x => x.Value).ToList();
            set => Prefs.SetString("lights.strings", string.Join(";", value.Select(x => x.Text)));
        }
        public static double Size { get => Prefs.GetDouble("lights.size", 100); set => Prefs.SetDouble("lights.size", value); }
        public static double Spacing { get => Prefs.GetDouble("lights.spacing", 100); set => Prefs.SetDouble("lights.spacing", value); }
        public static double Swag { get => Prefs.GetDouble("lights.swag", 14); set => Prefs.SetDouble("lights.swag", value); }
        /// Filament glow: how long a bulb's afterglow lasts when it goes off, 0 to 1 second (0: bulbs switch at once).
        public static double Filament { get => Math.Max(0, Math.Min(1, Prefs.GetDouble("lights.filament", 0.25))); set => Prefs.SetDouble("lights.filament", value); }
        public static bool AllDisplays { get => Prefs.GetBool("lights.allDisplays", true); set => Prefs.SetBool("lights.allDisplays", value); }
        public static bool HideFromCapture { get => Prefs.GetBool("lights.hideFromCapture", false); set => Prefs.SetBool("lights.hideFromCapture", value); }
        public static bool OverFullScreen { get => Prefs.GetBool("lights.overFullScreen", false); set => Prefs.SetBool("lights.overFullScreen", value); }
        public static LightSource Source { get => (LightSource)Clamp(Prefs.GetInt("lights.source", 0), 4); set => Prefs.SetInt("lights.source", (int)value); }
        public static GaugeMode GaugeMode { get => (GaugeMode)Clamp(Prefs.GetInt("lights.gaugeMode", 0), 5); set => Prefs.SetInt("lights.gaugeMode", (int)value); }
        /// -1 = whatever the boost gauge reads; otherwise a BoostMetric value.
        public static int GaugeMetric { get => Prefs.GetInt("lights.gaugeMetric", -1); set => Prefs.SetInt("lights.gaugeMetric", value); }
        public static int StreamPort { get => Prefs.GetInt("lights.streamPort", 49152); set => Prefs.SetInt("lights.streamPort", value); }
        public static bool StreamLAN { get => Prefs.GetBool("lights.streamLAN", false); set => Prefs.SetBool("lights.streamLAN", value); }
        /// The byte order of the numbers in a frame's header. Little-endian is what the ESP32 strips and their senders use.
        public static bool StreamBigEndian { get => Prefs.GetBool("lights.streamBigEndian", false); set => Prefs.SetBool("lights.streamBigEndian", value); }
        public static bool StreamStretch { get => Prefs.GetBool("lights.streamStretch", false); set => Prefs.SetBool("lights.streamStretch", value); }
        /// The DMX universe the first bulb is in; -1 = the lowest one heard.
        public static int DmxUniverse { get => Prefs.GetInt("lights.dmxUniverse", -1); set => Prefs.SetInt("lights.dmxUniverse", value); }
        /// Four DMX channels a bulb (red, green, blue, white) instead of three.
        public static bool DmxRgbw { get => Prefs.GetBool("lights.dmxRgbw", false); set => Prefs.SetBool("lights.dmxRgbw", value); }
        /// The snow the weather calls for, 0 (none) to 3 (heavy): by how fast it is coming down (water equivalent),
        /// medium when the report gives no rate, and light for sleet.
        public static int SnowFor(bool snowing, bool sleet, double? rateMMH)
        {
            if (sleet) return 1;
            if (!snowing) return 0;
            if (rateMMH == null || rateMMH.Value <= 0) return 2;
            return rateMMH.Value >= 2.5 ? 3 : (rateMMH.Value >= 0.5 ? 2 : 1);
        }
        /// Also send the bulbs' colours to the computer's RGB hardware through OpenRGB's SDK server.
        public static bool OpenRGB { get => Prefs.GetBool("lights.openRGB", false); set => Prefs.SetBool("lights.openRGB", value); }
        /// Where OpenRGB's SDK server is: "host:port".
        public static string OpenRGBAddress { get => Prefs.GetString("lights.openRGBAddress", "127.0.0.1:6742"); set => Prefs.SetString("lights.openRGBAddress", value); }
        /// 0 = off, 1 = light, 2 = medium, 3 = heavy, 4 = whatever the weather is doing.
        /// Untouched, Light in December and Use the weather otherwise; the first December writes Light once (see Migrate).
        public static int Snow { get => Prefs.GetInt("lights.snow", DateTime.Now.Month == 12 ? 1 : 4); set => Prefs.SetInt("lights.snow", value); }
        /// The weather's wind blows the falling snow (when the weather gauge is on).
        public static bool SnowWind { get => Prefs.GetBool("lights.snowWind", true); set => Prefs.SetBool("lights.snowWind", value); }
        /// How fast the snow drifts sideways, in points a second, for a wind of `speedMS` metres a second blowing from
        /// `fromDeg` (compass degrees), with north at the top of the screen: a west wind carries it right. Only the
        /// east-west part of the wind shows, and it is capped so the snow still falls.
        public static double SnowDrift(double speedMS, double fromDeg) => Math.Max(-120, Math.Min(120, -Math.Sin(fromDeg * Math.PI / 180) * speedMS * 12));
        /// The screen-edge string hangs in front of everything. Off: it sits at the bottom of the window stack, so
        /// every window covers it.
        public static bool Foreground { get => Prefs.GetBool("lights.foreground", true); set => Prefs.SetBool("lights.foreground", value); }
        /// Where the screen-edge string hangs: 0 = foreground (over everything), 1 = mid, 2 = background. On Windows
        /// mid and background are the same place: the bottom of the window stack, behind every app window.
        public static int Layer { get => Math.Max(0, Math.Min(2, Prefs.GetInt("lights.layer", Foreground ? 0 : 2))); set => Prefs.SetInt("lights.layer", value); }
        /// The bulbs swing: each is a little pendulum that windows being dragged and the pointer push.
        public static bool Physics { get => Prefs.GetBool("lights.physics", true); set => Prefs.SetBool("lights.physics", value); }
        /// Icicle lights drip: every moving pattern runs down all the drops, instead of along the string drop by drop.
        public static bool Drip { get => Prefs.GetBool("lights.drip", true); set => Prefs.SetBool("lights.drip", value); }
        /// How fast icicle lights drip: 0 = off, 1 = low, 2 = medium, 3 = high. (Before this there was only the Drip
        /// tick box: ticked counts as medium, unticked as off.)
        public static int DripSpeed { get => Math.Max(0, Math.Min(3, Prefs.GetInt("lights.dripSpeed", Drip ? 2 : 0))); set => Prefs.SetInt("lights.dripSpeed", value); }
        /// The delay from one icicle bulb to the next, in seconds, for a drip speed (0 = no drip).
        public static double DripDelay(int speed) => new[] { 0, 0.2, 0.12, 0.06 }[Math.Max(0, Math.Min(3, speed))];
        public static bool SnowWisps { get => Prefs.GetBool("lights.snowWisps", true); set => Prefs.SetBool("lights.snowWisps", value); }
        public static bool SnowPiles { get => Prefs.GetBool("lights.snowPiles", true); set => Prefs.SetBool("lights.snowPiles", value); }
    }

    /// A string of lights the user hung: two ends, as fractions of a display's width and height.
    struct LightString
    {
        public int Display; public double X0, Y0, X1, Y1;
        static readonly System.Globalization.CultureInfo C = System.Globalization.CultureInfo.InvariantCulture;
        public static LightString? Parse(string text)
        {
            var p = text.Split(',');
            if (p.Length != 5) return null;
            var v = new double[5];
            for (var i = 0; i < 5; i++) if (!double.TryParse(p[i], System.Globalization.NumberStyles.Float, C, out v[i])) return null;
            return new LightString { Display = (int)v[0], X0 = v[1], Y0 = v[2], X1 = v[3], Y1 = v[4] };
        }
        public string Text => string.Format(C, "{0},{1:0.0000},{2:0.0000},{3:0.0000},{4:0.0000}", Display, X0, Y0, X1, Y1);
    }

    /// A small seeded generator (xorshift64), the same on the Mac and on Windows.
    struct LRand
    {
        public ulong S;
        public LRand(ulong s) { S = s; }
        public double Next()
        {
            unchecked { S ^= S << 13; S ^= S >> 7; S ^= S << 17; }
            return (double)(S >> 11) / 9007199254740992.0;
        }
    }

    struct Led { public LRGB C; public double B, D; public LRGB K; }

    sealed class LightEngine
    {
        public Led[] Leds = new Led[0];
        LightPattern pattern = LightPattern.Cycle;
        public LightPattern Pattern { get => pattern; set { if (value != pattern) { pattern = value; Restart(); } } }
        public LightPalette Palette = LightPalette.Classic;
        public double Intensity = 0.7, Speed = 0.5;
        public double T;
        LightPattern? cur; double curAt;
        double[] meteorP = new double[0];
        LRand rng;
        public static readonly LightPattern[] Order = { LightPattern.Twinkle, LightPattern.Chase, LightPattern.Meteor, LightPattern.Scroll, LightPattern.Stars, LightPattern.Alternate, LightPattern.Flicker };
        public const double ShowSeconds = 18;

        public LightEngine(ulong seed = 0x9E3779B97F4A7C15UL) { rng = new LRand(seed); }
        public int Count => Leds.Length;
        /// Which way the pattern on the bulbs now travels along the string: -1 towards the first bulb (the marquee
        /// chase and the colour scroll), +1 away from it (the meteors, and the rest, which don't travel).
        public int Travel => Showing == LightPattern.Chase || Showing == LightPattern.Scroll ? -1 : 1;
        public LightPattern Showing => pattern == LightPattern.Cycle ? (cur ?? LightPattern.Twinkle) : pattern;

        public void Resize(int n)
        {
            if (n == Leds.Length) return;
            var old = Leds.Length;
            Array.Resize(ref Leds, n);
            for (var i = old; i < n; i++) { Leds[i].C = ColorAt(i); Leds[i].K = new LRGB(255, 255, 255); }
            meteorP = new double[0];
        }

        public void Restart() { cur = null; for (var i = 0; i < Leds.Length; i++) { Leds[i].D = 0; Leds[i].B = 0; } }

        public LRGB ColorAt(int i)
        {
            var p = LightNames.Colors(Palette);
            if (p != null) return p[((i % p.Length) + p.Length) % p.Length];
            return LRGB.Hsv((i / 14.0 + T * 0.05) % 1, 1, 1);
        }

        double R() => rng.Next();

        public void Step(double dt)
        {
            T += dt;
            var pat = pattern;
            if (pat == LightPattern.Cycle)
            {
                if (cur == null || T - curAt > ShowSeconds)
                {
                    var i = cur == null ? -1 : Array.IndexOf(Order, cur.Value);
                    cur = Order[(i + 1) % Order.Length]; curAt = T;
                }
                pat = cur ?? LightPattern.Twinkle;
            }
            int n = Leds.Length; double sp = Speed, inten = Intensity;
            if (n == 0) return;
            var hasPalette = LightNames.Colors(Palette) != null;
            switch (pat)
            {
                case LightPattern.Cycle:
                case LightPattern.Steady:
                    for (var i = 0; i < n; i++) { Leds[i].C = ColorAt(i); Leds[i].B = 1; }
                    break;
                case LightPattern.Alternate:
                    {
                        var ph = (int)Math.Floor(T * (0.6 + 2.4 * sp)) & 1;
                        for (var i = 0; i < n; i++) { Leds[i].C = ColorAt(i); Leds[i].B = (i & 1) == ph ? 1 : 0.06; }
                        break;
                    }
                case LightPattern.Chase:        // theater marquee: every third bulb lit, marching along
                    {
                        var off = (int)Math.Floor(T * (2 + 12 * sp));
                        for (var i = 0; i < n; i++) { Leds[i].C = ColorAt((i + off) / 3); Leds[i].B = (i + off) % 3 == 0 ? 1 : 0.08; }
                        break;
                    }
                case LightPattern.Scroll:       // the palette marching round the strand, in blocks of the same colour
                    {
                        var off = T * (1 + 9 * sp);
                        for (var i = 0; i < n; i++)
                        {
                            Leds[i].C = hasPalette ? ColorAt((int)Math.Floor((i + off) / 2)) : LRGB.Hsv(((i + off) / 24) % 1, 1, 1);
                            Leds[i].B = 1;
                        }
                        break;
                    }
                case LightPattern.Twinkle:      // bulbs come on in a colour, hold, then fade out
                    {
                        double want = n * (0.18 + 0.32 * inten), rate = 0.6 + 2.4 * sp, lit = 0;
                        for (var i = 0; i < n; i++) if (Leds[i].D > 0) lit += 1;
                        for (var i = 0; i < n; i++)
                        {
                            if (Leds[i].D > 0)
                            {
                                Leds[i].D -= dt * rate * 0.5; Leds[i].B = Math.Min(1, Leds[i].D * 2.2);
                                if (Leds[i].D <= 0) { Leds[i].D = 0; Leds[i].B = 0; }
                            }
                            else if (lit < want && R() < dt * rate * 0.9) { Leds[i].D = 1; Leds[i].B = 1; Leds[i].C = ColorAt((int)Math.Floor(R() * 7)); lit += 1; }
                            else { Leds[i].B = 0; Leds[i].C = ColorAt(i); }
                        }
                        break;
                    }
                case LightPattern.Stars:        // pops of white that settle into a colour and fade
                    {
                        var rate = 0.6 + 2.6 * sp;
                        for (var i = 0; i < n; i++)
                        {
                            if (Leds[i].D > 0)
                            {
                                Leds[i].D -= dt * rate * 0.6;
                                var age = 1 - Leds[i].D;
                                Leds[i].C = age < 0.12 ? new LRGB(255, 255, 255) : Leds[i].K;
                                Leds[i].B = Math.Max(0, Leds[i].D);
                            }
                            else if (R() < dt * rate * (0.03 + 0.06 * inten)) { Leds[i].D = 1; Leds[i].K = ColorAt((int)Math.Floor(R() * 7)); }
                            else { Leds[i].B = 0; Leds[i].C = ColorAt(i); }
                        }
                        break;
                    }
                case LightPattern.Flicker:      // candles: warm, uneven, never quite out
                    for (var i = 0; i < n; i++)
                    {
                        double fi = i;
                        Leds[i].C = hasPalette && Palette != LightPalette.Classic ? ColorAt(i) : new LRGB(255, 160 + 40 * Math.Sin(fi), 70);
                        var nz = Math.Sin(T * (3 + 9 * sp) + fi * 1.7) * 0.5 + Math.Sin(T * (5 + 13 * sp) + fi * 4.1) * 0.3 + (R() - 0.5) * 0.25;
                        Leds[i].B = Math.Max(0.25, Math.Min(1, 0.72 + 0.3 * nz));
                    }
                    break;
                case LightPattern.Meteor:       // a few meteors circling the strand, their tails breaking up as they fade
                    {
                        if (meteorP.Length != 3) meteorP = new[] { 0.0, n / 3.0, 2.0 * n / 3.0 };
                        var fade = Math.Pow(0.08, dt * (0.8 + 2 * sp));
                        for (var i = 0; i < n; i++) if (R() < 0.6) Leds[i].B *= fade;
                        for (var m = 0; m < 3; m++)
                        {
                            meteorP[m] = (meteorP[m] + dt * (6 + 40 * sp)) % n;
                            for (var k = 0; k < 2; k++)
                            {
                                var i = (((int)Math.Floor(meteorP[m]) - k) % n + n) % n;
                                Leds[i].C = ColorAt(m); Leds[i].B = 1;
                            }
                        }
                        break;
                    }
            }
        }

        static long Rnd(double v) => (long)Math.Round(v, MidpointRounding.AwayFromZero);

        /// A number that changes when any bulb does (for comparing a run between the Mac and Windows).
        public long Checksum
        {
            get
            {
                long s = 0;
                for (var i = 0; i < Leds.Length; i++)
                {
                    var l = Leds[i];
                    s = (s * 31 + Rnd(l.B * 100) + Rnd(l.C.R) * 3 + Rnd(l.C.G) * 5 + Rnd(l.C.B) * 7 + i) % 1000000007L;
                }
                return s;
            }
        }
    }

    /// A meter's reading (0...1) shown on the string.
    sealed class GaugeDriver
    {
        public double Level, Peak; double peakAge;

        /// Fast up (about 100 ms), slower down (about 400 ms); the peak bulb hangs for a moment and then sinks.
        public void Feed(double v, double dt)
        {
            var x = Math.Max(0, Math.Min(1, v));
            var k = 1 - Math.Exp(-dt / (x > Level ? 0.1 : 0.4));
            Level += (x - Level) * k;
            if (Level >= Peak) { Peak = Level; peakAge = 0; }
            else { peakAge += dt; if (peakAge > 1.2) Peak = Math.Max(Level, Peak - dt * 0.5); }
        }

        public static LRGB Heat(double x) => LRGB.Hsv((1 - Math.Max(0, Math.Min(1, x))) * 0.62, 1, 1);
        public static LRGB BarColor(double f) => f < 0.6 ? new LRGB(40, 210, 70) : (f < 0.85 ? new LRGB(255, 214, 40) : new LRGB(255, 36, 36));

        public void Fill(Led[] leds, GaugeMode mode)
        {
            var n = leds.Length;
            if (n == 0) return;
            switch (mode)
            {
                case GaugeMode.Bargraph:
                    {
                        double lit = Level * n; var pk = Math.Min(n - 1, (int)(Peak * n));
                        for (var i = 0; i < n; i++)
                        {
                            leds[i].C = BarColor((double)i / Math.Max(1, n - 1));
                            leds[i].B = i < lit ? 1 : (i < lit + 1 ? Math.Max(0.05, lit - Math.Floor(lit)) : 0.05);
                            if (i == pk && Peak > Level + 0.02) { leds[i].C = new LRGB(255, 255, 255); leds[i].B = 1; }
                        }
                        break;
                    }
                case GaugeMode.Vu:
                    {
                        var half = n / 2.0;
                        for (var i = 0; i < n; i++)
                        {
                            var dist = Math.Abs(i + 0.5 - half) / half;
                            leds[i].C = BarColor(dist); leds[i].B = dist <= Level ? 1 : 0.05;
                        }
                        break;
                    }
                case GaugeMode.Colour:
                    {
                        var c = Heat(Level);
                        for (var i = 0; i < n; i++) { leds[i].C = c; leds[i].B = 0.35 + 0.65 * Level; }
                        break;
                    }
            }
        }
    }

    // ---- OpenRGB

    /// The part of the OpenRGB SDK's network protocol the lights use, as a client (see OpenRGB's OpenRGBSDK.md): every
    /// packet is "ORGB", the device index, the packet ID and the data size (each four bytes, low byte first), then the
    /// data. BoostBar asks for protocol version 0, the plainest form of a device's description, and reads only its name
    /// and how many LEDs it has.
    static class OpenRGBProto
    {
        public const uint RequestCount = 0, RequestData = 1, SetName = 50, ListUpdated = 100, UpdateLEDs = 1050, SetCustomMode = 1100;
        public sealed class Device { public string Name; public int Leds; }

        public static byte[] Le(uint v, int n = 4) => Enumerable.Range(0, n).Select(i => (byte)(v >> (8 * i))).ToArray();
        public static byte[] Packet(int device, uint id, byte[] data = null)
        {
            data = data ?? new byte[0];
            return new byte[] { 79, 82, 71, 66 }.Concat(Le((uint)device)).Concat(Le(id)).Concat(Le((uint)data.Length)).Concat(data).ToArray();
        }

        /// UpdateLEDs data: its own size, the number of colours, then red, green, blue and a spare byte for each.
        public static byte[] LedData(byte[] rgb)
        {
            var n = rgb.Length / 3;
            var o = new List<byte>(Le((uint)(4 + 2 + 4 * n))); o.AddRange(Le((uint)n, 2));
            for (var i = 0; i < n; i++) { o.Add(rgb[3 * i]); o.Add(rgb[3 * i + 1]); o.Add(rgb[3 * i + 2]); o.Add(0); }
            return o.ToArray();
        }

        /// A device's description (protocol 0) down to what the lights need. null if it doesn't read as one.
        public static Device ParseController(byte[] d)
        {
            var at = 0;
            int U16() { if (at + 2 > d.Length) return -1; at += 2; return d[at - 2] | d[at - 1] << 8; }
            bool Skip(int n) { if (n < 0 || at + n > d.Length) return false; at += n; return true; }
            string Str() { var n = U16(); if (n < 0 || at + n > d.Length) return null; var s = System.Text.Encoding.UTF8.GetString(d, at, Math.Max(0, n - 1)); at += n; return s; }
            if (!Skip(8)) return null;
            var name = Str();
            if (name == null || Str() == null || Str() == null || Str() == null || Str() == null) return null;
            var modes = U16();
            if (modes < 0 || !Skip(4)) return null;
            for (var i = 0; i < modes; i++) { if (Str() == null || !Skip(36)) return null; var n = U16(); if (n < 0 || !Skip(4 * n)) return null; }
            var zones = U16();
            if (zones < 0) return null;
            for (var i = 0; i < zones; i++) { if (Str() == null || !Skip(16)) return null; var m = U16(); if (m < 0 || !Skip(m)) return null; }
            var leds = U16();
            if (leds < 0) return null;
            for (var i = 0; i < leds; i++) if (Str() == null || !Skip(4)) return null;
            var colors = U16();
            return colors < 0 || at + 4 * colors > d.Length ? null : new Device { Name = name, Leds = colors };
        }

        /// A made-up device's description, for the self-test.
        public static byte[] SampleController(string name, int leds)
        {
            IEnumerable<byte> S(string t) => Le((uint)(t.Length + 1), 2).Concat(System.Text.Encoding.UTF8.GetBytes(t)).Concat(new byte[] { 0 });
            var o = new List<byte>();
            o.AddRange(Le(0)); o.AddRange(Le(0)); o.AddRange(S(name)); o.AddRange(S("A test device")); o.AddRange(S("1.0")); o.AddRange(S("123")); o.AddRange(S("HID: test"));
            o.AddRange(Le(1, 2)); o.AddRange(Le(0)); o.AddRange(S("Direct")); o.AddRange(new byte[36]); o.AddRange(Le(0, 2));
            o.AddRange(Le(1, 2)); o.AddRange(S("Strip")); o.AddRange(new byte[16]); o.AddRange(Le(0, 2));
            o.AddRange(Le((uint)leds, 2));
            for (var i = 0; i < leds; i++) { o.AddRange(S("LED " + i)); o.AddRange(Le(0)); }
            o.AddRange(Le((uint)leds, 2)); o.AddRange(new byte[4 * leds]);
            return o.ToArray();
        }

        /// The string of bulbs spread over a device with `count` LEDs: red, green, blue for each, all dark when off.
        public static byte[] Colors(Led[] leds, int count, bool on, double scale)
        {
            var o = new byte[3 * Math.Max(0, count)];
            if (!on || leds.Length == 0 || count <= 0) return o;
            for (var j = 0; j < count; j++)
            {
                var l = leds[Math.Min(leds.Length - 1, (int)((long)j * leds.Length / count))]; var k = Math.Max(0, Math.Min(1, l.B)) * scale;
                o[3 * j] = (byte)Math.Max(0, Math.Min(255, l.C.R * k)); o[3 * j + 1] = (byte)Math.Max(0, Math.Min(255, l.C.G * k)); o[3 * j + 2] = (byte)Math.Max(0, Math.Min(255, l.C.B * k));
            }
            return o;
        }
    }

    // ---- DMX over IP

    /// One universe of DMX levels from the network: an Art-Net ArtDmx packet (UDP 6454) or an sACN / E1.31 data packet
    /// (UDP 5568).
    sealed class DMXPacket
    {
        public int Universe; public byte[] Data = new byte[0];
        static readonly byte[] ArtId = { 65, 114, 116, 45, 78, 101, 116, 0 };                       // "Art-Net" and a zero
        static readonly byte[] AcnId = { 0x41, 0x53, 0x43, 0x2d, 0x45, 0x31, 0x2e, 0x31, 0x37 };   // "ASC-E1.17"
        static bool At(byte[] b, int at, byte[] want) { for (var i = 0; i < want.Length; i++) if (b[at + i] != want[i]) return false; return true; }

        public static DMXPacket Parse(byte[] b)
        {
            if (b == null) return null;
            if (b.Length >= 18 && At(b, 0, ArtId))
            {
                if (b[8] != 0x00 || b[9] != 0x50) return null;          // only ArtDmx (OpCode 0x5000, low byte first)
                var len = Math.Min(512, Math.Min(b[16] << 8 | b[17], b.Length - 18));
                return new DMXPacket { Universe = b[14] | (b[15] & 0x7F) << 8, Data = b.Skip(18).Take(len).ToArray() };
            }
            if (b.Length >= 126 && b[0] == 0 && b[1] == 0x10 && At(b, 4, AcnId))
            {
                // root vector 4 (data), framing vector 2 (DMP), DMP vector 2 (set property), start code 0 (levels)
                if (!At(b, 18, new byte[] { 0, 0, 0, 4 }) || !At(b, 40, new byte[] { 0, 0, 0, 2 }) || b[117] != 2 || b[125] != 0) return null;
                var len = Math.Min(512, Math.Min(Math.Max(0, (b[123] << 8 | b[124]) - 1), b.Length - 126));
                return new DMXPacket { Universe = b[113] << 8 | b[114], Data = b.Skip(126).Take(len).ToArray() };
            }
            return null;
        }

        public static byte[] ArtNet(int universe, byte[] data)
        {
            var head = new byte[] { 0x00, 0x50, 0, 14, 0, 0, (byte)universe, (byte)(universe >> 8 & 0x7F), (byte)(data.Length >> 8), (byte)data.Length };
            return ArtId.Concat(head).Concat(data).ToArray();
        }

        public static byte[] Sacn(int universe, byte[] data)
        {
            var b = new byte[126 + data.Length];
            b[1] = 0x10; AcnId.CopyTo(b, 4); b[21] = 4; b[43] = 2; b[108] = 100;
            b[113] = (byte)(universe >> 8); b[114] = (byte)universe;
            b[117] = 2; b[118] = 0xa1; b[122] = 1; b[123] = (byte)((data.Length + 1) >> 8); b[124] = (byte)(data.Length + 1);
            data.CopyTo(b, 126);
            return b;
        }
    }

    /// The universes heard so far, and the bulbs they light: three channels a bulb (170 bulbs to a universe) or four
    /// with white (128), each universe carrying on where the one before stopped.
    sealed class DMXState
    {
        public readonly SortedDictionary<int, byte[]> Universes = new SortedDictionary<int, byte[]>();
        public void Take(DMXPacket p) { Universes[p.Universe] = p.Data; }
        /// The universe the first bulb is in: the one asked for, or the lowest heard.
        public int First(int asked) => asked >= 0 ? asked : (Universes.Count > 0 ? Universes.Keys.First() : 0);

        public void Fill(Led[] leds, int first, bool rgbw)
        {
            int cpb = rgbw ? 4 : 3, per = 512 / cpb;
            for (var i = 0; i < leds.Length; i++)
            {
                var o = (i % per) * cpb;
                if (!Universes.TryGetValue(first + i / per, out var u) || o + cpb > u.Length) { leds[i].B = 0; continue; }
                double r = u[o], g = u[o + 1], b = u[o + 2];
                if (rgbw) { double w = u[o + 3]; r = Math.Min(255, r + w); g = Math.Min(255, g + w * 0.77); b = Math.Min(255, b + w * 0.43); }
                var top = Math.Max(r, Math.Max(g, b));
                if (top <= 0) { leds[i].B = 0; continue; }
                leds[i].C = new LRGB(r / top * 255, g / top * 255, b / top * 255);
                leds[i].B = top / 255;
            }
        }
    }

    // ---- the Plummer-compatible stream

    /// One frame of colours from the network: the format NightDriverStrip accepts on TCP port 49152 (see the
    /// NightDriverServer README). Header: WORD command (3), WORD channel, DWORD LED count, 64-bit seconds, 64-bit
    /// microseconds; then three bytes (R, G, B) per LED. A compressed frame wraps that: DWORD 0x44415645, DWORD
    /// compressed length, DWORD original length, DWORD 0x12345678, then a zlib stream.
    sealed class StreamFrame
    {
        public int Channel; public ulong Seconds, Micros; public byte[] Rgb = new byte[0];
        public int Count => Rgb.Length / 3;
        public bool Same(StreamFrame o) => o != null && Channel == o.Channel && Seconds == o.Seconds && Micros == o.Micros && Rgb.SequenceEqual(o.Rgb);

        /// When to show it: at its timestamp, or now if it has none or its clock is more than two seconds from ours.
        public double Due(double now)
        {
            if (Seconds == 0 && Micros == 0) return now;
            var ts = Seconds + Micros / 1000000.0;
            return Math.Abs(ts - now) > 2 ? now : ts;
        }

        /// The frame on a string of bulbs: colour and brightness per bulb.
        public void Fill(Led[] leds, bool stretch)
        {
            int n = leds.Length, m = Count;
            for (var i = 0; i < n; i++)
            {
                var j = stretch && m > 0 ? Math.Min(m - 1, (int)((long)i * m / n)) : i;
                if (j >= m) { leds[i].B = 0; continue; }
                double r = Rgb[3 * j], g = Rgb[3 * j + 1], b = Rgb[3 * j + 2];
                var top = Math.Max(r, Math.Max(g, b));
                if (top <= 0) { leds[i].B = 0; continue; }
                leds[i].C = new LRGB(r / top * 255, g / top * 255, b / top * 255);
                leds[i].B = top / 255;
            }
        }
    }

    sealed class StreamException : Exception { public StreamException(string m) : base(m) { } }

    sealed class StreamParser
    {
        public const ushort Command = 3;
        public const uint CompressedTag = 0x44415645;
        public const int MaxLEDs = 8192, HeaderBytes = 24;
        public readonly bool BigEndian;
        readonly List<byte> buf = new List<byte>();
        /// The last bad header reads as a valid one in the other byte order (so the byte-order switch is probably wrong).
        public bool LooksSwapped;

        public StreamParser(bool bigEndian) { BigEndian = bigEndian; }

        ulong U(int at, int n) { ulong v = 0; for (var i = 0; i < n; i++) v = v << 8 | buf[at + (BigEndian ? i : n - 1 - i)]; return v; }

        /// Bytes from the socket in, whole frames out. Throws on anything that isn't a frame (the connection is dropped).
        public List<StreamFrame> Feed(byte[] bytes, int count = -1)
        {
            if (count < 0) count = bytes.Length;
            for (var i = 0; i < count; i++) buf.Add(bytes[i]);
            var frames = new List<StreamFrame>();
            var at = 0;
            try
            {
                while (buf.Count - at >= 4)
                {
                    var left = buf.Count - at;
                    var tag = (uint)U(at, 4);
                    if (tag == CompressedTag)
                    {
                        if (left < 16) break;
                        int comp = (int)U(at + 4, 4), orig = (int)U(at + 8, 4), most = HeaderBytes + 3 * MaxLEDs;
                        if (comp <= 0 || comp > most + 1024 || orig < HeaderBytes || orig > most) throw new StreamException("bad compressed frame");
                        if (left < 16 + comp) break;
                        var raw = Inflate(buf.GetRange(at + 16, comp).ToArray(), orig);
                        if (raw == null) throw new StreamException("bad compressed frame");
                        var inner = new StreamParser(BigEndian).Feed(raw);
                        if (inner.Count != 1) throw new StreamException("bad compressed frame");
                        frames.Add(inner[0]);
                        at += 16 + comp;
                        continue;
                    }
                    var cmd = (ushort)U(at, 2);
                    if (cmd != Command) { LooksSwapped = cmd == 0x0300 || tag == 0x45564144; throw new StreamException("not a frame (command " + cmd + ")"); }
                    if (left < HeaderBytes) break;
                    var n = (long)U(at + 4, 4);
                    if (n > MaxLEDs) { LooksSwapped = (n & 0xFFFF) == 0; throw new StreamException("too many LEDs (" + n + ")"); }
                    if (left < HeaderBytes + 3 * n) break;
                    frames.Add(new StreamFrame { Channel = (int)U(at + 2, 2), Seconds = U(at + 8, 8), Micros = U(at + 16, 8), Rgb = buf.GetRange(at + HeaderBytes, 3 * (int)n).ToArray() });
                    at += HeaderBytes + 3 * (int)n;
                }
            }
            finally { if (at > 0) buf.RemoveRange(0, Math.Min(at, buf.Count)); }
            return frames;
        }

        /// A zlib stream (two header bytes, deflate data, four checksum bytes) back to its bytes.
        public static byte[] Inflate(byte[] z, int size)
        {
            if (z.Length <= 6 || size <= 0) return null;
            try
            {
                var o = new byte[size];
                using (var d = new DeflateStream(new MemoryStream(z, 2, z.Length - 2), CompressionMode.Decompress))
                {
                    var got = 0;
                    while (got < size) { var r = d.Read(o, got, size - got); if (r <= 0) break; got += r; }
                    return got == size ? o : null;
                }
            }
            catch { return null; }
        }

        public static byte[] Deflate(byte[] raw)
        {
            var ms = new MemoryStream();
            using (var d = new DeflateStream(ms, CompressionMode.Compress, true)) d.Write(raw, 0, raw.Length);
            uint a = 1, b = 0;
            foreach (var x in raw) { a = (a + x) % 65521; b = (b + a) % 65521; }
            var adler = b << 16 | a;
            return new byte[] { 0x78, 0x9C }.Concat(ms.ToArray()).Concat(new[] { (byte)(adler >> 24), (byte)(adler >> 16), (byte)(adler >> 8), (byte)adler }).ToArray();
        }

        /// A frame's bytes (for the self-test).
        public static byte[] Encode(StreamFrame f, bool bigEndian, bool compressed = false)
        {
            IEnumerable<byte> Put(ulong v, int n) => Enumerable.Range(0, n).Select(i => (byte)(v >> (8 * (bigEndian ? n - 1 - i : i))));
            var raw = Put(Command, 2).Concat(Put((ulong)f.Channel, 2)).Concat(Put((ulong)f.Count, 4)).Concat(Put(f.Seconds, 8)).Concat(Put(f.Micros, 8)).Concat(f.Rgb).ToArray();
            if (!compressed) return raw;
            var z = Deflate(raw);
            return Put(CompressedTag, 4).Concat(Put((ulong)z.Length, 4)).Concat(Put((ulong)raw.Length, 4)).Concat(Put(0x12345678, 4)).Concat(z).ToArray();
        }
    }
}
