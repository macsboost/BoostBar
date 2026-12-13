// 0.4.18: the paste notice. Copies ClipBridge brings go on the clipboard as a live object that Windows asks for the
// data each time something pastes, so ClipBridge sees the paste; a small popup above the tray then says what was
// pasted and from where, with a live progress bar for files sent when pasted.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using System.Windows.Forms;

namespace ClipBridge
{
    /// What the paste notice says.
    sealed class PasteInfo
    {
        public string From, Title, Detail;
        public Image Thumb;
        public Transfer Transfer;          // files sent when pasted: their transfer, for the progress bar
    }

    /// A copy on the clipboard whose data is rendered when an app asks for it. Reads in the first second are taken for
    /// a program reading every copy as it lands (clipboard history, Win+V), not for a paste: no notice.
    [ComVisible(true)]
    public sealed class LiveClip : System.Runtime.InteropServices.ComTypes.IDataObject
    {
        [DllImport("shell32.dll")] static extern int SHCreateStdEnumFmtEtc(uint cfmt, [In] FORMATETC[] afmt, out IEnumFORMATETC ppenumFormatEtc);
        [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
        [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr h);
        [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr h);
        [DllImport("ole32.dll")] static extern void ReleaseStgMedium(ref STGMEDIUM medium);
        [DllImport("ole32.dll")] public static extern int OleSetClipboard(System.Runtime.InteropServices.ComTypes.IDataObject pDataObj);
        [DllImport("ole32.dll")] public static extern int OleIsCurrentClipboard(System.Runtime.InteropServices.ComTypes.IDataObject pDataObj);
        [DllImport("ole32.dll")] public static extern int OleFlushClipboard();

        public const short CfUnicodeText = 13, CfDib = 8, CfHdrop = 15;
        public static short Cf(string name) => (short)DataFormats.GetFormat(name).Id;
        const int DV_E_FORMATETC = unchecked((int)0x80040064), E_NOTIMPL = unchecked((int)0x80004001);
        const int OLE_E_ADVISENOTSUPPORTED = unchecked((int)0x80040003), DATA_S_SAMEFORMATETC = 0x00040130;

        readonly List<KeyValuePair<short, Func<byte[]>>> formats = new List<KeyValuePair<short, Func<byte[]>>>();
        readonly Dictionary<short, byte[]> made = new Dictionary<short, byte[]>();
        internal PasteInfo Info;
        internal DateTime SetAt = DateTime.UtcNow;
        internal volatile bool Flushing;
        internal Action<string> Log;                // the first request, for the log
        bool logged;
        static readonly short CfEffect = Cf("Preferred DropEffect");

        internal LiveClip Add(short cf, Func<byte[]> render) { formats.Add(new KeyValuePair<short, Func<byte[]>>(cf, render)); return this; }

        public void GetData(ref FORMATETC format, out STGMEDIUM medium)
        {
            medium = new STGMEDIUM();
            var cf = format.cfFormat;
            if ((format.tymed & TYMED.TYMED_HGLOBAL) == 0 || format.dwAspect != DVASPECT.DVASPECT_CONTENT || !formats.Any(f => f.Key == cf))
                Marshal.ThrowExceptionForHR(DV_E_FORMATETC);
            byte[] b;
            lock (made) if (!made.TryGetValue(cf, out b)) made[cf] = b = formats.First(f => f.Key == cf).Value() ?? new byte[0];
            var h = GlobalAlloc(0x0042, (UIntPtr)Math.Max(1, b.Length));
            var p = GlobalLock(h); Marshal.Copy(b, 0, p, b.Length); GlobalUnlock(h);
            medium.tymed = TYMED.TYMED_HGLOBAL; medium.unionmember = h;
            var now = DateTime.UtcNow;
            double after = (now - SetAt).TotalSeconds;
            if (!logged && !Flushing && cf != CfEffect)
            {
                logged = true;
                Log?.Invoke($"something asked for format {cf} {after * 1000:0} ms after the copy landed");
            }
        }

        public void GetDataHere(ref FORMATETC format, ref STGMEDIUM medium) { Marshal.ThrowExceptionForHR(E_NOTIMPL); }
        public int QueryGetData(ref FORMATETC format)
        {
            var cf = format.cfFormat;
            return (format.tymed & TYMED.TYMED_HGLOBAL) != 0 && formats.Any(f => f.Key == cf) ? 0 : DV_E_FORMATETC;
        }
        public int GetCanonicalFormatEtc(ref FORMATETC formatIn, out FORMATETC formatOut) { formatOut = formatIn; formatOut.ptd = IntPtr.Zero; return DATA_S_SAMEFORMATETC; }
        public void SetData(ref FORMATETC formatIn, ref STGMEDIUM medium, bool release) { if (release) ReleaseStgMedium(ref medium); }
        public IEnumFORMATETC EnumFormatEtc(DATADIR direction)
        {
            if (direction != DATADIR.DATADIR_GET) Marshal.ThrowExceptionForHR(E_NOTIMPL);
            var f = formats.Select(x => new FORMATETC { cfFormat = x.Key, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL }).ToArray();
            Marshal.ThrowExceptionForHR(SHCreateStdEnumFmtEtc((uint)f.Length, f, out var e));
            return e;
        }
        public int DAdvise(ref FORMATETC pFormatetc, ADVF advf, IAdviseSink adviseSink, out int connection) { connection = 0; return OLE_E_ADVISENOTSUPPORTED; }
        public void DUnadvise(int connection) { Marshal.ThrowExceptionForHR(OLE_E_ADVISENOTSUPPORTED); }
        public int EnumDAdvise(out IEnumSTATDATA enumAdvise) { enumAdvise = null; return OLE_E_ADVISENOTSUPPORTED; }

        // ---- what each format holds ----
        internal static byte[] Text(string s) => Encoding.Unicode.GetBytes((s ?? "") + "\0");

        internal static byte[] Dib(byte[] picture)
        {
            using (var ms = new MemoryStream(picture))
            using (var img = Image.FromStream(ms))
            using (var bmp = new Bitmap(img))
            using (var o = new MemoryStream())
            {
                bmp.Save(o, System.Drawing.Imaging.ImageFormat.Bmp);
                var b = o.ToArray();
                return b.Skip(14).ToArray();               // a DIB is a .bmp without its 14-byte file header
            }
        }

        internal static byte[] Drop(IEnumerable<string> paths)
        {
            var list = Encoding.Unicode.GetBytes(string.Concat(paths.Select(p => p + "\0")) + "\0");
            var o = new byte[20 + list.Length];
            BitConverter.GetBytes(20).CopyTo(o, 0);       // DROPFILES: where the names start, a point, fNC, fWide
            BitConverter.GetBytes(1).CopyTo(o, 16);
            list.CopyTo(o, 20);
            return o;
        }
    }

