using System;
using System.Collections.Generic;
using System.Linq;

namespace BoostBar
{
    /// How the string looks (as opposed to what it is showing).
    struct LightLook
    {
        public BulbType Type; public bool Retro; public double Glass, Glow; public bool Rgbw; public double Size, Spacing, Swag;
        /// 0 = along the top of the screen, 1 = around the whole screen, 2 = only the spans it is given (app windows).
        public int Placement;
        /// No wire or sockets: just the bulbs, poking in flush from the edge.
        public bool Flush;
        /// Hidden-wire bulbs that still hang at a slant and swing, each turning about its socket just past the edge.
        public bool FlushSways;
        public bool Perimeter { get => Placement == 1; set => Placement = value ? 1 : 0; }
        public static LightLook Default => new LightLook { Type = BulbType.C9, Glass = 0.85, Glow = 0.7, Size = 1, Spacing = 1, Swag = 14 };
        public static LightLook Current => new LightLook
        {
            Type = LightPrefs.Type, Retro = LightPrefs.Retro, Glass = LightPrefs.Glass / 100, Glow = LightPrefs.Glow / 100, Rgbw = LightPrefs.Rgbw,
            Size = LightPrefs.Size / 100, Spacing = LightPrefs.Spacing / 100, Swag = LightPrefs.Swag, Placement = LightPrefs.Placement, Flush = LightPrefs.Flush,
            FlushSways = LightPrefs.Flush && LightPrefs.Physics,
        };
        public string Key => $"{Type}|{Retro}|{Glass}|{Glow}|{Rgbw}|{Size}|{Spacing}|{Swag}|{Placement}|{Flush}|{FlushSways}";
    }

    /// One display's string of lights, drawn in software into thin strips along the screen's edges: a port of the Mac's
    /// LightScene. Coordinates are the screen's own, in points (96 to the inch) from its top-left corner. Each strip is
    /// a premultiplied BGRA buffer, the layout a layered window takes. The realistic style draws at the display's pixel
    /// scale; the 8-bit style draws one buffer pixel per three points and is shown enlarged with hard edges.
    sealed unsafe class LightScene
    {
        public struct Bulb { public double X, Y, Angle; }
        /// A string between two points (the top of an app window, or one the user hung), sagging `Sag` points in the middle.
        /// `Tag` names the app window it hangs on (0 for a string the user hung): strings with a tag can be moved without redrawing.
        public struct Span
        {
            public double X0, Y0, X1, Y1, Sag; public long Tag;
            /// Windows in front of this one (left, top, right, bottom): the string is cut away where they are.
            public double[][] Holes;
            public string Key => X0 + "," + Y0 + "," + X1 + "," + Y1 + "," + Sag + "," + Tag + (Holes == null ? "" : "/" + string.Join("/", Holes.Select(h => string.Join(" ", h))));
        }
        struct Px { public int Dx, Dy; public byte Cov, Shade, Core, Spec; }
        public sealed class Strip
        {
            public double X, Y, W, H; public int Pw, Ph; public byte[] Buf; public byte[] Cache; public double[][] Holes;
            /// The wire alone (the sockets are drawn each frame while the bulbs swing).
            public byte[] WireCache;
            /// Part of the string round the screen's edge (not one on a window or one hung by hand).
            public bool Edge;
            /// A string hung by hand: it goes on the same layer as the screen's own string.
            public bool Mine;
            /// On the back layer when the lights hang behind the windows: the screen's string and the ones hung by hand.
            public bool Back => Edge || Mine;
            public Strip(double x, double y, double w, double h, double scale)
            {
                X = x; Y = y; W = w; H = h;
                Pw = Math.Max(1, (int)Math.Ceiling(w * scale)); Ph = Math.Max(1, (int)Math.Ceiling(h * scale));
                Buf = new byte[Pw * Ph * 4];
            }
        }
        struct Shape { public double Sw, Sh, Len, Gap, Glow; public Func<double, double> R; }

        public const double RetroPx = 3;
        public readonly LightLook Look;
        public readonly double Width, Height, Scale;
        public Bulb[] Bulbs;
        public List<double[]> Wires = new List<double[]>();     // x, y, x, y, ...
        public List<Strip> Strips = new List<Strip>();
        List<Px[]> body = new List<Px[]>(), socket = new List<Px[]>();
        struct Part { public long Tag; public int Start, Count, Wire, Strip; }
        readonly List<Part> parts = new List<Part>();      // each extra string's pieces: its bulbs, its wire and its strip
        /// Icicles that drip: each drop follows one point of the pattern, and whatever happens there starts at the
        /// drop's top bulb and runs down it, DripDelay seconds a bulb (0: no drip). DripClock is the time now. Set by
        /// whoever renders.
        public double DripDelay, DripClock;
        int[] dripBase = new int[0], dripRow = new int[0];
        /// What each drop's point of the pattern has shown lately, oldest first.
        List<List<(double T, Led L)>> dripHist = new List<List<(double T, Led L)>>();
        static readonly int[] IcicleDrops = { 3, 5, 2, 4, 6, 3, 4 };
        /// What a drop's history showed at time `at` (its oldest if nothing is that old).
        public static Led DripSample(IList<(double T, Led L)> h, double at)
        {
            var pick = h.Count > 0 ? h[0].L : new Led();
            foreach (var s in h) if (s.T <= at + 1e-9) pick = s.L;
            return pick;
        }

        /// The LEDs as the bulbs show them with the drip on: each icicle bulb shows its drop's point of the pattern as
        /// it was `row` bulbs' delay ago, so every change runs from the top of the drop to its tip. null without the drip.
        Led[] DripLeds(Led[] leds, int n)
        {
            if (DripDelay <= 0 || leds.Length == 0 || Look.Type != BulbType.Icicle || liftCount <= 0 || dropOf.Length != liftCount || dripRow.Length != liftCount)
            {
                dripHist.Clear(); return null;
            }
            var drops = dropOf[dropOf.Length - 1] + 1;
            if (dripHist.Count != drops) { dripHist.Clear(); for (var d = 0; d < drops; d++) dripHist.Add(new List<(double T, Led L)>()); }
            var deepest = IcicleDrops.Max();
            for (var d = 0; d < drops; d++)
            {
                var now = leds[(int)((long)d * leds.Length / drops) % leds.Length];
                var h = dripHist[d];
                if (h.Count > 0 && DripClock - h[h.Count - 1].T < 0.004) h[h.Count - 1] = (h[h.Count - 1].T, now); else h.Add((DripClock, now));
                // keep only what the lowest bulb can still be showing
                while (h.Count > 2 && h[1].T <= DripClock - DripDelay * deepest - 0.05) h.RemoveAt(0);
            }
            var o = new Led[n];
            for (var i = 0; i < n; i++) o[i] = leds[i % leds.Length];
            for (var i = 0; i < liftCount; i++) o[i] = DripSample(dripHist[dropOf[i]], DripClock - dripRow[i] * DripDelay);
            return o;
        }
        int[] sprite, runStart, runLen; int liftCount, liftWires;      // bulbs with the same tilt share a sprite; a string is reeled in on its own
        byte[] kernel = new byte[0]; int kr;
        List<double> glowX = new List<double>(), glowY = new List<double>();
        long lastSig = -1; double lift;
        /// The screen's own string comes first: this many bulbs and wires. A strip draws only its own kind (the screen's
        /// string, or the strings on windows and the ones hung by hand), because the two can sit on different layers.
        int edgeBulbs, edgeWires;

