// The tray shell: paperclip icon (with the transfer bar drawn inside it), hover panel, menu, pairing prompts,
// the clipboard listener and the log window.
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
        public static string Human(double n) => n < 1024 ? $"{n:0} bytes" : n < 1024 * 1024 ? $"{n / 1024:0.0} KB" : $"{n / 1024 / 1024:0.0} MB";

        public static string Ago(double t)
        {
            var d = Math.Max(0, T.Now() - t);
            var when = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(t).ToLocalTime().ToString("h:mm tt");
            return d < 60 ? $"just now, {when}" : d < 3600 ? $"{(int)(d / 60)} min ago, {when}" : when;
        }

        /// The paperclip in a `size` square. December 2026: it stands upright, as everywhere else (it leaned 35
        /// degrees), and its states are ClipArt's; the first of these shows. Paused: dim, with the slash. `missed` (the
        /// last copy didn't go across): an amber "!" in the clip's place. `bar` (0..1, a running transfer): the dim clip
        /// fills from the bottom, green for one coming here and the ink for one going out; this replaces the little bar
        /// that was drawn under the clip. `glow` (a copy ready to paste): the heavy green clip. Then linked or not.
        public static Bitmap Paperclip(int size, string state, double? bar, string direction, bool failed, Color ink, bool glow = false, bool missed = false)
        {
            var bmp = new Bitmap(size, size);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                float s = size / 24f;
                var dim = Color.FromArgb(115, ink);
                bool paused = state == "paused", bang = !paused && missed;
                bool filling = !paused && !bang && bar.HasValue && !failed, heavy = !paused && !bang && !filling && glow;
                var st = g.Save();
                g.ScaleTransform(s, s);
                if (bang) ClipArt.Bang(g, ClipArt.Amber(false));
                else if (!heavy) ClipArt.Wire(g, paused || filling || state != "ready" ? dim : ink);
                if (paused) using (var pen = new Pen(Color.FromArgb(240, 80, 80), 2f)) g.DrawLine(pen, 4, 20, 20, 3);
                g.Restore(st);
                if (filling || heavy)
                    using (var top = ClipArt.Heavy(size, size, s, 0, 0, filling && direction == "send" ? ink : ClipArt.Green(false), filling ? bar.Value : 1))
                    {
                        g.InterpolationMode = InterpolationMode.NearestNeighbor;
                        g.PixelOffsetMode = PixelOffsetMode.Half;
                        g.DrawImage(top, new Rectangle(0, 0, size, size));
                    }
            }
            return bmp;
        }

        /// December 2026, for the self-test: every state of the tray's paperclip draws, the "!" has nothing of the
        /// clip's left side, and the heavy clip's inner loop is see-through. Points are on the 24-point grid, at 96 pixels.
        public static List<string> SelfTest()
        {
            var bad = new List<string>();
            Func<Bitmap, double, double, int> a = (b, gx, gy) => { using (b) return b.GetPixel((int)(gx * 4), (int)(gy * 4)).A; };
            if (a(Paperclip(96, "ready", null, "send", false, Color.White), 8, 12) < 128) bad.Add("tray: linked");
            if (a(Paperclip(96, "alone", null, "send", false, Color.White), 8, 12) < 60) bad.Add("tray: not connected");
            if (a(Paperclip(96, "paused", 0.5, "recv", false, Color.White, true, true), 8, 12) < 60) bad.Add("tray: paused comes first");
            if (a(Paperclip(96, "ready", 0.5, "recv", false, Color.White, true, true), 8, 12) != 0) bad.Add("tray: the ! has nothing of the clip");
            if (a(Paperclip(96, "ready", null, "send", false, Color.White, false, true), 12, 10) < 128) bad.Add("tray: the !");
            if (a(Paperclip(96, "ready", null, "send", false, Color.White, true), 10.5, 12) != 0) bad.Add("tray: the heavy clip's inner loop is see-through");
            if (a(Paperclip(96, "ready", null, "send", false, Color.White, true), 12, 12) < 128) bad.Add("tray: the heavy clip is filled");
            if (a(Paperclip(96, "ready", 0.5, "recv", false, Color.White), 12, 18) < 128) bad.Add("tray: receiving, half filled");
            if (a(Paperclip(96, "ready", 0.5, "send", false, Color.White), 12, 10) != 0) bad.Add("tray: sending, the upper half is still the wire");
            if (a(Paperclip(96, "ready", 1, "send", false, Color.White), 12, 12) < 128) bad.Add("tray: sending, full");
            if (a(Paperclip(96, "ready", 0.5, "send", true, Color.White), 12, 18) != 0) bad.Add("tray: a stopped transfer doesn't fill");
            using (var small = Paperclip(16, "ready", 0.3, "recv", false, Color.White, true)) if (small.Width != 16) bad.Add("tray: small");
            return bad;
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
                                 Color = b.Kind != "member" ? Amber : b.Link == "bluetooth" ? Blue : Green,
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
            using (var b = new SolidBrush(Color.FromArgb(225, 14, 14, 18))) HoverForm.FillRound(g, b, t, 5);
            using (var b = new SolidBrush(color))
            using (var f = new StringFormat(StringFormatFlags.NoWrap) { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center, Trimming = StringTrimming.EllipsisCharacter })
                g.DrawString(text, PairFont, b, new RectangleF(t.X - 6, t.Y, t.Width + 12, t.Height), f);
        }

        public void Paint(Graphics g, RectangleF r)
        {
            using (var b = new SolidBrush(Color.FromArgb(15, 255, 255, 255))) HoverForm.FillRound(g, b, r, 6);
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
            // phosphor: the beam's wake fades over about two and a half seconds
            double deg = angle * 180 / Math.PI;
            const int steps = 48; double span = 300.0 / steps;
            for (int i = steps - 1; i >= 0; i--)
            {
                double age = i * span / 180.0;                 // seconds behind the beam (180 degrees a second)
                int alpha = (int)(140 * Math.Exp(-age * 1.1));
                if (alpha < 2) continue;
                using (var b = new SolidBrush(Color.FromArgb(alpha, Blue)))
                    g.FillPie(b, cx - R, cy - R, 2 * R, 2 * R, (float)(deg - (i + 1) * span), (float)span + 0.6f);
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

    /// The hover panel (0.4.21): BoostBar's look (dark, 400 wide, rounded, Segoe UI). A radar of the machines in range
    /// with a phosphor sweep and the last transfer's stats; or, while a transfer runs, a small panel with a pie of its
    /// progress, where it comes from and its stats.
    sealed class HoverForm : Form
    {
        public Shell Shell;
        const int W = 400, CompactW = 320, RadarH = 190;
        static readonly Font TitleFont = new Font("Segoe UI Semibold", 13f, GraphicsUnit.Pixel);
        static readonly Font LineFont = new Font("Segoe UI", 11.5f, GraphicsUnit.Pixel);
        static readonly Font SmallFont = new Font("Segoe UI", 11f, GraphicsUnit.Pixel);
        static readonly Font PctFont = new Font("Segoe UI Semibold", 13f, GraphicsUnit.Pixel);
        static readonly Color Blue = Color.FromArgb(62, 194, 255), Green = Color.FromArgb(60, 210, 90);
        readonly Timer anim = new Timer { Interval = 33 };
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
        double lastT;
        readonly RadarPainter radar = new RadarPainter { CenterLabel = "this PC" };
        public bool Pinned;

        public HoverForm()
        {
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; TopMost = true; StartPosition = FormStartPosition.Manual;
            BackColor = Color.FromArgb(32, 32, 36); DoubleBuffered = true;
            anim.Tick += (s, a) => Step();
            VisibleChanged += (s, a) => { if (Visible) { lastT = clock.Elapsed.TotalSeconds; anim.Start(); } else anim.Stop(); };
        }
        protected override bool ShowWithoutActivation => true;
        protected override CreateParams CreateParams
        {
            get { var p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80 | 0x20; p.ClassStyle |= 0x20000; return p; }   // no activate, tool window, click-through, drop shadow
        }
        [DllImport("gdi32.dll")] static extern IntPtr CreateRoundRectRgn(int l, int t, int r, int b, int w, int h);
        float S => DeviceDpi / 96f;

        /// The transfer running now, or one that ended in the last 3 s (so its final figures show for a moment).
        Transfer Current()
        {
            var e = Shell.Engine; var t = e.ActiveTransfer();
            if (t != null) return t;
            return e.RecentTransfers().Where(x => x.Finished.HasValue && T.Now() - x.Finished.Value < 3 && x.Finished.Value - x.Started > 0.3)
                .OrderByDescending(x => x.Finished.Value).FirstOrDefault();
        }

        // December 2026: why the last copy didn't go across comes first, above the line about the links. Read here
        // by the person (the pointer on the paperclip, or the panel kept open), the "!" in the tray goes
        // (Engine.NotDeliveredSeen); the words stay until the panel closes.
        string missedHeld;
        List<string> missed = new List<string>();
        const int MissedRow = 15;
        public void ForgetMissed() { missedHeld = null; missed = new List<string>(); }

        void ReadMissed()
        {
            var e = Shell.Engine;
            var nd = e.NotDelivered();
            var text = nd == null ? null : ClipArt.NotDeliveredText(nd);
            if (Shell.Looking)
            {
                if (text != null) { missedHeld = text; e.NotDeliveredSeen(); } else text = missedHeld;
            }
            missed = string.IsNullOrEmpty(text) ? new List<string>() : ClipArt.Wrap(text, LineFont, W - 32);
            olderLine = Shell.OlderLine();
        }

        // December 2026 (PROTOCOL.md section 9b): under the line about the links, a copy older than 2 minutes that
        // another machine still holds ("Copied 6 min ago on Office PC"; the paperclip's menu has Get).
        string olderLine;
        const int OlderRow = 16;

        public Size Wanted()
        {
            if (Current() != null) return new Size((int)(CompactW * S), (int)(104 * S));
            ReadMissed();
            return new Size((int)(W * S), (int)((14 + 20 + 18 + 8 + RadarH + 10 + Stats(null).Count * 17 + 12 + (Pinned ? 16 : 0) + missed.Count * MissedRow + (olderLine != null ? OlderRow : 0)) * S));
        }

        /// Sizes and rounds the panel; it stays centred on `anchorX`, its bottom edge at `bottom` (it grows upward).
        public void Place(int anchorX, int bottom, Rectangle area)
        {
            var size = Wanted();
            int x = Math.Max(area.Left + 6, Math.Min(anchorX - size.Width / 2, area.Right - size.Width - 6));
            var b = new Rectangle(x, Math.Max(area.Top + 6, bottom - size.Height), size.Width, size.Height);
            if (Bounds != b)
            {
                Bounds = b;
                Region = Region.FromHrgn(CreateRoundRectRgn(0, 0, b.Width + 1, b.Height + 1, (int)(20 * S), (int)(20 * S)));
            }
        }

        string Title(Transfer t)
        {
            var e = Shell.Engine;
            if (t == null) return "ClipBridge";
            List<string> who; lock (t.Peers) who = t.Peers.Keys.Select(e.NameOf).OrderBy(x => x).ToList();
            var verb = t.Direction == "send" ? (t.State == "active" ? "Sending to" : "Sent to") : (t.State == "active" ? "Pasting from" : t.State == "done" ? "Pasted from" : "Paste from");
            return verb + " " + (who.Count == 0 ? "another machine" : string.Join(", ", who)) + (t.State == "failed" ? ": stopped" : t.State == "cancelled" ? ": cancelled" : "");
        }

        string Subtitle(Transfer t)
        {
            var e = Shell.Engine;
            if (t != null) { var n = Shell.NoticeInfo(); return n != null && n.Transfer == t ? n.Title : t.Describe(); }
            string s;
            var links = e.LinkKinds();
            switch (e.Status())
            {
                case "off": s = "Off: no machines yet. Add one in Settings."; break;
                case "paused": s = "Paused"; break;
                default: s = ClipArt.LinkedText(links.Select(l => Tuple.Create(l.Item2, l.Item3 || l.Item4))); break;     // and who is away
            }
            var inv = e.InviteOpen();
            if (inv != null) s += $" \u00b7 code {inv.Code.Substring(0, 4)} {inv.Code.Substring(4)}";
            return s;
        }

        List<Tuple<string, string>> Stats(Transfer t)
        {
            var e = Shell.Engine; var o = new List<Tuple<string, string>>();
            if (t != null)
            {
                List<string> paths; lock (t.Peers) paths = t.Peers.Values.Select(p => p.Path == "bluetooth" ? "Bluetooth" : "network").Distinct().OrderBy(x => x).ToList();
                o.Add(Tuple.Create("Size", $"{Art.Human(t.DoneBytes)} of {Art.Human(t.TotalBytes)}"));
                if (t.State == "active")
                {
                    var left = t.SecondsLeft();
                    o.Add(Tuple.Create("Speed", Art.Human(t.Rate()) + "/s"));
                    string waits; lock (t.Peers) waits = t.Peers.Values.Select(q => q.Note).FirstOrDefault(why => why != null && why.StartsWith("waiting"));
                    if (waits != null) o.Add(Tuple.Create("Paused", waits));
                    else o.Add(Tuple.Create("Left", left.HasValue ? (left.Value < 1 ? "almost done" : $"{Math.Round(left.Value):0} s") : "working it out"));
                }
                else
                {
                    o.Add(Tuple.Create("Speed", "avg " + Art.Human(t.AvgRate()) + "/s"));
                    o.Add(Tuple.Create("Took", $"{Math.Max(0.1, (t.Finished ?? T.Now()) - t.Started):0.0} s"));
                }
                o.Add(Tuple.Create("Via", paths.Count == 0 ? "network" : string.Join(" + ", paths)));
                return o;
            }
            var lc = e.Last;
            if (lc == null) { o.Add(Tuple.Create("Last transfer", "none yet")); return o; }
            var whoL = string.Join(", ", lc.Peers.Select(e.NameOf));
            double d = Math.Max(0, T.Now() - lc.At);
            var ago = d < 60 ? "just now" : d < 3600 ? $"{(int)(d / 60)} min ago" : $"{(int)(d / 3600)} h ago";
            o.Add(Tuple.Create("Last transfer", $"{(lc.Direction == "received" ? "from" : "to")} {(whoL.Length == 0 ? "nobody" : whoL)}, {ago}"));
            o.Add(Tuple.Create("What", lc.Describe()));
            if (lc.Note != "") o.Add(Tuple.Create("Clipboard", lc.Note));
            if (lc.Secs > 0)
            {
                o.Add(Tuple.Create("Took", $"{lc.Secs:0.00} s by " + string.Join(" + ", lc.Paths.Select(p => p == "bluetooth" ? "Bluetooth" : "network"))));
                o.Add(Tuple.Create("Speed", Art.Human(lc.Rate) + "/s"));
            }
            return o;
        }

        void Step()
        {
            double now = clock.Elapsed.TotalSeconds, dt = Math.Min(0.1, now - lastT); lastT = now;
            if (Current() == null) radar.Step(dt);
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs pe)
        {
            var g = pe.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            g.ScaleTransform(S, S);
            float Wd = Width / S;
            var t = Current();
            if (t != null) { PaintCompact(g, t, Wd); return; }
            using (var b = new SolidBrush(Color.White)) g.DrawString(Title(null), TitleFont, b, 16, 12);
            float ty = 34;
            using (var b = new SolidBrush(Color.FromArgb(230, 255, 255, 255)))
                foreach (var line in missed) { g.DrawString(line, LineFont, b, 16, ty); ty += MissedRow; }
            using (var b = new SolidBrush(Color.FromArgb(153, 255, 255, 255))) g.DrawString(Subtitle(null), LineFont, b, 16, ty);
            if (olderLine != null)
            {
                ty += OlderRow;
                var fmt = new StringFormat(StringFormatFlags.NoWrap) { Trimming = StringTrimming.EllipsisCharacter };
                using (var b = new SolidBrush(Color.FromArgb(153, 255, 255, 255))) g.DrawString(olderLine, LineFont, b, new RectangleF(16, ty, Wd - 32, 16), fmt);
            }
            var r = new RectangleF(16, ty + 26, Wd - 32, RadarH);
            radar.Engine = Shell.Engine;
            var shown = Shell.ShownCopy();                    // Dec 28, 2026: a copy that arrived in the last 2 minutes
            if (shown != null) PreviewPainter.Paint(g, shown, r, Shell.Engine); else radar.Paint(g, r);
            float yy = r.Bottom + 10;
            DrawStats(g, Stats(null), 16, ref yy, Wd - 32);
            if (Pinned) using (var b = new SolidBrush(Color.FromArgb(90, 255, 255, 255))) g.DrawString("Click the paperclip again to close", SmallFont, b, 16, yy + 2);
        }

        internal static void FillRound(Graphics g, Brush b, RectangleF r, float rad)
        {
            using (var p = new GraphicsPath())
            {
                p.AddArc(r.X, r.Y, 2 * rad, 2 * rad, 180, 90); p.AddArc(r.Right - 2 * rad, r.Y, 2 * rad, 2 * rad, 270, 90);
                p.AddArc(r.Right - 2 * rad, r.Bottom - 2 * rad, 2 * rad, 2 * rad, 0, 90); p.AddArc(r.X, r.Bottom - 2 * rad, 2 * rad, 2 * rad, 90, 90);
                p.CloseFigure(); g.FillPath(b, p);
            }
        }

        static void DrawStats(Graphics g, List<Tuple<string, string>> rows, float x, ref float y, float width)
        {
            var fmt = new StringFormat(StringFormatFlags.NoWrap) { Trimming = StringTrimming.EllipsisCharacter, Alignment = StringAlignment.Far };
            using (var lb = new SolidBrush(Color.FromArgb(115, 255, 255, 255)))
            using (var vb = new SolidBrush(Color.FromArgb(217, 255, 255, 255)))
                foreach (var row in rows)
                {
                    g.DrawString(row.Item1, SmallFont, lb, x, y);
                    float lw = g.MeasureString(row.Item1, SmallFont).Width + 10;
                    g.DrawString(row.Item2, SmallFont, vb, new RectangleF(x + lw, y, width - lw, 16), fmt);
                    y += 17;
                }
        }

        void PaintCompact(Graphics g, Transfer t, float Wd)
        {
            float cx = 12 + 40, cy = 104 / 2f, R = 34;
            using (var b = new SolidBrush(Color.FromArgb(31, 255, 255, 255))) g.FillEllipse(b, cx - R, cy - R, 2 * R, 2 * R);
            float f = (float)Math.Max(0, Math.Min(1, t.Fraction));
            if (f > 0)
                using (var b = new SolidBrush(t.State == "failed" || t.State == "cancelled" ? Color.IndianRed : Color.FromArgb(230, Blue)))
                    g.FillPie(b, cx - R, cy - R, 2 * R, 2 * R, -90, Math.Max(0.5f, 360 * f));
            var pct = $"{Math.Round(f * 100):0}%";
            var ps = g.MeasureString(pct, PctFont);
            g.DrawString(pct, PctFont, Brushes.White, cx - ps.Width / 2, cy - ps.Height / 2);
            float x = 104, w = Wd - x - 12;
            var fmt = new StringFormat(StringFormatFlags.NoWrap) { Trimming = StringTrimming.EllipsisCharacter };
            g.DrawString(Title(t), TitleFont, Brushes.White, new RectangleF(x, 10, w, 18), fmt);
            using (var b = new SolidBrush(Color.FromArgb(153, 255, 255, 255))) g.DrawString(Subtitle(t), LineFont, b, new RectangleF(x, 28, w, 16), fmt);
            float y = 46;
            DrawStats(g, Stats(t), x, ref y, w);
        }
    }

    sealed class Shell : ApplicationContext, IEngineUI
    {
        public readonly Engine Engine;
        readonly ClipboardWatcher clip = new ClipboardWatcher();
        /// The preview the hover shows in the radar's place, or null.
        public CopyPreview ShownCopy() { var p = clip.ShownPreview; clip.WantFirstPicture(p); return p; }
        NoticeForm notice;
        bool lastGlow;
        readonly Lan lan; readonly Ble ble; readonly PortMapper portmap;
        readonly NotifyIcon icon = new NotifyIcon();
        Point? hoverAnchor;

        [StructLayout(LayoutKind.Sequential)] struct NotifyIconId { public int cbSize; public IntPtr hWnd; public uint uID; public Guid guidItem; }
        [StructLayout(LayoutKind.Sequential)] struct Rect32 { public int Left, Top, Right, Bottom; }
        [DllImport("shell32.dll")] static extern int Shell_NotifyIconGetRect(ref NotifyIconId id, out Rect32 rect);

        /// The middle of the paperclip's top edge on screen (where the panel hangs from), or where the pointer is
        /// when Windows won't say (the panel is then still placed once and held).
        Point TrayAnchor()
        {
            try
            {
                var f = typeof(NotifyIcon).GetField("id", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance);
                var w = typeof(NotifyIcon).GetField("window", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance);
                var win = w?.GetValue(icon) as NativeWindow;
                if (f != null && win != null)
                {
                    var nid = new NotifyIconId { cbSize = Marshal.SizeOf(typeof(NotifyIconId)), hWnd = win.Handle, uID = (uint)(int)f.GetValue(icon) };
                    if (Shell_NotifyIconGetRect(ref nid, out var rc) == 0 && rc.Right > rc.Left)
                    {
                        var area = Screen.FromPoint(new Point(rc.Left, rc.Top)).WorkingArea;
                        return new Point((rc.Left + rc.Right) / 2, Math.Min(rc.Top, area.Bottom));    // the overflow flyout counts too
                    }
                }
            }
            catch { }
            var p = Cursor.Position; var ar = Screen.FromPoint(p).WorkingArea;
            return new Point(p.X, ar.Bottom);
        }

        public PasteInfo NoticeInfo() => notice?.Current;
        readonly HoverForm hover = new HoverForm();
        readonly Timer timer = new Timer { Interval = 100 };
        readonly Control ui;
        public readonly Updates Updates = new Updates();
        volatile bool dirty = true;
        double lastHover; string lastIconKey = ""; IntPtr lastHicon = IntPtr.Zero;
        Form logForm; TextBox logBox; Form note; Label noteLabel; string noteKey = "";
        static readonly string[] Levels = { "Nothing in the tray", "Paperclip and progress", "Paperclip, progress and time left", "Also open the chart by itself" };
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);

        public Shell(Store store, string dir)
        {
            ui = clip;
            Engine = new Engine(store, clip, this) { LogPath = Path.Combine(dir, "log.jsonl"), EchoSeconds = 15 };
            clip.Engine = Engine;
            notice = new NoticeForm(Engine);
            clip.OnPaste = i => notice.Show(i);
            Application.ApplicationExit += (s3, a3) => clip.FlushOnExit();
            lan = new Lan(Engine);
            ble = new Ble(Engine);
            portmap = new PortMapper(Engine, Engine.ListenPort);
            Engine.PortMap = portmap;
            Application.ApplicationExit += (s2, a2) => portmap.Remove();      // take the router forward away on quit
            hover.Shell = this;
            icon.Visible = true;
            icon.ContextMenuStrip = new ContextMenuStrip();
            icon.ContextMenuStrip.Opening += (s, a) => { BuildMenu(); T.Spawn(() => Engine.Nudge("the menu was opened")); };
            icon.MouseMove += (s, a) => { lastHover = T.Now(); dirty = true; };
            icon.MouseClick += (s, a) => { if (a.Button == MouseButtons.Left) { hover.Pinned = !hover.Pinned; dirty = true; } };   // 0.4.21: a click keeps the panel open
            timer.Tick += (s, a) => Tick();
            timer.Start();
            Updates.Start();
            Engine.Log(new D { ["what"] = "started", ["note"] = "ClipBridge " + Application.ProductVersion + ", " + Environment.OSVersion });
            // 0.4.21: after sleep every link is dead though nothing says so yet: drop them so they are made again at once
            Microsoft.Win32.SystemEvents.PowerModeChanged += (s4, a4) =>
            {
                if (a4.Mode == Microsoft.Win32.PowerModes.Resume) T.Spawn(() => { System.Threading.Thread.Sleep(2000); Engine.Woke(); });
            };
            // unlocking means a copy may be coming: call any member that isn't linked, the network first
            Microsoft.Win32.SystemEvents.SessionSwitch += (s5, a5) =>
            {
                if (a5.Reason == Microsoft.Win32.SessionSwitchReason.SessionUnlock) T.Spawn(() => Engine.Nudge("unlocked"));
            };
        }

        // ---- engine callbacks (any thread) ---------------------------------------------------------------
        public void StateChanged() => dirty = true;

        // December 2026 (PROTOCOL.md section 9b): a copy older than 2 minutes that another machine still holds. The hover
        // has its line and the menu has Get; the clipboard and the paperclip don't change for it.
        string olderSaid; double olderSaidAt;

        /// The hover's line: "Copied 6 min ago on Office PC", for a few seconds after Get what the engine answered, or null.
        public string OlderLine()
        {
            if (olderSaid != null && T.Now() - olderSaidAt < 6) return olderSaid;
            olderSaid = null;
            var o = Engine.OlderOffer();
            return o == null ? null : ClipArt.OlderText(o);
        }

        /// Get was chosen: the engine asks for the copy, away from the window's thread.
        void GetOlder()
        {
            var e = Engine;
            T.Spawn(() =>
            {
                var said = e.GetOlder();
                Post(() => { olderSaid = said; olderSaidAt = T.Now(); dirty = true; });
            });
        }
        public void TransferChanged(Transfer t) => dirty = true;
        public void RemovedFromGroup() => Post(() => Info("This PC was removed from the group."));
        public void Log(D line) => Post(() => AppendLog(line));
        void Post(Action a) { try { ui.BeginInvoke(a); } catch { } }

        public void JoinRequest(D peer, string sas, Action<bool> respond) => Post(() =>
        {
            var r = MessageBox.Show($"{peer.Str("name")} wants to join.\n\nCheck that it shows the same number:\n\n{sas.Substring(0, 3)} {sas.Substring(3)}\n\nApprove?",
                "ClipBridge", MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2, MessageBoxOptions.DefaultDesktopOnly);
            respond(r == DialogResult.Yes);
        });

        // ---- status text shared by the hover panel and the menu ------------------------------------------
        public List<string> Lines()
        {
            var e = Engine; var o = new List<string>();
            var tr = e.ActiveTransfer();
            if (tr != null)
            {
                List<string> who; lock (tr.Peers) who = tr.Peers.Select(p => $"{e.NameOf(p.Key)} by {p.Value.Path}").OrderBy(x => x).ToList();
                o.Add((tr.Direction == "send" ? "Sending to " : "Receiving from ") + string.Join(", ", who));
                o.Add($"{tr.Fraction * 100:0}%  {Art.Human(tr.DoneBytes)} of {Art.Human(tr.TotalBytes)}   {Art.Human(tr.Rate())}/s now, {Art.Human(tr.AvgRate())}/s average");
                var left = tr.SecondsLeft();
                o.Add($"{T.Now() - tr.Started:0} s elapsed" + (left.HasValue ? $", {left.Value:0} s left" : ""));
                o.Add(tr.Describe());
                return o;
            }
            switch (e.Status())
            {
                case "off": o.Add("ClipBridge is off (no group yet)"); break;
                case "paused": o.Add("Paused"); break;
                case "alone": o.Add("On. No other machine is reachable."); break;
                default: o.Add("ClipBridge is on"); break;
            }
            var inv = e.InviteOpen();
            if (inv != null) o.Add($"Invite code: {inv.Code.Substring(0, 4)} {inv.Code.Substring(4)}  ({(int)(inv.Until - T.Now())} s left)");
            var lc = e.Last;
            if (lc != null)
            {
                var who = string.Join(", ", lc.Peers.Select(e.NameOf));
                o.Add($"Last copy: {Art.Ago(lc.At)}, {lc.Direction} {(lc.Direction == "received" ? "from" : "to")} {(who.Length == 0 ? "nobody" : who)}" + (lc.Paths.Count == 0 ? "" : " by " + string.Join(", ", lc.Paths)));
                o.Add(lc.Describe());
                if (lc.Secs > 0) o.Add($"Took {lc.Secs:0.00} s at {Art.Human(lc.Rate)}/s");
            }
            else o.Add("No copies yet");
            foreach (var m in e.Members()) { var r = e.Route(m.Str("id")); o.Add($"{m.Str("name")}: {(r == null ? "Not reachable" : char.ToUpper(r[0]) + r.Substring(1))}"); }
            if (e.RouteMode != "auto") o.Add("Sending by " + (e.RouteMode == "bluetooth" ? "Bluetooth" : "network") + " only");
            if (e.ReachableEnabled) o.Add("Reachable from other networks: " + e.ReachText);
            if (ble.Note != "on") o.Add("Bluetooth: " + ble.Note);
            if (e.WatchOnly) o.Add("Watch only: logging, sending nothing");
            return o;
        }

        // ---- tray icon and hover panel -------------------------------------------------------------------
        Transfer Shown()
        {
            var t = Engine.ActiveTransfer();
            if (t != null) return T.Now() - t.Started > 0.3 ? t : null;
            return Engine.RecentTransfers().Where(x => x.Finished.HasValue && T.Now() - x.Finished.Value < 1.0 && x.Finished.Value - x.Started > 0.3)
                .OrderByDescending(x => x.Finished.Value).FirstOrDefault();
        }

        void Tick()
        {
            var active = Engine.ActiveTransfer();
            bool hovering = T.Now() - lastHover < 1.5;
            if (clip.HoldsRemote != lastGlow) { lastGlow = !lastGlow; dirty = true; }
            if (active == null && !dirty && !hovering && !hover.Visible) return;
            dirty = false;
            var st = Engine.Status(); int level = (int)Engine.Store.Int("display_level");
            icon.Visible = level >= 2 || Engine.Group == null;
            var show = level >= 2 ? Shown() : null;
            var state = st == "off" ? "alone" : st;
            var left = show != null && show.State == "active" ? show.SecondsLeft() : null;
            bool glow = clip.HoldsRemote;
            // December 2026: the "!" when the last copy didn't go across; a running transfer fills the clip (over about
            // 25 pixels: the icon is made again only when that has moved by one, and this runs 10 times a second)
            var nd = Engine.NotDelivered();
            var fill = show != null && show.State == "active" ? show.Fraction : (double?)null;
            string key = state + "|" + glow + "|" + (nd != null) + "|" + (fill == null ? "" : $"{(int)(fill.Value * 25)}{show.Direction}");
            if (key != lastIconKey)
            {
                lastIconKey = key;
                using (var bmp = Art.Paperclip(32, state, fill, show?.Direction ?? "send", false, Color.White, glow, nd != null))
                {
                    var h = bmp.GetHicon();
                    icon.Icon = Icon.FromHandle(h);
                    if (lastHicon != IntPtr.Zero) DestroyIcon(lastHicon);
                    lastHicon = h;
                }
            }
            var tip = show != null && show.State == "active"
                ? $"ClipBridge: {(show.Direction == "send" ? "sending" : "receiving")} {show.Fraction * 100:0}%" + (level >= 3 && left.HasValue ? $", {left.Value:0} s left" : "")
                : "ClipBridge: " + st;
            if (nd != null && st != "paused") tip = ClipArt.NotDeliveredText(nd);      // why, first (the panel has all of it)
            else if (!(show != null && show.State == "active"))
            {
                var older = Engine.OlderOffer();            // December 2026: an older copy another machine still holds
                if (older != null) tip += "\n" + ClipArt.OlderText(older);
            }
            icon.Text = tip.Length > 63 ? tip.Substring(0, 63) : tip;
            bool want = hovering || hover.Pinned || (level >= 4 && active != null && T.Now() - active.Started > 0.3);
            if (want && !(icon.ContextMenuStrip?.Visible ?? false))
            {
                // 0.4.21: pinned like BoostBar's hover panels: centred on the paperclip, its bottom edge held still
                if (!hover.Visible || hoverAnchor == null) hoverAnchor = TrayAnchor();
                var a = hoverAnchor.Value;
                var area = Screen.FromPoint(new Point(a.X, a.Y)).WorkingArea;
                hover.Place(a.X, Math.Min(a.Y - 8, area.Bottom - 8), area);
                if (!hover.Visible) hover.Show();
                hover.Invalidate();
            }
            else if (hover.Visible) { hover.Hide(); hoverAnchor = null; hover.ForgetMissed(); }
            var inv = Engine.InviteOpen();
            if (inv != null) Note($"Invite code\n\n{inv.Code.Substring(0, 4)} {inv.Code.Substring(4)}\n\n{(int)(inv.Until - T.Now())} s left. Type it on the other machine.", "invite");
            else if (noteKey == "invite") CloseNote();
        }

        // ---- menu ----------------------------------------------------------------------------------------
        void BuildMenu()
        {
            hover.Hide(); lastHover = 0; hover.ForgetMissed();
            var m = icon.ContextMenuStrip; m.Items.Clear();
            ToolStripMenuItem Add(ToolStripItemCollection c, string title, Action a, bool on = false)
            {
                var it = new ToolStripMenuItem(title) { Checked = on, Enabled = a != null };
                if (a != null) it.Click += (s, x) => a();
                c.Add(it);
                return it;
            }
            // 0.4.21: four things here; every setting is in the Settings window (a tab of its own in BoostBar)
            // December 2026: why the last copy didn't go across, first; read here, the "!" in the tray goes
            var nd = Engine.NotDelivered();
            if (nd != null) { Add(m.Items, ClipArt.NotDeliveredText(nd), null); Engine.NotDeliveredSeen(); }
            foreach (var l in Lines().Take(3)) Add(m.Items, l, null);
            // December 2026: a copy older than 2 minutes that another machine still holds can be fetched here
            var older = Engine.OlderOffer();
            if (older != null) Add(m.Items, ClipArt.OlderGetText(older), GetOlder);
            m.Items.Add(new ToolStripSeparator());
            Add(m.Items, "Pause ClipBridge", () => { Engine.Store.Set("paused", !Engine.Store.Bool("paused")); dirty = true; }, Engine.Store.Bool("paused"));
            Add(m.Items, "Add a machine...", PairByHolding);
            Add(m.Items, "ClipBridge settings...", OpenSettings);
            m.Items.Add(new ToolStripSeparator());
            var nv = Updates.Newer;
            if (nv != null) Add(m.Items, "ClipBridge " + nv + " is available...", () => ClipBridge.Updates.OpenDownload(nv));
            Add(m.Items, "About ClipBridge", About.Open);
            Add(m.Items, "Check for updates...", Updates.Ask);
            Add(m.Items, "Quit ClipBridge", () => { icon.Visible = false; Application.Exit(); });
        }

        SpeedForm speedForm;
        public void SpeedTest()
        {
            if (speedForm == null || speedForm.IsDisposed) speedForm = new SpeedForm(Engine);
            speedForm.ShowNow();
        }

        HoldForm holdForm;
        SettingsForm settingsForm;

        /// 0.4.21: every setting, in cards (the same cards make ClipBridge's tab in BoostBar's Settings).
        public void OpenSettings()
        {
            if (settingsForm == null || settingsForm.IsDisposed) settingsForm = new SettingsForm(this);
            settingsForm.Show(); settingsForm.Activate();
        }

        public void RemoveMember(string id) { if (Confirm($"Remove {Engine.NameOf(id)} from the group?\n\nIt will be refused by every other machine from now on.")) T.Spawn(() => Engine.RemoveMember(id)); }
        public void LeaveGroup() { if (Confirm("Leave the group? This PC stops sharing its clipboard.")) T.Spawn(Engine.LeaveGroup); }
        public void Refresh() => dirty = true;
        public string BleNote => ble?.Note ?? "";
        public static string[] LevelNames => Levels;
        /// The person is looking at the hover panel (not one a transfer opened by itself).
        public bool Looking => T.Now() - lastHover < 1.5 || hover.Pinned;

        /// 0.4.21: the pairing screen for pairing by holding keys.
        public void PairByHolding()
        {
            if (holdForm == null || holdForm.IsDisposed) holdForm = new HoldForm(Engine, () => dirty = true, AddMachine, JoinGroup);
            holdForm.Show(); holdForm.Activate();
        }

        public void AddMachine()
        {
            // The Windows beta asks for a plain confirmation here; Windows Hello comes with BoostBar integration.
            if (Confirm("Add a machine to your ClipBridge group?\n\nA code will be shown for two minutes.")) { Engine.StartInvite(); dirty = true; }
        }

        public void JoinGroup()
        {
            using (var f = new Form { Text = "Join a group", FormBorderStyle = FormBorderStyle.FixedDialog, StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(340, 150), MaximizeBox = false, MinimizeBox = false, TopMost = true })
            {
                var l = new Label { Text = "On a machine already in the group choose Add a machine, then type its code here.", Left = 12, Top = 10, Width = 316, Height = 34 };
                var code = new TextBox { Left = 12, Top = 50, Width = 316 };
                var ip = new TextBox { Left = 12, Top = 80, Width = 316 };
                var ok = new Button { Text = "Join", Left = 172, Top = 112, Width = 75, DialogResult = DialogResult.OK };
                var no = new Button { Text = "Cancel", Left = 253, Top = 112, Width = 75, DialogResult = DialogResult.Cancel };
                f.Controls.AddRange(new Control[] { l, code, ip, ok, no }); f.AcceptButton = ok; f.CancelButton = no;
                f.Shown += (s, a) => { SetCue(code, "Invite code"); SetCue(ip, "Optional: that machine's IP address"); };
                if (f.ShowDialog() != DialogResult.OK || C.NormalizeCode(code.Text).Length != 8) return;
                string c = code.Text, addr = ip.Text.Trim();
                Note("Looking for the other machine...", "join");
                T.Spawn(() =>
                {
                    Action<string, D> onSas = (sas, peer) => Post(() => Note($"Joining {peer.Str("name")}\n\n{sas.Substring(0, 3)} {sas.Substring(3)}\n\nCheck this number on that machine, then press Approve there.", "join"));
                    string res;
                    if (addr.Length > 0) { var p = lan.FindInvite(C.InviteKey(c), 5, addr); res = p == null ? "not found" : Engine.JoinWithPipe(p, C.InviteKey(c), onSas) ? "ok" : "failed"; }
                    else res = Engine.Join(c, onSas);
                    Post(() =>
                    {
                        CloseNote();
                        Info(res == "ok" ? "Joined." : res == "failed" ? "Joining did not complete: it was declined, timed out, or the numbers did not match."
                            : "No machine with that code was found. If both machines are on the same network, this network may block machines from talking to each other. Try Bluetooth range or a phone hotspot.");
                    });
                });
            }
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, string l);
        static void SetCue(TextBox t, string cue) => SendMessage(t.Handle, 0x1501, (IntPtr)1, cue);

        // ---- small windows -------------------------------------------------------------------------------
        void Note(string text, string key)
        {
            if (note == null)
            {
                note = new Form { Text = "ClipBridge", FormBorderStyle = FormBorderStyle.FixedToolWindow, StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(380, 170), TopMost = true, ShowInTaskbar = false };
                noteLabel = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Segoe UI", 12f) };
                note.Controls.Add(noteLabel);
                note.FormClosing += (s, a) => { a.Cancel = true; note.Hide(); if (noteKey == "invite") Engine.CancelInvite(); noteKey = ""; };
            }
            noteKey = key;
            if (noteLabel.Text != text) noteLabel.Text = text;
            if (!note.Visible) note.Show();
        }

        void CloseNote() { noteKey = ""; note?.Hide(); }
        void Info(string text) => MessageBox.Show(text, "ClipBridge", MessageBoxButtons.OK, MessageBoxIcon.Information, MessageBoxDefaultButton.Button1, MessageBoxOptions.DefaultDesktopOnly);
        bool Confirm(string text) => MessageBox.Show(text, "ClipBridge", MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button1, MessageBoxOptions.DefaultDesktopOnly) == DialogResult.OK;

        public static string Format(D line)
        {
            var keys = new[] { "what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "read_ms", "secs", "rate", "to", "note", "content" };
            var t = line.Str("time");
            return (t.Length > 12 ? t.Substring(t.Length - 12) : t) + "  " + string.Join("  ", keys.Where(line.ContainsKey).Select(k => $"{k}={line[k]}"));
        }

        void AppendLog(D line)
        {
            if (logBox == null || logBox.IsDisposed) return;
            logBox.AppendText(Format(line) + "\r\n");
        }

        public void ShowLog()
        {
            if (logForm == null || logForm.IsDisposed)
            {
                logForm = new Form { Text = "ClipBridge Log", ClientSize = new Size(980, 480), StartPosition = FormStartPosition.CenterScreen };
                logBox = new TextBox { Multiline = true, ReadOnly = true, Dock = DockStyle.Fill, ScrollBars = ScrollBars.Both, WordWrap = false, Font = new Font("Consolas", 9f), BackColor = Color.White };
                logForm.Controls.Add(logBox);
                var sb = new StringBuilder();
                var all = Engine.LogSnapshot();
                foreach (var l in all.Skip(Math.Max(0, all.Count - 500))) sb.Append(Format(l)).Append("\r\n");
                logBox.Text = sb.ToString();
            }
            logForm.Show(); logForm.Activate();
        }

        public void ExportLog()
        {
            using (var d = new SaveFileDialog { FileName = $"clipbridge-log-{Engine.Me.Str("name").Replace(' ', '_')}-{DateTime.Now:yyyyMMdd-HHmmss}.jsonl", Filter = "Log (*.jsonl)|*.jsonl" })
                if (d.ShowDialog() == DialogResult.OK) File.WriteAllText(d.FileName, string.Join("\n", Engine.LogSnapshot().Select(J.Write)) + "\n");
        }
    }

    /// Live speed test: choose a machine, test the network or Bluetooth link, watch it run.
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
            Add(new Label { Text = "Open Add a machine on both machines and put them side by side." }, "Segoe UI Semibold", 19, 6);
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
}

namespace ClipBridge
{
    /// 0.4.21: ClipBridge's settings, in titled cards: everyday ones first, troubleshooting last. The same cards
    /// become ClipBridge's own tab in BoostBar's Settings window.
    sealed class SettingsForm : Form
    {
        readonly Shell shell;
        Engine E => shell.Engine;
        readonly FlowLayoutPanel page = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true, Padding = new Padding(16, 12, 16, 16) };
        readonly Label status = new Label { AutoSize = true, MaximumSize = new Size(440, 0) };
        readonly FlowLayoutPanel machines = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true };
        readonly Timer timer = new Timer { Interval = 1000 };
        string memberKey = "";

        public SettingsForm(Shell shell)
        {
            this.shell = shell;
            Text = "ClipBridge settings"; StartPosition = FormStartPosition.CenterScreen; AutoScaleMode = AutoScaleMode.Dpi;
            ClientSize = new Size(520, 640); Font = new Font("Segoe UI", 9.5f); BackColor = SystemColors.Window; MinimizeBox = false;
            Controls.Add(page);
            Card("ClipBridge " + About.Version,
                Note("Free. If you like it, buy Mac an energy drink to keep the boost coming."),
                Row(Btn("About ClipBridge", About.Open), Btn("Check for updates...", shell.Updates.Ask)));
            Card("Status", status,
                Check("Pause ClipBridge", E.Store.Bool("paused"), on => { E.Store.Set("paused", on); shell.Refresh(); }),
                Row(Btn("Add a machine...", shell.PairByHolding), Btn("Speed test...", shell.SpeedTest)));
            Card("Machines", machines);
            Card("Copying",
                Check("Send formatting with text", !E.PlainOnly, on => E.Store.Set("plain_only", !on)),
                Pick("Keep copies for", new[] { Tuple.Create<string, object>("2 minutes (like Apple's own sync)", 120), Tuple.Create<string, object>("5 minutes", 300), Tuple.Create<string, object>("15 minutes", 900) },
                     v => (int)v == (int)E.KeepSeconds, v => E.Store.Set("keep_time", (int)v)),
                Pick("Notice", new[] { Tuple.Create<string, object>("Every copy and paste", "every"), Tuple.Create<string, object>("Only transfers over 1 second", "slow"), Tuple.Create<string, object>("Off", "off") },
                     v => (string)v == E.PasteNotice, v => E.Store.Set("paste_notice", (string)v)),
                Note("A copy from another machine turns the paperclip green while it's ready to paste, and for 2 minutes the paperclip's panel shows it."));
            Card("Big files",
                Check("No size limit for files sent when pasted", E.UnlimitedFiles, on => E.Store.Set("unlimited_files", on)),
                Note("Small copies travel as soon as you copy: text, a picture up to 32 MB, files up to 8 MB. Bigger pictures and files wait on this PC until you paste them elsewhere."));
            Card("Connection",
                Pick("Send by", new[] { Tuple.Create<string, object>("Fastest connection", "auto"), Tuple.Create<string, object>("Network only", "network"), Tuple.Create<string, object>("Bluetooth only", "bluetooth") },
                     v => (string)v == E.RouteMode, v => { E.Store.Set("route_mode", (string)v); shell.Refresh(); }),
                Check("Reachable from other networks", E.ReachableEnabled, on => { E.SetReachable(on); shell.Refresh(); }));
            Card("Tray",
                Pick("Show in the tray", Shell.LevelNames.Select((n, i) => Tuple.Create<string, object>(n, i + 1)).ToArray(),
                     v => (int)v == Math.Max(1, (int)E.Store.Int("display_level")), v => { E.Store.Set("display_level", (int)v); shell.Refresh(); }));
            Card("Troubleshooting",
                Row(Btn("Show log...", shell.ShowLog), Btn("Export log...", shell.ExportLog)),
                Check("Show content in the log", E.ShowContent, on => E.ShowContent = on),
                Check("Watch only (log copies, send nothing)", E.WatchOnly, on => { E.WatchOnly = on; shell.Refresh(); }),
                Check("Bluetooth trace for 5 minutes", E.Tracing, on => { E.TraceToggle(); shell.Refresh(); }));
            timer.Tick += (s, a) => Tick(); timer.Start(); Tick();
            FormClosed += (s, a) => timer.Stop();
        }

        void Card(string title, params Control[] items)
        {
            var head = new Label { Text = title, AutoSize = true, Font = new Font("Segoe UI Semibold", 10.5f), Margin = new Padding(0, 10, 0, 4) };
            var inner = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true, Padding = new Padding(10, 8, 10, 8),
                                              Width = 470, MinimumSize = new Size(470, 0), BackColor = Color.FromArgb(248, 248, 250), BorderStyle = BorderStyle.FixedSingle };
            inner.Controls.AddRange(items);
            page.Controls.Add(head); page.Controls.Add(inner);
        }

        static Control Note(string text) => new Label { Text = text, AutoSize = true, MaximumSize = new Size(440, 0), ForeColor = SystemColors.GrayText, Margin = new Padding(3, 4, 3, 2) };

        static CheckBox Check(string text, bool on, Action<bool> set)
        {
            var c = new CheckBox { Text = text, Checked = on, AutoSize = true };
            c.CheckedChanged += (s, a) => set(c.Checked);
            return c;
        }

        static Button Btn(string text, Action a)
        {
            var b = new Button { Text = text, AutoSize = true, MinimumSize = new Size(120, 28) };
            b.Click += (s, x) => a();
            return b;
        }

        static Control Row(params Control[] cs)
        {
            var r = new FlowLayoutPanel { FlowDirection = FlowDirection.LeftToRight, WrapContents = false, AutoSize = true, Margin = new Padding(0, 4, 0, 2) };
            r.Controls.AddRange(cs);
            return r;
        }

        static Control Pick(string label, Tuple<string, object>[] items, Func<object, bool> selected, Action<object> set)
        {
            var l = new Label { Text = label, AutoSize = true, Margin = new Padding(3, 7, 8, 3) };
            var c = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 240 };
            foreach (var it in items) c.Items.Add(it.Item1);
            for (int i = 0; i < items.Length; i++) if (selected(items[i].Item2)) c.SelectedIndex = i;
            c.SelectedIndexChanged += (s, a) => { if (c.SelectedIndex >= 0) set(items[c.SelectedIndex].Item2); };
            return Row(l, c);
        }

        /// The live parts: the status text and the machines list.
        void Tick()
        {
            var e = E; var lines = new List<string>(); var links = e.LinkKinds();
            switch (e.Status())
            {
                case "off": lines.Add("Off: no machines yet. Choose Add a machine to pair one."); break;
                case "paused": lines.Add("Paused: copies stay on this PC."); break;
                default: lines.Add($"On: {links.Count(l => l.Item3 || l.Item4)} of {links.Count} {(links.Count == 1 ? "machine" : "machines")} linked."); break;
            }
            var lc = e.Last;
            if (lc != null) { var who = string.Join(", ", lc.Peers.Select(e.NameOf)); lines.Add($"Last transfer: {(lc.Direction == "received" ? "from" : "to")} {(who.Length == 0 ? "nobody" : who)}, {Art.Ago(lc.At)}."); }
            lines.Add($"Reachable from other networks: {e.ReachText}. Bluetooth: {shell.BleNote}.");
            status.Text = string.Join("\n", lines);
            var key = string.Join(",", links.Select(l => $"{l.Item1}|{l.Item2}|{l.Item3}|{l.Item4}")) + "|" + (e.Group != null);
            if (key == memberKey) return;
            memberKey = key;
            machines.SuspendLayout();
            machines.Controls.Clear();
            if (links.Count == 0) machines.Controls.Add(Note(e.Group == null ? "No machines yet. Choose Add a machine above." : "No other machines in the group yet."));
            foreach (var l in links)
            {
                var how = !(l.Item3 || l.Item4) ? "not linked" : "linked by " + string.Join(" and ", new[] { l.Item4 ? "network" : null, l.Item3 ? "Bluetooth" : null }.Where(x => x != null));
                var lab = new Label { Text = $"{l.Item2}: {how}", AutoSize = false, Width = 320, Height = 22, TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true };
                var id = l.Item1;
                machines.Controls.Add(Row(lab, Btn("Remove...", () => shell.RemoveMember(id))));
            }
            if (e.Group != null) machines.Controls.Add(Btn("Leave group...", shell.LeaveGroup));
            machines.ResumeLayout();
        }
    }
}