    /// The popup above the tray. It never takes the focus from the app being pasted into.
    sealed class NoticeForm : Form
    {
        readonly Engine engine;
        PasteInfo info;
        public PasteInfo Current => info;
        DateTime shownAt;
        DateTime? endedAt;
        bool hovering;
        readonly Timer timer = new Timer { Interval = 100 };
        // 0.4.20: laid out for the screen's scaling (the app is per-monitor DPI aware: fonts grow with it, so every
        // size here does too), measured from the fonts, never clipped
        float S => DeviceDpi / 96f;
        int P(float v) => (int)Math.Round(v * S);
        Rectangle CloseRect => new Rectangle(Width - P(26), P(8), P(18), P(18));
        Font bold, norm, small;
        int fontDpi;
        void Fonts()
        {
            if (fontDpi == DeviceDpi && bold != null) return;
            bold?.Dispose(); norm?.Dispose(); small?.Dispose();
            // point sizes, for this screen's DPI: WinForms fonts are made at the system DPI, so scale by the difference
            float k = DeviceDpi / (float)SysDpi;
            bold = new Font("Segoe UI Semibold", 10f * k); norm = new Font("Segoe UI", 9.5f * k); small = new Font("Segoe UI", 9f * k);
            fontDpi = DeviceDpi;
        }
        static int SysDpi { get { using (var g = Graphics.FromHwnd(IntPtr.Zero)) return (int)g.DpiX; } }
        int LineH(Font f) => TextRenderer.MeasureText("Ag", f, new Size(int.MaxValue, int.MaxValue), TextFormatFlags.NoPadding).Height;

        /// The rows, top to bottom, and the height they need.
        int Layout(out int yHead, out int yTitle, out int yDetail, out int yBar, out int yLine, out int yNote)
        {
            Fonts();
            int y = P(10);
            yHead = y; y += LineH(bold) + P(3);
            yTitle = y; y += LineH(norm) + P(2);
            yDetail = -1; if (info?.Detail != null) { yDetail = y; y += LineH(small) + P(2); }
            yBar = yLine = yNote = -1;
            var t = info?.Transfer;
            if (t != null)
            {
                y += P(6); yBar = y; y += P(6) + P(6);
                yLine = y; y += LineH(small);
                string note = null; lock (t.Peers) note = t.Peers.Values.Select(p => p.Note).FirstOrDefault(n => n != null);
                if (note != null && t.State == "active") { y += P(2); yNote = y; y += LineH(small); }
            }
            y += P(10);
            return info?.Thumb != null ? Math.Max(y, P(76)) : y;
        }