        // Swinging: each bulb is a little pendulum about its socket, with its own weight (so its own pace). Swing is
        // how far it has turned from the way it hangs at rest.
        public const double SwingQuantum = 0.035;
        public double[] Swing = new double[0];
        double[] swingV = new double[0], swingPace = new double[0], swingLink = new double[0];
        long[] swingKey = new long[0], bulbTag = new long[0];
        /// The angle each bulb's pendulum hangs at when still (an icicle's is its stretch of cord, straight down).
        double[] swingBase = new double[0];
        /// Which drop each icicle bulb is on.
        int[] dropOf = new int[0];
        bool Chained => Look.Type == BulbType.Icicle && CanSwing && liftCount > 0 && Swing.Length == Bulbs.Length && dropOf.Length == liftCount;

        /// Icicle drops hang as chains: each bulb's stretch of cord turns by that bulb's swing, so the cord bends and
        /// everything below moves with it. Where each bulb's knot on the cord is (x, y pairs), and where the bulb is.
        void HungDrops(out double[] node, out double[] at)
        {
            node = new double[liftCount * 2]; at = new double[liftCount * 2];
            for (var i = 0; i < liftCount; i++)
            {
                var line = Wires[dropOf[i]]; var j = dripRow[i];
                double ax = line[j * 2], ay = line[j * 2 + 1], rx = line[j * 2 + 2], ry = line[j * 2 + 3];
                double fx = j == 0 ? ax : node[(i - 1) * 2], fy = j == 0 ? ay : node[(i - 1) * 2 + 1];
                double len = ry - ay, ca = Math.Cos(Swing[i]), sa = Math.Sin(Swing[i]);
                node[i * 2] = fx - sa * len; node[i * 2 + 1] = fy + ca * len;
                double ox = Bulbs[i].X - rx, oy = Bulbs[i].Y - ry;
                at[i * 2] = node[i * 2] + ox * ca - oy * sa; at[i * 2 + 1] = node[i * 2 + 1] + ox * sa + oy * ca;
            }
        }

        /// Each drop's cord as it hangs now.
        double[][] DropLines(double[] node)
        {
            var lines = new List<double>[Math.Max(0, liftWires - 1)];
            for (var k = 0; k < lines.Length; k++) lines[k] = new List<double> { Wires[k][0], Wires[k][1] };
            for (var i = 0; i < liftCount; i++) if (dropOf[i] < lines.Length) { lines[dropOf[i]].Add(node[i * 2]); lines[dropOf[i]].Add(node[i * 2 + 1]); }
            return lines.Select(l => l.ToArray()).ToArray();
        }
        Shape shp;
        Dictionary<int, int> known = new Dictionary<int, int>();
        int[] cur = new int[0];
        /// Rigid looks don't swing: the 8-bit style, the LED tape and bulbs set flush in the screen's edge.
        /// (Hidden-wire bulbs swing only when they are set to: see LightLook.FlushSways.)
        public bool CanSwing => !Look.Retro && Look.Type != BulbType.Strip && (!Look.Flush || Look.FlushSways);

        /// What pushes the bulbs this step: the pointer (this screen's points from its top-left corner, and its speed
        /// in points a second), and a window being dragged, whose strings are carried along (points/s²). Lean and
        /// Shake are a tilted or shaken computer, where it can tell (radians, and g).
        public struct Push { public double Lean, Shake, Px, Py, Pvx, Pvy, Ax, Ay; public long Tag; public bool Pointer; }

        /// One small step of a damped pendulum driven by `drive` (rad/s²), resting at `rest`.
        public static void SwingAdvance(ref double theta, ref double omega, double pace, double damping, double rest, double drive, double dt)
        {
            omega += (-pace * pace * (theta - rest) - 2 * damping * pace * omega + drive) * dt;
            theta += omega * dt;
        }

        void SetUpSwing(int edge)
        {
            var n = Bulbs.Length;
            Swing = new double[n]; swingV = new double[n]; swingLink = new double[n]; swingKey = new long[n]; bulbTag = new long[n]; swingPace = new double[n];
            double pace = Look.Type == BulbType.C9 ? 8.5 : Look.Type == BulbType.C7 ? 9.5 : Look.Type == BulbType.Globe ? 7.5 : Look.Type == BulbType.Led ? 13 : Look.Type == BulbType.Icicle ? 8.5 : 12;      // a whole icicle drop swings, not one small bulb
            swingBase = Bulbs.Select(b => b.Angle).ToArray();
            if (Look.Type == BulbType.Icicle) for (var i = 0; i < Math.Min(edge, n); i++) swingBase[i] = 0;
            for (var i = 0; i < n; i++) { swingKey[i] = i; var h = Math.Sin(i * 78.233) * 43758.5453; swingPace[i] = pace * (0.88 + 0.24 * (h - Math.Floor(h))); }
            if (Look.Type == BulbType.Icicle)
            {
                for (var i = 0; i < edge - 1; i++) if (i + 1 < dripRow.Length && dripRow[i + 1] == dripRow[i] + 1) swingLink[i] = 2;
            }
            else
            {
                // the top string hangs from a hook every seventh bulb: a swing passes a hook only weakly
                var top = 0;
                while (top < edge && Bulbs[top].Angle < 1) top++;
                for (var i = 0; i < edge - 1; i++) swingLink[i] = i + 1 < top && (i % 7 == 0 || (i + 1) % 7 == 0) ? 0.3 : 1;
            }
            for (var pi = 0; pi < parts.Count; pi++)
            {
                var part = parts[pi];
                for (var k = 0; k < part.Count; k++)
                {
                    var i = part.Start + k;
                    swingKey[i] = (1L << 50) + ((part.Tag != 0 ? (part.Tag & 0xFFFFFFFFL) : 1000000000L + pi) << 12) + k;
                    bulbTag[i] = part.Tag;
                    if (k + 1 < part.Count) swingLink[i] = 1;
                }
            }
            // hidden wires: no wire to see carry a swing along, so neighbours give each other only a weak tug
            if (Look.Flush) for (var q = 0; q < swingLink.Length; q++) swingLink[q] *= 0.3;
        }

        /// Moves the bulbs on by `dt` seconds. Returns false once every bulb hangs still.
        public bool SwingStep(double dt, Push e)
        {
            var n = Swing.Length;
            if (!CanSwing || n == 0 || n != Bulbs.Length) return false;
            var span = Math.Min(dt, 0.064); var steps = Math.Max(1, (int)Math.Ceiling(span / 0.008)); var h = span / steps;
            double lc = (shp.Sh + shp.Len * 0.55) * Look.Size, reach = Math.Max(9, shp.Len * Look.Size * 0.75);
            var pointer = e.Pointer && e.Pvx * e.Pvx + e.Pvy * e.Pvy > 900;
            var drive = new double[n];
            double[] hungAt = null;
            if (Chained) HungDrops(out var unusedNode, out hungAt);
            for (var step = 0; step < steps; step++)
            {
                for (var i = 0; i < n; i++)
                {
                    double phi = swingBase[i] + Swing[i], c = Math.Cos(phi), sn = Math.Sin(phi), w = swingPace[i];
                    var d = w * w * e.Shake * c * 0.9;
                    if (e.Tag != 0 && bulbTag[i] == e.Tag) d += (e.Ax * c + e.Ay * sn) * w * w / 1600 * 0.6;
                    if (i > 0 && swingLink[i - 1] > 0) d += 30 * swingLink[i - 1] * (Swing[i - 1] - Swing[i]);
                    if (i + 1 < n && swingLink[i] > 0) d += 30 * swingLink[i] * (Swing[i + 1] - Swing[i]);
                    drive[i] = d;
                    if (pointer)
                    {
                        // the pointer brushing the glass carries it along
                        double bx = Bulbs[i].X, by = Bulbs[i].Y, gs = sn, gc = c;
                        if (hungAt != null && i * 2 + 1 < hungAt.Length) { bx = hungAt[i * 2]; by = hungAt[i * 2 + 1]; gs = Math.Sin(Bulbs[i].Angle + Swing[i]); gc = Math.Cos(Bulbs[i].Angle + Swing[i]); }
                        double dx = e.Px - (bx - gs * lc), dy = e.Py - (by + gc * lc), d2 = dx * dx + dy * dy;
                        if (d2 < reach * reach)
                        {
                            var along = Math.Max(-22, Math.Min(22, (-e.Pvx * c - e.Pvy * sn) / lc));
                            swingV[i] += (along - swingV[i]) * Math.Min(1, 10 * h) * (1 - Math.Sqrt(d2) / reach);
                        }
                    }
                }
                for (var i = 0; i < n; i++)
                {
                    SwingAdvance(ref Swing[i], ref swingV[i], swingPace[i], 0.085, e.Lean * Math.Cos(swingBase[i]), drive[i], h);
                    // a hidden-wire bulb turns only so far, so the base of its glass never pulls out of its hole
                    var most = Look.Flush ? 0.45 : 1;
                    if (Swing[i] > most) { Swing[i] = most; swingV[i] *= -0.3; } else if (Swing[i] < -most) { Swing[i] = -most; swingV[i] *= -0.3; }
                }
            }
            var active = false;
            for (var i = 0; i < n && !active; i++) active = Math.Abs(Swing[i] - e.Lean * Math.Cos(swingBase[i])) > 0.004 || Math.Abs(swingV[i]) > 0.04;
            if (!active) for (var i = 0; i < n; i++) { Swing[i] = e.Lean * Math.Cos(swingBase[i]); swingV[i] = 0; }
            return active;
        }

