using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace BoostBar
{
    static class LightsNative
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct BITMAPINFOHEADER { public int Size, Width, Height; public short Planes, BitCount; public int Compression, SizeImage, XPels, YPels, ClrUsed, ClrImportant; }
        [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFOHEADER bmi, uint usage, out IntPtr bits, IntPtr section, uint offset);
        [DllImport("gdi32.dll")] public static extern IntPtr CreateSolidBrush(int color);
        [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);
        [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint ms);
        [DllImport("user32.dll")] public static extern int FillRect(IntPtr dc, ref Native.RECT r, IntPtr brush);
        [DllImport("user32.dll")] public static extern bool SetLayeredWindowAttributes(IntPtr h, int key, byte alpha, int flags);
        [DllImport("user32.dll")] public static extern bool SetWindowDisplayAffinity(IntPtr h, uint affinity);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int max);
        public const int LWA_COLORKEY = 1;
        [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int ht, uint flags);
        public static bool MouseDown => (GetAsyncKeyState(1) & 0x8000) != 0 || (GetAsyncKeyState(2) & 0x8000) != 0;
        /// A window's true frame (without the invisible resize border).
        public static bool FrameOf(IntPtr h, out Native.RECT r) => DwmGetWindowAttribute(h, 9, out r, 16) == 0 || Native.GetWindowRect(h, out r);
        public delegate bool EnumProc(IntPtr h, IntPtr l);
        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr h);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attr, out Native.RECT r, int size);
        [DllImport("dwmapi.dll", EntryPoint = "DwmGetWindowAttribute")] public static extern int DwmGetWindowInt(IntPtr h, int attr, out int v, int size);

        /// The frames of the app windows on screen, front window first (what the lights hang over).
        public static List<KeyValuePair<IntPtr, Native.RECT>> AppWindows()
        {
            var o = new List<KeyValuePair<IntPtr, Native.RECT>>();
            // BoostBar's own Settings and About windows count like any other: they get a string, and they hide strings behind
            // them. (The lights, the snow, the strip and the string editor are tool windows or untitled, so they are skipped.)
            EnumWindows((h, l) =>
            {
                if (o.Count >= 24 || !IsWindowVisible(h) || IsIconic(h) || GetWindowTextLength(h) == 0) return true;
                if ((Native.GetWindowLong(h, -20) & Native.WS_EX_TOOLWINDOW) != 0) return true;
                if (DwmGetWindowInt(h, 14, out var cloaked, 4) == 0 && cloaked != 0) return true;       // on another desktop, or a suspended app
                var name = new StringBuilder(64); GetClassName(h, name, 64);
                var c = name.ToString();
                if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd") return true;
                if (DwmGetWindowAttribute(h, 9, out var r, 16) != 0 && !Native.GetWindowRect(h, out r)) return true;
                if (r.Width > 150 && r.Height > 80) o.Add(new KeyValuePair<IntPtr, Native.RECT>(h, r));
                return true;
            }, IntPtr.Zero);
            return o;
        }
        public const uint WDA_EXCLUDEFROMCAPTURE = 0x11;
        public static int ClickThrough => Native.WS_EX_LAYERED | Native.WS_EX_TRANSPARENT | Native.WS_EX_TOOLWINDOW | Native.WS_EX_NOACTIVATE | Native.WS_EX_TOPMOST;

        [DllImport("user32.dll")] static extern bool SystemParametersInfo(int action, int param, out bool value, int winIni);

        /// Windows' "Animation effects" is off (Settings > Accessibility > Visual effects): the pattern holds still and
        /// no snow falls.
        public static bool ReduceMotion { get { try { return SystemParametersInfo(0x1042, 0, out var on, 0) && !on; } catch { return false; } } }

        /// Running on battery: the lights and the snow step 15 times a second instead of 30.
        public static bool OnBattery => SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Offline;

        /// Another program's window covers a whole screen (a game, a video): the lights stay out of its way.
        public static bool FullScreenAppInFront()
        {
            var h = Native.GetForegroundWindow();
            if (h == IntPtr.Zero || !Native.GetWindowRect(h, out var r)) return false;
            var name = new StringBuilder(64); GetClassName(h, name, 64);
            var c = name.ToString();
            if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd" || c.StartsWith("WindowsForms")) return false;
            return Screen.AllScreens.Any(s => r.Left <= s.Bounds.Left && r.Top <= s.Bounds.Top && r.Right >= s.Bounds.Right && r.Bottom >= s.Bounds.Bottom);
        }
    }

    /// A click-through window showing one strip of the lights (per-pixel alpha, through UpdateLayeredWindow).
    sealed unsafe class LightStripWindow : Form
    {
        IntPtr memDC, dib, bits, oldBmp; int dibW, dibH;
        /// How solid every strip is shown, 0...255 (the Transparency slider).
        public static byte Alpha = 255;

        /// At the bottom of the window stack (true) or on top of everything; `Placed` once that has been applied.
        public bool Low, Placed;
        public LightStripWindow()
        {
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; StartPosition = FormStartPosition.Manual; TopMost = true;
        }
        protected override bool ShowWithoutActivation => true;
        protected override CreateParams CreateParams { get { var cp = base.CreateParams; cp.ExStyle |= LightsNative.ClickThrough; return cp; } }

        void Ensure(int w, int h)
        {
            if (w == dibW && h == dibH && dib != IntPtr.Zero) return;
            Free();
            var screen = Native.GetDC(IntPtr.Zero);
            memDC = Native.CreateCompatibleDC(screen);
            Native.ReleaseDC(IntPtr.Zero, screen);
            var bi = new LightsNative.BITMAPINFOHEADER { Size = 40, Width = w, Height = -h, Planes = 1, BitCount = 32 };
            dib = LightsNative.CreateDIBSection(memDC, ref bi, 0, out bits, IntPtr.Zero, 0);
            oldBmp = Native.SelectObject(memDC, dib);
            dibW = w; dibH = h;
        }

        /// Moves the window without drawing anything (its picture stays as it is).
        public void MoveTo(int x, int y) { if (IsHandleCreated) LightsNative.SetWindowPos(Handle, IntPtr.Zero, x, y, 0, 0, 0x0001 | 0x0004 | 0x0010); }

        void Free()
        {
            if (memDC != IntPtr.Zero) { Native.SelectObject(memDC, oldBmp); Native.DeleteDC(memDC); memDC = IntPtr.Zero; }
            if (dib != IntPtr.Zero) { Native.DeleteObject(dib); dib = IntPtr.Zero; }
        }

        /// Shows a premultiplied BGRA buffer at (x, y) on the desktop, each buffer pixel `k` screen pixels square.
        public void Present(byte[] buf, int pw, int ph, int k, int x, int y)
        {
            if (!IsHandleCreated) return;
            int w = pw * k, h = ph * k;
            Ensure(w, h);
            if (bits == IntPtr.Zero) return;
            fixed (byte* src = buf)
            {
                if (k == 1) Buffer.MemoryCopy(src, (void*)bits, (long)w * h * 4, (long)w * h * 4);
                else
                {
                    var d = (uint*)bits; var s = (uint*)src;
                    for (var yy = 0; yy < ph; yy++)
                    {
                        var row = d + (long)yy * k * w;
                        for (var xx = 0; xx < pw; xx++) { var v = s[yy * pw + xx]; for (var i = 0; i < k; i++) row[xx * k + i] = v; }
                        for (var i = 1; i < k; i++) Buffer.MemoryCopy(row, row + (long)i * w, (long)w * 4, (long)w * 4);
                    }
                }
            }
            var size = new Native.SIZE(w, h); var srcPt = new Native.POINT(0, 0); var dst = new Native.POINT(x, y);
            var blend = new Native.BLENDFUNCTION { BlendOp = 0, BlendFlags = 0, SourceConstantAlpha = Alpha, AlphaFormat = 1 };
            Native.UpdateLayeredWindow(Handle, IntPtr.Zero, ref dst, ref size, memDC, ref srcPt, 0, ref blend, Native.ULW_ALPHA);
        }

        protected override void Dispose(bool disposing) { Free(); base.Dispose(disposing); }
    }

    /// One display's snow: a click-through window keyed on one colour, with only the flakes' own pixels repainted.
    ///
    /// Flakes sit at a depth from 0 (far: small, slow, grey) to 1 (near: big, fast, white). The pointer stirs a coarse
    /// grid of wind as it moves; every flake drifts on it, but by depth: the near ones are swept along, the middle ones
    /// nudged, the far ones barely notice.
    sealed class SnowWindow : Form
    {
        struct Flake { public double X, Y, Vx, Vy, Z, Size, Phase; public int Lx, Ly, Ls; }
        const int Key = 0x00010001;      // COLORREF of the transparent colour (R 1, G 0, B 1)
        const int GW = 32, GH = 18;
        readonly Screen screen; readonly double scale, w, h, ground;
        Flake[] flakes = new Flake[0];
        public int Level; bool retro, piles;
        readonly double[] wind = new double[GW * GH * 2]; bool windAlive;
        readonly double[] heights; readonly int[] drawn;
        // the drifts' surface, one screen pixel column at a time (a smooth line instead of 4-point steps)
        int[] drawnPx = new int[0]; double[] smooth = new double[0];
        const double Col = 4;
        Point? lastMouse;
        /// The weather's wind: a steady sideways drift (points a second) and how much stronger the gusts are than usual.
        public double Drift, GustScale = 1;
        /// Little whirls shed behind the moving pointer, alternately to its left and right.
        struct Eddy { public double X, Y, Vx, Vy, Spin, Age; }
        readonly List<Eddy> eddies = new List<Eddy>();
        double eddyTravel, eddySide = 1;
        const double EddyLife = 1.7, EddyRadius = 55;
        LRand rng = new LRand(0x2545F4914F6CDD1DUL);
        readonly IntPtr keyBrush = LightsNative.CreateSolidBrush(Key);
        readonly IntPtr[] brushes = { LightsNative.CreateSolidBrush(0x00B4A8A0), LightsNative.CreateSolidBrush(0x00E6DCD6), LightsNative.CreateSolidBrush(0x00FFFFFF) };
        readonly IntPtr pileBrush = LightsNative.CreateSolidBrush(0x00FFFAF5);

        public SnowWindow(Screen s, double scale)
        {
            screen = s; this.scale = scale;
            w = s.Bounds.Width / scale; h = s.Bounds.Height / scale; ground = (s.WorkingArea.Bottom - s.Bounds.Top) / scale;
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; StartPosition = FormStartPosition.Manual; TopMost = true;
            BackColor = Color.FromArgb(1, 0, 1);
            Bounds = s.Bounds;
            heights = new double[(int)(w / Col) + 2]; drawn = new int[heights.Length];
        }
        protected override bool ShowWithoutActivation => true;
        protected override CreateParams CreateParams { get { var cp = base.CreateParams; cp.ExStyle |= LightsNative.ClickThrough; return cp; } }
        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            LightsNative.SetLayeredWindowAttributes(Handle, Key, 0, LightsNative.LWA_COLORKEY);
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.Clear(BackColor);
            for (var i = 0; i < flakes.Length; i++) flakes[i].Ls = 0;
            Array.Clear(drawn, 0, drawn.Length);
            Array.Clear(drawnPx, 0, drawnPx.Length);
        }

        public void Configure(int level, bool retro, bool piles)
        {
            this.piles = piles;
            if (level == Level && retro == this.retro) return;
            if (retro != this.retro && IsHandleCreated) Invalidate();   // the drifts switch between steps and a smooth line
            Level = level; this.retro = retro;
            var want = level == 0 ? 0 : Math.Min(900, (int)(w * h / 9000 * new[] { 0, 1, 2.2, 4.5 }[Math.Min(3, level)]));
            var old = flakes.Length;
            if (IsHandleCreated && want < old) Invalidate();
            Array.Resize(ref flakes, want);
            for (var i = old; i < want; i++) Spawn(ref flakes[i], true);
        }

        void Spawn(ref Flake f, bool anywhere)
        {
            f.Z = rng.Next(); f.X = rng.Next() * w;
            f.Y = anywhere ? rng.Next() * ground : -6 - rng.Next() * 30;
            f.Phase = rng.Next() * 6.283; f.Size = 1.4 + 3.2 * f.Z * f.Z; f.Vx = 0; f.Vy = 20 + 55 * f.Z;
        }

        /// Advances the snow. Returns false once it is switched off and nothing is left on screen.
        public bool Step(double dt, double t, Point mouse, bool wisps)
        {
            if (!IsHandleCreated) return Level > 0;
            double mx = (mouse.X - screen.Bounds.Left) / scale, my = (mouse.Y - screen.Bounds.Top) / scale;
            var inside = mx >= 0 && my >= 0 && mx <= w && my <= h;
            double mvx = 0, mvy = 0;
            if (lastMouse.HasValue && dt > 0) { mvx = (mouse.X - lastMouse.Value.X) / scale / dt; mvy = (mouse.Y - lastMouse.Value.Y) / scale / dt; }
            lastMouse = mouse;
            var mspeed = Math.Sqrt(mvx * mvx + mvy * mvy);
            // eddies: every so often along its path a fast pointer leaves a whirl spinning off to one side, then the other
            for (var i = eddies.Count - 1; i >= 0; i--)
            {
                var e = eddies[i]; e.Age += dt; e.X += e.Vx * dt; e.Y += e.Vy * dt;
                if (e.Age > EddyLife) eddies.RemoveAt(i); else eddies[i] = e;
            }
            if (wisps && inside && mspeed > 60 && mspeed < 20000 && flakes.Length > 0)
            {
                eddyTravel += mspeed * dt;
                if (eddyTravel > 75)
                {
                    eddyTravel = 0; eddySide = -eddySide;
                    double eux = mvx / mspeed, euy = mvy / mspeed;
                    if (eddies.Count >= 12) eddies.RemoveAt(0);
                    eddies.Add(new Eddy { X = mx - euy * 30 * eddySide, Y = my + eux * 30 * eddySide, Vx = mvx * 0.12, Vy = mvy * 0.12, Spin = eddySide * Math.Min(mspeed, 1800) * 0.24 });
                }
            }
            double cw = w / GW, ch = h / GH;

            // the pointer stirs the air: a push along its path, and a shove outwards on either side of it
            if (wisps && inside && mspeed > 30 && flakes.Length > 0)
            {
                double ux = mvx / mspeed, uy = mvy / mspeed, nx = -uy, ny = ux, R = 120, sp = Math.Min(mspeed, 2400);
                int x0 = Math.Max(0, (int)((mx - R) / cw)), x1 = Math.Min(GW - 1, (int)((mx + R) / cw)), y0 = Math.Max(0, (int)((my - R) / ch)), y1 = Math.Min(GH - 1, (int)((my + R) / ch));
                for (var gy = y0; gy <= y1; gy++)
                    for (var gx = x0; gx <= x1; gx++)
                    {
                        double rx = (gx + 0.5) * cw - mx, ry = (gy + 0.5) * ch - my, dist = Math.Sqrt(rx * rx + ry * ry);
                        if (dist > R) continue;
                        double fall = (1 - dist / R) * (1 - dist / R), side = Math.Max(-1, Math.Min(1, (rx * nx + ry * ny) / 45)), gain = Math.Min(1, dt * 12);
                        var i = (gy * GW + gx) * 2;
                        wind[i] = Math.Max(-900, Math.Min(900, wind[i] + fall * sp * (ux * 0.5 + nx * side * 0.42) * gain));
                        wind[i + 1] = Math.Max(-900, Math.Min(900, wind[i + 1] + fall * sp * (uy * 0.5 + ny * side * 0.42) * gain));
                        windAlive = true;
                    }
            }
            if (windAlive)
            {
                double keep = Math.Exp(-dt / 0.75), most = 0;
                for (var i = 0; i < wind.Length; i++) { wind[i] *= keep; most = Math.Max(most, Math.Abs(wind[i])); }
                if (most < 0.5) { windAlive = false; Array.Clear(wind, 0, wind.Length); }
            }

            var dc = Native.GetDC(Handle);
            try
            {
                double gust = 10 * Math.Sin(t * 0.13) + 7 * Math.Sin(t * 0.31 + 1), pull = Math.Min(1, dt * 3.5);
                var unit = retro ? (int)Math.Max(1, Math.Round(3 * scale)) : 1;
                for (var i = 0; i < flakes.Length; i++)
                {
                    var f = flakes[i];
                    double wx = 0, wy = 0;
                    if (windAlive)
                    {
                        int gx = Math.Max(0, Math.Min(GW - 1, (int)(f.X / cw))), gy = Math.Max(0, Math.Min(GH - 1, (int)(f.Y / ch)));
                        var k = 0.12 + 0.88 * f.Z * f.Z;         // layered: the near flakes ride the wind, the far ones barely feel it
                        wx = wind[(gy * GW + gx) * 2] * k; wy = wind[(gy * GW + gx) * 2 + 1] * k;
                    }
                    if (eddies.Count > 0)
                    {
                        // each whirl carries the flakes round it (fastest at its rim, fading as it ages), again by depth
                        var ek = 0.12 + 0.88 * f.Z * f.Z;
                        foreach (var ed in eddies)
                        {
                            double edx = f.X - ed.X, edy = f.Y - ed.Y, r2 = edx * edx + edy * edy;
                            if (r2 > EddyRadius * EddyRadius * 6 || r2 < 1) continue;
                            double er = Math.Sqrt(r2), q = er / EddyRadius;
                            var swirl = ed.Spin * (1 - ed.Age / EddyLife) * q * Math.Exp(0.5 * (1 - q * q)) * ek / er;
                            wx -= edy * swirl; wy += edx * swirl;
                        }
                    }
                    var tx = wx + Math.Sin(t * 0.8 + f.Phase) * (5 + 9 * f.Z) + gust * GustScale * (0.3 + 0.7 * f.Z) + Drift * (0.35 + 0.65 * f.Z);
                    f.Vx += (tx - f.Vx) * pull; f.Vy += (20 + 55 * f.Z + wy - f.Vy) * pull;
                    f.X += f.Vx * dt; f.Y += f.Vy * dt;
                    if (f.X < -8) f.X += w + 16; else if (f.X > w + 8) f.X -= w + 16;
                    var c = Math.Max(0, Math.Min(heights.Length - 1, (int)(f.X / Col)));
                    if (f.Y >= ground - heights[c] || f.Y < -80)
                    {
                        if (f.Y > 0 && piles && Level > 0 && heights[c] < 44)
                        {
                            var add = f.Size * 0.45;
                            heights[c] += add * 0.5;
                            if (c > 0) heights[c - 1] += add * 0.25;
                            if (c + 1 < heights.Length) heights[c + 1] += add * 0.25;
                        }
                        Spawn(ref f, false);
                    }
                    // repaint just this flake: its old square back to the key colour, its new one in its depth's shade
                    int s = retro ? unit * (f.Z > 0.72 ? 2 : 1) : Math.Max(1, (int)Math.Round(f.Size * scale * 0.8));
                    int nx2 = (int)(f.X * scale), ny2 = (int)(f.Y * scale);
                    if (retro) { nx2 = nx2 / unit * unit; ny2 = ny2 / unit * unit; }
                    if (f.Ls > 0 && (nx2 != f.Lx || ny2 != f.Ly || s != f.Ls)) { var o = new Native.RECT { Left = f.Lx, Top = f.Ly, Right = f.Lx + f.Ls, Bottom = f.Ly + f.Ls }; LightsNative.FillRect(dc, ref o, keyBrush); }
                    if (ny2 < (ground - heights[c]) * scale - s)
                    {
                        var r = new Native.RECT { Left = nx2, Top = ny2, Right = nx2 + s, Bottom = ny2 + s };
                        LightsNative.FillRect(dc, ref r, brushes[f.Z < 0.35 ? 0 : (f.Z < 0.7 ? 1 : 2)]);
                        f.Lx = nx2; f.Ly = ny2; f.Ls = s;
                    }
                    else f.Ls = 0;
                    flakes[i] = f;
                }

                // the drifts: they slump to a natural slope, the pointer brushes them away, and they melt once the snow stops
                var tall = heights.Max();
                if (tall > 0)
                {
                    if (!piles || Level == 0)
                    {
                        var keep = Math.Exp(-dt / 1.6);
                        for (var i = 0; i < heights.Length; i++) heights[i] = heights[i] < 0.3 ? 0 : heights[i] * keep;
                    }
                    else
                    {
                        for (var i = 0; i + 1 < heights.Length; i++)
                        {
                            var d = heights[i] - heights[i + 1];
                            if (Math.Abs(d) > 1.4) { var m = (Math.Abs(d) - 1.4) * 0.25 * (d > 0 ? 1 : -1); heights[i] -= m; heights[i + 1] += m; }
                        }
                        var c = (int)(mx / Col);
                        if (inside && mspeed > 20 && c >= 0 && c < heights.Length && my > ground - heights[c] - 10)
                            for (var j = Math.Max(0, c - 5); j <= Math.Min(heights.Length - 1, c + 5); j++)
                                if (heights[j] > 0.2) heights[j] *= 1 - 0.6 * (1 - Math.Abs(j - c) / 6.0);
                    }
                }
                int gpx = (int)(ground * scale), colPx = Math.Max(1, (int)Math.Round(Col * scale));
                if (!retro) { DrawSmoothDrifts(dc, gpx, colPx); return Level > 0 || heights.Max() > 0.3; }
                for (var i = 0; i < heights.Length; i++)
                {
                    var hp = (int)(heights[i] * scale);
                    if (retro) hp = hp / unit * unit;
                    if (hp == drawn[i]) continue;
                    var r = new Native.RECT { Left = i * colPx, Right = (i + 1) * colPx, Top = gpx - Math.Max(hp, drawn[i]), Bottom = gpx - Math.Min(hp, drawn[i]) };
                    LightsNative.FillRect(dc, ref r, hp > drawn[i] ? pileBrush : keyBrush);
                    drawn[i] = hp;
                }
            }
            finally { Native.ReleaseDC(Handle, dc); }
            return Level > 0 || heights.Max() > 0.3;
        }

        /// The drifts as a smooth surface: the column heights eased (a light 1-2-1 blur) and joined by straight runs,
        /// filled one pixel column at a time. Only the pixel columns whose height changed are touched.
        void DrawSmoothDrifts(IntPtr dc, int gpx, int colPx)
        {
            int n = heights.Length, px = n * colPx;
            if (drawnPx.Length != px) { drawnPx = new int[px]; smooth = new double[n]; }
            for (var i = 0; i < n; i++)
            {
                double l = heights[Math.Max(0, i - 1)], r = heights[Math.Min(n - 1, i + 1)];
                smooth[i] = (l + 2 * heights[i] + r) * 0.25;
            }
            var unitCol = 1.0 / colPx;
            for (var x = 0; x < px; x++)
            {
                var u = (x + 0.5) * unitCol - 0.5;          // column centres sit at whole numbers
                int i0 = (int)Math.Floor(u); double f = u - i0;
                if (i0 < 0) { i0 = 0; f = 0; } else if (i0 >= n - 1) { i0 = n - 1; f = 0; }
                var hv = i0 + 1 < n ? smooth[i0] + (smooth[i0 + 1] - smooth[i0]) * f : smooth[i0];
                var hp = hv < 0.25 ? 0 : (int)Math.Round(hv * scale);
                var was = drawnPx[x];
                if (hp == was) continue;
                var r = new Native.RECT { Left = x, Right = x + 1, Top = gpx - Math.Max(hp, was), Bottom = gpx - Math.Min(hp, was) };
                LightsNative.FillRect(dc, ref r, hp > was ? pileBrush : keyBrush);
                drawnPx[x] = hp;
            }
            Array.Clear(drawn, 0, drawn.Length);           // the stepped drawing is not on screen now
        }

        protected override void Dispose(bool disposing)
        {
            Native.DeleteObject(keyBrush); Native.DeleteObject(pileBrush);
            foreach (var b in brushes) Native.DeleteObject(b);
            base.Dispose(disposing);
        }
    }

    /// Listens the way a NightDriverStrip does (TCP, port 49152 unless changed), so NightDriverServer, NDSCPP or any
    /// other sender written for Dave Plummer's strips can drive the desktop string. Nothing is sent back. The wire
    /// format has no sign-in, so the listener is on this computer only unless the local network is chosen, and frame
    /// size and connection count are capped.
    sealed class LightStreamServer
    {
        public const int MaxClients = 4;
        readonly object gate = new object();
        TcpListener listener; string config = ""; bool bigEndian;
        readonly List<TcpClient> clients = new List<TcpClient>();
        readonly List<KeyValuePair<double, StreamFrame>> pending = new List<KeyValuePair<double, StreamFrame>>();
        readonly List<double> stamps = new List<double>();
        public double LastFrameAt;
        public bool Listening; public string Address = "", Error; public int Leds; public bool LooksSwapped;
        public int Clients { get { lock (gate) return clients.Count; } }
        public double Fps { get { lock (gate) { var now = Now; stamps.RemoveAll(s => now - s > 2); return stamps.Count / 2.0; } } }

        public static double Now => (DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;

        public void Start(int port, bool lan, bool big)
        {
            var key = port + "|" + lan + "|" + big;
            if (listener != null && key == config) return;
            Stop();
            config = key; bigEndian = big;
            try
            {
                var l = new TcpListener(lan ? IPAddress.Any : IPAddress.Loopback, port);
                l.Start();
                listener = l; Listening = true; Error = null; Address = (lan ? "every address" : "127.0.0.1") + ", port " + port;
                new Thread(() => AcceptLoop(l)) { IsBackground = true, Name = "lights-stream" }.Start();
            }
            catch (Exception e) { Listening = false; Error = "Couldn't listen on port " + port + ": " + e.Message; }
        }

        public void Stop()
        {
            try { listener?.Stop(); } catch { }
            listener = null; config = ""; Listening = false;
            lock (gate) { foreach (var c in clients) try { c.Close(); } catch { } clients.Clear(); pending.Clear(); stamps.Clear(); }
        }

        void AcceptLoop(TcpListener l)
        {
            while (true)
            {
                TcpClient c;
                try { c = l.AcceptTcpClient(); } catch { return; }
                lock (gate)
                {
                    if (clients.Count >= MaxClients) { c.Close(); continue; }
                    clients.Add(c);
                }
                new Thread(() => Read(c)) { IsBackground = true, Name = "lights-sender" }.Start();
            }
        }

        void Read(TcpClient c)
        {
            var parser = new StreamParser(bigEndian);
            var buf = new byte[1 << 16];
            try
            {
                var s = c.GetStream();
                while (true)
                {
                    var n = s.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    var frames = parser.Feed(buf, n);
                    if (frames.Count == 0) continue;
                    var now = Now;
                    lock (gate)
                    {
                        foreach (var f in frames)
                        {
                            if (f.Channel > 1) continue;       // channel 0 (all) and 1 are the desktop string
                            pending.Add(new KeyValuePair<double, StreamFrame>(f.Due(now), f));
                            stamps.Add(now); Leds = f.Count;
                        }
                        if (pending.Count > 240) pending.RemoveRange(0, pending.Count - 240);
                        LooksSwapped = false;
                    }
                }
            }
            catch (StreamException e) { Error = "A sender was dropped: " + e.Message; LooksSwapped = parser.LooksSwapped; }
            catch { }
            finally { try { c.Close(); } catch { } lock (gate) clients.Remove(c); }
        }

        /// The newest frame whose time has come (earlier ones that are also due are skipped).
        public StreamFrame Next(double now)
        {
            lock (gate)
            {
                StreamFrame found = null;
                while (pending.Count > 0 && pending[0].Key <= now) { found = pending[0].Value; pending.RemoveAt(0); }
                if (found != null) LastFrameAt = now;
                return found;
            }
        }
    }

    /// Sends the bulbs' colours to the computer's RGB hardware through OpenRGB (its SDK server, port 6742 unless
    /// changed): connects as a client, learns each device's LED count, puts each in its direct mode and then updates
    /// its LEDs about twenty times a second while the colours change. OpenRGB has to be running with its SDK server on.
    sealed class OpenRGBClient
    {
        readonly object gate = new object();
        TcpClient tcp; NetworkStream ns;
        OpenRGBProto.Device[] devices = new OpenRGBProto.Device[0];
        bool ready, connecting; string target = "";
        DateTime lastTry = DateTime.MinValue, lastSent = DateTime.MinValue; long lastHash;
        public string Status = "Off.";

        public void Stop()
        {
            lock (gate) { try { tcp?.Close(); } catch { } tcp = null; ns = null; ready = false; target = ""; }
            Status = "Off.";
        }

        void Send(byte[] b) { lock (gate) { try { ns?.Write(b, 0, b.Length); } catch { Drop("OpenRGB closed the connection; trying again shortly."); } } }
        void Drop(string why) { lock (gate) { try { tcp?.Close(); } catch { } tcp = null; ns = null; ready = false; } Status = why; }

        /// Called every frame while the option is on: (re)connects when needed, and sends the colours when they change.
        public void Push(Led[] leds, bool on, double scale, string address)
        {
            var now = DateTime.UtcNow;
            OpenRGBProto.Device[] list;
            lock (gate)
            {
                if (address != target) { try { tcp?.Close(); } catch { } tcp = null; ns = null; ready = false; target = address; lastTry = DateTime.MinValue; }
                if (tcp == null)
                {
                    if (!connecting && (now - lastTry).TotalSeconds > 5) { lastTry = now; connecting = true; new Thread(() => Connect(address)) { IsBackground = true, Name = "lights-openrgb" }.Start(); }
                    return;
                }
                if (!ready || (now - lastSent).TotalSeconds < 0.05) return;
                long hash = on ? 1 : 0;
                foreach (var l in leds) hash = (hash * 31 + (long)(l.B * 255) * 65537 + (long)l.C.R * 257 + (long)l.C.G * 17 + (long)l.C.B) & 0x7FFFFFFFFFFFL;
                if (hash == lastHash && (now - lastSent).TotalSeconds < 2) return;
                lastHash = hash; lastSent = now; list = devices;
            }
            for (var i = 0; i < list.Length; i++)
                if (list[i] != null && list[i].Leds > 0) Send(OpenRGBProto.Packet(i, OpenRGBProto.UpdateLEDs, OpenRGBProto.LedData(OpenRGBProto.Colors(leds, list[i].Leds, on, scale))));
        }

        static byte[] ReadExact(NetworkStream s, int n)
        {
            var b = new byte[n]; var got = 0;
            while (got < n) { var r = s.Read(b, got, n - got); if (r <= 0) throw new IOException("closed"); got += r; }
            return b;
        }

        void Connect(string address)
        {
            var parts = address.Split(':'); var host = parts[0].Length > 0 ? parts[0] : "127.0.0.1";
            var port = parts.Length > 1 && int.TryParse(parts[1], out var p) ? p : 6742;
            var where = host + ":" + port;
            try
            {
                Status = "Looking for OpenRGB at " + where + "…";
                var c = new TcpClient();
                if (!c.ConnectAsync(host, port).Wait(2000)) { c.Close(); throw new IOException("no answer"); }
                NetworkStream s;
                lock (gate) { tcp = c; ns = s = c.GetStream(); ready = false; devices = new OpenRGBProto.Device[0]; connecting = false; }
                Send(OpenRGBProto.Packet(0, OpenRGBProto.SetName, System.Text.Encoding.ASCII.GetBytes("BoostBar\0")));
                Send(OpenRGBProto.Packet(0, OpenRGBProto.RequestCount));
                while (true)
                {
                    var h = ReadExact(s, 16);
                    if (h[0] != 79 || h[1] != 82 || h[2] != 71 || h[3] != 66) { Drop("That isn't an OpenRGB SDK server."); return; }
                    int dev = BitConverter.ToInt32(h, 4), size = BitConverter.ToInt32(h, 12); var id = BitConverter.ToUInt32(h, 8);
                    if (size < 0 || size > 4000000) { Drop("OpenRGB sent something BoostBar couldn't read."); return; }
                    var data = ReadExact(s, size);
                    if (id == OpenRGBProto.RequestCount && data.Length >= 4)
                    {
                        var n = Math.Min(64, data[0] | data[1] << 8);
                        lock (gate) { devices = new OpenRGBProto.Device[n]; if (n == 0) ready = true; }
                        if (n == 0) Status = "Connected to OpenRGB, which reports no devices.";
                        for (var i = 0; i < n; i++) Send(OpenRGBProto.Packet(i, OpenRGBProto.RequestData));
                    }
                    else if (id == OpenRGBProto.RequestData && dev >= 0 && dev < devices.Length)
                    {
                        var all = false;
                        lock (gate) { devices[dev] = OpenRGBProto.ParseController(data) ?? new OpenRGBProto.Device { Name = "a device BoostBar couldn't read", Leds = 0 }; all = devices.All(x => x != null); }
                        if (all)
                        {
                            for (var i = 0; i < devices.Length; i++) Send(OpenRGBProto.Packet(i, OpenRGBProto.SetCustomMode));
                            lock (gate) { ready = true; lastHash = 0; }
                            Status = "Connected to OpenRGB: " + string.Join(", ", devices.Select(x => x.Name + " (" + x.Leds + " LEDs)")) + ".";
                        }
                    }
                    else if (id == OpenRGBProto.ListUpdated) { lock (gate) ready = false; Send(OpenRGBProto.Packet(0, OpenRGBProto.RequestCount)); }
                }
            }
            catch
            {
                lock (gate) connecting = false;
                Drop("OpenRGB isn't answering at " + where + ". Start OpenRGB and its SDK server; BoostBar tries again every few seconds.");
            }
        }
    }

    /// DMX over IP: listens for Art-Net (UDP 6454) and sACN / E1.31 (UDP 5568, with the multicast groups of universes
    /// 1 to 8 joined when the local network is allowed). On this computer only unless the local network is chosen.
    sealed class LightDMXServer
    {
        readonly object gate = new object();
        readonly List<UdpClient> socks = new List<UdpClient>();
        readonly DMXState state = new DMXState();
        readonly List<double> stamps = new List<double>();
        double lastAt; string config = "", error;

        public bool Live { get { lock (gate) return LightStreamServer.Now - lastAt < 5; } }
        public void Fill(Led[] leds, int first, bool rgbw) { lock (gate) state.Fill(leds, state.First(first), rgbw); }

        public void Start(bool lan)
        {
            if (socks.Count > 0 && config == lan.ToString()) return;
            Stop(); config = lan.ToString(); error = null;
            foreach (var port in new[] { 6454, 5568 })
                try
                {
                    var u = new UdpClient(); u.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    u.Client.Bind(new IPEndPoint(lan ? IPAddress.Any : IPAddress.Loopback, port));
                    if (lan && port == 5568) for (var g = 1; g <= 8; g++) try { u.JoinMulticastGroup(IPAddress.Parse("239.255.0." + g)); } catch { }
                    socks.Add(u);
                    Listen(u);
                }
                catch (Exception e) { error = "Couldn't listen on UDP port " + port + ": " + e.Message; }
        }

        void Listen(UdpClient u)
        {
            try
            {
                u.BeginReceive(r =>
                {
                    try
                    {
                        var from = new IPEndPoint(IPAddress.Any, 0);
                        var p = DMXPacket.Parse(u.EndReceive(r, ref from));
                        if (p != null) lock (gate) { state.Take(p); lastAt = LightStreamServer.Now; stamps.Add(lastAt); if (stamps.Count > 400) stamps.RemoveRange(0, 200); }
                    }
                    catch (ObjectDisposedException) { return; }
                    catch { }
                    Listen(u);
                }, null);
            }
            catch { }
        }

        public void Stop()
        {
            foreach (var u in socks) try { u.Close(); } catch { }
            socks.Clear(); config = "";
            lock (gate) { state.Universes.Clear(); stamps.Clear(); lastAt = 0; }
        }

        public string Status
        {
            get
            {
                lock (gate)
                {
                    if (socks.Count == 0) return error ?? "Starting…";
                    var now = LightStreamServer.Now; var pps = stamps.Count(s => now - s < 2) / 2;
                    var o = "Listening for Art-Net (UDP 6454) and sACN (UDP 5568).";
                    o += state.Universes.Count == 0 || !(now - lastAt < 5) ? " Nothing heard." : " Hearing universe" + (state.Universes.Count == 1 ? " " : "s ") + string.Join(", ", state.Universes.Keys.OrderBy(k => k)) + ", " + pps + " packets a second.";
                    return error == null ? o : o + " " + error;
                }
            }
        }
    }

    /// The holiday lights on the desktop: the strip windows, the snow behind them, and the timers that run both.
    /// Nothing here runs while the lights are switched off in Settings.
    sealed class LightsController
    {
        public static readonly LightsController Shared = new LightsController();
        public readonly LightEngine Engine = new LightEngine((ulong)DateTime.UtcNow.Ticks | 1);
        readonly GaugeDriver gauge = new GaugeDriver();
        public readonly LightStreamServer Stream = new LightStreamServer();
        /// A meter's reading, 0...1 (a BoostMetric value, or -1 for whatever the boost gauge reads). Set by the app.
        public Func<int, double> Reading;
        public readonly LightDMXServer Dmx = new LightDMXServer();
        public readonly OpenRGBClient OpenRGB = new OpenRGBClient();

        sealed class Display { public Screen Screen; public LightScene Scene; public List<LightStripWindow> Windows = new List<LightStripWindow>(); public double Scale; public LightScene.Span[] Spans; public string SpanKey; public bool Shown; }
        readonly List<Display> displays = new List<Display>();
        readonly List<SnowWindow> snow = new List<SnowWindow>();
        string layoutKey = "", snowKey = "";
        System.Windows.Forms.Timer timer, snowTimer;
        DateTime last = DateTime.UtcNow, snowLast = DateTime.UtcNow, checkedAt, windowsAt, lastDownAt;
        IntPtr dragWindow; Native.RECT dragRect; bool wasDown;
        // swinging: how far the dragged window moved this step and how fast it was going, and the pointer
        /// The time the icicle drip runs on.
        static readonly System.Diagnostics.Stopwatch DripWatch = System.Diagnostics.Stopwatch.StartNew();
        double dragMovedX, dragMovedY, dragVelX, dragVelY, pointerVelX, pointerVelY; Point? pointerWas;

        /// Lets everything that pushes the bulbs act for `dt` seconds. True while any bulb is still moving.
        bool SwingAll(double dt)
        {
            var step = Math.Max(0.001, Math.Min(dt, 0.064));
            // the dragged window's speed, and from its change the pull on its strings
            double vx = dragMovedX / step, vy = dragMovedY / step;
            var push = new LightScene.Push { Tag = dragWindow.ToInt64(), Pointer = true };
            push.Ax = Math.Max(-30000, Math.Min(30000, (vx - dragVelX) / step)); push.Ay = Math.Max(-30000, Math.Min(30000, (vy - dragVelY) / step));
            dragVelX = vx; dragVelY = vy; dragMovedX = 0; dragMovedY = 0;
            var m = Cursor.Position;
            var active = false;
            foreach (var d in displays)
            {
                if (!d.Scene.CanSwing) continue;
                var unit = Math.Max(0.1, d.Scale);
                if (pointerWas.HasValue && dt < 0.2) { pointerVelX = (m.X - pointerWas.Value.X) / unit / step; pointerVelY = (m.Y - pointerWas.Value.Y) / unit / step; } else { pointerVelX = 0; pointerVelY = 0; }
                push.Px = (m.X - d.Screen.Bounds.Left) / unit; push.Py = (m.Y - d.Screen.Bounds.Top) / unit; push.Pvx = pointerVelX; push.Pvy = pointerVelY;
                if (d.Scene.SwingStep(step, push)) active = true;
            }
            pointerWas = m;
            return active;
        }

        /// The pointer is over a string (so a string that hangs still should wake up for it).
        bool PointerOverString()
        {
            var m = Cursor.Position;
            foreach (var d in displays)
            {
                if (!d.Scene.CanSwing) continue;
                var unit = Math.Max(0.1, d.Scale);
                double x = (m.X - d.Screen.Bounds.Left) / unit, y = (m.Y - d.Screen.Bounds.Top) / unit;
                foreach (var st in d.Scene.Strips) if (x >= st.X && x <= st.X + st.W && y >= st.Y && y <= st.Y + st.H) return true;
            }
            return false;
        }
        /// How long the last full look at the window list took, in milliseconds.
        public double ScanMs;
        /// The snow the weather calls for right now, 0...3 (set by the app; 0 while the weather gauge is off).
        public Func<int> WeatherSnow;
        /// The weather's wind: speed, the compass direction it blows from, and gust (metres a second); null when unknown.
        public Func<double[]> WeatherWind;
        double windAt = -100;
        DateTime weatherAt; int weatherLevel = -1;
        /// The snow to show: the chosen amount, or what the weather is doing.
        public int SnowLevel => LightPrefs.Snow >= 4 ? Math.Max(0, Math.Min(3, WeatherSnow?.Invoke() ?? 0)) : LightPrefs.Snow;
        double acc, hang, lit, snowClock, snowing; int quiet; bool hidden, locked, watching;
        Led[] frameLeds = new Led[0];
        StreamFrame streamFrame;

        public int BulbCount => displays.Count > 0 ? displays[0].Scene.Bulbs.Length : 0;
        bool WantHung => LightPrefs.Enabled && (LightPrefs.On || LightPrefs.SwitchMode == 0);
        bool WantLit => LightPrefs.Enabled && LightPrefs.On;
        /// A string is on its way up or down, or its bulbs are switching on or off.
        bool Animating => LightPrefs.Enabled && ((WantLit ? lit < 1 : lit > 0) || (WantHung ? hang < 1 : hang > 0));
        // Windows' timers tick about every 15.6 ms, so "16 ms" frames land unevenly. While a string moves (or a window
        // is dragged) the system timer is set to 1 ms so they come every 16 ms; it goes back as soon as that ends.
        bool fineTimer;
        void FineTimer(bool on)
        {
            if (on == fineTimer) return;
            fineTimer = on;
            if (on) LightsNative.timeBeginPeriod(1); else LightsNative.timeEndPeriod(1);
        }
        double stepAt = -1;

        static double DpiScale() { using (var g = Graphics.FromHwnd(IntPtr.Zero)) return Math.Max(1, g.DpiX / 96.0); }
        static Screen[] Screens() => LightPrefs.AllDisplays ? Screen.AllScreens : new[] { Screen.PrimaryScreen };

        /// Bring everything in line with the settings (called at launch and on any change).
        public void Apply()
        {
            LightPrefs.Migrate();      // cheap; catches the first December day on a PC that stays running
            if (!watching)
            {
                watching = true;
                Microsoft.Win32.SystemEvents.SessionSwitch += (s, e) =>
                {
                    if (e.Reason == Microsoft.Win32.SessionSwitchReason.SessionLock) locked = true;
                    else if (e.Reason == Microsoft.Win32.SessionSwitchReason.SessionUnlock) { locked = false; last = snowLast = DateTime.UtcNow; }
                };
                Microsoft.Win32.SystemEvents.DisplaySettingsChanged += (s, e) => { layoutKey = ""; snowKey = ""; Apply(); };
            }
            if (!LightPrefs.Enabled)
            {
                Teardown(); Stream.Stop(); Dmx.Stop(); OpenRGB.Stop();
                hang = 0; lit = 0;
                ApplySnow();
                // snow on its own still needs a slow tick: the weather's snow and stepping aside for full-screen apps
                if (LightPrefs.SnowActive)
                {
                    if (timer == null) { timer = new System.Windows.Forms.Timer { Interval = 33 }; timer.Tick += (s, e) => Step(); }
                    timer.Interval = 500; timer.Start();
                }
                else timer?.Stop();
                FineTimer(false);
                return;
            }
            Engine.Pattern = LightPrefs.Pattern; Engine.Palette = LightPrefs.Palette;
            LightStripWindow.Alpha = (byte)Math.Round(255 * (1 - Math.Max(0, Math.Min(90, LightPrefs.Transparency)) / 100));
            Engine.Intensity = Math.Max(0.1, Math.Min(1, LightPrefs.Intensity / 100)); Engine.Speed = Math.Max(0.1, Math.Min(1, LightPrefs.Speed / 100));
            if (LightPrefs.Source == LightSource.Stream) Stream.Start(LightPrefs.StreamPort, LightPrefs.StreamLAN, LightPrefs.StreamBigEndian);
            else { Stream.Stop(); streamFrame = null; }
            if (LightPrefs.Source == LightSource.Dmx) Dmx.Start(LightPrefs.StreamLAN); else Dmx.Stop();
            if (!LightPrefs.OpenRGB) OpenRGB.Stop();
            Rebuild();
            foreach (var d in displays) d.Scene.Invalidate();
            ApplySnow();
            quiet = 0;
            if (timer == null) { timer = new System.Windows.Forms.Timer { Interval = 33 }; timer.Tick += (s, e) => Step(); }
            FineTimer(Animating);
            timer.Interval = Animating ? 16 : 33; timer.Start();
        }

        static LightScene Make(Screen s, double scale, LightLook look, LightScene.Span[] spans) =>
            new LightScene(s.Bounds.Width / scale, s.Bounds.Height / scale, 0, (s.WorkingArea.Bottom - s.Bounds.Top) / scale, scale, look, spans);

        /// The extra strings on a display: the ones the user hung there, and (if chosen) the top of each app window.
        static LightScene.Span[] SpansFor(Screen s, int index, double scale)
        {
            double w = s.Bounds.Width / scale, h = s.Bounds.Height / scale;
            var o = new List<LightScene.Span>();
            foreach (var st in LightPrefs.Strings)
            {
                if (st.Display != index && !(st.Display >= Screen.AllScreens.Length && index == 0)) continue;
                double dx = (st.X1 - st.X0) * w, dy = (st.Y1 - st.Y0) * h;
                o.Add(new LightScene.Span { X0 = st.X0 * w, Y0 = st.Y0 * h, X1 = st.X1 * w, Y1 = st.Y1 * h, Sag = Math.Min(70, Math.Sqrt(dx * dx + dy * dy) * 0.08) + LightPrefs.Swag * 0.3 });
            }
            if (LightPrefs.OnWindows)
            {
                // the uncovered parts of the top edge of each app window, front window first
                var front = new List<Native.RECT>();
                foreach (var win in LightsNative.AppWindows())
                {
                    var r = win.Value;
                    var y = Math.Max(0, Math.Round((r.Top - s.Bounds.Top) / scale));
                    if (r.Top >= s.Bounds.Top - 12 && y < h - 30)
                    {
                        var parts = new List<double[]> { new double[] { r.Left, r.Right } };
                        foreach (var c in front)
                        {
                            if (!(c.Top <= r.Top && c.Bottom > r.Top + 2)) continue;
                            var next = new List<double[]>();
                            foreach (var part in parts)
                            {
                                if (c.Right <= part[0] || c.Left >= part[1]) { next.Add(part); continue; }
                                if (c.Left > part[0]) next.Add(new double[] { part[0], c.Left });
                                if (c.Right < part[1]) next.Add(new double[] { part[1] > c.Right ? c.Right : part[1], part[1] });
                            }
                            parts = next;
                        }
                        foreach (var part in parts)
                        {
                            double x0 = Math.Round((part[0] - s.Bounds.Left) / scale) + 8, x1 = Math.Round((part[1] - s.Bounds.Left) / scale) - 8;
                            // the bulbs hang below the edge, so a window in front that starts a little lower still has to hide them
                            var holes = front.Where(c => (c.Bottom - s.Bounds.Top) / scale > y - 6 && (c.Top - s.Bounds.Top) / scale < y + 160)
                                .Select(c => new[] { (c.Left - s.Bounds.Left) / scale, (c.Top - s.Bounds.Top) / scale, (c.Right - s.Bounds.Left) / scale, (c.Bottom - s.Bounds.Top) / scale }).ToArray();
                            if (x1 - x0 > 70 && x1 > 0 && x0 < w) o.Add(new LightScene.Span { X0 = x0, Y0 = y, X1 = x1, Y1 = y, Sag = LightPrefs.Swag * 0.3, Tag = win.Key.ToInt64(), Holes = holes });
                        }
                    }
                    front.Add(r);
                }
            }
            return o.ToArray();
        }

        void Rebuild()
        {
            var look = LightLook.Current; var list = Screens(); var scale = DpiScale();
            var key = look.Key + "|" + LightPrefs.Layer + "|" + LightStringEditor.IsOpen + "|" + LightPrefs.HideFromCapture + "|" + scale + "|" + string.Join(";", list.Select(s => s.Bounds + "" + s.WorkingArea));
            if (key != layoutKey)
            {
                layoutKey = key;
                Teardown(false);
                for (var i = 0; i < list.Length; i++)
                {
                    var sp = SpansFor(list[i], i, scale);
                    displays.Add(new Display { Screen = list[i], Scale = scale, Spans = sp, SpanKey = string.Join(";", sp.Select(x => x.Key)), Scene = Make(list[i], scale, look, sp) });
                }
            }
            else
            {
                // only the strings changed (a window moved, or one was hung): that display gets a new scene
                for (var i = 0; i < displays.Count; i++)
                {
                    var d = displays[i];
                    var sp = SpansFor(d.Screen, i, scale); var k = string.Join(";", sp.Select(x => x.Key));
                    if (k == d.SpanKey) continue;
                    var old = d.Scene;
                    d.Spans = sp; d.SpanKey = k; d.Scene = Make(d.Screen, scale, look, sp);
                    d.Scene.AdoptSwing(old);
                    d.Scene.AdoptFilament(old);
                    if (d.Shown) SyncWindows(d);
                }
            }
            Engine.Resize(Math.Max(1, displays.Count == 0 ? 0 : displays.Max(d => d.Scene.Bulbs.Length)));
            if (frameLeds.Length != Engine.Count) frameLeds = (Led[])Engine.Leds.Clone();
        }

        void Teardown(bool forget = true)
        {
            foreach (var d in displays) foreach (var w in d.Windows) { w.Hide(); w.Dispose(); }
            displays.Clear();
            if (forget) layoutKey = "";
        }

        void ShowWindows(Display d)
        {
            if (d.Shown) return;
            d.Shown = true;
            SyncWindows(d);
        }

        /// One window per strip (kept from scene to scene; each is moved and sized when its strip is shown).
        void SyncWindows(Display d)
        {
            while (d.Windows.Count > d.Scene.Strips.Count) { var w = d.Windows[d.Windows.Count - 1]; d.Windows.RemoveAt(d.Windows.Count - 1); w.Hide(); w.Dispose(); }
            while (d.Windows.Count < d.Scene.Strips.Count)
            {
                var w = new LightStripWindow();
                w.Show();
                if (LightPrefs.HideFromCapture) LightsNative.SetWindowDisplayAffinity(w.Handle, LightsNative.WDA_EXCLUDEFROMCAPTURE);
                d.Windows.Add(w);
            }
            // the screen's own string either stays on top with the rest or drops to the bottom of the window stack
            for (var i = 0; i < d.Windows.Count; i++)
            {
                // the strings hung by hand go with it, except while they're being edited (then they stay in front to grab)
                var st = d.Scene.Strips[i];
                var low = (st.Edge || (st.Mine && !LightStringEditor.IsOpen)) && LightPrefs.Layer != 0;
                if (d.Windows[i].Low != low || !d.Windows[i].Placed)
                {
                    d.Windows[i].Low = low; d.Windows[i].Placed = true;
                    LightsNative.SetWindowPos(d.Windows[i].Handle, new IntPtr(low ? 1 : -1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);
                }
            }
            d.Scene.Invalidate();
        }

        /// Keeps the strings on app windows where the windows are. While a mouse button is down the window in front is
        /// asked for by itself every frame and its string is slid along with it, not redrawn; the whole list (which
        /// strings other windows cover, new and closed windows) is read ten times a second during a drag and four
        /// times otherwise.
        void TrackWindows(DateTime now)
        {
            if (!LightPrefs.OnWindows) { dragWindow = IntPtr.Zero; return; }
            var down = LightsNative.MouseDown;
            if (down) lastDownAt = now;
            void FullLook()
            {
                var sw = System.Diagnostics.Stopwatch.StartNew();
                windowsAt = now; Rebuild();
                ScanMs = sw.Elapsed.TotalMilliseconds;
                if (dragWindow != IntPtr.Zero) LightsNative.FrameOf(dragWindow, out dragRect);
            }
            if (down && !wasDown)
            {
                FullLook();
                var h = Native.GetForegroundWindow();
                dragWindow = displays.Any(d => d.Spans.Any(sp => sp.Tag == h.ToInt64())) && LightsNative.FrameOf(h, out dragRect) ? h : IntPtr.Zero;
            }
            wasDown = down;
            if (down && dragWindow != IntPtr.Zero && LightsNative.FrameOf(dragWindow, out var r) && (r.Left != dragRect.Left || r.Top != dragRect.Top || r.Right != dragRect.Right || r.Bottom != dragRect.Bottom))
            {
                if (r.Width == dragRect.Width && r.Height == dragRect.Height)
                {
                    var tag = dragWindow.ToInt64();
                    var dragCounted = false;
                    foreach (var d in displays)
                    {
                        double dx = (r.Left - dragRect.Left) / d.Scale, dy = (r.Top - dragRect.Top) / d.Scale;
                        if (!d.Scene.Translate(tag, dx, dy)) continue;
                        if (!dragCounted) { dragCounted = true; dragMovedX += dx; dragMovedY += dy; }
                        for (var i = 0; i < d.Spans.Length; i++) if (d.Spans[i].Tag == tag) { d.Spans[i].X0 += dx; d.Spans[i].X1 += dx; d.Spans[i].Y0 += dy; d.Spans[i].Y1 += dy; }
                        d.SpanKey = string.Join(";", d.Spans.Select(x => x.Key));
                        var unit = d.Scene.Look.Retro ? Math.Max(1, (int)Math.Round(LightScene.RetroPx * d.Scale)) / LightScene.RetroPx : d.Scale;
                        for (var i = 0; i < d.Scene.Strips.Count && i < d.Windows.Count; i++)
                        {
                            var st = d.Scene.Strips[i];
                            d.Windows[i].MoveTo(d.Screen.Bounds.Left + (int)Math.Round(st.X * unit), d.Screen.Bounds.Top + (int)Math.Round(st.Y * unit));
                        }
                    }
                    dragRect = r;
                }
                else FullLook();        // resized: its string is a different length now
            }
            if ((now - windowsAt).TotalSeconds > ((now - lastDownAt).TotalSeconds < 0.5 ? 0.1 : 0.25)) FullLook();
            if (!down && (now - lastDownAt).TotalSeconds > 0.5) dragWindow = IntPtr.Zero;
        }

        void HideWindows()
        {
            foreach (var d in displays) { foreach (var w in d.Windows) { w.Hide(); w.Dispose(); } d.Windows.Clear(); d.Shown = false; }
        }

        void Step()
        {
            var nowT = DateTime.UtcNow;
            // the stopwatch, not the clock: the clock only moves every 15.6 ms, which made the motion uneven
            var tNow = DripWatch.Elapsed.TotalSeconds;
            var dt = stepAt < 0 ? Math.Min(0.6, Math.Max(0, (nowT - last).TotalSeconds)) : Math.Min(0.6, Math.Max(0, tNow - stepAt));
            stepAt = tNow;
            last = nowT;
            if (locked || (!LightPrefs.Enabled && !LightPrefs.SnowActive)) return;
            // snow that follows the weather: look again every half minute
            if (LightPrefs.Snow >= 4 && (nowT - weatherAt).TotalSeconds > 30)
            {
                weatherAt = nowT;
                var l = SnowLevel;
                if (l != weatherLevel) { weatherLevel = l; ApplySnow(); }
            }
            if ((nowT - checkedAt).TotalSeconds > 1)
            {
                checkedAt = nowT;
                var was = hidden;
                hidden = !LightPrefs.OverFullScreen && LightsNative.FullScreenAppInFront();
                // covered by a full-screen app: nothing to draw, so check once a second and let the snow rest
                if (hidden && !was) { HideWindows(); foreach (var s in snow) s.Hide(); snowTimer?.Stop(); FineTimer(false); timer.Interval = 1000; }
                if (!hidden && was) { foreach (var s in snow) if (s.Level > 0) s.Show(); if (snow.Count > 0) { snowLast = DateTime.UtcNow; snowTimer?.Start(); } quiet = 0; }
                onBattery = LightsNative.OnBattery;
                var rm = LightsNative.ReduceMotion;
                if (rm != reduceMotion) { reduceMotion = rm; ApplySnow(); }
            }
            if (hidden || !LightPrefs.Enabled) return;   // snow on its own: nothing more to do here

            // the switch: off goes dark first and then (if it takes them down) reels the string in; on is the reverse
            var takes = LightPrefs.SwitchMode == 1; var moved = false;
            // the first frame after an idle spell can come late: the string never jumps ahead for it
            var adt = Math.Min(dt, 0.05);
            if (!WantLit && lit > 0) { lit = Math.Max(0, lit - adt / (takes ? 0.6 : 0.2)); moved = true; }
            else if (!WantHung && hang > 0) { hang = Math.Max(0, hang - adt / 1.4); moved = true; }
            else if (WantHung && hang < 1) { hang = Math.Min(1, hang + adt / (hang == 0 && !takes ? 0.001 : 1.2)); moved = true; }
            else if (WantLit && lit < 1) { lit = Math.Min(1, lit + adt / (takes ? 0.6 : 0.2)); moved = true; }

            if (hang <= 0 && !WantHung) { HideWindows(); FineTimer(false); timer.Interval = 500; return; }
            TrackWindows(nowT);
            foreach (var d in displays) ShowWindows(d);

            // the 8-bit style steps at about 12 frames a second, like an old animated GIF (the reel-in runs smoothly)
            var retro = displays.Count > 0 && displays[0].Scene.Look.Retro;
            acc += dt;
            if (retro && !moved && acc < 1.0 / 12) return;
            var step = Math.Min(acc, 0.5); acc = 0;

            if (frameLeds.Length != Engine.Count) frameLeds = (Led[])Engine.Leds.Clone();
            var scaleBrightness = true; var source = LightPrefs.Source;
            if (source == LightSource.Stream)
            {
                var now = LightStreamServer.Now;
                var f = Stream.Next(now);
                if (f != null) streamFrame = f;
                // no frames for five seconds: back to the pattern until they resume
                if (streamFrame != null && now - Stream.LastFrameAt < 5) { streamFrame.Fill(frameLeds, LightPrefs.StreamStretch); scaleBrightness = false; }
                else source = LightSource.Pattern;
            }
            if (source == LightSource.Dmx)
            {
                // Art-Net or sACN; no packets for five seconds: back to the pattern until they resume
                if (Dmx.Live) { Dmx.Fill(frameLeds, LightPrefs.DmxUniverse, LightPrefs.DmxRgbw); scaleBrightness = false; }
                else source = LightSource.Pattern;
            }
            if (source == LightSource.Gauge)
            {
                gauge.Feed(Reading?.Invoke(LightPrefs.GaugeMetric) ?? 0, step);
                var mode = LightPrefs.GaugeMode;
                if (mode == GaugeMode.Intensity) { Engine.Intensity = 0.1 + 0.9 * gauge.Level; source = LightSource.Pattern; }
                else if (mode == GaugeMode.Speed) { Engine.Speed = 0.1 + 0.9 * gauge.Level; source = LightSource.Pattern; }
                else { gauge.Fill(frameLeds, mode); scaleBrightness = false; }
            }
            // Reduce Motion: the pattern holds still (the stream, DMX and the gauge still show what they're sent)
            // in step with the other machines (LightsSync): every machine shows the same string, worked out from the
            // group's seed, the shared settings and the group's clock
            LightsSyncHost.Shared.Tick();
            if (source == LightSource.Pattern && LightPrefs.Source == LightSource.Pattern && !reduceMotion && LightsSyncHost.Shared.Fill(frameLeds)) { }
            else if (source == LightSource.Pattern) { if (!reduceMotion) Engine.Step(step); frameLeds = (Led[])Engine.Leds.Clone(); }

            if (LightPrefs.Physics && !reduceMotion) { if (SwingAll(step) || (quiet >= 45 && PointerOverString())) moved = true; }
            else foreach (var d in displays) d.Scene.StillSwing();
            if (LightPrefs.OpenRGB) OpenRGB.Push(frameLeds, WantLit && hang > 0, scaleBrightness ? 0.35 + 0.65 * Engine.Intensity : 1, LightPrefs.OpenRGBAddress);
            var changed = false;
            foreach (var d in displays)
            {
                d.Scene.Cap = LightPrefs.SnowPiles && SnowLevel > 0 ? Math.Min(3, (int)(snowing / 40)) : 0;
                // icicles drip: a bulb's delay below the one above, as fast as the drip speed says
                d.Scene.DripDelay = LightPrefs.Source == LightSource.Pattern && !reduceMotion ? LightPrefs.DripDelay(LightPrefs.DripSpeed) : 0;
                d.Scene.DripClock = DripWatch.Elapsed.TotalSeconds;
                d.Scene.Filament = reduceMotion ? 0 : LightPrefs.Filament;
                d.Scene.FilamentClock = d.Scene.DripClock;
                if (!d.Scene.Render(frameLeds, LightScene.Ease(hang), LightScene.Ease(lit), Engine.Intensity, scaleBrightness)) continue;
                changed = true;
                var k = d.Scene.Look.Retro ? Math.Max(1, (int)Math.Round(LightScene.RetroPx * d.Scale)) : 1;
                var unit = d.Scene.Look.Retro ? k / LightScene.RetroPx : d.Scale;        // screen pixels per point
                for (var i = 0; i < d.Scene.Strips.Count && i < d.Windows.Count; i++)
                {
                    var st = d.Scene.Strips[i];
                    d.Windows[i].Present(st.Buf, st.Pw, st.Ph, k, d.Screen.Bounds.Left + (int)Math.Round(st.X * unit), d.Screen.Bounds.Top + (int)Math.Round(st.Y * unit));
                }
            }
            // a steady string draws once and then only checks in twice a second
            quiet = changed || moved ? 0 : quiet + 1;
            var dragging = LightPrefs.OnWindows && (nowT - lastDownAt).TotalSeconds < 0.5;
            // following windows, an idle string still checks the mouse button twenty times a second so a drag is caught at once
            // (and with swinging bulbs, where the pointer is ten times a second, so brushing a still string wakes it)
            // a string on the move: 60 frames a second, on battery too (it lasts a second or two)
            var anim = Animating;
            FineTimer(anim || dragging);
            var want = anim || dragging ? 16 : (quiet < 45 ? (onBattery ? 66 : 33) : (LightPrefs.OnWindows ? 50 : (LightPrefs.Physics && !reduceMotion ? 100 : 500)));
            if (timer.Interval != want) timer.Interval = want;
            // the snow: 15 frames a second on battery or while the lights are steady, 30 otherwise
            if (snowTimer != null) { var sw = onBattery || quiet >= 45 ? 66 : 33; if (snowTimer.Interval != sw) snowTimer.Interval = sw; }
        }

        bool onBattery, reduceMotion = LightsNative.ReduceMotion;

        /// One line for Settings: where a sender points.
        public string AddressLine
        {
            get
            {
                var ips = new List<string>();
                try
                {
                    foreach (var n in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
                    {
                        if (n.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up || n.NetworkInterfaceType == System.Net.NetworkInformation.NetworkInterfaceType.Loopback) continue;
                        foreach (var a in n.GetIPProperties().UnicastAddresses) if (a.Address.AddressFamily == AddressFamily.InterNetwork) ips.Add(a.Address.ToString());
                    }
                }
                catch { }
                var net = LightPrefs.StreamLAN ? (ips.Count == 0 ? "no network address found" : string.Join(" or ", ips)) : "not open to the network (tick the box below)";
                return "Send to: 127.0.0.1 from this computer; from another device, " + net + ". Light stream: TCP port " + LightPrefs.StreamPort + ". Art-Net: UDP port 6454. sACN: UDP port 5568.";
            }
        }

        /// One line for Settings.
        public string StreamStatus
        {
            get
            {
                if (LightPrefs.Enabled && LightPrefs.Source == LightSource.Dmx) return Dmx.Status + " This string has " + BulbCount + " bulbs (" + (LightPrefs.DmxRgbw ? 128 : 170) + " to a universe).";
                if (!LightPrefs.Enabled || LightPrefs.Source != LightSource.Stream) return "Off. Choose the light stream or DMX under “Driven by” to listen.";
                var o = Stream.Listening ? "Listening on " + Stream.Address + "." : (Stream.Error ?? "Starting…");
                if (Stream.Listening)
                {
                    var c = Stream.Clients;
                    o += c == 0 ? " No sender connected." : " " + c + " sender" + (c == 1 ? "" : "s") + " connected, " + Math.Round(Stream.Fps) + " frames a second, " + Stream.Leds + " LEDs a frame.";
                    if (Stream.Error != null) o += " " + Stream.Error;
                }
                if (Stream.LooksSwapped) o += " That looked like the other byte order: try the byte-order switch.";
                return o + " This string has " + BulbCount + " bulbs.";
            }
        }

        // ---- snow

        void ApplySnow()
        {
            windAt = -100;
            var level = LightPrefs.SnowActive && !reduceMotion ? SnowLevel : 0;   // no falling snow with Reduce Motion
            var list = level > 0 ? Screens() : new Screen[0];
            var key = string.Join(";", list.Select(s => s.Bounds + "" + s.WorkingArea));
            if (level > 0 && key != snowKey)
            {
                foreach (var s in snow) { s.Hide(); s.Dispose(); }
                snow.Clear(); snowKey = key;
                var scale = DpiScale();
                foreach (var s in list) { var w = new SnowWindow(s, scale); w.Show(); if (LightPrefs.HideFromCapture) LightsNative.SetWindowDisplayAffinity(w.Handle, LightsNative.WDA_EXCLUDEFROMCAPTURE); snow.Add(w); }
            }
            foreach (var s in snow) s.Configure(level, LightPrefs.Retro, LightPrefs.SnowPiles);
            if (level == 0) snowing = 0;
            if (snow.Count > 0)
            {
                if (snowTimer == null) { snowTimer = new System.Windows.Forms.Timer { Interval = 33 }; snowTimer.Tick += (s, e) => SnowStep(); }
                snowLast = DateTime.UtcNow; snowTimer.Start();
            }
        }

        void StopSnow()
        {
            foreach (var s in snow) { s.Hide(); s.Dispose(); }
            snow.Clear(); snowKey = ""; snowTimer?.Stop(); snowing = 0;
        }

        void SnowStep()
        {
            var now = DateTime.UtcNow;
            var dt = Math.Min(0.1, Math.Max(0, (now - snowLast).TotalSeconds));
            snowLast = now;
            if (locked || hidden) return;
            snowClock += dt;
            if (snowClock - windAt > 20 || snowClock < windAt)       // the weather's wind, looked at every twenty seconds
            {
                windAt = snowClock;
                var wind = LightPrefs.SnowWind ? WeatherWind?.Invoke() : null;
                foreach (var s in snow)
                {
                    s.Drift = wind == null ? 0 : LightPrefs.SnowDrift(wind[0], wind[1]);
                    s.GustScale = wind == null ? 1 : 1 + Math.Min(3, Math.Max(0, wind[2] - wind[0]) / 3);
                }
            }
            if (SnowLevel > 0) snowing += dt;
            var alive = false;
            foreach (var s in snow) if (s.Step(dt, snowClock, Cursor.Position, LightPrefs.SnowWisps)) alive = true;
            if (!alive) StopSnow();      // switched off and the last drift has melted
        }
    }

    /// A dimmed sheet over a display for hanging strings by hand: drag from one point to another to hang one, drag an
    /// end to move it, right-click a string to take it down. Esc or Done closes it.
    sealed class LightStringEditor : Form
    {
        static readonly List<LightStringEditor> open = new List<LightStringEditor>();
        readonly int display; int grab = -1, grabEnd;

        public static bool IsOpen => open.Count > 0;

        public static void Open()
        {
            if (open.Count > 0) return;
            var screens = Screen.AllScreens;
            for (var i = 0; i < screens.Length; i++) { var f = new LightStringEditor(screens[i], i); open.Add(f); f.Show(); }
            if (open.Count > 0) open[0].Activate();
            LightsController.Shared.Apply();      // the strings hung by hand come to the front while they're edited
        }
        static void CloseAll() { foreach (var f in open.ToArray()) f.Close(); open.Clear(); LightsController.Shared.Apply(); }

        LightStringEditor(Screen s, int index)
        {
            display = index;
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; StartPosition = FormStartPosition.Manual; TopMost = true; KeyPreview = true;
            Bounds = s.Bounds; BackColor = Color.Black; Opacity = 0.4; DoubleBuffered = true; Cursor = Cursors.Cross;
            var done = new Button { Text = "Done", AutoSize = true, BackColor = SystemColors.Control, Cursor = Cursors.Default };
            done.Click += (a, b) => CloseAll();
            Controls.Add(done);
            Shown += (a, b) => done.Location = new Point((ClientSize.Width - done.Width) / 2, 150);
            KeyDown += (a, e) => { if (e.KeyCode == Keys.Escape) CloseAll(); };
        }

        PointF At(double x, double y) => new PointF((float)(x * ClientSize.Width), (float)(y * ClientSize.Height));
        static double Dist(PointF a, PointF b) => Math.Sqrt((a.X - b.X) * (a.X - b.X) + (a.Y - b.Y) * (a.Y - b.Y));

        protected override void OnMouseDown(MouseEventArgs e)
        {
            var all = LightPrefs.Strings; PointF p = e.Location;
            for (var i = 0; i < all.Count; i++)
            {
                if (all[i].Display != display) continue;
                PointF a = At(all[i].X0, all[i].Y0), b = At(all[i].X1, all[i].Y1);
                if (e.Button == MouseButtons.Right)
                {
                    float vx = b.X - a.X, vy = b.Y - a.Y, t = Math.Max(0, Math.Min(1, ((p.X - a.X) * vx + (p.Y - a.Y) * vy) / Math.Max(1, vx * vx + vy * vy)));
                    if (Dist(p, new PointF(a.X + t * vx, a.Y + t * vy)) < 22) { all.RemoveAt(i); LightPrefs.Strings = all; Invalidate(); return; }
                    continue;
                }
                if (Dist(p, a) < 16) { grab = i; grabEnd = 0; return; }
                if (Dist(p, b) < 16) { grab = i; grabEnd = 1; return; }
            }
            if (e.Button != MouseButtons.Left) return;
            double fx = (double)p.X / ClientSize.Width, fy = (double)p.Y / ClientSize.Height;
            all.Add(new LightString { Display = display, X0 = fx, Y0 = fy, X1 = fx, Y1 = fy });
            grab = all.Count - 1; grabEnd = 1;
            LightPrefs.Strings = all;
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            if (grab < 0) return;
            var all = LightPrefs.Strings;
            if (grab >= all.Count) { grab = -1; return; }
            double fx = Math.Max(0, Math.Min(1, (double)e.X / ClientSize.Width)), fy = Math.Max(0, Math.Min(1, (double)e.Y / ClientSize.Height));
            var s = all[grab];
            if (grabEnd == 0) { s.X0 = fx; s.Y0 = fy; } else { s.X1 = fx; s.Y1 = fy; }
            all[grab] = s;
            LightPrefs.Strings = all;
            Invalidate();
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (grab < 0) return;
            var all = LightPrefs.Strings;
            // a click without a drag leaves no string
            if (grab < all.Count && Dist(At(all[grab].X0, all[grab].Y0), At(all[grab].X1, all[grab].Y1)) < 40) { all.RemoveAt(grab); LightPrefs.Strings = all; }
            grab = -1;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (var font = new Font("Segoe UI", 13, FontStyle.Bold))
            using (var dash = new Pen(Color.White, 1.5f) { DashStyle = DashStyle.Dash })
            using (var ring = new Pen(Color.LimeGreen, 3))
            {
                var text = "Drag to hang a string of lights. Drag an end to move it. Right-click a string to take it down. Esc when done.";
                var size = g.MeasureString(text, font);
                g.DrawString(text, font, Brushes.White, (ClientSize.Width - size.Width) / 2, 100);
                foreach (var s in LightPrefs.Strings)
                {
                    if (s.Display != display) continue;
                    PointF a = At(s.X0, s.Y0), b = At(s.X1, s.Y1);
                    g.DrawLine(dash, a, b);
                    foreach (var q in new[] { a, b }) { g.FillEllipse(Brushes.White, q.X - 7, q.Y - 7, 14, 14); g.DrawEllipse(ring, q.X - 7, q.Y - 7, 14, 14); }
                }
            }
        }
    }

    /// The lights' control drawn as a wall switch: a toggle lever, or a decorator (rocker) paddle.
    static class LightSwitchArt
    {
        public const float Width = 12;

        /// snow: the snow switch, an icy blue plate with a small flake where the top screw would be.
        public static void Draw(Graphics g, RectangleF r, bool on, bool decorator, bool snow = false)
        {
            var old = g.SmoothingMode; g.SmoothingMode = SmoothingMode.AntiAlias;
            float ph = Math.Min(r.Height - 3, 18), pw = 10;
            var plate = new RectangleF(r.X + (r.Width - pw) / 2, r.Y + (r.Height - ph) / 2, pw, ph);
            using (var path = Rounded(plate, 1.6f))
            using (var fill = new SolidBrush(snow ? Color.FromArgb(204, 230, 255) : Color.FromArgb(242, 237, 222)))
            using (var edge = new Pen(Color.FromArgb(190, 64, 64, 64), 0.6f))
            using (var screw = new SolidBrush(Color.FromArgb(115, 115, 115)))
            using (var ink = new Pen(Color.FromArgb(215, 50, 50, 50), 0.5f))
            {
                g.FillPath(fill, path); g.DrawPath(edge, path);
                float mx = plate.X + plate.Width / 2, my = plate.Y + plate.Height / 2;
                if (snow)
                {
                    using (var flake = new Pen(Color.FromArgb(38, 102, 217), 0.6f))
                        for (int k = 0; k < 3; k++)
                        {
                            double a = k * Math.PI / 3; float dx = (float)Math.Cos(a) * 1.6f, dy = (float)Math.Sin(a) * 1.6f, cy = plate.Y + 2.3f;
                            g.DrawLine(flake, mx - dx, cy - dy, mx + dx, cy + dy);
                        }
                }
                else g.FillEllipse(screw, mx - 0.6f, plate.Y + 1.5f, 1.2f, 1.2f);
                g.FillEllipse(screw, mx - 0.6f, plate.Bottom - 2.7f, 1.2f, 1.2f);
                if (decorator)
                {
                    // a rocker: the pressed half sits in shadow (top for on)
                    var pad = new RectangleF(mx - 3, plate.Y + 3.6f, 6, plate.Height - 7.2f);
                    using (var white = new SolidBrush(Color.FromArgb(252, 252, 252)))
                    using (var shade = new SolidBrush(Color.FromArgb(189, 189, 189)))
                    using (var lamp = new SolidBrush(Color.FromArgb(76, 242, 90)))
                    {
                        g.FillRectangle(white, pad);
                        g.FillRectangle(shade, pad.X, on ? pad.Y : pad.Y + pad.Height / 2, pad.Width, pad.Height / 2);
                        g.DrawRectangle(ink, pad.X, pad.Y, pad.Width, pad.Height);
                        g.DrawLine(ink, pad.X, pad.Y + pad.Height / 2, pad.Right, pad.Y + pad.Height / 2);
                        if (on) g.FillEllipse(lamp, mx - 0.7f, pad.Bottom - 2.3f, 1.4f, 1.4f);
                    }
                }
                else
                {
                    // a toggle: the lever up for on, down for off, in a slot
                    var slot = new RectangleF(mx - 2, my - 3.6f, 4, 7.2f);
                    using (var dark = new SolidBrush(Color.FromArgb(158, 158, 158)))
                    using (var lever = new SolidBrush(on ? Color.White : Color.FromArgb(230, 230, 230)))
                    using (var sp = Rounded(slot, 0.8f))
                    using (var lp = Rounded(new RectangleF(mx - 1.6f, on ? slot.Y - 1.2f : my - 0.4f, 3.2f, 5.2f), 1f))
                    {
                        g.FillPath(dark, sp); g.FillPath(lever, lp); g.DrawPath(ink, lp);
                    }
                }
            }
            g.SmoothingMode = old;
        }

        static GraphicsPath Rounded(RectangleF r, float rad)
        {
            var p = new GraphicsPath(); var d = rad * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }
    }

    /// `BoostBar.exe --lights-selftest <file>` checks the patterns, the stream parser in both byte orders, the gauge and
    /// the layout (the same checks as the Mac's); `--snapshot-lights <dir>` draws every bulb type in both styles.
    static class LightsSelfTest
    {
        public static int Run(string file)
        {
            var o = new List<string>(); var fails = 0;
            void Check(string name, bool ok) { o.Add((ok ? "PASS " : "FAIL ") + name); if (!ok) fails++; }
            try
            {
                foreach (LightPattern p in Enum.GetValues(typeof(LightPattern)))
                {
                    var e = new LightEngine(42); e.Resize(60); e.Pattern = p;
                    var ok = true; double litSum = 0;
                    for (var k = 0; k < 240; k++)
                    {
                        e.Step(1.0 / 12);
                        foreach (var l in e.Leds) if (!(l.B >= 0 && l.B <= 1.0001) || l.C.R < -0.01 || l.C.R > 255.01 || l.C.G > 255.01 || l.C.B > 255.01) ok = false;
                        litSum += e.Leds.Count(l => l.B > 0.5);
                    }
                    o.Add("CHECK pattern " + LightNames.PatternKeys[(int)p] + " " + e.Checksum);
                    Check("pattern " + LightNames.PatternKeys[(int)p] + " stays in range", ok);
                    if (p == LightPattern.Steady) Check("steady lights every bulb", litSum == 60 * 240);
                    if (p == LightPattern.Chase) Check("chase lights a third", Math.Abs(litSum / 240 - 20) < 0.01);
                    if (p == LightPattern.Alternate) Check("blink lights half", Math.Abs(litSum / 240 - 30) < 0.01);
                }
                var frame = new StreamFrame { Seconds = 1800000000, Micros = 250000, Rgb = Enumerable.Range(0, 30).Select(i => (byte)(i * 8)).ToArray() };
                foreach (var big in new[] { false, true })
                {
                    var name = big ? "big-endian" : "little-endian";
                    var bytes = StreamParser.Encode(frame, big);
                    Check(name + ": a frame is 24 bytes and its colours", bytes.Length == 54);
                    var got = new StreamParser(big).Feed(bytes);
                    Check(name + ": a frame parses", got.Count == 1 && got[0].Same(frame));
                    var q = new StreamParser(big);
                    var first = q.Feed(bytes.Take(11).ToArray());
                    var rest = q.Feed(bytes.Skip(11).Concat(bytes).ToArray());
                    Check(name + ": split across reads, then two at once", first.Count == 0 && rest.Count == 2 && rest[1].Same(frame));
                    var packed = StreamParser.Encode(frame, big, true);
                    var z = new StreamParser(big).Feed(packed);
                    Check(name + ": a compressed frame parses", z.Count == 1 && z[0].Same(frame));
                    var wrong = new StreamParser(!big); var threw = false;
                    try { wrong.Feed(bytes); } catch (StreamException) { threw = true; }
                    Check(name + ": the other byte order is refused, and says so", threw && wrong.LooksSwapped);
                }
                Check("little-endian header starts 03 00", StreamParser.Encode(frame, false)[0] == 3 && StreamParser.Encode(frame, false)[1] == 0);
                var junk = false;
                try { new StreamParser(false).Feed(new byte[] { 71, 69, 84, 32, 47, 32 }); } catch (StreamException) { junk = true; }
                Check("anything else is refused", junk);
                Check("no timestamp shows now", new StreamFrame().Due(500) == 500);
                Check("a far timestamp shows now", new StreamFrame { Seconds = 9000 }.Due(500) == 500);
                var g = new GaugeDriver();
                for (var i = 0; i < 30; i++) g.Feed(1, 1.0 / 30);
                var up = g.Level;
                for (var i = 0; i < 6; i++) g.Feed(0, 1.0 / 30);
                Check("the gauge rises fast and falls slower", up > 0.99 && g.Level > 0.5 && g.Level < 0.7);
                foreach (var retro in new[] { false, true })
                    foreach (BulbType t in Enum.GetValues(typeof(BulbType)))
                    {
                        var look = LightLook.Default; look.Type = t; look.Retro = retro;
                        var top = LightScene.Layout(1470, 37, 900, look, null).Length;
                        look.Perimeter = true;
                        var all = LightScene.Layout(1470, 37, 900, look, null).Length;
                        Check((retro ? "8-bit " : "realistic ") + t + ": bulbs along the top (" + top + "), more around the screen (" + all + ")", top >= 5 && (t == BulbType.Icicle || all > top));
                    }
                var scene = new LightScene(800, 500, 24, 480, 2, LightLook.Default);
                var en = new LightEngine(3); en.Resize(scene.Bulbs.Length); en.Pattern = LightPattern.Steady; en.Step(0.1);
                var drew = scene.Render(en.Leds, 1, 1, 0.7, true); var again = scene.Render(en.Leds, 1, 1, 0.7, true);
                Check("a frame draws, and an unchanged one is skipped", drew && !again && scene.Strips[0].Buf.Any(b => b != 0));
                var wl = LightLook.Default; wl.Placement = 2;
                var two = new LightScene(800, 500, 24, 480, 2, wl, new[] { new LightScene.Span { X0 = 100, Y0 = 200, X1 = 500, Y1 = 200, Sag = 4 }, new LightScene.Span { X0 = 300, Y0 = 60, X1 = 700, Y1 = 320, Sag = 30 } });
                var e2 = new LightEngine(3); e2.Resize(two.Bulbs.Length); e2.Pattern = LightPattern.Steady; e2.Step(0.1);
                Check("two strings of their own: a strip each, bulbs on both", two.Strips.Count == 2 && two.Bulbs.Length > 20 && two.Render(e2.Leds, 1, 1, 0.7, true) && two.Strips.All(st => st.Buf.Any(b => b != 0)));
                var tagged = new LightScene(800, 500, 24, 480, 2, wl, new[] { new LightScene.Span { X0 = 100, Y0 = 200, X1 = 500, Y1 = 200, Sag = 4, Tag = 7 }, new LightScene.Span { X0 = 300, Y0 = 60, X1 = 700, Y1 = 60, Sag = 4, Tag = 9 } });
                tagged.Render(e2.Leds, 1, 1, 0.7, true);
                var before = (byte[])tagged.Strips[0].Buf.Clone(); double sx = tagged.Strips[0].X, ox = tagged.Strips[1].X, bx = tagged.Bulbs[0].X;
                var slid = tagged.Translate(7, 40, -15); var redrawn = tagged.Render(e2.Leds, 1, 1, 0.7, true);
                Check("a dragged window's string slides without being redrawn, and the others stay put", slid && !redrawn && tagged.Strips[0].Buf.SequenceEqual(before) && tagged.Strips[0].X == sx + 40 && tagged.Strips[1].X == ox && tagged.Bulbs[0].X == bx + 40 && !tagged.Translate(3, 1, 1));
                var mixed = new LightScene(800, 500, 24, 480, 2, wl, new[] { new LightScene.Span { X0 = 100, Y0 = 300, X1 = 500, Y1 = 300, Sag = 4, Tag = 7 }, new LightScene.Span { X0 = 100, Y0 = 200, X1 = 500, Y1 = 200, Sag = 4 } });
                Check("strings hung by hand go behind the windows with the screen's string; window strings don't",
                      mixed.Strips.Count(s => s.Mine) == 1 && mixed.Strips.Count(s => !s.Back) == 1 && mixed.Strips[0].Mine);
                var off = new LightScene(800, 500, 24, 480, 2, wl, new[] { new LightScene.Span { X0 = -200, Y0 = 100, X1 = 300, Y1 = 100, Sag = 4, Tag = 5 } });
                Check("a window hanging off the screen keeps its whole strip", off.Strips.Count == 1 && off.Strips[0].X < -200);
                Check("with no strings and no screen edge there is nothing to draw", new LightScene(800, 500, 24, 480, 2, wl).Bulbs.Length == 0);
                wl.Placement = 0; wl.Flush = true;
                var flush = new LightScene(800, 500, 24, 480, 2, wl);
                flush.Render(e2.Leds, 1, 1, 0.7, true);
                Check("hidden wires: the bulbs start at the very edge", flush.Strips[0].Buf.Take(flush.Strips[0].Pw * 4).Any(b => b != 0) && flush.Bulbs.All(b => b.Angle == 0));
                var str = new LightString { Display = 1, X0 = 0.25, Y0 = 0.5, X1 = 0.75, Y1 = 0.125 };
                var back = LightString.Parse(str.Text);
                Check("a hung string is saved and read back", back != null && back.Value.Display == 1 && back.Value.X1 == 0.75 && back.Value.Y1 == 0.125);
                Check("snow from the weather: none, light, medium, heavy, and light for sleet", LightPrefs.SnowFor(false, false, 5) == 0 && LightPrefs.SnowFor(true, false, 0.2) == 1 && LightPrefs.SnowFor(true, false, null) == 2 && LightPrefs.SnowFor(true, false, 4) == 3 && LightPrefs.SnowFor(false, true, null) == 1);
                var tapeLook = LightLook.Default; tapeLook.Type = BulbType.Strip; tapeLook.Placement = 2;
                var tapeScene = new LightScene(800, 500, 24, 480, 2, tapeLook, new[] { new LightScene.Span { X0 = 100, Y0 = 200, X1 = 600, Y1 = 200, Sag = 40 } });
                Check("an LED strip stays straight however much the string would droop", tapeScene.Bulbs.Select(b => b.Y).Distinct().Count() == 1);
                Check("the weather's wind: a west wind carries the snow right, an east wind left, a north wind neither, and a gale is capped", LightPrefs.SnowDrift(5, 270) > 50 && LightPrefs.SnowDrift(5, 90) < -50 && Math.Abs(LightPrefs.SnowDrift(5, 0)) < 0.001 && LightPrefs.SnowDrift(40, 270) == 120);
                {
                    // a drop's point of the pattern lights up at t = 1: the top bulb shows it at once, each bulb below a delay later
                    var dOff = new Led { B = 0 }; var dOn = new Led { B = 1 };
                    var dh = new List<(double T, Led L)> { (0, dOff), (0.5, dOff), (1, dOn), (1.1, dOn), (1.2, dOn), (1.3, dOn) };
                    var rows = Enumerable.Range(0, 4).Select(r => LightScene.DripSample(dh, 1.15 - r * 0.1).B).ToArray();
                    Check("icicles drip: a change starts at a drop's top bulb and runs down it, one delay a bulb", rows.SequenceEqual(new double[] { 1, 1, 0, 0 }));
                    Check("drip speeds: off has no delay, and high drips faster than medium, medium faster than low", LightPrefs.DripDelay(0) == 0 && LightPrefs.DripDelay(3) < LightPrefs.DripDelay(2) && LightPrefs.DripDelay(2) < LightPrefs.DripDelay(1));
                }
                {
                    // one bulb let go from the side: it swings through, loses height each swing, and comes to rest
                    double th = 0.4, om = 0, peak = 0, lastTh = 0.4; var crossings = 0;
                    for (var i = 0; i < (int)(6 / 0.004); i++)
                    {
                        LightScene.SwingAdvance(ref th, ref om, 9, 0.085, 0, 0, 0.004);
                        if ((th > 0) != (lastTh > 0)) crossings++;
                        lastTh = th;
                        if (i > (int)(2 / 0.004)) peak = Math.Max(peak, Math.Abs(th));
                    }
                    double lean = 0, lv = 0;
                    for (var i = 0; i < (int)(8 / 0.004); i++) LightScene.SwingAdvance(ref lean, ref lv, 9, 0.085, 0.3, 0, 0.004);
                    Check("a bulb swings like a pendulum: back and forth, dying away, and it leans when down turns", crossings >= 8 && peak < 0.12 && Math.Abs(th) < 0.01 && Math.Abs(lean - 0.3) < 0.01);
                    var lk = LightLook.Current; lk.Type = BulbType.C9; lk.Retro = false; lk.Flush = false; lk.Placement = 0;
                    var sc = new LightScene(800, 500, 0, 500, 1, lk);
                    var push = new LightScene.Push { Shake = 0.5 };
                    var movedAny = false;
                    for (var i = 0; i < 10; i++) if (sc.SwingStep(1.0 / 60, push)) movedAny = true;
                    var far = sc.Swing.Max(sv => Math.Abs(sv));
                    push.Shake = 0;
                    var still = false;
                    for (var i = 0; i < 60 * 20 && !still; i++) if (!sc.SwingStep(1.0 / 60, push)) still = true;
                    var rk = lk; rk.Retro = true;
                    var rigid = new LightScene(800, 500, 0, 500, 1, rk);
                    Check("a shake sets the string swinging, it settles again, and the 8-bit bulbs stay rigid", movedAny && far > 0.02 && still && sc.Swing.All(sv => sv == 0) && !rigid.SwingStep(1.0 / 60, new LightScene.Push { Shake = 0.5 }));
                }
                {
                    // icicles: with the computer leaning, every drop hangs along the new "down", cord and bulbs together
                    var ik = LightLook.Default; ik.Type = BulbType.Icicle;
                    var ice = new LightScene(800, 500, 0, 500, 1, ik);
                    var ie = new LightEngine(3); ie.Resize(ice.Bulbs.Length); ie.Pattern = LightPattern.Steady; ie.Step(0.1);
                    ice.Render(ie.Leds, 1, 1, 0.7, true);
                    var straight = (byte[])ice.Strips[0].Buf.Clone();
                    var ipush = new LightScene.Push { Lean = 0.4 };
                    for (var i = 0; i < 60 * 20; i++) if (!ice.SwingStep(1.0 / 60, ipush)) break;
                    var leaning = ice.Swing.Take(8).All(sv => Math.Abs(sv - 0.4) < 0.001);
                    var iredrawn = ice.Render(ie.Leds, 1, 1, 0.7, true);
                    Check("icicle drops hang with gravity: a lean turns every stretch of cord, and the picture follows", leaning && iredrawn && !ice.Strips[0].Buf.SequenceEqual(straight));
                }
                {
                    // a string on a window that sits under the screen's string: the window's strip (always in front) must
                    // not carry the screen's bulbs, or they would show over the window when the screen's string hangs behind
                    Func<bool, byte[]> windowStrip = withEdge =>
                    {
                        var wk = LightLook.Default; wk.Type = BulbType.C9; wk.Placement = withEdge ? 0 : 2;
                        var ws = new LightScene(800, 500, 0, 500, 1, wk, new[] { new LightScene.Span { X0 = 100, Y0 = 12, X1 = 700, Y1 = 12, Tag = 7 } });
                        var wleds = new Led[ws.Bulbs.Length];
                        for (var q9 = 0; q9 < wleds.Length; q9++) { wleds[q9].C = new LRGB(255, 255, 255); wleds[q9].B = 1; }
                        ws.Render(wleds, 1, 1, 0.7, false);
                        return ws.Strips.First(x => !x.Edge).Buf.ToArray();
                    };
                    Check("a window's strip carries only the window's string, never the screen's bulbs that hang across it", windowStrip(false).SequenceEqual(windowStrip(true)));
                }
                {
                    // hidden wires: straight in and rigid, unless they are set to sway; then they slant and swing like wired ones
                    var fk = LightLook.Default; fk.Type = BulbType.C9; fk.Flush = true;
                    var fstill = new LightScene(800, 500, 0, 500, 1, fk);
                    fk.FlushSways = true;
                    var fsway = new LightScene(800, 500, 0, 500, 1, fk);
                    var fshake = new LightScene.Push { Shake = 0.5 };
                    var fmoved = false;
                    for (var q = 0; q < 10; q++) if (fsway.SwingStep(1.0 / 60, fshake)) fmoved = true;
                    Check("hidden-wire bulbs slant and swing only when set to, and never turn far enough to leave their holes",
                          fstill.Bulbs.All(b => b.Angle == 0) && !fstill.SwingStep(1.0 / 60, fshake) && fsway.Bulbs.Any(b => b.Angle != 0) && fmoved && fsway.Swing.All(sv => Math.Abs(sv) <= 0.45));
                }
                {
                    // the filament: a third as quick to light as to fade; the light is down to 5% at the afterglow time,
                    // and down by half much sooner (a fast drop, then a long dim tail)
                    double fade = 0.6, fp = LightScene.FilamentPower, fh = 0.004, fheat = 0, ft = 0, fup = 0, fhalf = 0, fgone = 0;
                    while (fheat < 1 && ft < 3) { fheat = LightScene.FilamentStep(fheat, 1, fh, fade); ft += fh; if (fup == 0 && Math.Pow(fheat, fp) > 0.9) fup = ft; }
                    fheat = 1; ft = 0;
                    while (fgone == 0 && ft < 5)
                    {
                        fheat = LightScene.FilamentStep(fheat, 0, fh, fade); ft += fh;
                        if (fhalf == 0 && Math.Pow(fheat, fp) < 0.5) fhalf = ft;
                        if (Math.Pow(fheat, fp) < 0.05) fgone = ft;
                    }
                    Check("a filament lights in about a third of its afterglow, drops fast, then fades to 5% at the afterglow time", Math.Abs(fup - fade / 3) < 0.05 && Math.Abs(fgone - fade) < 0.06 && fhalf < fade * 0.25);
                }
                {
                    // hanging eases in and out: flat at both ends, symmetric, and done on time
                    Func<double, double> e = LightScene.Ease; var mono = true;
                    for (var k = 0; k < 100; k++) if (e((k + 1) / 100.0) < e(k / 100.0)) mono = false;
                    Check("hanging and taking down ease in and out, and finish on time",
                          e(0) == 0 && e(1) == 1 && Math.Abs(e(0.5) - 0.5) < 1e-9 && e(0.05) < 0.01 && e(0.95) > 0.99 && Math.Abs(e(0.3) + e(0.7) - 1) < 1e-9 && mono);
                }
                var orgb = OpenRGBProto.Packet(2, OpenRGBProto.UpdateLEDs, OpenRGBProto.LedData(new byte[] { 255, 128, 0, 1, 2, 3 }));
                Check("OpenRGB: a packet is ORGB, device, ID and size, low byte first", orgb.Take(16).SequenceEqual(new byte[] { 79, 82, 71, 66, 2, 0, 0, 0, 0x1A, 0x04, 0, 0, 14, 0, 0, 0 }));
                Check("OpenRGB: LED data is its size, a count, then four bytes a colour", orgb.Skip(16).SequenceEqual(new byte[] { 14, 0, 0, 0, 2, 0, 255, 128, 0, 0, 1, 2, 3, 0 }));
                var kb = OpenRGBProto.ParseController(OpenRGBProto.SampleController("Test Keyboard", 104));
                Check("OpenRGB: a device's description gives its name and LED count", kb != null && kb.Name == "Test Keyboard" && kb.Leds == 104 && OpenRGBProto.ParseController(new byte[] { 1, 2, 3 }) == null);
                var six = new Led[6];
                for (var i = 0; i < 6; i++) { six[i].C = new LRGB(i < 3 ? 255 : 0, 0, i < 3 ? 0 : 255); six[i].B = 1; }
                Check("OpenRGB: the string is spread over a device's LEDs, and goes dark with the switch", OpenRGBProto.Colors(six, 2, true, 1).SequenceEqual(new byte[] { 255, 0, 0, 0, 0, 255 }) && OpenRGBProto.Colors(six, 2, false, 1).All(b => b == 0));
                var dmx = new byte[512]; dmx[0] = 255; dmx[4] = 128; dmx[509] = 9; dmx[510] = 77;
                var art = DMXPacket.Parse(DMXPacket.ArtNet(3, dmx)); var sacn = DMXPacket.Parse(DMXPacket.Sacn(7, dmx));
                Check("Art-Net: an ArtDmx packet parses", art != null && art.Universe == 3 && art.Data.SequenceEqual(dmx));
                Check("sACN: an E1.31 data packet parses", sacn != null && sacn.Universe == 7 && sacn.Data.SequenceEqual(dmx));
                Check("DMX: anything else is ignored", DMXPacket.Parse(new byte[200]) == null && DMXPacket.Parse(new byte[] { 65, 114, 116 }) == null);
                var ds = new DMXState(); ds.Take(new DMXPacket { Universe = 4, Data = dmx }); ds.Take(new DMXPacket { Universe = 5, Data = new byte[] { 0, 0, 255 } });
                var dl = new Led[172]; ds.Fill(dl, ds.First(-1), false);
                Check("DMX: 170 RGB bulbs a universe, the next universe carries on", ds.First(-1) == 4 && dl[0].C.Equals(new LRGB(255, 0, 0)) && Math.Abs(dl[1].B - 128.0 / 255) < 1e-9 && dl[169].B > 0 && dl[170].C.Equals(new LRGB(0, 0, 255)) && dl[171].B == 0);
                var d4 = new Led[2]; ds.Fill(d4, 4, true);
                Check("DMX: four channels a bulb reads RGBW", d4[0].B == 1 && d4[1].C.Equals(new LRGB(255, 0, 0)));
            }
            catch (Exception e) { o.Add("FAIL exception " + e); fails++; }
            try { SyncChecks(o, Check); } catch (Exception e) { o.Add("FAIL exception in the sync checks " + e); fails++; }
            o.Add(fails == 0 ? "lights self-test: all passed" : "lights self-test: " + fails + " FAILED");
            File.WriteAllLines(file, o);
            return fails == 0 ? 0 : 1;
        }

        // ---- in step with other machines (LightsSync.cs; the same checks and numbers as the Mac and Android) ----
        static void SyncChecks(List<string> o, Action<string, bool> Check)
        {
            // the sums and the shared string: these numbers must come out the same on every platform (docs/lights-sync.md)
            long m1 = SyncMath.Mix(1), m5 = SyncMath.Mix(-5);
            long gs = SyncMath.GroupSeed("00112233445566778899aabbccddeeff"), ss = SyncMath.SlotSeed(42, 14000000, 3);
            o.Add("CHECK sync mix " + m1 + " " + m5);
            o.Add("CHECK sync groupSeed " + gs);
            o.Add("CHECK sync slotSeed " + ss);
            Check("sync sums: mix, group seed, slot seed",
                  m1 == -7995527694508729151L && m5 == 1635312068028924514L && gs == -2443012293398396471L && ss == 4139567448245037485L);
            const long T = 1797700000000L;
            foreach (var v in new[] { new[] { 1, 1, 0, T, 514505797 }, new[] { 0, 7, 0, T + 100000, 829103160 },
                                      new[] { 3, 2, T + 40000, T + 65500, 231574881 }, new[] { 6, 5, T - 500000, T + 125990, 597423419 } })
            {
                var got = SharedString.Vector((int)v[0], v[1], v[2], v[3]);
                o.Add("CHECK sync string " + v[0] + " " + v[1] + " " + got);
                Check("shared string: pattern " + v[0] + ", change " + v[1] + " (" + v[4] + ", got " + got + ")", got == v[4]);
            }
            {
                var s = new LightSettings(4, "a", true, 0, 0, 50, 70, T + 3000);
                var a = new SharedString(9); a.Advance(s, T + 300000);
                var b = new SharedString(9);
                for (var t = T; t < T + 300000; t += 16) b.Advance(s, t);
                b.Advance(s, T + 300000);
                Check("shared string: joining late lands on the same lights as running all along", a.Engine.Checksum == b.Engine.Checksum);
            }
            {
                var a = new LightSettings(3, "aa", false, 2, 5, 37, 91, 123456789012L);
                var b = LightSettings.FromMap(SyncNet.Wire(a.ToMap()));
                Check("settings: the newest change wins, then the larger machine id; they survive a message",
                      new LightSettings(4, "aa").NewerThan(a) && new LightSettings(3, "ab").NewerThan(a) && !a.NewerThan(a) &&
                      b != null && b.Same(a) && b.N == 3 && b.By == "aa" && b.At == a.At && LightSettings.FromMap(new Dictionary<string, object> { ["k"] = "set" }) == null);
                var text = Json.Write(new GroupClock("a").Request(T));
                var back = SyncNet.Wire(new GroupClock("a").Request(T));
                Check("messages carry the 64-bit times as whole numbers", text.Contains("\"a\":" + T) && text.Contains("\"g\":" + T) && SyncMath.Num(back["a"]) == T);
            }
            var mesh = new SyncNet(new[] { Tuple.Create("a", 800L), Tuple.Create("b", -350L), Tuple.Create("c", 12345L) }); mesh.LinkAll(); mesh.Run(6000);
            Check("clock: three machines 12 seconds apart agree within 5 ms, on the lowest id's time",
                  mesh.Spread() <= 5 && Math.Abs(mesh.Group("a") - mesh.Group("c")) <= 5 && mesh.Nodes["a"].Sync.Clock.Offset == 0.0);
            {
                var before = mesh.Sent("set");
                mesh.Nodes["c"].Local = new LightSettings(0, "c", true, 3, 4, 80, 60, 0); mesh.Run(2000);
                var sets = mesh.Sent("set") - before;
                var sums = mesh.Nodes.Values.Select(n => n.Sync.Engine().Checksum).Distinct().Count();
                Check("clock: a change lands on the same step everywhere, and is not sent back",
                      sets == 2 && sums == 1 && mesh.Nodes.Values.All(n => n.Sync.Cur.Pattern == 3 && n.Sync.Cur.By == "c" && n.Sync.Cur.N == 2) &&
                      mesh.Nodes["a"].Applied == 3 && mesh.Nodes["c"].Applied == 0);
            }
            {
                var before = mesh.Sent("set"); var c = mesh.Nodes["b"];
                for (var i = 0; i < 100; i++) { c.Local = new LightSettings(0, "b", true, 3, 4, 20 + i % 70, 60, 0); mesh.Run(20); }
                mesh.Run(1500);
                var per = (mesh.Sent("set") - before) / 2;          // each change goes to two members
                Check("clock: a slider dragged for two seconds sends at most three changes a second (" + per + ")",
                      per >= 2 && per <= 8 && mesh.Nodes.Values.All(n => n.Sync.Cur.Speed == c.Local.Speed));
            }
            {
                var g0 = mesh.Group("b") - mesh.Now;
                mesh.Drop("a"); mesh.Run(5000);
                Check("clock: the lowest machine leaves and group time does not jump",
                      Math.Abs((mesh.Group("b") - mesh.Now) - g0) <= 5 && mesh.Spread() <= 5 && mesh.Nodes["b"].Sync.Clock.Root == "b");
            }
            {
                var n = new SyncNet(new[] { Tuple.Create("p", 400L), Tuple.Create("m", -900L), Tuple.Create("d", 3000L) }); n.Link("p", "m"); n.Link("m", "d"); n.Run(8000);
                Check("clock: a chain (phone to one desktop to another) still ends on one time",
                      n.Spread() <= 5 && n.Nodes["m"].Sync.Clock.Root == "d" && n.Nodes["p"].Sync.Clock.Root == "d");
            }
            {
                var n = new SyncNet(new[] { Tuple.Create("a", 0L), Tuple.Create("b", 250L) }); n.LinkAll(); n.Run(4000);
                n.Nodes["b"].Local = new LightSettings(0, "b", true, 6, 2, 30, 90, 0); n.Run(200000);
                n.Add("z", -4000, new LightSettings(0, "z", true, 1, 1, 50, 70, 0)); n.Link("z", "a"); n.Link("z", "b"); n.Run(8000);
                Check("clock: a machine that joins late takes the group's settings and shows the same lights",
                      n.Spread() <= 5 && n.Nodes["z"].Sync.Cur.Pattern == 6 && n.Nodes.Values.Select(x => x.Sync.Engine().Checksum).Distinct().Count() == 1);
            }
            {
                var n = new SyncNet(new[] { Tuple.Create("a", 0L), Tuple.Create("b", 70L) }); n.LinkAll(); n.Run(10000);
                var before = n.Count; n.Run(1800000, 100);
                Check("clock: nothing is sent while nothing changes, except a clock check per link every ten minutes (" + (n.Count - before) + ")",
                      n.Count - before >= 8 && n.Count - before <= 16);
            }
            {
                // what the app shows: bulb i shows shared bulb i mod 96
                var n = new SyncNet(new[] { Tuple.Create("a", 0L), Tuple.Create("b", 0L) }); n.LinkAll(); n.Run(2000);
                var src = n.Nodes["a"].Sync.Engine().Leds;
                var leds = new Led[200];
                for (var i = 0; i < leds.Length; i++) leds[i] = src[i % src.Length];
                Check("the shared string has 96 bulbs, and both machines are showing it",
                      src.Length == 96 && n.Nodes.Values.All(x => x.Sync.Active) && leds[5].C.Equals(leds[101].C) && leds[5].B == leds[101].B);
            }
        }

        /// A pretend network for the sync checks: machines whose clocks differ, and messages that take 5 ms (and go
        /// through JSON, as they do between machines).
        sealed class SyncNet
        {
            public sealed class Node { public string Id; public long Skew; public LightsSync Sync; public LightSettings Local; public int Applied; }
            sealed class Msg { public long Due; public string To, From; public Dictionary<string, object> Body; }
            public readonly Dictionary<string, Node> Nodes = new Dictionary<string, Node>();     // (insertion order: nothing is removed but in Drop)
            readonly HashSet<string> links = new HashSet<string>();
            List<Msg> queue = new List<Msg>();
            readonly Dictionary<string, int> kinds = new Dictionary<string, int>();
            public long Now = 1797700000000L;
            public int Count;

            public SyncNet(IEnumerable<Tuple<string, long>> start) { foreach (var x in start) Add(x.Item1, x.Item2, new LightSettings(0, x.Item1, true, 1, 0, 50, 70, 0)); }

            public static Dictionary<string, object> Wire(Dictionary<string, object> body) => Json.Parse(Json.Write(body));

            public void Add(string id, long skew, LightSettings local)
            {
                var n = new Node { Id = id, Skew = skew, Local = local };
                n.Sync = new LightsSync(id, "group", () => Now + n.Skew, (peer, body) =>
                {
                    var b = Wire(body);
                    foreach (var other in Nodes.Keys.ToList())
                        if (other != id && (peer == null || peer == other) && Linked(id, other))
                        {
                            queue.Add(new Msg { Due = Now + 5, To = other, From = id, Body = b }); Count++;
                            var k = body["k"] as string ?? "";
                            kinds[k] = (kinds.TryGetValue(k, out var c) ? c : 0) + 1;
                        }
                }, s => { n.Applied++; n.Local = s.Copy(); });
                Nodes[id] = n;
            }
            static string Key(string a, string b) => string.CompareOrdinal(a, b) < 0 ? a + "|" + b : b + "|" + a;
            bool Linked(string a, string b) => links.Contains(Key(a, b));
            public void Link(string a, string b)
            {
                links.Add(Key(a, b));
                Nodes[a].Sync.PeerUp(b, Nodes[a].Local); Nodes[b].Sync.PeerUp(a, Nodes[b].Local);
            }
            public void LinkAll() { var ids = Nodes.Keys.ToList(); for (var i = 0; i < ids.Count; i++) for (var j = i + 1; j < ids.Count; j++) Link(ids[i], ids[j]); }
            public void Drop(string id)
            {
                Nodes.Remove(id); links.RemoveWhere(l => l.Split('|').Contains(id));
                foreach (var n in Nodes.Values) n.Sync.PeerDown(id);
            }
            public int Sent(string kind) => kinds.TryGetValue(kind, out var c) ? c : 0;
            public long Group(string id) => Nodes[id].Sync.GroupNow();
            public long Spread() { var g = Nodes.Values.Select(n => n.Sync.GroupNow()).ToList(); return g.Max() - g.Min(); }
            public void Run(long ms, long step = 10)
            {
                var end = Now + ms;
                while (Now < end)
                {
                    Now += step;
                    var due = queue.Where(m => m.Due <= Now).ToList();
                    queue = queue.Where(m => m.Due > Now).ToList();
                    foreach (var m in due) if (Nodes.TryGetValue(m.To, out var to)) to.Sync.OnMessage(m.From, m.Body);
                    foreach (var n in Nodes.Values.ToList())
                    {
                        if (n.Local != null) n.Sync.Local(n.Local.On, n.Local.Pattern, n.Local.Palette, n.Local.Speed, n.Local.Intensity);
                        n.Sync.Tick();
                    }
                }
            }
        }

        static unsafe void Paste(LightScene scene, Graphics g, double y, double S)
        {
            foreach (var st in scene.Strips)
                using (var bmp = new Bitmap(st.Pw, st.Ph, PixelFormat.Format32bppPArgb))
                {
                    var d = bmp.LockBits(new Rectangle(0, 0, st.Pw, st.Ph), ImageLockMode.WriteOnly, PixelFormat.Format32bppPArgb);
                    for (var row = 0; row < st.Ph; row++) Marshal.Copy(st.Buf, row * st.Pw * 4, d.Scan0 + row * d.Stride, st.Pw * 4);
                    bmp.UnlockBits(d);
                    g.InterpolationMode = scene.Look.Retro ? InterpolationMode.NearestNeighbor : InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = PixelOffsetMode.Half;
                    g.DrawImage(bmp, new RectangleF((float)(st.X * S), (float)((y + st.Y) * S), (float)(st.W * S), (float)(st.H * S)));
                }
        }

        public static int Snapshot(string dir)
        {
            Directory.CreateDirectory(dir);
            double S = 2, W = 760, rowH = 74;
            var types = (BulbType[])Enum.GetValues(typeof(BulbType));
            foreach (var retro in new[] { false, true })
                using (var bmp = new Bitmap((int)(W * S), (int)(rowH * types.Length * 2 * S), PixelFormat.Format32bppPArgb))
                using (var g = Graphics.FromImage(bmp))
                {
                    for (var i = 0; i < types.Length; i++)
                        for (var j = 0; j < 2; j++)
                        {
                            var row = i * 2 + j;
                            using (var bg = new SolidBrush(j == 1 ? Color.FromArgb(219, 224, 230) : Color.FromArgb(18, 26, 43))) g.FillRectangle(bg, 0, (float)(row * rowH * S), (float)(W * S), (float)(rowH * S));
                            var look = LightLook.Default; look.Type = types[i]; look.Retro = retro;
                            if (j == 1) look.Glass = 0.4;
                            var scene = new LightScene(W, 400, 0, 400, S, look);
                            var e = new LightEngine(11); e.Resize(scene.Bulbs.Length); e.Pattern = j == 0 ? LightPattern.Steady : LightPattern.Twinkle;
                            for (var k = 0; k < 40; k++) e.Step(1.0 / 12);
                            scene.Render(e.Leds, 1, 1, 0.7, true);
                            Paste(scene, g, row * rowH, S);
                        }
                    bmp.Save(Path.Combine(dir, retro ? "lights_8bit.png" : "lights_realistic.png"), ImageFormat.Png);
                }
            using (var bmp = new Bitmap(16 * 8 * 8, 26 * 8, PixelFormat.Format32bppPArgb))
            using (var g = Graphics.FromImage(bmp))
            {
                g.ScaleTransform(8, 8);
                for (var k = 0; k < 8; k++)
                {
                    using (var bg = new SolidBrush(k >= 4 ? Color.FromArgb(36, 36, 36) : Color.FromArgb(230, 230, 230))) g.FillRectangle(bg, k * 16, 0, 16, 26);
                    LightSwitchArt.Draw(g, new RectangleF(k * 16 + 2, 2, 12, 22), k % 2 == 0, k % 4 >= 2);
                }
                bmp.Save(Path.Combine(dir, "lights_switches.png"), ImageFormat.Png);
            }
            return 0;
        }
    }
}