        public NoticeForm(Engine e)
        {
            engine = e;
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; TopMost = true; StartPosition = FormStartPosition.Manual;
            DoubleBuffered = true; BackColor = SystemColors.Window; Width = 380; Height = 80;
            timer.Tick += (s, a) => Step();
            MouseEnter += (s, a) => hovering = true;
            MouseLeave += (s, a) => hovering = false;
            MouseDown += (s, a) =>
            {
                if (!CloseRect.Contains(a.Location)) return;
                var t = info?.Transfer;
                if (t != null && t.State == "active") engine.CancelTransfer(t.Id); else Close2();
            };
        }

        protected override bool ShowWithoutActivation => true;
        protected override CreateParams CreateParams
        {
            get { var p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80 | 0x8; return p; }   // no activate, tool window, topmost
        }

        public void Show(PasteInfo i)
        {
            var mode = engine.PasteNotice;
            if (mode == "off" || (mode == "slow" && i.Transfer == null)) return;
            info = i; shownAt = DateTime.UtcNow; endedAt = null;
            timer.Start();
            Step();
        }

        void Close2() { info = null; timer.Stop(); Hide(); }

        /// A quick paste for 1.5 s; a transfer while it runs (with "only transfers over 1 second", once it has run that
        /// long), then 2 s after it is done, or 5 s after it stopped. Hovering keeps it.
        void Step()
        {
            if (info == null) { timer.Stop(); return; }
            var t = info.Transfer;
            if (t != null && t.State != "active" && endedAt == null)
            {
                endedAt = DateTime.UtcNow;
                if (engine.PasteNotice == "slow" && !Visible) { Close2(); return; }
            }
            else if (t == null && endedAt == null) endedAt = shownAt;
            double hold = t == null ? 1.5 : t.State == "done" ? 2 : 5;
            if (endedAt.HasValue && (DateTime.UtcNow - endedAt.Value).TotalSeconds > hold && !hovering) { Close2(); return; }
            if (engine.PasteNotice == "slow" && t != null && t.State == "active" && (DateTime.UtcNow - shownAt).TotalSeconds < 1) return;
            int h = Layout(out _, out _, out _, out _, out _, out _);
            var wa = Screen.PrimaryScreen.WorkingArea;
            int w = P(380);
            Bounds = new Rectangle(wa.Right - w - P(12), wa.Bottom - h - P(12), w, h);
            if (!Visible) Show();
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (var pen = new Pen(SystemColors.ControlDark)) g.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
            if (info == null) return;
            Layout(out int yHead, out int yTitle, out int yDetail, out int yBar, out int yLine, out int yNote);
            int x = P(14);
            if (info.Thumb != null) { g.DrawImage(info.Thumb, new Rectangle(P(10), P(10), P(56), P(56))); x = P(76); }
            int right = Width - P(14);
            var t = info.Transfer; var state = t?.State ?? "done";
            var head = t == null ? "Ready to paste from " + info.From : state == "active" ? "Pasting from " + info.From
                     : state == "done" ? "Pasted from " + info.From : state == "cancelled" ? "Paste cancelled" : "Paste stopped";
            const TextFormatFlags One = TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine | TextFormatFlags.NoPadding;
            var fg = SystemColors.WindowText; var grey = SystemColors.GrayText;

            // the head leaves room for the ×
            TextRenderer.DrawText(g, head, bold, new Rectangle(x, yHead, CloseRect.Left - P(6) - x, LineH(bold)), fg, One | TextFormatFlags.EndEllipsis);

            // the name shortened in its middle (its ending and extension stay), the size kept whole on the right
            string name = info.Title ?? "", size = "";
            int cut = name.LastIndexOf(", ", StringComparison.Ordinal);
            if (cut > 0) { size = name.Substring(cut + 2); name = name.Substring(0, cut); }
            int sw = size.Length > 0 ? TextRenderer.MeasureText(g, size, norm, Size.Empty, One).Width : 0;
            int nameW = right - x - (sw > 0 ? sw + P(10) : 0);
            TextRenderer.DrawText(g, Middle(g, name, norm, nameW, One), norm, new Rectangle(x, yTitle, nameW, LineH(norm)), fg, One);
            if (sw > 0) TextRenderer.DrawText(g, size, norm, new Rectangle(right - sw, yTitle, sw, LineH(norm)), grey, One);
            if (yDetail >= 0) TextRenderer.DrawText(g, info.Detail, small, new Rectangle(x, yDetail, right - x, LineH(small)), grey, One | TextFormatFlags.EndEllipsis);

            var c = CloseRect;
            using (var p = new Pen(grey, 1.5f * S)) { int m = P(5); g.DrawLine(p, c.Left + m, c.Top + m, c.Right - m, c.Bottom - m); g.DrawLine(p, c.Right - m, c.Top + m, c.Left + m, c.Bottom - m); }
            if (t == null) return;

            double frac = Math.Max(0, Math.Min(1, t.Fraction));
            var bar = new Rectangle(x, yBar, right - x, P(6));
            using (var b = new SolidBrush(Color.FromArgb(40, 0, 0, 0))) FillRound(g, b, bar);
            if (frac > 0)
                using (var b = new SolidBrush(state == "failed" || state == "cancelled" ? Color.IndianRed : SystemColors.Highlight))
                    FillRound(g, b, new Rectangle(bar.X, bar.Y, Math.Max(bar.Height, (int)(bar.Width * frac)), bar.Height));

            // amounts on the left, speed and time left on the right
            string left, rightText = "";
            if (state == "active")
            {
                left = $"{Art.Human(t.DoneBytes)} of {Art.Human(t.TotalBytes)}";
                double rate = t.Rate();
                var secs = t.SecondsLeft();
                if (rate > 0) rightText = $"{Art.Human(rate)}/s";
                if (secs.HasValue) rightText += (rightText.Length > 0 ? "  \u00b7  " : "") + Left(secs.Value);
            }
            else if (state == "done") left = $"Done: {Art.Human(t.DoneBytes)} in {Math.Max(1, (t.Finished ?? T.Now()) - t.Started):0} s";
            else left = state == "cancelled" ? "Cancelled" : "Stopped";
            int rw = rightText.Length > 0 ? TextRenderer.MeasureText(g, rightText, small, Size.Empty, One).Width : 0;
            TextRenderer.DrawText(g, left, small, new Rectangle(x, yLine, right - x - (rw > 0 ? rw + P(10) : 0), LineH(small)), grey, One | TextFormatFlags.EndEllipsis);
            if (rw > 0) TextRenderer.DrawText(g, rightText, small, new Rectangle(right - rw, yLine, rw, LineH(small)), grey, One);
            if (yNote >= 0)
            {
                string note; lock (t.Peers) note = t.Peers.Values.Select(p => p.Note).FirstOrDefault(n => n != null);
                if (note != null) TextRenderer.DrawText(g, note, small, new Rectangle(x, yNote, right - x, LineH(small)), Color.DarkOrange, One | TextFormatFlags.EndEllipsis);
            }
        }