        /// Every bulb back to hanging still (swinging was switched off).
        // Filament glow: an incandescent bulb doesn't switch, its filament heats and cools. Each bulb keeps its
        // filament's heat (0 cold, 1 full); light goes with roughly the heat to the 3.5th power, so a bulb lights with a
        // quick S-shaped rise, drops fast when switched off and then leaves a dim tail that reddens as it cools.
        /// The afterglow, in seconds (0: no filament), and the time now. Set by whoever renders.
        public double Filament, FilamentClock;
        double[] filHeat = new double[0], filHot = new double[0];
        double filAt = -1;
        public const double FilamentPower = 3.5;

        /// Hanging, taking down and the switch's sweep ease in and out: a string starts moving gently, picks up speed
        /// and settles into place, rather than starting and stopping dead. Same start, end and duration as going straight.
        public static double Ease(double t)
        {
            var x = Math.Max(0, Math.Min(1, t));
            return x * x * (3 - 2 * x);
        }
        /// LEDs have no filament.
        public bool HasFilament => Look.Type != BulbType.Led && Look.Type != BulbType.Strip;

        /// One small step of a filament's heat toward `target`: heating fast with the surge a cold filament draws,
        /// cooling by radiation (quick while hot, slow as it cools). `fade` is the afterglow: the light is down to 5%
        /// after it.
        public static double FilamentStep(double heat, double target, double h, double fade)
        {
            if (target > heat) return Math.Min(target, heat + (target - heat) * (1 + 4 * (1 - heat)) / (fade * 0.165) * h);
            return Math.Max(target, heat - ((Math.Pow(heat, 4) - Math.Pow(target, 4)) + 0.3 * (heat - target)) / (fade * 0.68) * h);
        }

        /// The bulbs' brightness and colour as their filaments show them.
        void ApplyFilament(LRGB[] col, double[] br)
        {
            var n = br.Length;
            if (Filament <= 0.004 || !HasFilament || n == 0) { filHeat = new double[0]; filHot = new double[0]; filAt = -1; return; }
            var dt = filAt < 0 ? 0 : Math.Max(0, Math.Min(0.1, FilamentClock - filAt));
            filAt = FilamentClock;
            if (filHeat.Length != n)
            {
                filHeat = br.Select(b => Math.Pow(Math.Max(0, Math.Min(1, b)), 1 / FilamentPower)).ToArray();
                filHot = (double[])filHeat.Clone();
            }
            var steps = dt > 0 ? Math.Max(1, (int)Math.Ceiling(dt / 0.004)) : 0; var h = steps > 0 ? dt / steps : 0;
            for (var i = 0; i < n; i++)
            {
                var target = Math.Pow(Math.Max(0, Math.Min(1, br[i])), 1 / FilamentPower);
                var heat = filHeat[i];
                for (var k = 0; k < steps; k++) heat = FilamentStep(heat, target, h, Filament);
                filHeat[i] = heat;
                if (target > 0.05) filHot[i] = target;
                br[i] = Math.Pow(heat, FilamentPower);
                // a filament below its running heat glows redder: orange, then deep red
                var rel = Math.Max(0, Math.Min(1, heat / Math.Max(filHot[i], 0.05)));
                if (rel < 0.999) col[i] = new LRGB(col[i].R, col[i].G * Math.Pow(rel, 0.9), col[i].B * Math.Pow(rel, 2.4));
            }
        }

        /// Carries the filaments' heat over from the scene this one replaces (the bulbs are the same ones).
        public void AdoptFilament(LightScene old)
        {
            if (old.filHeat.Length == 0 || old.filHeat.Length != old.swingKey.Length || swingKey.Length != Bulbs.Length) return;
            var have = new Dictionary<long, int>();
            for (var i = 0; i < old.swingKey.Length; i++) have[old.swingKey[i]] = i;
            filHeat = new double[Bulbs.Length]; filHot = new double[Bulbs.Length];
            for (var i = 0; i < Bulbs.Length; i++)
            {
                if (have.TryGetValue(swingKey[i], out var j)) { filHeat[i] = old.filHeat[j]; filHot[i] = old.filHot[j]; } else filHot[i] = 1;
            }
            filAt = old.filAt;
        }

        public void StillSwing()
        {
            if (!Swing.Any(sv => sv != 0)) return;
            Array.Clear(Swing, 0, Swing.Length); Array.Clear(swingV, 0, swingV.Length);
            lastSig = -1;
        }

        /// Carries the swinging over from the scene this one replaces (a window moved; the bulbs are the same ones),
        /// and its sprites if it looks the same.
        public void AdoptSwing(LightScene old)
        {
            if (!CanSwing || !old.CanSwing || old.Swing.Length == 0 || Swing.Length != Bulbs.Length) return;
            if (old.Look.Key == Look.Key && old.Scale == Scale)
            {
                known = old.known; body = old.body; socket = old.socket; glowX = old.glowX; glowY = old.glowY;
                for (var i = 0; i < Bulbs.Length; i++) sprite[i] = SpriteFor(Bulbs[i].Angle);
            }
            var have = new Dictionary<long, int>();
            for (var i = 0; i < old.swingKey.Length; i++) have[old.swingKey[i]] = i;
            for (var i = 0; i < swingKey.Length; i++) if (have.TryGetValue(swingKey[i], out var j)) { Swing[i] = old.Swing[j]; swingV[i] = old.swingV[j]; }
        }
        int cap;
        /// Snow sitting on the sockets, 0...3 (drawn into the cached wire).
        public int Cap { get => cap; set { if (value != cap) { cap = value; foreach (var s in Strips) { s.Cache = null; s.WireCache = null; } lastSig = -1; } } }

