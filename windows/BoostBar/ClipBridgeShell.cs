// ClipBridge's Windows shell pieces that BoostBar reuses, carried over from the ClipBridge Beta's Shell.cs (0.4.21):
// the paperclip art and sizes for people, the clipboard listener (with files offered for pasting), the radar, the
// pairing screen and the speed test. BoostBar's own ClipBridgeHost.cs is the rest of the shell (the piece on the strip,
// its hover, the Settings tab and the paste notice).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    static class Art
    {
        internal static void FillRound(Graphics g, Brush b, RectangleF r, float rad)
        {
            using (var p = new GraphicsPath())
            {
                p.AddArc(r.X, r.Y, 2 * rad, 2 * rad, 180, 90); p.AddArc(r.Right - 2 * rad, r.Y, 2 * rad, 2 * rad, 270, 90);
                p.AddArc(r.Right - 2 * rad, r.Bottom - 2 * rad, 2 * rad, 2 * rad, 0, 90); p.AddArc(r.X, r.Bottom - 2 * rad, 2 * rad, 2 * rad, 90, 90);
                p.CloseFigure(); g.FillPath(b, p);
            }
        }

        public static string Human(double n) => n < 1024 ? $"{n:0} bytes" : n < 1024 * 1024 ? $"{n / 1024:0.0} KB" : $"{n / 1024 / 1024:0.0} MB";

        public static string Ago(double t)
        {
            var d = Math.Max(0, T.Now() - t);
            var when = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(t).ToLocalTime().ToString("h:mm tt");
            return d < 60 ? $"just now, {when}" : d < 3600 ? $"{(int)(d / 60)} min ago, {when}" : when;
        }

        /// The paperclip in a `size` square. `bar` (0..1) draws the transfer bar along the bottom.
        public static Bitmap Paperclip(int size, string state, double? bar, string direction, bool failed, Color ink, bool glow = false)
        {
            var bmp = new Bitmap(size, size);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                if (glow) ink = Color.FromArgb(60, 210, 90);     // 0.4.20: the paperclip turns green while a copy from another machine is on the clipboard
                float s = size / 24f;
                g.ScaleTransform(s, s);
                var col = Color.FromArgb(state == "ready" || glow ? 255 : 115, ink);
                var st = g.Save();
                g.TranslateTransform(12, bar.HasValue ? 10f : 11.5f);
                g.RotateTransform(35);
                g.TranslateTransform(-12, -11);
                using (var pen = new Pen(col, 1.9f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                using (var path = new GraphicsPath())
                {
                    path.AddLine(8, 7, 8, 15.5f);
                    path.AddArc(8, 11.5f, 8, 8, 180, -180);
                    path.AddLine(16, 15.5f, 16, 5.5f);
                    path.AddArc(10.5f, 2.75f, 5.5f, 5.5f, 0, -180);
                    path.AddLine(10.5f, 5.5f, 10.5f, 14.5f);
                    path.AddArc(10.5f, 13f, 3, 3, 180, -180);
                    path.AddLine(13.5f, 14.5f, 13.5f, 8);
                    g.DrawPath(pen, path);
                }
                g.Restore(st);
                if (state == "paused") using (var pen = new Pen(Color.FromArgb(240, 80, 80), 2f)) g.DrawLine(pen, 4, 20, 20, 3);
                if (bar.HasValue)
                {
                    using (var back = new SolidBrush(Color.FromArgb(90, ink))) g.FillRectangle(back, 1, 20, 22, 3.5f);
                    float w = 22 * (float)Math.Max(0, Math.Min(1, bar.Value));
                    using (var fill = new SolidBrush(failed ? Color.FromArgb(240, 80, 80) : Color.FromArgb(64, 190, 255)))
                        g.FillRectangle(fill, direction == "send" ? 1 : 23 - w, 20, w, 3.5f);
                }
            }
            return bmp;
        }
    }

    /// Hidden window that hears clipboard changes and owns clipboard writes (both must happen on an STA thread).
    /// Offered files on the clipboard: Windows asks for them when they are pasted, and they are fetched then.
    sealed class OfferData : DataObject
    {
        readonly ClipboardWatcher watcher;
        public readonly D Meta; public readonly byte[] Manifest; public readonly string Dir; public readonly double Keep;
        public readonly List<string> Tops;
        public int State;           // 0 not asked for yet, 1 fetching, 2 fetched, 3 failed or over (under lock on this)
        public List<string> Got;    // what the fetch put in Dir: exact names, or a .zip for a name Windows refused
        internal PasteInfo Info;
        internal DateTime SetAt = DateTime.UtcNow;
        public uint Seq;
        const string Effect = "Preferred DropEffect";

        public OfferData(ClipboardWatcher w, D meta, byte[] manifest, string dir, double keep, List<string> tops)
        { watcher = w; Meta = meta; Manifest = manifest; Dir = dir; Keep = keep; Tops = tops; }

        public override string[] GetFormats(bool autoConvert) => new[] { DataFormats.FileDrop, Effect };
        public override string[] GetFormats() => GetFormats(true);
        public override bool GetDataPresent(string format, bool autoConvert) => format == DataFormats.FileDrop || format == Effect;
        public override bool GetDataPresent(string format) => GetDataPresent(format, true);
        public override object GetData(string format) => GetData(format, true);
        public override object GetData(string format, bool autoConvert)
        {
            if (format == Effect) return new MemoryStream(BitConverter.GetBytes(1));     // copy, not move
            if (format != DataFormats.FileDrop) return null;
            return watcher.ResolveOffer(this);
        }
    }

    /// The Windows clipboard's "HTML Format": a short header of byte positions, then the page as UTF-8.
    static class CfHtml
    {
        /// The page itself from what the clipboard gave, as UTF-8; null if there is none.
        public static byte[] Document(string clip)
        {
            if (string.IsNullOrEmpty(clip)) return null;
            int i = clip.IndexOf('<');
            if (i < 0) return null;
            var doc = clip.Substring(i).TrimEnd('\0');
            return doc.Length == 0 ? null : Encoding.UTF8.GetBytes(doc);
        }

        /// What to put on the clipboard for a page: the header, then the page with its fragment marked.
        public static byte[] Build(byte[] utf8)
        {
            const string S = "<!--StartFragment-->", E = "<!--EndFragment-->";
            var html = Encoding.UTF8.GetString(utf8);
            if (html.IndexOf(S, StringComparison.OrdinalIgnoreCase) < 0 || html.IndexOf(E, StringComparison.OrdinalIgnoreCase) < 0)
            {
                int b = html.IndexOf("<body", StringComparison.OrdinalIgnoreCase);
                int be = b >= 0 ? html.IndexOf('>', b) : -1;
                int end = html.LastIndexOf("</body", StringComparison.OrdinalIgnoreCase);
                if (be >= 0 && end > be) html = html.Substring(0, be + 1) + S + html.Substring(be + 1, end - be - 1) + E + html.Substring(end);
                else html = "<html><body>" + S + html + E + "</body></html>";
            }
            const string head = "Version:0.9\r\nStartHTML:{0:D10}\r\nEndHTML:{1:D10}\r\nStartFragment:{2:D10}\r\nEndFragment:{3:D10}\r\n";
            int hl = string.Format(head, 0, 0, 0, 0).Length;
            var body = Encoding.UTF8.GetBytes(html);
            int sf = Encoding.UTF8.GetByteCount(html.Substring(0, html.IndexOf(S, StringComparison.OrdinalIgnoreCase) + S.Length));
            int ef = Encoding.UTF8.GetByteCount(html.Substring(0, html.IndexOf(E, StringComparison.OrdinalIgnoreCase)));
            var h = Encoding.ASCII.GetBytes(string.Format(head, hl, hl + body.Length, hl + sf, hl + ef));
            var o = new byte[h.Length + body.Length + 1];
            Buffer.BlockCopy(h, 0, o, 0, h.Length);
            Buffer.BlockCopy(body, 0, o, h.Length, body.Length);
            return o;
        }
    }

    sealed class ClipboardWatcher : Form, IClipboardWriter, IClipboardAgain
    {
        [DllImport("user32.dll")] static extern bool AddClipboardFormatListener(IntPtr hwnd);
        [DllImport("user32.dll")] static extern uint GetClipboardSequenceNumber();
        public Engine Engine;
        uint ignore, seen = GetClipboardSequenceNumber();
        uint lastWrite;                            // the clipboard's number when ClipBridge last wrote a copy there
        uint ours;          // 0.4.18: the clipboard's sequence number when ClipBridge last put a copy there

        /// Whether the clipboard still holds a copy ClipBridge brought from another machine (the paperclip glows).
        /// 0.4.20: whether the clipboard holds a copy ClipBridge brought from another machine (the paperclip glows).
        /// Asked of OLE first: Windows raises the clipboard's number each time it hands a copy of ours to a program that
        /// reads it the old way (clipboard history, many apps), so the number alone said "not ours" after the first read.
        public bool HoldsRemote => ours != 0 && ClipIsOurs();

        bool ClipIsOurs()
        {
            try
            {
                if (live != null && LiveClip.OleIsCurrentClipboard(live) == 0) return true;
                if (offer is VirtualFiles v && VirtualFiles.OleIsCurrentClipboard(v) == 0) return true;
            }
            catch { }
            return ours != 0 && GetClipboardSequenceNumber() == ours;
        }

        // Dec 28, 2026: what the green copy is, and its preview in the hover (Preview.cs)
        readonly CopyLook look = new CopyLook();
        public CopyPreview ShownPreview => look.Shown(HoldsRemote);

        /// The hover is open on files that are sent when pasted: the first picture among them, if it is small, is
        /// fetched so it can be shown. A paste afterwards uses it again rather than fetching it twice.
        public void WantFirstPicture(CopyPreview p)
        {
            var e = Engine;
            if (e == null || p == null || p.Here || p.Asked || p.Image != null || p.Files == null || p.Files.FirstPicture < 0 || !e.HasSession(p.Origin, "network")) return;
            var man = FileBundle.ParseManifest(p.Manifest); int i = p.Files.FirstPicture;
            if (man == null || i >= man.Files.Count || man.Files[i].Size >= 10L << 20) return;
            p.Asked = true;
            T.Spawn(() =>
            {
                var dir = ReceiveFolder(Limits.OfferWindow);
                if (dir == null) return;
                try
                {
                    if (e.FetchOffer(p.Meta, p.Manifest, dir, out _, true, null, i) != null)
                        p.SetFirst(File.ReadAllBytes(FileBundle.Long(Path.Combine(new[] { dir }.Concat(man.Files[i].Name.Split('/')).ToArray()))));
                }
                catch { }
                ExpireLater(dir, () => 0, Limits.OfferWindow);
            });
        }

        /// True when the user copied something here that ClipBridge hasn't read yet: theirs wins, and the incoming copy
        /// is not put on the clipboard (logged). A number raised only by handing out our own copy doesn't count.
        bool TheirsWaiting(string what)
        {
            uint seq = GetClipboardSequenceNumber();
            if (seq == seen) return false;
            if (ClipIsOurs()) { ignore = seen = seq; if (ours != 0) ours = seq; return false; }
            Engine?.Log(new D { ["what"] = "note", ["note"] = $"{what} not put on the clipboard: something newer was copied on this machine" });
            var lc = Engine?.Last; if (lc != null && lc.Direction == "received") lc.Note = "not kept: something was copied here";
            return true;
        }

        public ClipboardWatcher() { CleanReceived(0); var _ = Handle; AddClipboardFormatListener(Handle); }
        protected override void SetVisibleCore(bool value) => base.SetVisibleCore(false);

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x031D) OnChange();      // WM_CLIPBOARDUPDATE
            base.WndProc(ref m);
        }

        void OnChange()
        {
            uint seq = GetClipboardSequenceNumber();
            seen = seq;
            if (seq == ignore) return;             // our own write is not a new copy
            look.Engine = Engine;
            // A clipboard manager can put the same copy back as its own: what is there decides, not the number.
            // (Still our own object on the clipboard: only the number moved on, as when a program was handed the copy.)
            bool was = ours != 0, still = was && ClipIsOurs(), back = still;
            if (still) ours = seq;
            void Look(CopyMark m) { back = true; if (look.Kept(m, was)) ours = seq; else ours = 0; }
            Engine?.LocalChangeStarted();
            string[] files = null; string htmlS = null, rtfS = null;
            string text = null; bool secret = false; byte[] pic = null; string mime = null; int w = 0, h = 0, fmts = 0;
            var sw = Stopwatch.StartNew();
            for (int i = 0; i < 5; i++)
            {
                try
                {
                    var data = Clipboard.GetDataObject();
                    if (data == null) break;
                    fmts = data.GetFormats().Length;
                    secret = data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing") || IsZero(data, "CanIncludeInClipboardHistory");
                    if (secret) { text = ""; break; }
                    // 0.4.14: files copied in File Explorer
                    if (data.GetDataPresent(DataFormats.FileDrop) && data.GetData(DataFormats.FileDrop) is string[] dropped && dropped.Length > 0)
                    { files = dropped; break; }
                    text = data.GetDataPresent(DataFormats.UnicodeText) ? data.GetData(DataFormats.UnicodeText) as string : null;
                    if (text == null) ReadPicture(data, out pic, out mime, out w, out h);
                    else if (OnlyPlaceholders(text))
                    {
                        // 0.4.13: a picture copied in Word and the like can come with a plain-text version that is only
                        // the object placeholder U+FFFC or a line break; send the picture, not the placeholder
                        ReadPicture(data, out pic, out mime, out w, out h);
                        if (pic == null) ReadPictureFile(data, out pic, out mime, out w, out h);
                        if (pic != null) text = null;
                    }
                    else
                    {
                        // 0.4.15: the copy's formatting goes along when it has any
                        try { htmlS = data.GetDataPresent(DataFormats.Html) ? data.GetData(DataFormats.Html) as string : null; } catch { }
                        try { rtfS = data.GetDataPresent(DataFormats.Rtf) ? data.GetData(DataFormats.Rtf) as string : null; } catch { }
                    }
                    break;
                }
                catch { System.Threading.Thread.Sleep(30); }     // another program has the clipboard open
            }
            var extra = new D { ["clip_counter"] = (long)seq, ["read_ms"] = sw.ElapsedMilliseconds, ["formats"] = fmts };
            var e = Engine; bool sec = secret; string t = text; byte[] p = pic; string mm = mime; int ww = w, hh = h;
            try
            {
                if (still || !look.Wants(was) || secret) { }
                else if (files != null) Look(CopyMark.Names(files.Select(Path.GetFileName)));
                else if (text != null) Look(CopyMark.Text(text));
                else if (pic != null) Look(CopyMark.Picture(CopyPreview.OfPicture(pic, "")));
            }
            catch { }
            if (!back) { ours = 0; look.Gone("something else was copied here"); }
            // December 2026: what was copied here is shown in the hover too, once it was sent (text and pictures; never a secret)
            if (!still) try { look.Made(secret ? null : text != null ? CopyPreview.OfText(text, "") : pic != null ? CopyPreview.OfPicture(pic, "") : null); } catch { }
            if (files != null)
            {
                var ff = files;
                T.Spawn(() => e?.ClipboardPaths(ff, "this machine", extra));
                return;
            }
            if (t != null && !sec && (htmlS != null || rtfS != null))
            {
                byte[] html = CfHtml.Document(htmlS), rtf = string.IsNullOrEmpty(rtfS) ? null : Encoding.Default.GetBytes(rtfS.TrimEnd('\0'));
                T.Spawn(() => e?.ClipboardRich(t, html, rtf, "this machine", extra));
                return;
            }
            if (t == null && p != null) T.Spawn(() => e?.ClipboardImage(p, mm, ww, hh, "this machine", extra));
            else T.Spawn(() => e?.ClipboardChanged(t, sec, "this machine", extra));
        }

        /// Takes the picture as copied when the app offered PNG or JPEG; otherwise converts the bitmap to PNG.
        static void ReadPicture(IDataObject d, out byte[] data, out string mime, out int w, out int h)
        {
            data = null; mime = null; w = h = 0;
            foreach (var f in new[] { Tuple.Create("GIF", "image/gif"), Tuple.Create("PNG", "image/png"), Tuple.Create("image/png", "image/png"), Tuple.Create("JFIF", "image/jpeg") })
            {
                if (!d.GetDataPresent(f.Item1)) continue;
                if (d.GetData(f.Item1) is MemoryStream ms && ms.Length > 0) { data = ms.ToArray(); mime = f.Item2; break; }
            }
            if (data == null && d.GetDataPresent(DataFormats.Bitmap) && d.GetData(DataFormats.Bitmap) is Image img)
                using (var o = new MemoryStream()) { img.Save(o, System.Drawing.Imaging.ImageFormat.Png); data = o.ToArray(); mime = "image/png"; }
            if (data == null) return;
            try { using (var ms = new MemoryStream(data)) using (var im = Image.FromStream(ms, false, false)) { w = im.Width; h = im.Height; } }
            catch { data = null; }
        }

        // 0.4.16: kept short, to leave room for long names inside
        static string ReceiveRoot => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ClipBridge", "R");
        static readonly HashSet<string> busy = new HashSet<string>();     // receive folders still in use: each is removed by its own timer

        /// Removes received files left behind (at start: everything from before).
        public static void CleanReceived(double olderThan)
        {
            try
            {
                if (!Directory.Exists(ReceiveRoot)) return;
                foreach (var d in Directory.GetDirectories(ReceiveRoot))
                {
                    bool inUse; lock (busy) inUse = busy.Contains(d);
                    if (!inUse && (DateTime.Now - Directory.GetCreationTime(d)).TotalSeconds >= olderThan)
                        try { Directory.Delete(FileBundle.Long(d), true); } catch { }
                }
            }
            catch { }
        }

        /// Where received files wait to be pasted: %LOCALAPPDATA%\ClipBridge\Received\<date time>\. Pasting in File
        /// Explorer copies them to wherever the user pastes. They are removed when the keep time runs out, like the copy.
        static string ReceiveFolder(double keep)
        {
            var root = ReceiveRoot;
            try
            {
                CleanReceived(keep);
                var stamp = DateTime.Now.ToString("HHmmss");
                var dir = Path.Combine(root, stamp);
                for (int n = 2; Directory.Exists(dir); n++) dir = Path.Combine(root, stamp + " " + n);
                Directory.CreateDirectory(dir);
                lock (busy) busy.Add(dir);
                return dir;
            }
            catch { return null; }
        }

        /// The keep time ran out for received files: they are removed and, if the clipboard still holds them, emptied.
        void Expire(string dir, uint seqAtWrite, double keep)
        {
            try { Directory.Delete(FileBundle.Long(dir), true); } catch { }
            lock (busy) busy.Remove(dir);
            Engine?.Log(new D { ["what"] = "files removed", ["note"] = $"received files no longer kept (after {keep:0} s)" });
            if (seqAtWrite == 0) return;
            try
            {
                BeginInvoke((Action)(() =>
                {
                    try { if (GetClipboardSequenceNumber() == seqAtWrite || (seqAtWrite == lastWrite && ClipIsOurs())) { Clipboard.Clear(); ignore = seen = GetClipboardSequenceNumber(); ours = 0; look.Gone("the copy is over"); } } catch { }
                }));
            }
            catch { }
        }

        /// Empties the clipboard if it still holds this copy of ours (nothing left to paste: the glow goes off).
        void ClearIfOurs(uint seq)
        {
            if (seq == 0) return;
            try { BeginInvoke((Action)(() => { try { if (GetClipboardSequenceNumber() == seq || (seq == lastWrite && ClipIsOurs())) { Clipboard.Clear(); ignore = seen = GetClipboardSequenceNumber(); ours = 0; look.Gone("the copy is over"); } } catch { } })); } catch { }
        }

        void ExpireLater(string dir, Func<uint> seqAtWrite, double keep)
        {
            T.Spawn(() => { System.Threading.Thread.Sleep(TimeSpan.FromSeconds(keep)); Expire(dir, seqAtWrite(), keep); });
        }

        // ---- 0.4.18: the paste notice ----
        string from = "another machine";
        LiveClip live;                                     // the copy now on the clipboard, kept alive while it is
        public Action<PasteInfo> OnPaste;                  // set by the shell: shows the notice

        string From => from;
        public void WillWrite(D meta, string fromName) { from = string.IsNullOrEmpty(fromName) ? "another machine" : fromName; }

        void Notify(PasteInfo i) { try { BeginInvoke((Action)(() => OnPaste?.Invoke(i))); } catch { } }

        PasteInfo TextInfo(string kind, string text)
        {
            string detail = null;
            if (Engine?.ShowContent == true)               // the first line, only when the log may show content too
            {
                var line = (text ?? "").Split('\n').Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0) ?? "";
                if (line.Length > 0) detail = line.Length > 80 ? line.Substring(0, 79) + "\u2026" : line;
            }
            int n = (text ?? "").Length;
            return new PasteInfo { From = From, Title = $"{kind}, {n:N0} {(n == 1 ? "character" : "characters")}", Detail = detail };
        }

        static string FilesTitle(List<string> tops, int files, long size, HashSet<string> folders)
        {
            if (tops.Count == 0) return $"{files} files, {Art.Human(size)}";
            var t = tops[0];
            if (tops.Count > 1) t += $" + {tops.Count - 1} more";
            else if (folders.Contains(tops[0])) t += $" (folder, {files} {(files == 1 ? "file" : "files")})";
            return t + ", " + Art.Human(size);
        }

        /// The engine: the copy on the clipboard was made again on its machine, so its 2 minutes start afresh.
        public void Again() { try { BeginInvoke((Action)(() => look.Again())); } catch { } }

        /// Puts a live copy on the clipboard: Windows asks it for the data on each paste. False if Windows won't take it.
        bool PutLive(LiveClip c)
        {
            c.Log = n => Engine?.Log(new D { ["what"] = "clipboard asked", ["note"] = n });
            // December 2026 (PROTOCOL.md section 9a): a copy ClipBridge brought isn't handed to Windows' own clipboard sync
            // as well; the other PCs in the group have it from ClipBridge already. (It stays in the clipboard history.)
            c.Add(LiveClip.Cf("CanUploadToCloudClipboard"), () => BitConverter.GetBytes(0));
            if (LiveClip.OleSetClipboard(c) != 0) return false;
            c.SetAt = DateTime.UtcNow;
            ignore = seen = ours = lastWrite = GetClipboardSequenceNumber();
            live = c;
            look.Landed();
            if (c.Info != null) Notify(c.Info);            // 0.4.20: the notice says what arrived, as it lands
            return true;
        }

        /// On quit, the copy now on the clipboard is handed over whole, so it can still be pasted.
        public void FlushOnExit()
        {
            try { if (live != null && LiveClip.OleIsCurrentClipboard(live) == 0) { live.Flushing = true; LiveClip.OleFlushClipboard(); } } catch { }
        }

        /// Keeps received files and folders ready under their exact names (a .zip for any Windows refuses) and puts them
        /// on the clipboard as files, so they paste wherever the user pastes in File Explorer. A single picture file goes
        /// on as a picture too, so Word and the like can paste it.
        public void WriteFiles(byte[] bundle)
        {
            double keep = Engine?.KeepSeconds ?? Limits.KeepDefault;
            List<FileEntry> files = null; List<string> dirs = null;
            var dir = FileBundle.UnpackBundle(bundle, out files, out dirs) ? ReceiveFolder(keep) : null;
            if (dir == null) { Engine?.Log(new D { ["what"] = "failed", ["kind"] = "files", ["note"] = "could not save the received files for pasting" }); return; }
            var pl = Placer.PlaceBundle(dir, files, dirs);
            if (pl.Zipped.Count > 0)
                Engine?.Log(new D { ["what"] = "note", ["note"] = "kept in a .zip (Windows refused the name): " + string.Join("; ", pl.Zipped.Select(z => z.Item1 + " -> " + Path.GetFileName(z.Item2))) });
            var paths = new System.Collections.Specialized.StringCollection();
            foreach (var t in pl.Tops) paths.Add(t);
            uint wrote = 0;
            ExpireLater(dir, () => wrote, keep);
            var shown = CopyPreview.OfFiles(files, dirs, From);
            if (paths.Count == 0) return;
            var ext = files.Count == 1 && dirs.Count == 0 && pl.Zipped.Count == 0 ? Path.GetExtension(paths[0]).ToLowerInvariant() : "";
            byte[] picData = ext == ".png" || ext == ".jpg" || ext == ".jpeg" ? files[0].Data : null;
            BeginInvoke((Action)(() =>
            {
                try
                {
                    look.Engine = Engine; look.Coming(CopyMark.Names(pl.Tops.Select(Path.GetFileName)), shown);
                    if (TheirsWaiting("the received files")) return;   // the user copied something we haven't read yet: theirs wins
                    var list = paths.Cast<string>().ToList();
                    var live = new LiveClip().Add(LiveClip.CfHdrop, () => LiveClip.Drop(list)).Add(LiveClip.Cf("Preferred DropEffect"), () => BitConverter.GetBytes(1));
                    Image thumb = null;
                    if (picData != null) { live.Add(LiveClip.CfDib, () => LiveClip.Dib(picData)); try { using (var ms = new MemoryStream(picData)) using (var im = Image.FromStream(ms)) thumb = new Bitmap(im, 56, Math.Max(1, 56 * im.Height / Math.Max(1, im.Width))); } catch { } }
                    live.Info = new PasteInfo { From = From, Title = FilesTitle(list.Select(Path.GetFileName).ToList(), files.Count, files.Sum(f => (long)f.Data.Length), new HashSet<string>(dirs.Where(d => d.IndexOf('/') < 0))), Thumb = thumb };
                    if (PutLive(live)) { wrote = seen; return; }
                    var obj = new DataObject();
                    obj.SetFileDropList(paths);
                    obj.SetData("Preferred DropEffect", new MemoryStream(BitConverter.GetBytes(1)));   // copy, not move
                    if (picData != null)
                        try { using (var ms = new MemoryStream(picData)) using (var img = Image.FromStream(ms)) obj.SetData(DataFormats.Bitmap, true, new Bitmap(img)); } catch { }
                    for (int i = 0; i < 5; i++)
                    {
                        try { Clipboard.SetDataObject(obj, true, 3, 50); ignore = seen = ours = lastWrite = GetClipboardSequenceNumber(); wrote = seen; look.Landed(); Notify(live.Info); return; }
                        catch { System.Threading.Thread.Sleep(40); }
                    }
                }
                catch (Exception ex) { Engine?.Log(new D { ["what"] = "failed", ["note"] = "could not put the files on the clipboard: " + ex.Message }); }
            }));
        }

        /// 0.4.15: text with its formatting, for apps that paste formatted.
        public void WriteRich(RichText r)
        {
            BeginInvoke((Action)(() =>
            {
                try
                {
                    look.Engine = Engine; look.Coming(CopyMark.Text(r.Text), CopyPreview.OfText(r.Text, From));
                    if (TheirsWaiting("the formatted text")) return;   // the user copied something we haven't read yet: theirs wins
                    var live = new LiveClip().Add(LiveClip.CfUnicodeText, () => LiveClip.Text(r.Text));
                    if (r.Html != null && r.Html.Length > 0) live.Add(LiveClip.Cf(DataFormats.Html), () => CfHtml.Build(r.Html));
                    if (r.Rtf != null && r.Rtf.Length > 0) live.Add(LiveClip.Cf(DataFormats.Rtf), () => r.Rtf.Concat(new byte[] { 0 }).ToArray());
                    live.Info = TextInfo("Formatted text", r.Text);
                    if (PutLive(live)) return;
                    var obj = new DataObject();
                    obj.SetData(DataFormats.UnicodeText, true, r.Text);
                    if (r.Html != null && r.Html.Length > 0) obj.SetData(DataFormats.Html, false, new MemoryStream(CfHtml.Build(r.Html)));
                    if (r.Rtf != null && r.Rtf.Length > 0) obj.SetData(DataFormats.Rtf, false, Encoding.Default.GetString(r.Rtf));
                    for (int i = 0; i < 5; i++)
                    {
                        try { Clipboard.SetDataObject(obj, true, 3, 50); ignore = seen = ours = lastWrite = GetClipboardSequenceNumber(); look.Landed(); Notify(live.Info); return; }
                        catch { System.Threading.Thread.Sleep(40); }
                    }
                }
                catch (Exception ex) { Engine?.Log(new D { ["what"] = "failed", ["note"] = "could not put the formatted text on the clipboard: " + ex.Message }); }
            }));
        }

        object offer;           // the offer now on the clipboard, kept alive while it is

        /// 0.4.16: files another machine sends when pasted, for 15 minutes. They go on the clipboard as Explorer's own
        /// virtual files: Explorer shows the list at once and copies them in its own copy window when they are pasted,
        /// while ClipBridge fetches them (resuming after any interruption). If Windows won't take that, they go on as a
        /// plain file list that is fetched when first asked for.
        public void WriteOffer(D meta, byte[] manifest)
        {
            double keep = Limits.OfferWindow;
            var man = FileBundle.ParseManifest(manifest);
            var dir = man == null ? null : ReceiveFolder(keep);
            if (dir == null) { Engine?.Log(new D { ["what"] = "failed", ["kind"] = "offer", ["note"] = "could not get ready for the offered files" }); return; }
            BeginInvoke((Action)(() =>
            {
                try
                {
                    var shown = new CopyPreview { Who = From, Files = new FileFacts(man.Files, man.Dirs), Here = false, Origin = meta.Str("origin") ?? "", Meta = meta, Manifest = manifest };
                    look.Engine = Engine; look.Coming(CopyMark.Names(FileBundle.TopLevel(man)), shown);
                    if (TheirsWaiting("the offered files")) { T.Spawn(() => Expire(dir, 0, keep)); return; }
                    var vf = new VirtualFiles(Engine, meta, manifest, dir);
                    var oinfo = new PasteInfo { From = From, Title = FilesTitle(FileBundle.TopLevel(man), man.Files.Count, man.Files.Sum(f => f.Size), new HashSet<string>(man.Dirs.Where(d => d.IndexOf('/') < 0))) };
                    vf.OnStarted = tr => Notify(new PasteInfo { From = oinfo.From, Title = oinfo.Title, Transfer = tr });
                    vf.SetAt = DateTime.UtcNow;
                    if (VirtualFiles.OleSetClipboard(vf) == 0)
                    {
                        ignore = seen = ours = lastWrite = GetClipboardSequenceNumber();
                        offer = vf;
                        look.Landed();
                        Notify(oinfo);                          // 0.4.20: what arrived; nothing moves until a paste
                        T.Spawn(() => WatchVirtual(vf, dir));
                        return;
                    }
                    Engine?.Log(new D { ["what"] = "note", ["note"] = "Windows would not take the files as virtual files: using a plain file list" });
                    var o = new OfferData(this, meta, manifest, dir, keep, FileBundle.TopLevel(man));
                    o.Info = oinfo;
                    for (int i = 0; i < 5; i++)
                    {
                        // copy: false, so Windows asks this object for the files when they are pasted instead of now
                        try { Clipboard.SetDataObject(o, false, 3, 50); ignore = seen = ours = lastWrite = GetClipboardSequenceNumber(); o.Seq = seen; o.SetAt = DateTime.UtcNow; offer = o; look.Landed(); Notify(oinfo); break; }
                        catch { System.Threading.Thread.Sleep(40); }
                    }
                    T.Spawn(() =>
                    {
                        System.Threading.Thread.Sleep(TimeSpan.FromSeconds(keep));
                        bool over; lock (o) { over = o.State == 0; if (over) o.State = 3; }     // nobody pasted in time: the offer is over
                        if (over) Expire(dir, o.Seq, keep);
                    });
                }
                catch (Exception ex) { Engine?.Log(new D { ["what"] = "failed", ["note"] = "could not put the offered files on the clipboard: " + ex.Message }); }
            }));
        }

        /// Ends a virtual-file offer: after 15 minutes if nobody pasted, else 15 minutes after its fetch ended.
        void WatchVirtual(VirtualFiles vf, string dir)
        {
            var t0 = DateTime.UtcNow;
            while (true)
            {
                System.Threading.Thread.Sleep(1000);
                var j = vf.CurrentJob;
                if (!vf.Started && (DateTime.UtcNow - t0).TotalSeconds >= Limits.OfferWindow) break;
                if (j != null && j.Ended && !j.Ok) break;      // 0.4.20: the fetch failed: nothing to paste, so no glow
                if (j != null && j.Ended && look.Shown(true) is CopyPreview lp && lp.Meta == vf.Meta) lp.Here = true;
                if (j != null && j.Ended) { System.Threading.Thread.Sleep(TimeSpan.FromSeconds(Limits.OfferWindow)); break; }
            }
            vf.Over = true;
            try { BeginInvoke((Action)(() => { try { if (VirtualFiles.OleIsCurrentClipboard(vf) == 0) { Clipboard.Clear(); ignore = seen = GetClipboardSequenceNumber(); ours = 0; look.Gone("the copy is over"); } } catch { } })); } catch { }
            Expire(dir, 0, Limits.OfferWindow);
        }

        /// Asked by Windows for a plain-list offer's files (on the clipboard's thread, in the middle of another program's
        /// paste): fetches them the first time, and waits here until they are in.
        internal string[] ResolveOffer(OfferData o)
        {
            // 0.4.20: every request gets the files: the clipboard never refuses
            bool start; lock (o) { start = o.State == 0; if (start) o.State = 1; }
            if (start)
            {
                T.Spawn(() =>
                {
                    List<string> got = null;
                    try { got = Engine?.FetchOffer(o.Meta, o.Manifest, o.Dir, out _, true, j => Notify(new PasteInfo { From = o.Info?.From, Title = o.Info?.Title, Transfer = j.Tr })); } catch { }
                    lock (o) { o.Got = got; o.State = got != null ? 2 : 3; }
                    if (got == null) ClearIfOurs(o.Seq);           // 0.4.20: nothing to paste, so no glow
                    ExpireLater(o.Dir, () => o.Seq, Limits.OfferWindow);
                });
            }
            while (true)
            {
                int st; lock (o) st = o.State;
                if (st != 1) break;
                try { Application.DoEvents(); } catch { }
                System.Threading.Thread.Sleep(15);
            }
            lock (o) if (o.State == 2 && look.Shown(true) is CopyPreview lp && lp.Meta == o.Meta) lp.Here = true;
            lock (o) return o.State == 2 && o.Got != null ? o.Got.ToArray() : null;
        }

        /// True for text made only of object placeholders (U+FFFC) and white space.
        public static bool OnlyPlaceholders(string t) => t.All(c => c == '\uFFFC' || char.IsWhiteSpace(c));

        /// A picture file the copy lists (one file only), as PNG or JPEG.
        static void ReadPictureFile(IDataObject d, out byte[] data, out string mime, out int w, out int h)
        {
            data = null; mime = null; w = h = 0;
            if (!(d.GetDataPresent(DataFormats.FileDrop) && d.GetData(DataFormats.FileDrop) is string[] files) || files.Length != 1) return;
            var ext = Path.GetExtension(files[0]).ToLowerInvariant();
            if (!new[] { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff" }.Contains(ext)) return;
            try
            {
                var raw = File.ReadAllBytes(files[0]);
                if (ext == ".png" || ext == ".jpg" || ext == ".jpeg") { data = raw; mime = ext == ".png" ? "image/png" : "image/jpeg"; }
                else using (var ms = new MemoryStream(raw)) using (var im = Image.FromStream(ms)) using (var o = new MemoryStream())
                { im.Save(o, System.Drawing.Imaging.ImageFormat.Png); data = o.ToArray(); mime = "image/png"; }
                using (var ms = new MemoryStream(data)) using (var im = Image.FromStream(ms, false, false)) { w = im.Width; h = im.Height; }
            }
            catch { data = null; }
        }

        static bool IsZero(IDataObject d, string fmt)
        {
            try { return d.GetDataPresent(fmt) && d.GetData(fmt) is MemoryStream ms && ms.Length >= 4 && BitConverter.ToInt32(ms.ToArray(), 0) == 0; } catch { return false; }
        }

        /// Puts the picture on the clipboard as a bitmap (what most Windows apps paste) and as it arrived.
        public void WriteImage(byte[] data, string mime)
        {
            BeginInvoke((Action)(() =>
            {
                try
                {
                    var shown = CopyPreview.OfPicture(data, From);
                    look.Engine = Engine; look.Coming(CopyMark.Picture(shown), shown);
                    if (TheirsWaiting("the picture")) return;   // the user copied something we haven't read yet: theirs wins
                    var fmtName = mime == "image/png" ? "PNG" : mime == "image/gif" ? "GIF" : "JFIF";
                    int pw = 0, ph = 0; Image thumb = null;
                    try { using (var ms = new MemoryStream(data)) using (var im = Image.FromStream(ms)) { pw = im.Width; ph = im.Height; thumb = new Bitmap(im, 56, Math.Max(1, 56 * ph / Math.Max(1, pw))); } } catch { }
                    var live = new LiveClip().Add(LiveClip.CfDib, () => LiveClip.Dib(data)).Add(LiveClip.Cf(fmtName), () => data);
                    live.Info = new PasteInfo { From = From, Title = $"{(fmtName == "JFIF" ? "JPEG" : fmtName)}, {pw} × {ph}, {Art.Human(data.Length)}", Thumb = thumb };
                    if (PutLive(live)) return;
                    var obj = new DataObject();
                    using (var ms = new MemoryStream(data))
                    using (var img = Image.FromStream(ms))
                        obj.SetData(DataFormats.Bitmap, true, new Bitmap(img));
                    obj.SetData(mime == "image/png" ? "PNG" : mime == "image/gif" ? "GIF" : "JFIF", false, new MemoryStream(data));
                    for (int i = 0; i < 5; i++)
                    {
                        try { Clipboard.SetDataObject(obj, true, 3, 50); ignore = seen = ours = lastWrite = GetClipboardSequenceNumber(); look.Landed(); Notify(live.Info); return; }
                        catch { System.Threading.Thread.Sleep(40); }
                    }
                }
                catch (Exception ex) { Engine?.Log(new D { ["what"] = "failed", ["note"] = "could not put the picture on the clipboard: " + ex.Message }); }
            }));
        }

        public void WriteText(string s)
        {
            BeginInvoke((Action)(() =>
            {
                look.Engine = Engine; look.Coming(CopyMark.Text(s), CopyPreview.OfText(s, From));
                if (TheirsWaiting("the text")) return;   // the user copied something we haven't read yet: theirs wins
                var live = new LiveClip().Add(LiveClip.CfUnicodeText, () => LiveClip.Text(s));
                live.Info = TextInfo("Text", s);
                if (PutLive(live)) return;
                for (int i = 0; i < 5; i++)
                {
                    try { Clipboard.SetDataObject(s, true, 3, 50); ignore = seen = ours = lastWrite = GetClipboardSequenceNumber(); look.Landed(); Notify(live.Info); return; }
                    catch { System.Threading.Thread.Sleep(40); }
                }
            }));
        }
    }

    /// 0.4.21: the radar: the machines in range with a phosphor sweep. The distance from the middle is the last ping,
    /// or for machines not yet paired the Bluetooth signal strength; the angle is fixed per machine and means nothing.
    /// On the pairing screen, machines that could pair are bright and machines already in the group dim.
    sealed class RadarPainter
    {
        public Engine Engine; public bool Pairing; public string CenterLabel = "this PC";
        public List<RadarBlip> Demo;                       // made-up machines, for the build's snapshots
        static readonly Font PairFont = new Font("Segoe UI Semibold", 14f, GraphicsUnit.Pixel);
        static readonly Font SmallFont = new Font("Segoe UI", 11f, GraphicsUnit.Pixel);
        static readonly Color Blue = Color.FromArgb(62, 194, 255), Green = Color.FromArgb(60, 210, 90), Amber = Color.FromArgb(255, 219, 41);
        // December 2026, the same on every system: green is the network (also with Bluetooth beside it), blue is Bluetooth
        // alone, yellow (Amber) is a machine that isn't paired. Like a real radar, a dot changes only when the beam passes it.
        public const double Turn = 2;                      // seconds for one turn of the beam
        readonly Dictionary<string, Blip> shown = new Dictionary<string, Blip>();           // each dot as it was painted at the last pass
        readonly Dictionary<string, KeyValuePair<double, double>> ghosts = new Dictionary<string, KeyValuePair<double, double>>();   // where a dot was before it moved, and when
        readonly Dictionary<string, double> gone = new Dictionary<string, double>();         // a machine that left, fading out after the beam passed
        double lastStep = -99;
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
        readonly Dictionary<string, double> lit = new Dictionary<string, double>();
        double angle;
        Bitmap trail; float trailR;
        /// For the build's snapshots: the beam at a fixed angle.
        public double Angle { get => angle; set => angle = value; }

        /// How bright the beam's wake is, phi radians behind it: a bright edge right behind the beam, then a smooth fade
        /// over about two and a half seconds (300 degrees at one turn in 3 s), easing out to nothing. Same as the Mac's.
        static double TrailAlpha(double phi)
        {
            double end = 300 * Math.PI / 180, fade = 40 * Math.PI / 180;
            if (phi > end) return 0;
            var a = 0.55 * Math.Exp(-1.1 * phi / (2 * Math.PI / 3));
            if (phi > end - fade) { var t = (end - phi) / fade; a *= t * t * (3 - 2 * t); }
            return Math.Min(1, a + 0.3 * Math.Exp(-phi / (10 * Math.PI / 180)));
        }

        /// The whole wake as one picture, the beam pointing right, worked out pixel by pixel once per size and then turned
        /// with the beam. Drawn as slices it showed a seam between each pair of slices.
        Bitmap TrailImage(float R)
        {
            if (trail != null && trailR == R) return trail;
            trail?.Dispose();
            const float scale = 2;
            int n = Math.Max(1, (int)Math.Ceiling(2 * R * scale));
            var px = new int[n * n];
            for (int y = 0; y < n; y++)
                for (int x = 0; x < n; x++)
                {
                    double dx = (x + 0.5) / scale - R, dy = (y + 0.5) / scale - R;
                    double cover = Math.Min(1, Math.Max(0, (R - Math.Sqrt(dx * dx + dy * dy)) * scale + 0.5));
                    if (cover <= 0) continue;
                    var phi = -Math.Atan2(dy, dx);
                    if (phi < 0) phi += 2 * Math.PI;
                    // a touch of noise (under one step of 256) keeps the slow fade from showing as bands
                    uint h = unchecked((uint)(x * 73856093 ^ y * 19349663) * 2654435761u);
                    var a = Math.Min(1, Math.Max(0, TrailAlpha(phi) * cover + ((h >> 24) / 255.0 - 0.5) / 255));
                    int A = (int)(a * 255), r = (int)(Blue.R * a), g = (int)(Blue.G * a), b = (int)(Blue.B * a);   // premultiplied
                    px[y * n + x] = (A << 24) | (r << 16) | (g << 8) | b;
                }
            var bmp = new Bitmap(n, n, System.Drawing.Imaging.PixelFormat.Format32bppPArgb);
            var data = bmp.LockBits(new Rectangle(0, 0, n, n), System.Drawing.Imaging.ImageLockMode.WriteOnly, System.Drawing.Imaging.PixelFormat.Format32bppPArgb);
            for (int y = 0; y < n; y++) Marshal.Copy(px, y * n, data.Scan0 + y * data.Stride, n);
            bmp.UnlockBits(data);
            trail = bmp; trailR = R;
            return bmp;
        }

        /// Ring (December 2026): linked by Bluetooth alone. Drawn as a ring, the network as a filled dot, so the
        /// difference doesn't rest on colour alone.
        sealed class Blip { public string Key, Label; public double A, R, Cap; public Color Color; public bool Away, Ring; }

        List<Blip> Blips()
        {
            var o = new List<Blip>();
            if (Engine == null && Demo == null) return o;
            foreach (var b in Demo ?? Engine.Radar(Pairing))
            {
                uint h = 2166136261; foreach (var c in Encoding.UTF8.GetBytes(b.Key)) h = (h ^ c) * 16777619;
                o.Add(new Blip { Key = b.Key, Label = b.Label, A = (h % 3600) / 3600.0 * 2 * Math.PI, R = b.Radius,
                                 Color = b.Kind != "member" ? Amber : b.Link == "bluetooth" ? Blue : Green,     // Bluetooth alone blue, the network green
                                 Cap = Pairing && b.Kind == "member" ? 0.22 : 1, Away = b.Link == null,
                                 Ring = b.Kind == "member" && b.Link == "bluetooth" });
            }
            return o;
        }

        public void Step(double dt)
        {
            double now = clock.Elapsed.TotalSeconds, a0 = angle;
            angle += dt * 2 * Math.PI / Turn;              // one turn in 2 s
            Func<double, bool> passed = a => ((a - a0) % (2 * Math.PI) + 2 * Math.PI) % (2 * Math.PI) <= angle - a0;
            var live = Blips();
            // (not stepped for a second: it was off screen, and starts from what is true now)
            if (now - lastStep > 1 || Demo != null) { shown.Clear(); ghosts.Clear(); gone.Clear(); foreach (var b in live) shown[b.Key] = b; }
            lastStep = now;
            foreach (var b in live)
            {
                if (!passed(b.A)) continue;                // painted as the beam crosses it: the place, the color, the name
                if (shown.TryGetValue(b.Key, out var old) && Math.Abs(old.R - b.R) > 0.02) ghosts[b.Key] = new KeyValuePair<double, double>(old.R, now);
                shown[b.Key] = b; gone.Remove(b.Key);
                if (!b.Away) lit[b.Key] = now;
            }
            var keys = new HashSet<string>(live.Select(b => b.Key));
            foreach (var kv in shown.Where(kv => !keys.Contains(kv.Key)).ToList())
            {
                if (gone.TryGetValue(kv.Key, out var left)) { if (now - left > Turn) { shown.Remove(kv.Key); gone.Remove(kv.Key); ghosts.Remove(kv.Key); } }
                else if (passed(kv.Value.A)) gone[kv.Key] = now;       // it left: not painted again, and fades out over one turn
            }
            foreach (var k in ghosts.Where(kv => now - kv.Value.Value > Turn).Select(kv => kv.Key).ToList()) ghosts.Remove(k);
            if (angle > 2 * Math.PI * 1000) angle %= 2 * Math.PI;
        }

        /// What the scope shows now: every dot as it was when the beam last passed it. (Never stepped, as in the build's
        /// snapshots: the machines as they are.)
        List<Blip> Painted() => lastStep < 0 ? Blips() : shown.Values.OrderBy(b => b.Key, StringComparer.Ordinal).ToList();

        /// A name on a dark tag, so it reads over the sweep: beside the dot, else under or over it (only under it
        /// when `side` is 0), inside the radar and off the other names and dots; if nothing is free, moved down.
        void Tag(Graphics g, RectangleF r, List<RectangleF> tags, string text, float x, float y, float side, Color color)
        {
            var sz = g.MeasureString(text, PairFont, 1000, StringFormat.GenericTypographic);
            float w = Math.Min(sz.Width + 14, r.Width - 8), h = 21;
            RectangleF At(float tx, float ty) => new RectangleF(Math.Max(r.X + 4, Math.Min(tx, r.Right - 4 - w)), Math.Max(r.Y + 2, Math.Min(ty, r.Bottom - 2 - h)), w, h);
            var spots = new List<RectangleF>();
            if (side == 0) spots.Add(At(x - w / 2, y));
            else
            {
                if (x + side + w <= r.Right - 4) spots.Add(At(x + side, y - h / 2));
                if (x - side - w >= r.X + 4) spots.Add(At(x - side - w, y - h / 2));
                foreach (var sy in new[] { y + 8, y - 8 - h }) foreach (var sx in new[] { x - w / 2, x - 14, x + 14 - w }) spots.Add(At(sx, sy));
            }
            var t = spots[0]; bool free = false;
            foreach (var c in spots) if (!tags.Any(o => o.IntersectsWith(c))) { t = c; free = true; break; }
            if (!free && side == 0) return;                    // this machine's own name: only where there's room
            for (int i = 0; !free && i < tags.Count; i++)
                if (tags[i].IntersectsWith(t) && tags[i].Bottom + 2 + h <= r.Bottom) { t.Y = tags[i].Bottom + 2; i = -1; }
            tags.Add(t);
            using (var b = new SolidBrush(Color.FromArgb(225, 14, 14, 18))) Art.FillRound(g, b, t, 5);
            using (var b = new SolidBrush(color))
            using (var f = new StringFormat(StringFormatFlags.NoWrap) { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center, Trimming = StringTrimming.EllipsisCharacter })
                g.DrawString(text, PairFont, b, new RectangleF(t.X - 6, t.Y, t.Width + 12, t.Height), f);
        }

        public void Paint(Graphics g, RectangleF r)
        {
            using (var b = new SolidBrush(Color.FromArgb(15, 255, 255, 255))) Art.FillRound(g, b, r, 6);
            float cx = r.X + r.Width / 2, cy = r.Y + r.Height / 2, R = Math.Min(r.Width, r.Height) / 2 - 6;
            using (var p = new Pen(Color.FromArgb(34, 255, 255, 255), 1))
            {
                // range rings where a machine answers in 1, 10 and 100 ms (Hold.Radius), and the rim
                foreach (var k in new[] { 0.18f, 0.49f, 0.80f, 1f }) g.DrawEllipse(p, cx - R * k, cy - R * k, 2 * R * k, 2 * R * k);
                g.DrawLine(p, cx - R, cy, cx + R, cy); g.DrawLine(p, cx, cy - R, cx, cy + R);
            }
            using (var p = new Pen(Color.FromArgb(76, 255, 255, 255), 1))      // a mark every 30 degrees round the rim
                for (int i = 0; i < 12; i++)
                {
                    double ta = i * Math.PI / 6;
                    g.DrawLine(p, cx + (R - 4) * (float)Math.Cos(ta), cy + (R - 4) * (float)Math.Sin(ta), cx + R * (float)Math.Cos(ta), cy + R * (float)Math.Sin(ta));
                }
            if (!Pairing)
                using (var rb = new SolidBrush(Color.FromArgb(82, 255, 255, 255)))
                using (var rf = new Font("Segoe UI", 9f, GraphicsUnit.Pixel))
                    foreach (var ring in new[] { Tuple.Create(0.18f, "1 ms"), Tuple.Create(0.49f, "10 ms"), Tuple.Create(0.80f, "100 ms") })
                        g.DrawString(ring.Item2, rf, rb, cx + 3, cy - R * ring.Item1 - 11);
            // phosphor: the beam's wake, one smooth picture turned to follow the beam
            {
                var st = g.Save();
                g.InterpolationMode = InterpolationMode.HighQualityBilinear;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.TranslateTransform(cx, cy);
                g.RotateTransform((float)(angle * 180 / Math.PI));
                g.DrawImage(TrailImage(R), -R, -R, 2 * R, 2 * R);
                g.Restore(st);
            }
            // the pairing screen is for reading the names: the wake is turned down behind them (December 2026)
            if (Pairing) using (var b = new SolidBrush(Color.FromArgb(120, 32, 32, 36))) g.FillEllipse(b, cx - R, cy - R, 2 * R, 2 * R);
            using (var p = new Pen(Color.FromArgb(242, 150, 225, 255), 1.5f)) g.DrawLine(p, cx, cy, cx + R * (float)Math.Cos(angle), cy + R * (float)Math.Sin(angle));
            g.FillEllipse(Brushes.White, cx - 3.5f, cy - 3.5f, 7, 7);
            var tags = new List<RectangleF>();
            if (Pairing)                                       // the dots first: no name covers one
            {
                tags.Add(new RectangleF(cx - 6, cy - 6, 12, 12));
                foreach (var d in Painted()) tags.Add(new RectangleF(cx + R * (float)(d.R * Math.Cos(d.A)) - 6, cy + R * (float)(d.R * Math.Sin(d.A)) - 6, 12, 12));
            }
            else using (var b = new SolidBrush(Color.FromArgb(140, 255, 255, 255))) g.DrawString(CenterLabel, SmallFont, b, cx - 18, cy + 6);
            double now = clock.Elapsed.TotalSeconds;
            foreach (var bl in Painted())
            {
                float x = cx + R * (float)(bl.R * Math.Cos(bl.A)), y = cy + R * (float)(bl.R * Math.Sin(bl.A));
                double age = lit.TryGetValue(bl.Key, out var at) ? now - at : 99;
                // brightest as the beam crosses it, then fading to a quarter until the next pass
                double k = (bl.Away ? 0.25 : Math.Max(0.25, 1 - 0.75 * age / Turn)) * bl.Cap;
                if (Pairing) k = bl.Away ? 0.5 : bl.Cap < 1 ? 0.6 : 1;                  // steady dots
                if (gone.TryGetValue(bl.Key, out var leftAt)) k *= Math.Max(0, 1 - (now - leftAt) / Turn);
                if (ghosts.TryGetValue(bl.Key, out var was))                           // where it was before: a fading ghost
                {
                    float qx = cx + R * (float)(was.Key * Math.Cos(bl.A)), qy = cy + R * (float)(was.Key * Math.Sin(bl.A));
                    using (var gb = new SolidBrush(Color.FromArgb((int)(76 * Math.Max(0, 1 - (now - was.Value) / Turn)), bl.Color))) g.FillEllipse(gb, qx - 3, qy - 3, 6, 6);
                }
                if (bl.Ring && !bl.Away) using (var p = new Pen(Color.FromArgb((int)(255 * k), bl.Color), 1.8f)) g.DrawEllipse(p, x - 3.6f, y - 3.6f, 7.2f, 7.2f);
                else using (var b = new SolidBrush(Color.FromArgb((int)(255 * k), bl.Away ? Color.White : bl.Color))) g.FillEllipse(b, x - 4.5f, y - 4.5f, 9, 9);
                if (!bl.Away && age < 0.4 && bl.Cap >= 1)
                {
                    float gr = 4.5f + (float)age * 22;
                    using (var p = new Pen(Color.FromArgb((int)(127 * (1 - age / 0.4)), bl.Color))) g.DrawEllipse(p, x - gr, y - gr, 2 * gr, 2 * gr);
                }
                var label = bl.Away ? bl.Label + ": away" : bl.Label;
                if (Pairing) { Tag(g, r, tags, label, x, y, 10, bl.Cap >= 1 ? Amber : bl.Away ? Color.FromArgb(190, 190, 196) : Color.White); continue; }
                var lw = g.MeasureString(label, SmallFont).Width;
                float lx = x + 8 + lw > r.Right - 4 ? x - 8 - lw : x + 8;
                using (var b = new SolidBrush(Color.FromArgb((int)(255 * (bl.Away ? 0.4 : 0.45 + 0.5 * k) * (bl.Cap < 1 ? 0.6 : 1)), 255, 255, 255))) g.DrawString(label, SmallFont, b, lx, y - 8);
            }
            if (Pairing) Tag(g, r, tags, CenterLabel, cx, cy + 8, 0, Color.White);
        }
    }

    /// 0.4.21: the radar on its own, for the pairing screen.
    sealed class RadarControl : Control
    {
        public readonly RadarPainter Painter = new RadarPainter();
        public float Zoom;                                 // set by the pairing screen; 0: from the display
        readonly Timer anim = new Timer { Interval = 33 };
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
        double lastT;
        public RadarControl()
        {
            DoubleBuffered = true; BackColor = Color.FromArgb(32, 32, 36);
            anim.Tick += (s, a) => { double now = clock.Elapsed.TotalSeconds; Painter.Step(Math.Min(0.1, now - lastT)); lastT = now; Invalidate(); };
            anim.Start();
            Disposed += (s, a) => anim.Dispose();
        }
        protected override void OnPaint(PaintEventArgs pe)
        {
            var g = pe.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            float s = Zoom > 0 ? Zoom : DeviceDpi / 96f; g.ScaleTransform(s, s);
            Painter.Paint(g, new RectangleF(6, 6, Width / s - 12, Height / s - 12));
        }
    }

    /// The pairing screen for pairing by holding keys. It reads keys only while it is in front.
    sealed class HoldForm : Form, IMessageFilter
    {
        readonly Engine engine;
        readonly Action changed;
        readonly RadarControl radar = new RadarControl();
        readonly Label ready = new Label(), result = new Label(), code = new Label(), number = new Label();
        /// One-key pairing: the 6-digit number and this person's yes or no, shown only while it is asked.
        readonly FlowLayoutPanel asking = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Visible = false };
        Action<bool> respond;
        Button yesButton;
        /// December 2026: with one machine ready, Pair goes straight to the number. It can't take the keyboard focus, so a
        /// number key still held never presses it.
        sealed class QuietButton : Button { public QuietButton() { SetStyle(ControlStyles.Selectable, false); TabStop = false; } }
        readonly Button pairButton = new QuietButton { Text = "Pair", AutoSize = true, UseVisualStyleBackColor = true, Visible = false };
        readonly Hold.Tracker tracker = new Hold.Tracker();
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly Timer timer = new Timer { Interval = 500 };

        /// Laid out top to bottom by the text's own size, everything scaled for the display (December 2026: with fixed boxes
        /// the text outgrew them at 125% and up). `zoom` and a null engine are for the build's snapshots.
        public HoldForm(Engine e, Action changed, Action showCode, Action typeCode, float zoom = 0)
        {
            engine = e; this.changed = changed;
            float z = zoom > 0 ? zoom : DeviceDpi / 96f;
            int P(float v) => (int)Math.Round(v * z);
            int wide = P(500);
            Font F(string family, float px) => new Font(family, px * z, GraphicsUnit.Pixel);
            Text = "Add a machine"; FormBorderStyle = FormBorderStyle.FixedDialog; MaximizeBox = MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen; AutoScaleMode = AutoScaleMode.None;
            BackColor = Color.White; ForeColor = Color.FromArgb(24, 24, 28);
            Font = F("Segoe UI", 16);
            AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink;
            var flow = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(P(24), P(20), P(24), P(22)) };
            Label Add(Label l, string family, float px, int gap)
            {
                l.AutoSize = true; l.MaximumSize = new Size(wide, 0); l.MinimumSize = new Size(wide, 0); l.Font = F(family, px);
                l.Margin = new Padding(0, 0, 0, P(gap)); l.UseMnemonic = false; flow.Controls.Add(l); return l;
            }
            Add(new Label { Text = "Open Pair on both machines and put them side by side." }, "Segoe UI Semibold", 19, 6);
            // December 2026: one line and the radar; the number keys are drawn on the phone only.
            Add(new Label { Text = "With one other machine ready, press Pair on either one. With several, press the same number key on both at the same moment, hold a second or two, and let go of both together. Then check that both show the same number." }, "Segoe UI", 16, 14);
            radar.Size = new Size(wide, P(260)); radar.Margin = new Padding(0, 0, 0, P(12)); radar.Zoom = z;
            radar.Painter.Engine = e; radar.Painter.Pairing = true;   // what's in range: pairing screens and codes in amber, members white
            flow.Controls.Add(radar);
            Add(ready, "Segoe UI Semibold", 16, 4);
            pairButton.MinimumSize = new Size(P(150), P(36)); pairButton.Font = F("Segoe UI", 15); pairButton.Margin = new Padding(0, P(4), 0, P(8));
            pairButton.Click += (s, a) => PairPressed();
            flow.Controls.Add(pairButton);
            Add(code, "Segoe UI Semibold", 22, 4); code.Visible = false;
            Add(result, "Segoe UI Semibold", 17, 12); result.ForeColor = Color.FromArgb(0, 84, 160);
            result.MinimumSize = new Size(wide, P(26));
            Add(number, "Segoe UI Semibold", 34, 6); number.Visible = false;
            asking.Margin = new Padding(0, 0, 0, P(14)); flow.Controls.Add(asking);
            Add(new Label { Text = "Not side by side? Use a code instead:" }, "Segoe UI", 16, 8);
            var row = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Margin = Padding.Empty };
            Button B(string text, Action act, FlowLayoutPanel into = null)
            {
                var b = new Button { Text = text, AutoSize = true, MinimumSize = new Size(P(150), P(36)), Font = F("Segoe UI", 15), Margin = new Padding(0, 0, P(10), 0), UseVisualStyleBackColor = true };
                b.Click += (s, a) => act(); (into ?? row).Controls.Add(b); return b;
            }
            yesButton = B("They match", () => Answer(true), asking); B("They don't", () => Answer(false), asking);
            B("Show a code", showCode); B("Type a code...", typeCode);
            flow.Controls.Add(row);
            Controls.Add(flow);
            // a short screen: the radar gives up height so the buttons stay on it (room for the code and two lines of result)
            int room = Screen.FromPoint(Cursor.Position).WorkingArea.Height - P(40) - P(64);
            int need = flow.GetPreferredSize(Size.Empty).Height;
            if (need > room) radar.Height = Math.Max(P(130), radar.Height - (need - room));
            engine?.OpenHold();
            engine?.HoldListen(DoneLater, AskLater);             // December 2026: Pair pressed on the other machine shows the number here
            Application.AddMessageFilter(this);
            timer.Tick += (s, a) => Tick(); timer.Start(); Tick();
            FormClosed += (s, a) => { Answer(false); Application.RemoveMessageFilter(this); timer.Stop(); engine?.CloseHold(); changed(); };
        }

        /// For the build's snapshots: made-up machines in range, one of them ready, and a code showing.
        public void Demo()
        {
            radar.Painter.Angle = -0.9;
            radar.Painter.Demo = new List<RadarBlip> {
                new RadarBlip { Key = "a", Label = "ready to pair", Kind = "ready", Link = "network", Radius = 0.5f },
                new RadarBlip { Key = "macbook", Label = "Mac's MacBook Air", Kind = "member", Link = "network", Radius = 0.62f },
                new RadarBlip { Key = "moto", Label = "moto g stylus 5G - 2024", Kind = "member", Radius = 0.94f } };
            ready.Text = "1 other machine is ready."; ShowCodeLine("4821 7730", 118);
            Ask("482913", "Mac's MacBook Air", yes => { });
        }

        void ShowCodeLine(string c, int secs)
        {
            var t = c == null ? "" : $"Your code: {c}   ({secs} s left)";
            if (code.Text != t) code.Text = t;
            if (code.Visible != (c != null)) code.Visible = c != null;
        }

        void Tick()
        {
            if (engine == null) return;
            if (engine.HoldIdle) { Close(); return; }          // left open with nothing pressed
            int n = engine.HoldReady().Count;
            bool one = engine.HoldOne() != null;                 // December 2026: Pair, while exactly one machine is ready
            var t = n == 0 ? "Waiting for the other machine to open its pairing screen..." : one ? "1 other machine is ready. Press Pair, here or there."
                : n == 1 ? "1 other machine is ready." : $"{n} other machines are ready. Only the one you press together with counts.";
            bool show = one && respond == null;
            if (pairButton.Visible != show) pairButton.Visible = show;
            var inv = engine.InviteOpen();
            if (inv != null) t = "Type this code on the other machine.";
            ShowCodeLine(inv == null ? null : inv.Code.Substring(0, 4) + " " + inv.Code.Substring(4), inv == null ? 0 : (int)(inv.Until - T.Now()));
            if (ready.Text != t) ready.Text = t;
        }

        /// Key messages for this window, read by their scan code (where the key is), not by letter.
        public bool PreFilterMessage(ref Message m)
        {
            const int WM_KEYDOWN = 0x100, WM_KEYUP = 0x101, WM_SYSKEYDOWN = 0x104, WM_SYSKEYUP = 0x105;
            if (m.Msg != WM_KEYDOWN && m.Msg != WM_KEYUP && m.Msg != WM_SYSKEYDOWN && m.Msg != WM_SYSKEYUP) return false;
            if (IsDisposed || !(m.HWnd == Handle || FromChildHandle(m.HWnd) == this)) return false;
            long lp = m.LParam.ToInt64();
            int scan = (int)((lp >> 16) & 0xFF) | ((lp & (1 << 24)) != 0 ? 0x100 : 0);     // extended keys never count
            double t = clock.Elapsed.TotalSeconds;
            int vk = (int)m.WParam.ToInt64();
            bool keypad = vk >= 0x60 && vk <= 0x69;                                          // VK_NUMPAD0 to 9: they don't count
            if (m.Msg == WM_KEYDOWN || m.Msg == WM_SYSKEYDOWN)
            {
                if (keypad) result.Text = "Use the number keys on the top row, not the keypad.";
                tracker.KeyDown(scan, t);
            }
            else { var got = tracker.KeyUp(scan, t); if (got != null) Release(got.Item1, got.Item2); }
            return true;                                         // swallowed
        }

        /// The engine's answers come on its own threads: the result, and the number to ask about.
        void DoneLater(string r, string note) { try { BeginInvoke((Action)(() => Done(r, note))); } catch { } }
        void AskLater(D peer, string sas, Action<bool> answer)
        {
            try { BeginInvoke((Action)(() => { if (IsDisposed) answer(false); else Ask(sas, peer.Str("name"), answer); })); } catch { answer(false); }
        }

        void Release(int[] keys, int ms)
        {
            result.Text = "Pairing...";
            engine.HoldRelease(keys, ms, DoneLater, AskLater);
        }

        /// December 2026: Pair was pressed here, with one other machine ready.
        void PairPressed()
        {
            if (engine == null) return;
            pairButton.Visible = false;
            result.Text = "Pairing...";
            engine.HoldPairOne(DoneLater, AskLater);
        }

        /// Both people compare the number, and neither machine pairs before its own person says yes.
        void Ask(string sas, string name, Action<bool> answer)
        {
            respond = answer;
            pairButton.Visible = false;
            var note = engine?.HoldNote() ?? "";
            result.Text = (name == "" ? "The other machine" : name) + " must show this same number now. If it doesn't, press They don't." + (note == "" ? "" : " " + note);
            yesButton.Enabled = false;                           // not pressed by habit
            var later = new Timer { Interval = 2000 };
            later.Tick += (s, a) => { later.Stop(); later.Dispose(); if (!IsDisposed) yesButton.Enabled = true; };
            later.Start();
            number.Text = sas.Substring(0, 3) + " " + sas.Substring(3);
            number.Visible = asking.Visible = true;
        }

        void Answer(bool yes)
        {
            var r = respond; respond = null;
            if (r == null) return;
            asking.Visible = false;
            result.Text = yes ? "Waiting for the other machine to confirm..." : "Not paired.";
            r(yes);
        }

        void Done(string r, string note)
        {
            respond = null; number.Visible = asking.Visible = false;
            result.Text = r == "paired" ? "Paired with " + note + "." : note;
            changed();
            if (r == "paired" || r == "closed")
            {
                var t = new Timer { Interval = r == "paired" ? 1500 : 2500 };
                t.Tick += (s, a) => { t.Stop(); t.Dispose(); Close(); };
                t.Start();
            }
        }
    }

    sealed class SpeedForm : Form
    {
        readonly Engine e;
        readonly ComboBox who = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 340 };
        readonly Button net = new Button { Text = "Test network (10 MB)", AutoSize = true };
        readonly Button ble = new Button { Text = "Test Bluetooth (256 KB)", AutoSize = true };
        readonly Button both = new Button { Text = "Test both roles", AutoSize = true };
        readonly ComboBox role = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 220 };
        static readonly string[] RoleKeys = { "auto", "me", "other" };
        readonly Button halt = new Button { Text = "Stop", AutoSize = true };
        readonly Label links = new Label { AutoSize = true }, status = new Label { AutoSize = true };
        readonly Label live = new Label { AutoSize = true, Font = new Font("Segoe UI", 16f, FontStyle.Bold) };
        readonly ProgressBar bar = new ProgressBar { Maximum = 1000, Width = 520, Height = 16 };
        readonly TextBox results = new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Width = 520, Height = 130, BackColor = Color.White };
        readonly Timer timer = new Timer { Interval = 500 };
        List<string> ids = new List<string>();
        volatile bool running, stop;

        public SpeedForm(Engine engine)
        {
            e = engine;
            Text = "ClipBridge Speed Test"; StartPosition = FormStartPosition.CenterScreen; AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Font = new Font("Segoe UI", 9f); Padding = new Padding(12);
            var flow = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, AutoSize = true, WrapContents = false, Dock = DockStyle.Fill };
            var top = new FlowLayoutPanel { AutoSize = true };
            top.Controls.Add(new Label { Text = "Machine", AutoSize = true, Padding = new Padding(0, 6, 0, 0) }); top.Controls.Add(who);
            var btns = new FlowLayoutPanel { AutoSize = true };
            btns.Controls.AddRange(new Control[] { net, ble, both, halt });
            var roleRow = new FlowLayoutPanel { AutoSize = true };
            roleRow.Controls.Add(new Label { Text = "Bluetooth role (testing)", AutoSize = true, Padding = new Padding(0, 6, 0, 0) });
            role.Items.AddRange(new object[] { "Automatic", "This PC connects", "The other machine connects" });
            role.SelectedIndex = Math.Max(0, Array.IndexOf(RoleKeys, e.BleRoleSetting));
            role.SelectedIndexChanged += (s, a) => { var v = RoleKeys[Math.Max(0, role.SelectedIndex)]; T.Spawn(() => e.SetBleRoleSetting(v)); };
            roleRow.Controls.Add(role);
            flow.Controls.AddRange(new Control[] { top, btns, roleRow, links, status, bar, live, results });
            Controls.Add(flow);
            net.Click += (s, a) => Start("network");
            ble.Click += (s, a) => Start("bluetooth");
            both.Click += (s, a) => StartBoth();
            halt.Click += (s, a) => stop = true;
            who.SelectedIndexChanged += (s, a) => Refresh2();
            timer.Tick += (s, a) => { if (!running) Refresh2(); };
            timer.Start();
            FormClosed += (s, a) => timer.Stop();
        }

        public void ShowNow()
        {
            who.Items.Clear(); ids = new List<string>();
            foreach (var m in e.Members()) { ids.Add(m.Str("id")); who.Items.Add(m.Str("name")); }
            if (who.Items.Count > 0) who.SelectedIndex = 0;
            Refresh2();
            Show(); Activate();
        }

        string Mid => who.SelectedIndex >= 0 && who.SelectedIndex < ids.Count ? ids[who.SelectedIndex] : null;

        void Refresh2()
        {
            var m = Mid;
            if (m == null) { links.Text = "No other machine in the group yet."; net.Enabled = ble.Enabled = both.Enabled = halt.Enabled = false; return; }
            bool n = e.HasSession(m, "network"), b = e.HasSession(m, "bluetooth");
            var r = e.Route(m);
            links.Text = $"Network: {(n ? "connected" : "not connected")}     Bluetooth: {(b ? "connected" : "not connected")}     Copies go by: {(r == null ? "Nothing" : char.ToUpper(r[0]) + r.Substring(1))}";
            net.Enabled = n && !running; ble.Enabled = b && !running; both.Enabled = b && !running; halt.Enabled = running;
        }

        void StartBoth()
        {
            var m = Mid;
            if (m == null || running) return;
            running = true; stop = false; Refresh2();
            var name = e.NameOf(m);
            T.Spawn(() =>
            {
                var outp = e.SpeedTestBothRoles(m, (phase, done, total, rate, el, note) => BeginInvoke((Action)(() =>
                {
                    status.Text = $"Bluetooth: {phase} {done / 1024} of {total / 1024} KB" + (note.Length > 0 ? $"  ({note})" : "");
                    bar.Value = total > 0 ? (int)Math.Min(1000, 1000.0 * done / total) : 0;
                    live.Text = Rate(rate);
                })), () => stop);
                var lines = new List<string> { $"{DateTime.Now:HH:mm:ss}  Bluetooth, both roles:" };
                foreach (var o in outp)
                    lines.Add("    " + o.Item1 + ": " + (o.Item2 != null && o.Item2.PingMs.HasValue
                        ? $"ping {o.Item2.PingMs.Value:0} ms, to {name} {Rate(o.Item2.Up)}, from {name} {Rate(o.Item2.Down)}"
                        : (e.LastSpeedNote ?? "not tested")));
                BeginInvoke((Action)(() =>
                {
                    results.AppendText(string.Join("\r\n", lines) + "\r\n");
                    status.Text = stop ? "Stopped." : "Done.";
                    running = false; Refresh2();
                }));
            });
        }

        static string Rate(double? v) => !v.HasValue || v.Value <= 0 ? "-" : v.Value >= 1048576 ? $"{v.Value / 1048576:0.00} MB/s" : $"{v.Value / 1024:0.0} KB/s";

        void Start(string kind)
        {
            var m = Mid;
            if (m == null || running) return;
            running = true; stop = false; Refresh2();
            string name = e.NameOf(m), title = kind == "network" ? "Network" : "Bluetooth";
            var words = new Dictionary<string, string> { ["ping"] = "Round trip", ["up"] = "Sending", ["down"] = "Receiving" };
            T.Spawn(() =>
            {
                var r = e.SpeedTest(m, kind, (phase, done, total, rate, el, note) => BeginInvoke((Action)(() =>
                {
                    if (phase == "ping") { status.Text = $"{title} to {name}: {note}"; bar.Value = 0; return; }
                    status.Text = $"{title} to {name}: {words[phase]} {done / 1048576.0:0.00} of {total / 1048576.0:0.00} MB, {el:0.0} s" + (note.Length > 0 ? $"  ({note})" : "");
                    bar.Value = total > 0 ? (int)Math.Min(1000, 1000.0 * done / total) : 0;
                    live.Text = $"{words[phase]} {Rate(rate)}";
                })), () => stop);
                string Sz(int n) => n >= 1048576 ? $"{n / 1048576} MB" : $"{n / 1024} KB";
                var line = $"{DateTime.Now:HH:mm:ss}  {title} to {name}: ";
                if (r == null) line += e.LastSpeedNote ?? $"not connected by {kind}.";
                else
                {
                    line += (r.PingMs.HasValue ? $"ping {r.PingMs.Value:0} ms, " : "ping failed, ") + $"sending {Rate(r.Up)} ({Sz(r.UpSize)}), receiving {Rate(r.Down)} ({Sz(r.DownSize)})";
                    if (r.Fallback) line += ". Slow link: tested with the smaller size.";
                    if (kind == "bluetooth" && r.Up > 0) line += $" A 4 MB copy would take about {4 * 1048576 / r.Up.Value:0} s.";
                }
                BeginInvoke((Action)(() =>
                {
                    results.AppendText(line + "\r\n");
                    status.Text = stop ? "Stopped." : "Done.";
                    running = false; Refresh2();
                }));
            });
        }
    }

    /// The paste notice (the beta's, from Notice.cs), hung from the paperclip piece on BoostBar's strip instead of the
    /// corner of the screen. It never takes the focus from the app being pasted into.
    sealed class StripNoticeForm : Form
    {
        readonly Engine engine;
        PasteInfo info;
        public PasteInfo Current => info;
        /// The paperclip piece on screen (pixels), or null while it isn't shown; and whether the notice goes above it.
        public Func<Rectangle?> AnchorRect;
        public Func<bool> Above;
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

        public StripNoticeForm(Engine e)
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
            int w = P(380);
            var a = AnchorRect?.Invoke();
            if (a.HasValue)
            {
                // centred on the paperclip, above the strip on a bottom taskbar and below it on a top one
                var r = a.Value; var wa = Screen.FromRectangle(r).WorkingArea;
                int x = Math.Max(wa.Left + P(6), Math.Min(r.X + r.Width / 2 - w / 2, wa.Right - w - P(6)));
                int y = Above?.Invoke() ?? true ? r.Top - h - P(8) : r.Bottom + P(8);
                Bounds = new Rectangle(x, Math.Max(wa.Top + P(6), Math.Min(y, wa.Bottom - h - P(6))), w, h);
            }
            else
            {
                var wa = Screen.PrimaryScreen.WorkingArea;          // the paperclip is hidden: the corner of the screen
                Bounds = new Rectangle(wa.Right - w - P(12), wa.Bottom - h - P(12), w, h);
            }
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