        static string Left(double s)
        {
            if (s < 1) return "almost done";
            if (s < 60) return $"about {Math.Round(s):0} s left";
            if (s < 3600) return $"about {Math.Round(s / 60):0} min left";
            return $"about {s / 3600:0.#} h left";
        }

        /// Shortens text in its middle to fit, so a file name keeps its ending and extension.
        static string Middle(Graphics g, string s, Font f, int width, TextFormatFlags flags)
        {
            if (width <= 0 || TextRenderer.MeasureText(g, s, f, Size.Empty, flags).Width <= width) return s;
            int lo = 0, hi = s.Length;
            string best = "\u2026";
            while (lo <= hi)
            {
                int keep = (lo + hi) / 2;
                int head = (keep + 1) / 2, tail = keep - head;
                string tryS = s.Substring(0, head) + "\u2026" + s.Substring(s.Length - tail);
                if (TextRenderer.MeasureText(g, tryS, f, Size.Empty, flags).Width <= width) { best = tryS; lo = keep + 1; } else hi = keep - 1;
            }
            return best;
        }

        static void FillRound(Graphics g, Brush b, Rectangle r)
        {
            int d = r.Height;
            using (var path = new GraphicsPath())
            {
                path.AddArc(r.X, r.Y, d, d, 90, 180);
                path.AddArc(r.Right - d, r.Y, d, d, 270, 180);
                path.CloseFigure();
                g.FillPath(b, path);
            }
        }

        protected override void OnDpiChanged(DpiChangedEventArgs e) { base.OnDpiChanged(e); fontDpi = 0; }
    }
}