        static Shape ShapeOf(BulbType t)
        {
            Func<double, double> Flame(double R) => s => s < 0.32 ? R * Math.Sqrt(Math.Max(0, 1 - Math.Pow(1 - s / 0.32, 2))) : R * Math.Pow(Math.Max(0, Math.Cos((s - 0.32) / 0.68 * Math.PI / 2)), 0.8);
            switch (t)
            {
                case BulbType.C9: return new Shape { Sw = 5.6, Sh = 5, Len = 17, R = Flame(5.4), Gap = 34, Glow = 1 };
                case BulbType.C7: return new Shape { Sw = 4.6, Sh = 4, Len = 12.5, R = Flame(4.2), Gap = 28, Glow = 0.8 };
                case BulbType.Mini:
                case BulbType.Icicle:
                    return new Shape { Sw = 3, Sh = 3.5, Len = 8.5, R = s => s < 0.6 ? 1.9 : 1.9 * Math.Pow(Math.Max(0, 1 - (s - 0.6) / 0.4), 0.6), Gap = t == BulbType.Icicle ? 17 : 20, Glow = 0.55 };
                case BulbType.Led:
                    return new Shape { Sw = 3.6, Sh = 2.5, Len = 6.5, R = s => s < 0.12 ? 3.0 : (s < 0.6 ? 2.4 : 2.4 * Math.Sqrt(Math.Max(0, 1 - Math.Pow((s - 0.6) / 0.4, 2)))), Gap = 18, Glow = 0.6 };
                case BulbType.Globe: return new Shape { Sw = 5, Sh = 4, Len = 14, R = s => 7 * Math.Sqrt(Math.Max(0, 1 - Math.Pow(2 * s - 1, 2))), Gap = 44, Glow = 1.15 };
                default: return new Shape { Sw = 0, Sh = 0, Len = 4.4, R = s => 2.2, Gap = 11, Glow = 0.5 };
            }
        }

        /// Where the bulbs go on a screen `w` points wide whose usable area runs from `top` to `bottom`.
        public static Bulb[] Layout(double w, double top, double bottom, LightLook look, List<double[]> wires)
        {
            var sh = ShapeOf(look.Type);
            var gap = sh.Gap * look.Spacing * Math.Max(0.6, look.Size);
            if (look.Retro) gap = Math.Max(gap, (look.Type == BulbType.Strip ? 4 : (look.Type == BulbType.Mini || look.Type == BulbType.Icicle || look.Type == BulbType.Led ? 6 : 10)) * RetroPx);
            double m = 6, inset = look.Retro ? 0 : sh.Sh * look.Size;
            // flush: each bulb's socket sits just off the screen, so only the glass pokes in
            var y0 = look.Flush ? top - inset : top + 5;
            int topN = Math.Max(4, (int)((w - 2 * m) / gap)), per = 7;
            var bulbs = new List<Bulb>();
            double Tilt(int k)
            {
                if (look.Retro || look.Type == BulbType.Strip || (look.Flush && !look.FlushSways)) return 0;
                var h = Math.Sin(k * 12.9898) * 43758.5453;
                return Math.Round((h - Math.Floor(h) - 0.5) * 4, MidpointRounding.AwayFromZero) * 0.11;
            }
            if (look.Type == BulbType.Icicle)
            {
                var drops = IcicleDrops;
                var main = new List<double>();
                for (var k = 0; k <= topN; k++)
                {
                    double x = m + (w - 2 * m) * k / topN, y = y0 + look.Swag * 0.25 * Math.Sin(Math.PI * (k % per) / per);
                    main.Add(x); main.Add(y);
                    var line = new List<double> { x, y };
                    for (var j = 0; j < drops[k % drops.Length]; j++)
                    {
                        var side = j % 2 == 0 ? -1.0 : 1.0;
                        var by = y + 7 + j * 11 * Math.Max(0.7, look.Size);
                        bulbs.Add(new Bulb { X = x + (look.Retro ? 0 : side * 1.5), Y = by, Angle = look.Retro ? 0 : side * -0.55 });
                        line.Add(x); line.Add(by);
                    }
                    wires?.Add(line.ToArray());
                }
                wires?.Add(main.ToArray());
                return bulbs.ToArray();
            }
            var swag = look.Type == BulbType.Strip || look.Flush ? 0 : look.Swag;
            for (var k = 0; k <= topN; k++)
                bulbs.Add(new Bulb { X = m + (w - 2 * m) * k / topN, Y = y0 + swag * Math.Sin(Math.PI * (k % per) / per), Angle = Tilt(k) });
            if (look.Perimeter)
            {
                int sideN = Math.Max(3, (int)((bottom - top - 2 * m) / gap)); var H = bottom - top - 2 * m;
                for (var k = 1; k < sideN; k++) bulbs.Add(new Bulb { X = look.Flush ? w + inset : w - m - 3, Y = top + m + H * k / sideN, Angle = Math.PI / 2 + Tilt(k + 100) });
                for (var k = topN; k >= 0; k--) bulbs.Add(new Bulb { X = m + (w - 2 * m) * k / topN, Y = look.Flush ? bottom + inset : bottom - m, Angle = Math.PI + Tilt(k + 200) });
                for (var k = sideN - 1; k >= 1; k--) bulbs.Add(new Bulb { X = look.Flush ? -inset : m + 3, Y = top + m + H * k / sideN, Angle = 1.5 * Math.PI + Tilt(k + 300) });
            }
            if (wires != null)
            {
                // an LED strip is a flat tape: it runs through the middle of its LEDs
                var mid = look.Type == BulbType.Strip && !look.Retro ? sh.Len / 2 * look.Size : 0;
                var line = bulbs.SelectMany(b => new[] { b.X - Math.Sin(b.Angle) * mid, b.Y + Math.Cos(b.Angle) * mid }).ToList();
                if (look.Perimeter && bulbs.Count > 0) { line.Add(bulbs[0].X); line.Add(bulbs[0].Y); }
                wires.Add(line.ToArray());
            }
            return bulbs.ToArray();
        }

