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
        internal Action<PasteInfo> OnPaste;
        internal DateTime SetAt = DateTime.UtcNow;
        internal volatile bool Flushing;
        internal Action<string> Log;                // the first request, for the log
        bool logged;
        public const double Grace = 1.0;
        DateTime lastNotice = DateTime.MinValue;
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
                Log?.Invoke($"something asked for format {cf} {after * 1000:0} ms after the copy landed"
                            + (after < Grace ? ": taken as a program reading every copy, no notice" : ": a paste"));
            }
            if (!Flushing && cf != CfEffect && after >= Grace && (now - lastNotice).TotalSeconds > 2 && Info != null)
            {
                lastNotice = now;
                OnPaste?.Invoke(Info);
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
        DateTime shownAt;
        DateTime? endedAt;
        bool hovering;
        readonly Timer timer = new Timer { Interval = 100 };
        Rectangle CloseRect => new Rectangle(Width - 26, 6, 18, 18);

        public NoticeForm(Engine e)
        {
            engine = e;
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; TopMost = true; StartPosition = FormStartPosition.Manual;
            DoubleBuffered = true; BackColor = SystemColors.Window; Width = 360; Height = 80;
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
            int h = 62 + (info.Detail != null ? 18 : 0) + (t != null ? 38 : 0);
            if (info.Thumb != null) h = Math.Max(h, 78);
            var wa = Screen.PrimaryScreen.WorkingArea;
            Bounds = new Rectangle(wa.Right - Width - 12, wa.Bottom - h - 12, Width, h);
            if (!Visible) Show();
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            using (var pen = new Pen(SystemColors.ControlDark)) g.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
            if (info == null) return;
            int x = 12;
            if (info.Thumb != null) { g.DrawImage(info.Thumb, new Rectangle(10, 10, 56, 56)); x = 76; }
            var t = info.Transfer; var state = t?.State ?? "done";
            var head = t == null ? "Pasted from " + info.From : state == "active" ? "Pasting from " + info.From : state == "done" ? "Pasted from " + info.From : "Paste stopped";
            var w = Width - x - 34;
            var fmt = new StringFormat { Trimming = StringTrimming.EllipsisPath, FormatFlags = StringFormatFlags.NoWrap };
            using (var bold = new Font("Segoe UI", 9.5f, FontStyle.Bold))
            using (var norm = new Font("Segoe UI", 9.5f))
            using (var small = new Font("Segoe UI", 8.5f))
            {
                g.DrawString(head, bold, SystemBrushes.WindowText, new RectangleF(x, 8, w, 18), fmt);
                g.DrawString(info.Title, norm, SystemBrushes.WindowText, new RectangleF(x, 27, w, 18), fmt);
                int y = 46;
                if (info.Detail != null) { g.DrawString(info.Detail, small, SystemBrushes.GrayText, new RectangleF(x, y, w, 16), fmt); y += 18; }
                var c = CloseRect;
                using (var p = new Pen(SystemColors.GrayText, 1.5f)) { g.DrawLine(p, c.Left + 5, c.Top + 5, c.Right - 5, c.Bottom - 5); g.DrawLine(p, c.Right - 5, c.Top + 5, c.Left + 5, c.Bottom - 5); }
                double frac = t?.Fraction ?? 1;
                var bar = new Rectangle(x, y + 2, Width - x - 14, 6);
                using (var b = new SolidBrush(Color.FromArgb(40, 0, 0, 0))) g.FillRectangle(b, bar);
                using (var b = new SolidBrush(state == "failed" || state == "cancelled" ? Color.IndianRed : SystemColors.Highlight))
                    g.FillRectangle(b, new Rectangle(bar.X, bar.Y, Math.Max(6, (int)(bar.Width * frac)), bar.Height));
                if (t == null) return;
                string line;
                if (state == "active")
                {
                    line = $"{Art.Human(t.DoneBytes)} of {Art.Human(t.TotalBytes)}  ·  {Art.Human(t.Rate())}/s";
                    var left = t.SecondsLeft(); if (left.HasValue) line += $"  ·  about {Math.Round(left.Value):0} s left";
                }
                else if (state == "done") line = $"Done: {Art.Human(t.DoneBytes)} in {Math.Max(1, (t.Finished ?? T.Now()) - t.Started):0} s";
                else line = state == "cancelled" ? "Cancelled" : "Stopped";
                g.DrawString(line, small, SystemBrushes.GrayText, new RectangleF(x, y + 12, w + 20, 16), fmt);
                string note; lock (t.Peers) note = t.Peers.Values.Select(p => p.Note).FirstOrDefault(n => n != null);
                if (note != null && state == "active") g.DrawString(note, small, Brushes.DarkOrange, new RectangleF(x, y + 28, w + 20, 16), fmt);
            }
        }
    }
}
