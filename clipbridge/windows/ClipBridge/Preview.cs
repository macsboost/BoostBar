// What the paperclip's hover says about a copy from another machine: a picture, the beginning of a text, or facts about
// files, drawn in the radar's place for 2 minutes and never bigger than it (Dec 28, 2026; the Mac's Preview.swift and
// PreviewMac.swift, and Linux's preview.py, show the same). Kept in memory only, never logged or saved.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    static class FileKinds
    {
        /// "1.4 GB", "3.2 MB", "640 KB", "12 bytes".
        public static string SizeText(long n)
        {
            if (n < 1024) return n + (n == 1 ? " byte" : " bytes");
            if (n < 1024 * 1024) return (n < 10240 ? (n / 1024.0).ToString("0.0") : (n / 1024.0).ToString("0")) + " KB";
            if (n < 1024L * 1024 * 1024) return (n / 1048576.0).ToString("0.0") + " MB";
            return (n / 1073741824.0).ToString("0.0") + " GB";
        }

        static readonly Dictionary<string, Tuple<string, string>> table = new Dictionary<string, Tuple<string, string>>();
        static FileKinds()
        {
            void Add(string endings, string one, string many) { foreach (var e in endings.Split(' ')) table[e] = Tuple.Create(one, many); }
            Add("jpg jpeg png heic heif gif webp tif tiff bmp dng avif", "photo", "photos");
            Add("mov mp4 m4v avi mkv webm", "video", "videos");
            Add("pdf", "PDF", "PDFs");
            Add("mp3 m4a wav aac flac aif aiff ogg", "audio file", "audio files");
            Add("doc docx pages rtf txt md odt", "document", "documents");
            Add("xls xlsx csv numbers ods", "spreadsheet", "spreadsheets");
            Add("ppt pptx key odp", "presentation", "presentations");
            Add("zip 7z rar gz tar dmg iso", "archive", "archives");
        }

        public static string Ending(string name)
        {
            var last = name.Substring(name.LastIndexOf('/') + 1);
            int dot = last.LastIndexOf('.');
            return dot <= 0 ? "" : last.Substring(dot + 1).ToLowerInvariant();
        }
        public static Tuple<string, string> Of(string name) => table.TryGetValue(Ending(name), out var k) ? k : null;
        public static bool IsPicture(string name) => Of(name)?.Item1 == "photo";
        /// "PDF", "HEIC photo", "ZIP archive", "XYZ file", "file".
        public static string Name(string n)
        {
            var e = Ending(n).ToUpperInvariant(); var k = Of(n);
            return k == null ? (e == "" ? "file" : e + " file") : k.Item1 == "PDF" ? "PDF" : e + " " + k.Item1;
        }
        public static string Some(int n, string one, string many) => n.ToString("N0") + " " + (n == 1 ? one : many);
    }

    /// The beginning of a text, and how much there is.
    sealed class TextFacts
    {
        public readonly string Head, Site, Rest; public readonly int Chars, Lines;

        public TextFacts(string s)
        {
            var t = (s ?? "").Replace("\r\n", "\n").Replace('\r', '\n');
            Chars = new System.Globalization.StringInfo(t).LengthInTextElements;
            var trimmed = t.Trim('\n');
            Lines = trimmed == "" ? 0 : trimmed.Count(c => c == '\n') + 1;
            Head = string.Join("\n", (trimmed.Length > 1500 ? trimmed.Substring(0, 1500) : trimmed).Split('\n').Take(30)).Replace("\t", "    ");
            var one = t.Trim();
            if (one.Length < 4000 && !one.Any(char.IsWhiteSpace) && (one.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || one.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                && Uri.TryCreate(one, UriKind.Absolute, out var u) && u.Host != "")
            {
                Site = u.Host.StartsWith("www.") ? u.Host.Substring(4) : u.Host;
                int at = one.IndexOf(u.Host, StringComparison.OrdinalIgnoreCase);
                Rest = at < 0 ? "" : one.Substring(at + u.Host.Length);
                if (Rest == "/") Rest = "";
            }
        }

        /// "1,240 characters, 18 lines"
        public string Count => FileKinds.Some(Chars, "character", "characters") + (Lines > 1 ? ", " + Lines.ToString("N0") + " lines" : "");
    }

    /// Files and folders of a copy: what to show of them.
    sealed class FileFacts
    {
        public sealed class Row { public string Name; public long Size; public bool Folder; }
        public readonly List<Row> Rows; public readonly int More, Files, Folders, Pictures, FirstPicture = -1;
        public readonly long Size; public readonly string Title, Line = "";
        public int Others => Files - Pictures;

        public FileFacts(IList<ManifestFile> list, IEnumerable<string> dirs)
        {
            var by = new Dictionary<string, Row>(); var order = new List<Row>();
            Row Top(string path)
            {
                var t = path.Split('/')[0];
                if (!by.TryGetValue(t, out var r)) { r = by[t] = new Row { Name = t }; order.Add(r); }
                return r;
            }
            foreach (var d in dirs) Top(d).Folder = true;
            foreach (var f in list) { var r = Top(f.Name); r.Size += f.Size; if (f.Name.IndexOf('/') >= 0) r.Folder = true; }
            var all = order.OrderByDescending(r => r.Size).ToList();
            Rows = all.Take(5).ToList(); More = Math.Max(0, all.Count - 5);
            Files = list.Count; Folders = all.Count(r => r.Folder); Size = list.Sum(f => f.Size);
            for (int i = 0; i < list.Count; i++) if (FileKinds.IsPicture(list[i].Name)) { Pictures++; if (FirstPicture < 0) FirstPicture = i; }
            var count = FileKinds.Some(Files, "file", "files");
            if (all.Count == 1)
            {
                Title = all[0].Name;
                if (all[0].Folder) Line = count + ", " + FileKinds.SizeText(Size) + KindsLine(list.Select(f => f.Name));
                else
                {
                    long m = list.Count > 0 ? list[0].Mtime : 0;
                    Line = FileKinds.Name(Title) + ", " + FileKinds.SizeText(Size) + (m > 0 ? ", changed " + DateTimeOffset.FromUnixTimeMilliseconds(m).LocalDateTime.ToString("MMM d, yyyy") : "");
                }
            }
            else Title = count + (Folders > 0 ? ", " + FileKinds.Some(Folders, "folder", "folders") : "") + ", " + FileKinds.SizeText(Size);
        }

        static string KindsLine(IEnumerable<string> names)
        {
            var kinds = names.Select(FileKinds.Of).ToList();
            var top = kinds.Where(k => k != null).GroupBy(k => k.Item1).OrderByDescending(g => g.Count()).ThenBy(g => g.Key, StringComparer.Ordinal).ToList();
            var o = top.Take(3).Select(g => FileKinds.Some(g.Count(), g.Key, g.First().Item2)).ToList();
            int other = kinds.Count(k => k == null) + top.Skip(3).Sum(g => g.Count());
            if (other > 0 && o.Count > 0) o.Add(other.ToString("N0") + " other");
            return o.Count == 0 ? "" : "\n" + string.Join(", ", o);
        }
    }

    /// One copy from another machine, ready to be shown.
    sealed class CopyPreview
    {
        public TextFacts Text; public FileFacts Files;
        public Bitmap Image; public int W, H;         // a picture (its own size), or the first picture among files
        public string Who = "", Origin = ""; public double At = T.Now();
        public bool Here = true;                      // false: files that are sent when pasted
        public D Meta; public byte[] Manifest; public bool Asked;

        public const double Seconds = 120;            // how long after it arrived a copy is shown

        public string Sent;                           // Dec 2026: a copy made here: the tag says where it went ("Sent · 3 machines")
        public string Tag => Sent ?? "ClipBridge \u00b7 " + (string.IsNullOrEmpty(Who) ? "another machine" : Who);

        /// "1 of 6 images, 2 other files", for a copy of files whose first picture is shown.
        public string PictureTag => Files == null || Image == null || Files.Pictures == 0 || Files.Files < 2 ? null
            : (Files.Pictures == 1 ? "1 image" : "1 of " + Files.Pictures.ToString("N0") + " images") + (Files.Others > 0 ? ", " + FileKinds.Some(Files.Others, "other file", "other files") : "");

        /// The useful line under files: whether a paste gets them, and how long it takes. free < 0: not known.
        public static string Status(bool here, long size, string who, bool linked, double rate, long free)
        {
            if (here) return "Ready to paste";
            if (!linked) return (string.IsNullOrEmpty(who) ? "The other machine" : who) + " isn't connected";
            if (free >= 0 && free < size + 64L * 1048576) return "Not enough room on this disk: needs " + FileKinds.SizeText(size);
            if (rate <= 0) return "Sent when you paste";
            double s = Math.Max(1, size / rate);
            return "Sent when you paste, about " + (s < 90 ? $"{Math.Round(s):0} s" : s < 5400 ? $"{Math.Round(s / 60):0} min" : $"{Math.Round(s / 3600):0} h");
        }

        public string Status(Engine e)
        {
            if (Here || e == null) return Here ? "Ready to paste" : "Sent when you paste";
            long free = -1;
            try { free = new DriveInfo(Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData))).AvailableFreeSpace; } catch { }
            var past = e.RecentTransfers().Where(t => { if (t.State != "done" || t.DoneBytes < 262144) return false; lock (t.Peers) return t.Peers.TryGetValue(Origin, out var p) && p.Path == "network"; })
                .OrderByDescending(t => t.Finished ?? 0).FirstOrDefault();
            return Status(false, Files.Size, Who, e.HasSession(Origin, "network"), past?.AvgRate() ?? 0, free);
        }

        /// A picture made small enough for the box (sharp at 200%), turned upright by its EXIF mark. Never enlarged.
        public static Bitmap Thumb(byte[] data, out int w, out int h)
        {
            w = h = 0;
            try
            {
                using (var ms = new MemoryStream(data)) using (var im = System.Drawing.Image.FromStream(ms))
                {
                    if (im.PropertyIdList.Contains(0x112))
                    {
                        var turns = new[] { RotateFlipType.RotateNoneFlipNone, RotateFlipType.RotateNoneFlipX, RotateFlipType.Rotate180FlipNone, RotateFlipType.Rotate180FlipX,
                                            RotateFlipType.Rotate90FlipX, RotateFlipType.Rotate90FlipNone, RotateFlipType.Rotate270FlipX, RotateFlipType.Rotate270FlipNone };
                        int k = im.GetPropertyItem(0x112).Value[0];
                        if (k >= 2 && k <= 8) im.RotateFlip(turns[k - 1]);
                    }
                    w = im.Width; h = im.Height;
                    double f = Math.Min(1, 736.0 / Math.Max(w, h));
                    var b = new Bitmap(Math.Max(1, (int)Math.Round(w * f)), Math.Max(1, (int)Math.Round(h * f)), PixelFormat.Format32bppPArgb);
                    using (var g = Graphics.FromImage(b)) { g.InterpolationMode = InterpolationMode.HighQualityBicubic; g.PixelOffsetMode = PixelOffsetMode.HighQuality; g.DrawImage(im, 0, 0, b.Width, b.Height); }
                    return b;
                }
            }
            catch { return null; }
        }

        public static CopyPreview OfText(string s, string who) => new CopyPreview { Text = new TextFacts(s), Who = who };
        public static CopyPreview OfPicture(byte[] data, string who)
        {
            var b = Thumb(data, out int w, out int h);
            return b == null ? null : new CopyPreview { Image = b, W = w, H = h, Who = who };
        }
        public void SetFirst(byte[] data) { var b = Thumb(data, out int w, out int h); if (b != null) { W = w; H = h; Image = b; } }
        public static CopyPreview OfFiles(List<FileEntry> files, List<string> dirs, string who)
        {
            var p = new CopyPreview { Who = who, Files = new FileFacts(files.Select(f => new ManifestFile { Name = f.Name, Size = f.Data.Length, Mtime = f.Mtime }).ToList(), dirs) };
            if (p.Files.FirstPicture >= 0) p.SetFirst(files[p.Files.FirstPicture].Data);
            return p;
        }
    }

    /// What a copy is, for telling whether the same copy is still on the clipboard after another program put it back.
    sealed class CopyMark
    {
        string text; int w, h; byte[] grey;
        public static CopyMark Text(string s) => new CopyMark { text = "t" + Sha((s ?? "").Replace("\r\n", "\n").Trim('\n', '\0')) };
        public static CopyMark Names(IEnumerable<string> n) => new CopyMark { text = "f" + string.Join("\n", n.OrderBy(x => x, StringComparer.Ordinal)) };
        static string Sha(string s) { using (var h = SHA256.Create()) return Convert.ToBase64String(h.ComputeHash(Encoding.UTF8.GetBytes(s))); }

        /// A picture by its size and a 16 by 16 grey version of it: Windows hands the same picture back in other formats.
        public static CopyMark Picture(CopyPreview p)
        {
            if (p?.Image == null) return null;
            var m = new CopyMark { w = Math.Max(p.W, p.H), h = Math.Min(p.W, p.H), grey = new byte[256] };
            using (var b = new Bitmap(16, 16, PixelFormat.Format24bppRgb))
            {
                using (var g = Graphics.FromImage(b)) { g.Clear(Color.Black); g.InterpolationMode = InterpolationMode.HighQualityBilinear; g.PixelOffsetMode = PixelOffsetMode.HighQuality; g.DrawImage(p.Image, 0, 0, 16, 16); }
                for (int i = 0; i < 256; i++) { var c = b.GetPixel(i % 16, i / 16); m.grey[i] = (byte)((c.R * 3 + c.G * 6 + c.B) / 10); }
            }
            return m;
        }

        public bool Same(CopyMark o)
        {
            if (o == null || text != o.text) return false;
            if (text != null) return true;
            if (w != o.w || h != o.h) return false;
            int sum = 0, worst = 0;
            for (int i = 0; i < 256; i++) { int d = Math.Abs(grey[i] - o.grey[i]); sum += d; worst = Math.Max(worst, d); }
            return sum <= 256 * 4 && worst <= 32;
        }
    }

    /// The copy that keeps the paperclip green, and its preview. The clipboard watcher tells it what happens.
    sealed class CopyLook
    {
        CopyMark mark; CopyPreview preview;
        CopyMark incoming; CopyPreview incomingPreview; double incomingAt;
        bool said; public Engine Engine;

        void Say(bool on, string why)
        {
            if (on == said) return;
            said = on;
            Engine?.Log(new D { ["what"] = on ? "green on" : "green off", ["note"] = why });
        }

        /// ClipBridge has a copy to put on the clipboard (whether or not it can).
        public void Coming(CopyMark m, CopyPreview p) { incoming = m; incomingPreview = p; incomingAt = T.Now(); }
        /// ... and it is there now.
        public void Landed() { made = null; mark = incoming; preview = incomingPreview; if (preview != null) preview.At = T.Now(); Say(true, "a copy from " + (preview?.Who ?? "another machine")); }
        /// The clipboard changed here. True: it is the copy that was green, or one another machine made, so it stays (or goes) green.
        public bool Kept(CopyMark m, bool was)
        {
            if (m != null && was && m.Same(mark)) return true;
            if (m != null && incoming != null && T.Now() - incomingAt < 120 && m.Same(incoming)) { mark = incoming; preview = incomingPreview; Say(true, "the same copy, put back by another program"); return true; }
            Gone("something else was copied here");
            return false;
        }
        public bool Wants(bool was) => was || (incoming != null && T.Now() - incomingAt < 120);
        public void Gone(string why) { mark = null; preview = null; Say(false, why); }

        /// What the hover shows: for 2 minutes after a copy arrived, while it is still there.
        public void Again() { if (preview != null) preview.At = T.Now(); if (made != null) made.At = T.Now(); }
        CopyPreview made;
        /// December 2026: something copied here (never a secret): shown too once it was sent, with where it went.
        public void Made(CopyPreview p) { made = p; if (p != null) p.At = T.Now(); }
        public CopyPreview Shown(bool green)
        {
            if (green && preview != null && T.Now() - preview.At < CopyPreview.Seconds) return preview;
            var lc = Engine?.Last;
            if (made != null && T.Now() - made.At < CopyPreview.Seconds && lc != null && lc.Direction == "sent" && lc.Peers != null && lc.Peers.Count > 0 && lc.At >= made.At - 1)
            {
                made.Sent = "Sent \u00b7 " + (lc.Peers.Count == 1 ? Engine.NameOf(lc.Peers[0]) : lc.Peers.Count + " machines");
                return made;
            }
            return null;
        }
        internal void Age(double secs) { if (preview != null) preview.At = T.Now() - secs; }
    }

    static class PreviewPainter
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct SHFILEINFO { public IntPtr hIcon; public int iIcon; public uint attr; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string name; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)] public string type; }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SHGetFileInfo(string path, uint attr, ref SHFILEINFO i, int size, uint flags);
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
        static readonly Dictionary<string, Bitmap> icons = new Dictionary<string, Bitmap>();

        static Bitmap IconFor(string name, bool folder)
        {
            var key = folder ? "/" : FileKinds.Ending(name);
            if (icons.TryGetValue(key, out var b)) return b;
            try
            {
                var i = new SHFILEINFO();
                SHGetFileInfo(folder ? "folder" : "x." + key, folder ? 0x10u : 0x80u, ref i, Marshal.SizeOf(typeof(SHFILEINFO)), 0x100 | 0x10);   // the icon, by the name alone
                if (i.hIcon != IntPtr.Zero) { using (var ic = Icon.FromHandle(i.hIcon)) b = ic.ToBitmap(); DestroyIcon(i.hIcon); }
            }
            catch { }
            return icons[key] = b;
        }

        static Font F(float px, bool bold = false) => new Font(bold ? "Segoe UI Semibold" : "Segoe UI", px, GraphicsUnit.Pixel);

        static void Put(Graphics g, string s, RectangleF r, float px, int alpha, bool bold = false, bool wrap = false, bool middle = false, StringAlignment align = StringAlignment.Near, bool rtl = false)
        {
            using (var f = F(px, bold)) using (var b = new SolidBrush(Color.FromArgb(alpha, 255, 255, 255)))
            using (var sf = new StringFormat { Alignment = align, Trimming = StringTrimming.EllipsisCharacter, FormatFlags = (wrap ? 0 : StringFormatFlags.NoWrap) | StringFormatFlags.LineLimit | (rtl ? StringFormatFlags.DirectionRightToLeft : 0) })
            {
                if (middle && g.MeasureString(s, f).Width > r.Width)            // the ending stays readable
                {
                    int keep = Math.Min(12, s.Length / 3), n = s.Length - keep;
                    var end = s.Substring(s.Length - keep);
                    while (n > 1 && g.MeasureString(s.Substring(0, n) + "\u2026" + end, f).Width > r.Width) n--;
                    s = s.Substring(0, n) + "\u2026" + end;
                }
                g.DrawString(s, f, b, r, sf);
            }
        }

        static bool RightToLeft(string s) { foreach (var c in s) { if (c >= 0x590 && c <= 0x8FF || c >= 0xFB1D && c <= 0xFEFC) return true; if (char.IsLetter(c)) return false; } return false; }

        static GraphicsPath Round(RectangleF r, float a)
        {
            var p = new GraphicsPath();
            p.AddArc(r.X, r.Y, 2 * a, 2 * a, 180, 90); p.AddArc(r.Right - 2 * a, r.Y, 2 * a, 2 * a, 270, 90);
            p.AddArc(r.Right - 2 * a, r.Bottom - 2 * a, 2 * a, 2 * a, 0, 90); p.AddArc(r.X, r.Bottom - 2 * a, 2 * a, 2 * a, 90, 90);
            p.CloseFigure();
            return p;
        }

        public static void Paint(Graphics g, CopyPreview p, RectangleF r, Engine e)
        {
            var st = g.Save();
            using (var box = Round(r, 6)) using (var b = new SolidBrush(Color.FromArgb(15, 255, 255, 255))) { g.FillPath(b, box); g.SetClip(box, CombineMode.Intersect); }
            if (p.Image != null) Picture(g, p, r);
            else if (p.Text != null) Words(g, p.Text, r);
            else if (p.Files != null) Rows(g, p.Files, r, p.Status(e));
            float taken = Corner(g, p.Tag, r, 200, true);
            if (p.PictureTag != null) Corner(g, p.PictureTag, r, r.Width - taken - 28, false);
            g.Restore(st);
        }

        /// Whole and centred: shrunk to fit, never enlarged; one smaller than the box gets a thin border.
        static void Picture(Graphics g, CopyPreview p, RectangleF r)
        {
            float f = Math.Min(1, Math.Min(r.Width / p.W, r.Height / p.H));
            float w = Math.Max(1, (float)Math.Round(p.W * f)), h = Math.Max(1, (float)Math.Round(p.H * f));
            var at = new RectangleF((float)Math.Round(r.X + (r.Width - w) / 2), (float)Math.Round(r.Y + (r.Height - h) / 2), w, h);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic; g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.DrawImage(p.Image, at);
            g.PixelOffsetMode = PixelOffsetMode.Default;
            if (w < r.Width - 2 && h < r.Height - 2) using (var pen = new Pen(Color.FromArgb(115, 255, 255, 255), 1)) g.DrawRectangle(pen, at.X - 0.5f, at.Y - 0.5f, at.Width + 1, at.Height + 1);
        }

        static void Words(Graphics g, TextFacts t, RectangleF r)
        {
            float x = r.X + 12, w = r.Width - 24;
            if (t.Site != null)
            {
                Put(g, t.Site, new RectangleF(x, r.Y + 40, w, 34), 23, 242, bold: true, middle: true);
                Put(g, t.Rest, new RectangleF(x + 2, r.Y + 76, w - 4, 66), 13, 153, wrap: true);
                return;
            }
            bool rtl = RightToLeft(t.Head);
            if (t.Lines <= 2 && t.Chars <= 70) { Put(g, t.Head, new RectangleF(x, r.Y + 28, w, 112), 21, 242, bold: true, wrap: true, rtl: rtl); return; }
            var area = new RectangleF(x, r.Y + 9, w, 147);
            using (var f = F(13))
            {
                Put(g, t.Head, area, 13, 230, wrap: true, rtl: rtl);
                if (g.MeasureString(t.Head, f, (int)w).Height > area.Height)          // more than fits: the last line fades into the box
                    using (var b = new LinearGradientBrush(new RectangleF(r.X, area.Bottom - 23, r.Width, 22), Color.FromArgb(0, 44, 44, 48), Color.FromArgb(240, 44, 44, 48), 90f))
                        g.FillRectangle(b, r.X, area.Bottom - 22, r.Width, 20);
            }
            Put(g, t.Count, new RectangleF(x, r.Bottom - 23, 180, 17), 12, 128);
        }

        static void Rows(Graphics g, FileFacts f, RectangleF r, string status)
        {
            float x = r.X + 12, w = r.Width - 24;
            void Icon(string name, bool folder, RectangleF at) { var i = IconFor(name, folder); if (i != null) { g.InterpolationMode = InterpolationMode.HighQualityBicubic; g.DrawImage(i, at); } }
            if (f.Rows.Count == 1 && f.More == 0)
            {
                Icon(f.Rows[0].Name, f.Rows[0].Folder, new RectangleF(x + 4, r.Y + 34, 48, 48));
                Put(g, f.Rows[0].Name, new RectangleF(x + 66, r.Y + 32, w - 66, 22), 15, 242, bold: true, middle: true);
                Put(g, f.Line, new RectangleF(x + 66, r.Y + 55, w - 66, 54), 13, 166, wrap: true);
            }
            else
            {
                Put(g, f.Title, new RectangleF(x, r.Y + 9, w, 20), 14, 242, bold: true);
                float y = r.Y + 33;
                foreach (var row in f.Rows)
                {
                    Icon(row.Name, row.Folder, new RectangleF(x + 3, y + 1, 16, 16));
                    Put(g, row.Name, new RectangleF(x + 23, y, w - 100, 18), 13, 217, middle: true);
                    Put(g, FileKinds.SizeText(row.Size), new RectangleF(x + w - 76, y, 76, 18), 13, 140, align: StringAlignment.Far);
                    y += 18;
                }
                if (f.More > 0) Put(g, "and " + f.More.ToString("N0") + " more", new RectangleF(x + 23, y, w - 23, 18), 13, 140);
            }
            Put(g, status, new RectangleF(x, r.Bottom - 45, w, 18), 12, 204, bold: true);
        }

        /// A small label in the bottom corner.
        static float Corner(Graphics g, string s, RectangleF r, float most, bool right)
        {
            using (var f = F(11.5f))
            {
                float w = Math.Min(g.MeasureString(s, f).Width + 2, most) + 10;
                var b = new RectangleF(right ? r.Right - 6 - w : r.X + 6, r.Bottom - 25, w, 19);
                using (var p = Round(b, 5)) using (var br = new SolidBrush(Color.FromArgb(209, 14, 14, 18))) g.FillPath(br, p);
                Put(g, s, new RectangleF(b.X + 5, b.Y + 1.5f, b.Width - 8, 17), 11.5f, 235, middle: true);
                return w;
            }
        }

        // ---- checks in the build ----

        static Bitmap Made(int w, int h, bool clear = false)
        {
            var b = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
            using (var g = Graphics.FromImage(b))
            {
                if (!clear) using (var l = new LinearGradientBrush(new Rectangle(0, 0, w, h), Color.FromArgb(250, 158, 77), Color.FromArgb(25, 90, 153), 60f)) g.FillRectangle(l, 0, 0, w, h);
                float d = Math.Min(w, h) / 4f;
                using (var s = new SolidBrush(Color.FromArgb(255, 242, 190))) g.FillEllipse(s, w * 0.6f, h * 0.2f, d, d);
            }
            return b;
        }

        public static void Snapshot(string dir)
        {
            CopyPreview Pic(int w, int h, bool clear = false) => new CopyPreview { Image = Made(w, h, clear), W = w, H = h, Who = "Office PC" };
            ManifestFile MF(string n, long z, long m = 0) => new ManifestFile { Name = n, Size = z, Mtime = m };
            CopyPreview Files(IEnumerable<ManifestFile> l, string[] d, bool here) => new CopyPreview { Files = new FileFacts(l.ToList(), d), Who = "Mac's MacBook Air", Here = here };
            var none = new string[0];
            var six = Files(Enumerable.Range(1, 6).Select(i => MF("IMG_" + i + ".JPG", 900000)).Concat(new[] { MF("notes.txt", 900), MF("plan.pdf", 90000) }), none, true);
            six.Image = Made(1200, 900); six.W = 1200; six.H = 900;
            var shots = new Dictionary<string, CopyPreview>
            {
                ["wide"] = Pic(1600, 700), ["upright"] = Pic(900, 1200), ["tiny"] = Pic(32, 32), ["clear"] = Pic(200, 120, true), ["images"] = six,
                ["words"] = CopyPreview.OfText("Gate code 4417#", "Office PC"),
                ["text"] = CopyPreview.OfText(string.Join("\n", Enumerable.Range(1, 18).Select(i => $"Line {i}: the pump runs at 2,400 rpm with the bypass shut, so check it again when warm.")), "Office PC"),
                ["arabic"] = CopyPreview.OfText("مرحبا بالعالم، هذا نص منسوخ من جهاز آخر ويظهر من اليمين إلى اليسار في المعاينة كما هو مكتوب.", "Office PC"),
                ["link"] = CopyPreview.OfText("https://www.macsboost.com/products/boost-gauge?variant=42#reviews", "Office PC"),
                ["file"] = Files(new[] { MF("Intercooler drawing revision 7 with every dimension marked for the shop.pdf", 3355443, 1766800000000) }, none, true),
                ["many"] = Files(Enumerable.Range(1, 17).Select(i => MF("Part " + i + ".step", i * 9000000L)).Concat(new[] { MF("Photos/a.jpg", 4000000) }), new[] { "Photos" }, false),
                ["folder"] = Files(Enumerable.Range(1, 142).Select(i => MF("Race day/p" + i + ".jpg", 3000000)).Concat(new[] { MF("Race day/v1.mov", 900000000), MF("Race day/r.pdf", 9000) }), new[] { "Race day" }, false),
            };
            foreach (var s in shots)
                using (var b = new Bitmap(576, 309))
                {
                    using (var g = Graphics.FromImage(b))
                    {
                        g.Clear(Color.FromArgb(32, 32, 36)); g.SmoothingMode = SmoothingMode.AntiAlias; g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit; g.ScaleTransform(1.5f, 1.5f);
                        Paint(g, s.Value, new RectangleF(8, 8, 368, 190), null);
                    }
                    b.Save(Path.Combine(dir, "preview_" + s.Key + ".png"), ImageFormat.Png);
                }
        }

        /// What went wrong with the facts and the rules (empty: nothing).
        public static List<string> SelfTest()
        {
            var bad = new List<string>();
            void Is(bool ok, string what) { if (!ok) bad.Add(what); }
            var f = new FileFacts(new[] { new ManifestFile { Name = "a/1.jpg", Size = 10 }, new ManifestFile { Name = "a/2.jpg", Size = 10 }, new ManifestFile { Name = "b.pdf", Size = 3000000 } }, new[] { "a" });
            Is(f.Title == "3 files, 1 folder, 2.9 MB" && f.Pictures == 2 && f.Rows[0].Name == "b.pdf", "facts about files: " + f.Title);
            var t = new TextFacts("https://www.macsboost.com/a?b=1");
            Is(t.Site == "macsboost.com" && t.Rest == "/a?b=1", "a link");
            Is(new TextFacts("a\r\nb").Count == "3 characters, 2 lines", "a text's count");
            Is(CopyPreview.Status(false, 40 << 20, "Office PC", true, 1 << 20, -1) == "Sent when you paste, about 40 s", "the time a paste takes");
            Is(CopyPreview.Status(false, 1, "Office PC", false, 0, -1) == "Office PC isn't connected", "a machine away");
            var k = new CopyLook();
            k.Coming(CopyMark.Text("hello\nthere"), CopyPreview.OfText("hello\nthere", "Office PC")); k.Landed();
            Is(k.Shown(true)?.Tag == "ClipBridge \u00b7 Office PC", "the tag");
            Is(k.Kept(CopyMark.Text("hello\r\nthere"), true), "the same copy put back by another program stays green");
            k.Age(121); Is(k.Shown(true) == null, "after 2 minutes the radar is back");
            Is(!k.Kept(CopyMark.Text("other"), true) && k.Shown(true) == null, "a different copy puts it out");
            byte[] Png(Bitmap b) { using (var o = new MemoryStream()) { b.Save(o, ImageFormat.Png); return o.ToArray(); } }
            byte[] Jpg(Bitmap b) { using (var o = new MemoryStream()) { b.Save(o, ImageFormat.Bmp); return o.ToArray(); } }
            var made = Made(640, 400);
            Is(CopyMark.Picture(CopyPreview.OfPicture(Png(made), "")).Same(CopyMark.Picture(CopyPreview.OfPicture(Jpg(made), ""))), "the same picture in another format");
            Is(!CopyMark.Picture(CopyPreview.OfPicture(Png(made), "")).Same(CopyMark.Picture(CopyPreview.OfPicture(Png(Made(640, 400, true)), ""))), "a different picture of the same size");
            return bad;
        }
    }
}