        public LightScene(double width, double height, double top, double bottom, double pixelScale, LightLook look, Span[] spans = null)
        {
            Look = look; Width = width; Height = height;
            Scale = look.Retro ? 1 / RetroPx : pixelScale;
            var all = new List<Bulb>(look.Placement == 2 ? new Bulb[0] : Layout(width, top, bottom, look, Wires));
            Bulbs = all.ToArray();
            var sh = ShapeOf(look.Type);
            if (look.Type == BulbType.Icicle)
            {
                liftCount = all.Count; liftWires = Wires.Count;
                var db = new List<int>(); var dr = new List<int>(); var dof = new List<int>();
                for (var k = 0; db.Count < liftCount; k++)        // drop k's bulbs, top to bottom; the drops scattered along the string
                    for (var j = 0; j < IcicleDrops[k % IcicleDrops.Length] && db.Count < liftCount; j++) { db.Add(k * 37); dr.Add(j); dof.Add(k); }
                dripBase = db.ToArray(); dripRow = dr.ToArray(); dropOf = dof.ToArray();
            }
            var edgeCount = all.Count;
            edgeBulbs = all.Count; edgeWires = Wires.Count;
            var starts = Enumerable.Repeat(0, all.Count).ToList(); var lens = Enumerable.Repeat(all.Count, all.Count).ToList();
            var glowR = (5 + 14 * look.Glow) * look.Size * sh.Glow;
            var reach = Math.Max(glowR + (sh.Sh + sh.Len) * look.Size * 0.6, (sh.Sh + sh.Len) * look.Size) + 6;
            var lowest = top;
            foreach (var b in Bulbs) { if (b.Angle >= 1) break; lowest = Math.Max(lowest, b.Y); }
            lowest = Math.Max(0, lowest - top);
            var topH = Math.Min(bottom - top, (look.Perimeter ? Math.Max(lowest, look.Swag + 5) : lowest) + reach + 4);
            lift = topH + 20;
            if (look.Placement != 2) Strips.Add(new Strip(0, top, width, topH, Scale) { Edge = true });
            // the extra strings: bulbs along each one, a wire, and a strip of its own just big enough for it
            var gap = sh.Gap * look.Spacing * Math.Max(0.6, look.Size);
            if (look.Retro) gap = Math.Max(gap, (look.Type == BulbType.Strip ? 4 : (look.Type == BulbType.Mini || look.Type == BulbType.Icicle || look.Type == BulbType.Led ? 6 : 10)) * RetroPx);
            var drop = look.Retro ? 0 : sh.Sh * look.Size;
            // the strings hung by hand first, so they count with the screen's own string (they share its layer)
            if (spans != null) spans = spans.Where(s => s.Tag == 0).Concat(spans.Where(s => s.Tag != 0)).ToArray();
            int backBulbs = all.Count, backWires = Wires.Count;
            for (var si = 0; spans != null && si < spans.Length; si++)
            {
                var sp = spans[si];
                var len = Math.Sqrt((sp.X1 - sp.X0) * (sp.X1 - sp.X0) + (sp.Y1 - sp.Y0) * (sp.Y1 - sp.Y0));
                if (len <= gap * 0.8) continue;
                int n = Math.Max(1, (int)(len / gap)), start = all.Count;
                var line = new List<double>();
                for (var k = 0; k <= n; k++)
                {
                    var t = (double)k / n;
                    double x = sp.X0 + (sp.X1 - sp.X0) * t, y = sp.Y0 + (sp.Y1 - sp.Y0) * t + (look.Flush || look.Type == BulbType.Strip ? 0 : sp.Sag * 4 * t * (1 - t)), tilt = 0;
                    if (!look.Retro && look.Type != BulbType.Strip && (!look.Flush || look.FlushSways))
                    {
                        var h = Math.Sin((k + si * 37) * 12.9898) * 43758.5453;
                        tilt = Math.Round((h - Math.Floor(h) - 0.5) * 4, MidpointRounding.AwayFromZero) * 0.11;
                    }
                    all.Add(new Bulb { X = x, Y = look.Flush ? y - drop : y + 2, Angle = tilt });
                    line.Add(x); line.Add(y + (look.Flush ? 0 : 2) + (look.Type == BulbType.Strip && !look.Retro ? sh.Len / 2 * look.Size : 0));
                    starts.Add(start); lens.Add(n + 1);
                }
                Wires.Add(line.ToArray());
                // a window's string keeps its whole strip even where it hangs off the screen, so it can slide back on as it is
                var free = sp.Tag != 0;
                double sx0 = free ? Math.Min(sp.X0, sp.X1) - reach : Math.Max(0, Math.Min(sp.X0, sp.X1) - reach), sx1 = free ? Math.Max(sp.X0, sp.X1) + reach : Math.Min(width, Math.Max(sp.X0, sp.X1) + reach);
                double sy0 = free ? Math.Min(sp.Y0, sp.Y1) - 4 : Math.Max(0, Math.Min(sp.Y0, sp.Y1) - 4);
                var sy1 = (free ? Math.Max(sp.Y0, sp.Y1) : Math.Min(height, Math.Max(sp.Y0, sp.Y1))) + (look.Flush ? 0 : sp.Sag) + reach + 6;
                var stripAt = -1;
                if (sx1 - sx0 > 2 && sy1 - sy0 > 2) { Strips.Add(new Strip(sx0, sy0, sx1 - sx0, sy1 - sy0, Scale) { Holes = sp.Holes, Mine = sp.Tag == 0 }); stripAt = Strips.Count - 1; }
                if (sp.Tag == 0) { backBulbs = all.Count; backWires = Wires.Count; }
                parts.Add(new Part { Tag = sp.Tag, Start = start, Count = n + 1, Wire = Wires.Count - 1, Strip = stripAt });
            }
            Bulbs = all.ToArray(); runStart = starts.ToArray(); runLen = lens.ToArray();
            edgeBulbs = backBulbs; edgeWires = backWires;
            if (look.Perimeter)
            {
                double side = 6 + reach + 6, midY = top + topH, midH = Math.Max(1, bottom - top - topH - side);
                Strips.Add(new Strip(width - side, midY, side, midH, Scale) { Edge = true });
                Strips.Add(new Strip(0, bottom - side, width, side, Scale) { Edge = true });
                Strips.Add(new Strip(0, midY, side, midH, Scale) { Edge = true });
            }
            SetUpSwing(edgeCount);
            if (!look.Retro)
            {
                BuildSprites(sh);
                kr = Math.Max(1, (int)Math.Ceiling(glowR * Scale));
                var d = 2 * kr + 1;
                kernel = new byte[d * d];
                for (var y = 0; y < d; y++)
                    for (var x = 0; x < d; x++)
                    {
                        var dist = Math.Sqrt((x - kr) * (x - kr) + (y - kr) * (y - kr)) / kr;
                        kernel[y * d + x] = (byte)Math.Max(0, Math.Min(255, Math.Pow(Math.Max(0, 1 - dist), 2.2) * 255));
                    }
            }
        }

        static byte B8(double v) => (byte)Math.Max(0, Math.Min(255, v));

        /// Each bulb's glass and socket as lists of pixels around its centre (it has its own tilt, so its own list).
        void BuildSprites(Shape sh)
        {
            shp = sh;
            sprite = new int[Bulbs.Length];
            for (var bi = 0; bi < Bulbs.Length; bi++) sprite[bi] = SpriteFor(Bulbs[bi].Angle);
        }

        /// The sprite for a bulb turned to `angle`, drawn the first time it is wanted.
        int SpriteFor(double angle)
        {
            var key = (int)Math.Round(angle * 1000, MidpointRounding.AwayFromZero);
            if (known.TryGetValue(key, out var have)) return have;
            known[key] = body.Count;
            var sh = shp;
            double S = Scale, k = Look.Size;
            var maxR = Enumerable.Range(0, 21).Max(i => sh.R(i / 20.0));
            {
                double ca = Math.Cos(angle), sa = Math.Sin(angle);
                var ext = (int)Math.Ceiling(((sh.Sh + sh.Len) * k + 2) * S);
                var glass = new List<Px>(); var sock = new List<Px>();
                for (var py = -ext; py <= ext; py++)
                    for (var px = -ext; px <= ext; px++)
                    {
                        int covB = 0, covS = 0; double shade = 0, core = 0, spec = 0;
                        for (var sy = 0; sy < 2; sy++)
                            for (var sx = 0; sx < 2; sx++)
                            {
                                double dx = (px + 0.25 + 0.5 * sx) / S / k, dy = (py + 0.25 + 0.5 * sy) / S / k;
                                double u = dx * ca + dy * sa, v = -dx * sa + dy * ca;
                                if (v >= 0 && v < sh.Sh && Math.Abs(u) <= sh.Sw / 2) { covS++; shade += 0.85 - 0.5 * Math.Pow(2 * u / Math.Max(0.1, sh.Sw), 2); continue; }
                                var s = (v - sh.Sh) / sh.Len;
                                if (s < 0 || s > 1) continue;
                                var rr = Look.Type == BulbType.Strip ? 2.2 : sh.R(s);
                                if (rr <= 0.05 || Math.Abs(u) > rr) continue;
                                var x = u / Math.Max(rr, maxR * 0.45);
                                covB++;
                                shade += 1 - 0.4 * x * x - 0.12 * s;
                                core += Math.Max(0, 1 - (x * x * 1.6 + Math.Pow((s - 0.45) * 1.7, 2)));
                                spec += Math.Exp(-(Math.Pow((u / maxR + 0.4) / 0.2, 2) + Math.Pow((s - 0.27) / 0.13, 2)));
                            }
                        if (covB > 0) glass.Add(new Px { Dx = px, Dy = py, Cov = (byte)(covB * 255 / 4), Shade = B8(shade / covB * 255), Core = B8(core / covB * 255), Spec = B8(spec / covB * 255) });
                        else if (covS > 0) sock.Add(new Px { Dx = px, Dy = py, Cov = (byte)(covS * 255 / 4), Shade = B8(shade / covS * 255) });
                    }
                body.Add(glass.ToArray()); socket.Add(sock.ToArray());
                var gv = (sh.Sh + sh.Len * 0.45) * k * S;
                glowX.Add(-sa * gv); glowY.Add(ca * gv);
            }
            return body.Count - 1;
        }

        // ---- drawing into a strip (pixels are B, G, R, A, premultiplied)

        static void Over(byte* p, double r, double g, double b, double a)
        {
            var ia = 1 - a;
            p[2] = B8(r * a + p[2] * ia); p[1] = B8(g * a + p[1] * ia); p[0] = B8(b * a + p[0] * ia); p[3] = B8(255 * a + p[3] * ia);
        }

        static int Rnd(double v) => (int)Math.Round(v, MidpointRounding.AwayFromZero);

        void DrawWire(Strip st, byte* p, double[] pts, double dy0 = 0)
        {
            var S = Scale;
            if (Look.Flush) return;
            for (var i = 0; i + 3 < pts.Length; i += 2)
            {
                if (Look.Retro)
                {
                    int x0 = Rnd((pts[i] - st.X) * S), y0 = Rnd((pts[i + 1] + dy0 - st.Y) * S), x1 = Rnd((pts[i + 2] - st.X) * S), y1 = Rnd((pts[i + 3] + dy0 - st.Y) * S);
                    int dx = Math.Abs(x1 - x0), dy = -Math.Abs(y1 - y0), sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1, e = dx + dy;
                    for (var guard = 0; guard < 20000; guard++)
                    {
                        if (x0 >= 0 && y0 >= 0 && x0 < st.Pw && y0 < st.Ph) { var q = p + (y0 * st.Pw + x0) * 4; q[2] = 14; q[1] = 44; q[0] = 20; q[3] = 255; }
                        if (x0 == x1 && y0 == y1) break;
                        var e2 = 2 * e;
                        if (e2 >= dy) { e += dy; x0 += sx; }
                        if (e2 <= dx) { e += dx; y0 += sy; }
                    }
                    continue;
                }
                // an LED strip's wire is the tape itself: wide, flat and dark
                var tape = Look.Type == BulbType.Strip;
                var half = (tape ? 2.9 * Look.Size : 0.8) * S;
                double ax = (pts[i] - st.X) * S, ay = (pts[i + 1] + dy0 - st.Y) * S, bx = (pts[i + 2] - st.X) * S, by = (pts[i + 3] + dy0 - st.Y) * S;
                int minX = Math.Max(0, (int)(Math.Min(ax, bx) - half - 1)), maxX = Math.Min(st.Pw - 1, (int)(Math.Max(ax, bx) + half + 2));
                int minY = Math.Max(0, (int)(Math.Min(ay, by) - half - 1)), maxY = Math.Min(st.Ph - 1, (int)(Math.Max(ay, by) + half + 2));
                double vx = bx - ax, vy = by - ay, len2 = Math.Max(0.0001, vx * vx + vy * vy);
                for (var y = minY; y <= maxY; y++)
                    for (var x = minX; x <= maxX; x++)
                    {
                        double px = x + 0.5 - ax, py = y + 0.5 - ay;
                        var t = Math.Max(0, Math.Min(1, (px * vx + py * vy) / len2));
                        var d = Math.Sqrt((px - t * vx) * (px - t * vx) + (py - t * vy) * (py - t * vy));
                        var c = Math.Max(0, Math.Min(1, half + 0.5 - d));
                        if (c > 0) Over(p + (y * st.Pw + x) * 4, tape ? 34 : 18, tape ? 36 : 52.2, tape ? 40 : 27, c * (tape ? 0.95 : 0.9));
                    }
            }
        }

        // The 8-bit bulbs: rows from the wire outwards; s = socket, b = glass, h = highlight.
        static string[] RetroMap(BulbType t, out int glowV, out double glow)
        {
            switch (t)
            {
                case BulbType.C9: glowV = 4; glow = 1; return new[] { ".sss.", ".sss.", ".bhb.", "bhbbb", "bbbbb", ".bbb.", "..b.." };
                case BulbType.C7: glowV = 2; glow = 0.8; return new[] { ".sss.", ".bhb.", ".bbb.", ".bbb.", "..b.." };
                case BulbType.Mini:
                case BulbType.Icicle: glowV = 2; glow = 0.55; return new[] { "s", "h", "b", "b" };
                case BulbType.Led: glowV = 1; glow = 0.6; return new[] { "sss", "bhb", "bbb" };
                case BulbType.Globe: glowV = 3; glow = 1.15; return new[] { ".sss.", ".bbb.", "bhbbb", "bhbbb", "bbbbb", ".bbb." };
                default: glowV = 0; glow = 0.45; return new[] { "hb", "bb" };
            }
        }
        /// The Santa page's dithered halo round each 8-bit bulb. Off: on a desktop it was too much, so the bulbs alone light up.
        public static readonly bool RetroHalo = false;
        static readonly double[] Bayer = new[] { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 }.Select(v => (v + 0.5) / 16).ToArray();
        static double Q(double v) => Math.Round(Math.Max(0, Math.Min(255, v)) / 51, MidpointRounding.AwayFromZero) * 51;

        void DrawRetro(Strip st, byte* p, double x, double y, double angle, LRGB col, double br, double inten, bool socketOnly, bool glassOnly)
        {
            var rows = RetroMap(Look.Type, out var glowV, out var glowK);
            int cx = Rnd((x - st.X) * Scale), cy = Rnd((y - st.Y) * Scale);
            var turn = ((Rnd(angle / (Math.PI / 2)) % 4) + 4) % 4;     // 0 down, 1 left, 2 up, 3 right
            void O(int u, int v, out int ox, out int oy) { if (turn == 0) { ox = u; oy = v; } else if (turn == 1) { ox = -v; oy = u; } else if (turn == 2) { ox = -u; oy = -v; } else { ox = v; oy = -u; } }
            if (cx < -16 || cy < -16 || cx > st.Pw + 16 || cy > st.Ph + 16) return;
            if (!socketOnly && RetroHalo)
            {
                var R = (2 + 9 * Look.Glow) * br * glowK;
                if (R > 1)
                {
                    O(0, glowV - (Look.Flush ? rows.Count(r => r.Contains("s")) : 0), out var gx, out var gy); gx += cx; gy += cy;
                    var ir = (int)Math.Ceiling(R);
                    for (var dy = -ir; dy <= ir; dy++)
                        for (var dx = -ir; dx <= ir; dx++)
                        {
                            double d2 = dx * dx + dy * dy;
                            if (d2 > R * R) continue;
                            int px = gx + dx, py = gy + dy;
                            if (px < 0 || py < 0 || px >= st.Pw || py >= st.Ph) continue;
                            var f = (1 - Math.Sqrt(d2) / R) * br * (0.45 + 0.55 * inten);
                            if (f > Bayer[((py & 3) << 2) | (px & 3)])
                            {
                                var t = p + (py * st.Pw + px) * 4;
                                t[2] = B8(t[2] + col.R * 0.55); t[1] = B8(t[1] + col.G * 0.55); t[0] = B8(t[0] + col.B * 0.55);
                                t[3] = Math.Max(t[3], Math.Max(t[2], Math.Max(t[1], t[0])));
                            }
                        }
                }
            }
            double lit = 0.18 + 0.82 * br, ga = Look.Glass;
            var skip = Look.Flush ? rows.Count(r => r.Contains("s")) : 0;
            for (var v = 0; v < rows.Length; v++)
                for (var ci = 0; ci < rows[v].Length; ci++)
                {
                    var ch = rows[v][ci];
                    if (ch == '.' || (Look.Flush && ch == 's')) continue;
                    O(ci - rows[v].Length / 2, v - skip, out var ox, out var oy);
                    int px = cx + ox, py = cy + oy;
                    if (px < 0 || py < 0 || px >= st.Pw || py >= st.Ph) continue;
                    var t = p + (py * st.Pw + px) * 4;
                    if (ch == 's')
                    {
                        if (glassOnly) continue;
                        var snowy = cap > 0 && v == 0 && turn == 0;
                        t[2] = (byte)(snowy ? 240 : 18); t[1] = (byte)(snowy ? 246 : 58); t[0] = (byte)(snowy ? 255 : 26); t[3] = 255;
                    }
                    else
                    {
                        if (socketOnly) continue;
                        double add = ch == 'h' ? 120 * br : 0, emit = ga + (1 - ga) * br * 0.8, ia = 1 - ga;
                        t[2] = B8(Q(col.R * lit + add) * emit + t[2] * ia); t[1] = B8(Q(col.G * lit + add) * emit + t[1] * ia); t[0] = B8(Q(col.B * lit + add) * emit + t[0] * ia);
                        t[3] = B8(255 * ga + t[3] * ia);
                    }
                }
        }

        void DrawSocket(Strip st, byte* p, int i, double x, double y)
        {
            int cx = Rnd((x - st.X) * Scale), cy = Rnd((y - st.Y) * Scale);
            var brass = Look.Type == BulbType.Globe;
            var top = int.MaxValue;
            if (Look.Flush) return;
            foreach (var s in socket[cur[i]]) top = Math.Min(top, s.Dy);
            foreach (var s in socket[cur[i]])
            {
                int px = cx + s.Dx, py = cy + s.Dy;
                if (px < 0 || py < 0 || px >= st.Pw || py >= st.Ph) continue;
                var sh = s.Shade / 255.0;
                if (cap > 0 && Math.Abs(Bulbs[i].Angle) < 0.8 && s.Dy - top < cap) Over(p + (py * st.Pw + px) * 4, 244, 248, 255, s.Cov / 255.0);
                else Over(p + (py * st.Pw + px) * 4, (brass ? 150 : 30) * sh, (brass ? 120 : 82) * sh, (brass ? 60 : 40) * sh, s.Cov / 255.0);
            }
        }

        void DrawGlass(Strip st, byte* p, int i, double x, double y, LRGB col, double br, double inten, bool glowPass)
        {
            int cx = Rnd((x - st.X) * Scale), cy = Rnd((y - st.Y) * Scale);
            double gox = glowX[cur[i]], goy = glowY[cur[i]];
            var reach = kr + (int)(Math.Abs(gox) + Math.Abs(goy)) + 4;
            if (cx < -reach || cy < -reach || cx > st.Pw + reach || cy > st.Ph + reach) return;
            if (glowPass)
            {
                if (br <= 0.02 || Look.Glow <= 0.01) return;
                int gx = cx + Rnd(gox), gy = cy + Rnd(goy), d = 2 * kr + 1;
                var amp = br * (0.45 + 0.55 * inten) * (0.35 + 0.65 * Look.Glow);
                int ar = (int)(col.R * amp * 0.62), ag = (int)(col.G * amp * 0.62), ab = (int)(col.B * amp * 0.62);
                int y0 = Math.Max(0, gy - kr), y1 = Math.Min(st.Ph - 1, gy + kr), x0 = Math.Max(0, gx - kr), x1 = Math.Min(st.Pw - 1, gx + kr);
                fixed (byte* kp = kernel)
                    for (var yy = y0; yy <= y1; yy++)
                    {
                        var t = p + (yy * st.Pw + x0) * 4;
                        var ki = (yy - gy + kr) * d + (x0 - gx + kr);
                        for (var xx = x0; xx <= x1; xx++, t += 4, ki++)
                        {
                            int k = kp[ki];
                            if (k == 0) continue;
                            int r = Math.Min(255, t[2] + ((ar * k) >> 8)), g = Math.Min(255, t[1] + ((ag * k) >> 8)), b = Math.Min(255, t[0] + ((ab * k) >> 8));
                            t[2] = (byte)r; t[1] = (byte)g; t[0] = (byte)b;
                            t[3] = (byte)Math.Max(t[3], Math.Max(r, Math.Max(g, b)));
                        }
                    }
                return;
            }
            double lit = 0.16 + 0.84 * br, ga = Look.Glass, emit = ga + (1 - ga) * br * 0.85;
            foreach (var s in body[cur[i]])
            {
                int px = cx + s.Dx, py = cy + s.Dy;
                if (px < 0 || py < 0 || px >= st.Pw || py >= st.Ph) continue;
                double cov = s.Cov / 255.0, sh = s.Shade / 255.0, hot = s.Core / 255.0 * br * 0.78, sp = s.Spec / 255.0 * (55 + 120 * br);
                double r = col.R * lit * sh, g = col.G * lit * sh, b = col.B * lit * sh;
                r += (255 - r) * hot + sp; g += (255 - g) * hot + sp; b += (255 - b) * hot + sp;
                var t = p + (py * st.Pw + px) * 4;
                double a = cov * ga, ia = 1 - a, e = cov * emit;
                double nr = Math.Min(255, r * e + t[2] * ia), ng = Math.Min(255, g * e + t[1] * ia), nb = Math.Min(255, b * e + t[0] * ia);
                t[2] = (byte)nr; t[1] = (byte)ng; t[0] = (byte)nb;
                t[3] = (byte)Math.Min(255, Math.Max(255 * a + t[3] * ia, Math.Max(nr, Math.Max(ng, nb))));
            }
        }

        /// Draws the string. `hang` 0...1 is how much of it is up (1 = all of it), `lit` 0...1 how far along the bulbs
        /// have been switched on. Returns false when nothing changed since the last frame.
        public bool Render(Led[] leds, double hang, double lit, double inten, bool scaleBrightness)
        {
            var n = Bulbs.Length;
            if (n == 0) return false;
            var px = new double[n]; var py = new double[n]; var show = new bool[n]; var col = new LRGB[n]; var br = new double[n];
            var dripped = DripLeds(leds, n);
            var moving = hang < 0.9999;
            var gone = 1 - Math.Max(0, Math.Min(1, hang));
            for (var i = 0; i < n; i++)
            {
                var b = Bulbs[i]; show[i] = true;
                if (!moving) { px[i] = b.X; py[i] = b.Y; }
                else if (i < liftCount) { px[i] = b.X; py[i] = b.Y - gone * lift; }
                else
                {
                    // reeled in towards its string's first bulb: each one slides along, the loose end sagging behind
                    int rs = runStart[i], rn = runLen[i];
                    var s = i - rs - gone * rn;
                    if (s < 0) show[i] = false;
                    else
                    {
                        var j = rs + Math.Min(rn - 1, (int)s); var f = s - (j - rs); var nb = Bulbs[Math.Min(rs + rn - 1, j + 1)];
                        var tail = Math.Max(0, 1 - (rs + rn - 1 - i) / 8.0);
                        var droop = 12 * Look.Size * tail * tail * Math.Sin(Math.PI / 2 * Math.Min(1, gone * 5));
                        px[i] = Bulbs[j].X + (nb.X - Bulbs[j].X) * f; py[i] = Bulbs[j].Y + (nb.Y - Bulbs[j].Y) * f + droop;
                    }
                }
                if (leds.Length > 0)
                {
                    var l = dripped != null ? dripped[i] : leds[i % leds.Length];
                    col[i] = Look.Rgbw ? l.C.Rgbw : l.C;
                    if (i < lit * n) br[i] = Math.Max(0, Math.Min(1, l.B)) * (scaleBrightness ? 0.35 + 0.65 * inten : 1);
                }
            }
            ApplyFilament(col, br);
            // a bulb that has swung is drawn with the sprite for where it points now
            var swung = false;
            var haveSprites = sprite != null && sprite.Length == n;
            if (haveSprites && cur.Length != n) cur = (int[])sprite.Clone();
            if (haveSprites && CanSwing && Swing.Length == n)
                for (var i = 0; i < n; i++)
                {
                    var q = (int)Math.Round(Swing[i] / SwingQuantum, MidpointRounding.AwayFromZero);
                    if (q != 0) { swung = true; cur[i] = SpriteFor(Bulbs[i].Angle + q * SwingQuantum); } else cur[i] = sprite[i];
                }
            // icicle drops hang as chains: the bulbs move with the cord, and the cord is drawn bent
            double[][] drops = null; long[] shift = null;
            if (Chained && Swing.Take(liftCount).Any(sv => Math.Abs(sv) > 0.002))
            {
                swung = true;
                HungDrops(out var node, out var at);
                drops = DropLines(node);
                shift = new long[liftCount];
                for (var i = 0; i < liftCount; i++)
                {
                    double ddx = at[i * 2] - Bulbs[i].X, ddy = at[i * 2 + 1] - Bulbs[i].Y;
                    px[i] += ddx; py[i] += ddy;
                    shift[i] = (long)Math.Round(ddx * 4) * 4099 + (long)Math.Round(ddy * 4);
                }
            }
            long sig = moving ? (long)(hang * 100000) : 7;
            for (var i = 0; i < n; i++)
            {
                if (shift != null && i < shift.Length) sig = (sig * 131 + shift[i]) & 0x7FFFFFFFFFFFL;
                sig = (sig * 31 + (long)(br[i] * 255) * 65537 + (long)col[i].R * 257 + (long)col[i].G * 17 + (long)col[i].B) & 0x7FFFFFFFFFFFL;
                if (swung) sig = (sig * 131 + cur[i]) & 0x7FFFFFFFFFFFL;
            }
            if (sig == lastSig) return false;
            lastSig = sig;

            foreach (var st in Strips)
            {
                if (!moving && swung)
                {
                    if (st.WireCache == null)
                    {
                        var c = new byte[st.Buf.Length];
                        // (an icicle's drops are left out: their cords bend, so they are drawn each frame)
                        var skip = Look.Type == BulbType.Icicle ? Math.Max(0, liftWires - 1) : 0;
                        fixed (byte* p = c) for (var wi = skip; wi < Wires.Count; wi++) if ((wi < edgeWires) == st.Back) DrawWire(st, p, Wires[wi]);
                        st.WireCache = c;
                    }
                    Buffer.BlockCopy(st.WireCache, 0, st.Buf, 0, st.Buf.Length);
                }
                else if (!moving)
                {
                    if (st.Cache == null)
                    {
                        var c = new byte[st.Buf.Length];
                        fixed (byte* p = c)
                        {
                            for (var wi = 0; wi < Wires.Count; wi++) if ((wi < edgeWires) == st.Back) DrawWire(st, p, Wires[wi]);
                            for (var i = 0; i < n; i++)
                            if ((i < edgeBulbs) == st.Back)
                            {
                                if (Look.Retro) DrawRetro(st, p, Bulbs[i].X, Bulbs[i].Y, Bulbs[i].Angle, col[i], 0, inten, true, false);
                                else DrawSocket(st, p, i, Bulbs[i].X, Bulbs[i].Y);
                            }
                        }
                        st.Cache = c;
                    }
                    Buffer.BlockCopy(st.Cache, 0, st.Buf, 0, st.Buf.Length);
                }
                else Array.Clear(st.Buf, 0, st.Buf.Length);
                fixed (byte* p = st.Buf)
                {
                    if (moving)
                    {
                        for (var wi = 0; wi < liftWires; wi++) if ((wi < edgeWires) == st.Back) DrawWire(st, p, drops != null && wi < drops.Length ? drops[wi] : Wires[wi], -gone * lift);
                        for (var i = liftCount; i < n;)
                        {
                            var end = runStart[i] + runLen[i];
                            var own = (i < edgeBulbs) == st.Back;
                            var line = new List<double>();
                            for (; i < end; i++) if (show[i]) { line.Add(px[i]); line.Add(py[i]); }
                            if (own) DrawWire(st, p, line.ToArray());
                        }
                    }
                    if (!Look.Retro && swung && !moving)
                    {
                        if (Look.Type == BulbType.Icicle && st.Edge) for (var wi = 0; wi < Math.Max(0, liftWires - 1); wi++) DrawWire(st, p, drops != null && wi < drops.Length ? drops[wi] : Wires[wi]);
                        for (var i = 0; i < n; i++) if ((i < edgeBulbs) == st.Back) DrawSocket(st, p, i, px[i], py[i]);
                    }
                    if (!Look.Retro) for (var i = 0; i < n; i++) if (show[i] && (i < edgeBulbs) == st.Back) DrawGlass(st, p, i, px[i], py[i], col[i], br[i], inten, true);
                    for (var i = 0; i < n; i++)
                    {
                        if (!show[i] || (i < edgeBulbs) != st.Back) continue;
                        if (Look.Retro) DrawRetro(st, p, px[i], py[i], Bulbs[i].Angle, col[i], br[i], inten, false, !moving);
                        else
                        {
                            if (moving) DrawSocket(st, p, i, px[i], py[i]);
                            DrawGlass(st, p, i, px[i], py[i], col[i], br[i], inten, false);
                        }
                    }
                }
                // a window in front hides what hangs behind it
                if (st.Holes != null)
                    foreach (var hole in st.Holes)
                    {
                        int hx0 = Math.Max(0, (int)Math.Floor((hole[0] - st.X) * Scale)), hx1 = Math.Min(st.Pw, (int)Math.Ceiling((hole[2] - st.X) * Scale));
                        int hy0 = Math.Max(0, (int)Math.Floor((hole[1] - st.Y) * Scale)), hy1 = Math.Min(st.Ph, (int)Math.Ceiling((hole[3] - st.Y) * Scale));
                        if (hx0 >= hx1) continue;
                        for (var yy = hy0; yy < hy1; yy++) Array.Clear(st.Buf, (yy * st.Pw + hx0) * 4, (hx1 - hx0) * 4);
                    }
            }
            return true;
        }

        /// Moves the strings on one app window without redrawing them: a strip's picture is relative to the strip, so
        /// only where it sits changes. Returns false if this scene has no string with that tag.
        public bool Translate(long tag, double dx, double dy)
        {
            var moved = false;
            foreach (var p in parts)
            {
                if (p.Tag != tag || tag == 0) continue;
                for (var i = p.Start; i < p.Start + p.Count; i++) { Bulbs[i].X += dx; Bulbs[i].Y += dy; }
                var w = Wires[p.Wire];
                for (var i = 0; i + 1 < w.Length; i += 2) { w[i] += dx; w[i + 1] += dy; }
                if (p.Strip >= 0) { Strips[p.Strip].X += dx; Strips[p.Strip].Y += dy; }
                moved = true;
            }
            return moved;
        }

        /// Forget the last frame (the next Render draws even if nothing changed).
        public void Invalidate() { lastSig = -1; }
    }
}
