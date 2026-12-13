// 0.4.15: what copies of files, folders and formatted text look like on the wire, and the pieces that read and
// write them on disk. See PROTOCOL.md sections 9 to 11.
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    sealed class FileEntry { public string Name; public byte[] Data; public long Mtime; }        // a file held in memory
    sealed class ManifestFile { public string Name; public long Size, Mtime; }                 // a file named in a manifest
    sealed class DiskFile { public string Name, Path; public long Size, Mtime; }               // a copied file on this disk
    sealed class Manifest { public List<ManifestFile> Files = new List<ManifestFile>(); public List<string> Dirs = new List<string>(); }
    sealed class RichText { public string Text; public byte[] Html, Rtf; }
    sealed class Walk { public List<DiskFile> Files = new List<DiskFile>(); public List<string> Dirs = new List<string>(); public string Note; }

    static class FileBundle
    {
        static readonly string[] Reserved = { "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9" };

        /// One part of a received path. 0.4.16: kept exactly as sent; only what could step outside the folder ("",
        /// ".", "..") and the NUL character are replaced. A name Windows refuses goes into a .zip (see Placer).
        public static string SafeComponent(string c)
        {
            var n = (c ?? "").Replace('\0', '_');
            return n.Length == 0 || n == "." || n == ".." ? "_" : n;
        }

        /// Whether Windows (and Explorer) can hold this as one part of a path.
        public static bool WindowsName(string n)
        {
            if (string.IsNullOrEmpty(n) || n.Length > 255 || n.EndsWith(".") || n.EndsWith(" ")) return false;
            foreach (var ch in n) if ("<>:\"/\\|?*".IndexOf(ch) >= 0 || ch < 32) return false;
            return !Reserved.Contains(n.Split('.')[0].TrimEnd(' ').ToUpperInvariant());
        }

        /// A name for the .zip that stands in for `name`: valid on all three systems, the original otherwise kept,
        /// shortened only when it is very long.
        public static string ZipName(string name)
        {
            var sb = new StringBuilder();
            foreach (var ch in name ?? "") sb.Append("<>:\"/\\|?*".IndexOf(ch) >= 0 || ch < 32 ? '_' : ch);
            var n = sb.ToString().TrimEnd('.', ' ');
            if (n.Length == 0) n = "_";
            if (Reserved.Contains(n.Split('.')[0].ToUpperInvariant())) n = "_" + n;
            if (Encoding.UTF8.GetByteCount(n) > 240)
            {
                var o = new StringBuilder(); int size = 0;
                var e = System.Globalization.StringInfo.GetTextElementEnumerator(n);
                while (e.MoveNext())                     // whole characters only, then a sign that it was shortened
                {
                    var t = (string)e.Current; int b = Encoding.UTF8.GetByteCount(t);
                    if (size + b > 237) break;
                    o.Append(t); size += b;
                }
                n = o + "\u2026";
            }
            return n + ".zip";
        }

        /// A path that works however long it is: Windows' long form, \\?\.
        public static string Long(string p)
        {
            if (string.IsNullOrEmpty(p) || p.StartsWith(@"\\?\")) return p;
            var full = System.IO.Path.GetFullPath(p);
            return full.StartsWith(@"\\") ? @"\\?\UNC\" + full.Substring(2) : @"\\?\" + full;
        }

        /// A path without the long form, for showing and for the clipboard.
        public static string Short(string p) =>
            p == null ? null : p.StartsWith(@"\\?\UNC\") ? @"\\" + p.Substring(8) : p.StartsWith(@"\\?\") ? p.Substring(4) : p;

        /// SHA-256 of the first n bytes of a file, or null if it is shorter.
        public static string PrefixSha(string path, long n)
        {
            try
            {
                using (var sha = SHA256.Create())
                using (var f = new FileStream(Long(path), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
                {
                    var buf = new byte[1 << 20]; long left = n;
                    while (left > 0)
                    {
                        int k = f.Read(buf, 0, (int)Math.Min(buf.Length, left));
                        if (k <= 0) return null;
                        sha.TransformBlock(buf, 0, k, null, 0);
                        left -= k;
                    }
                    sha.TransformFinalBlock(new byte[0], 0, 0);
                    return C.Hex(sha.Hash);
                }
            }
            catch { return null; }
        }

        /// A received relative path ("folder/sub/a.txt") with every part made safe; null if nothing is left.
        public static string SafeRelPath(string s)
        {
            var parts = (s ?? "").Replace('\\', '/').Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            return parts.Length == 0 ? null : string.Join("/", parts.Select(SafeComponent));
        }

        public static byte[] MakeManifest(IEnumerable<ManifestFile> files, IEnumerable<string> dirs)
        {
            return J.Bytes(new D
            {
                ["files"] = files.Select(f => (object)new D { ["name"] = f.Name, ["size"] = f.Size, ["mtime"] = f.Mtime }).ToList(),
                ["dirs"] = dirs.Cast<object>().ToList(),
            });
        }

        /// The files and folders a manifest names, made safe; null for a manifest that names the same place twice, puts
        /// a file inside a file, or can't be read.
        public static Manifest ParseManifest(byte[] b, int at, int len)
        {
            try
            {
                var m = J.Parse(Encoding.UTF8.GetString(b, at, len));
                var o = new Manifest();
                var seen = new HashSet<string>(StringComparer.Ordinal);
                if (m.TryGetValue("dirs", out var dv) && dv is IEnumerable de && !(dv is string))
                    foreach (var x in de)
                    {
                        var p = SafeRelPath(x as string);
                        if (p != null && seen.Add(p)) o.Dirs.Add(p);
                    }
                var dset = new HashSet<string>(seen);
                var list = m.List("files");
                if (list == null) return null;
                foreach (var e in list)
                {
                    var p = SafeRelPath(e.Str("name"));
                    if (p == null || !e.ContainsKey("size")) return null;
                    long size = e.Int("size");
                    if (size < 0 || !seen.Add(p)) return null;
                    o.Files.Add(new ManifestFile { Name = p, Size = size, Mtime = e.Int("mtime") });
                }
                foreach (var f in o.Files)                       // a file can't sit inside another file
                {
                    var parts = f.Name.Split('/');
                    for (int k = 1; k < parts.Length; k++)
                    {
                        var pre = string.Join("/", parts.Take(k));
                        if (seen.Contains(pre) && !dset.Contains(pre)) return null;
                    }
                }
                return o.Files.Count == 0 && o.Dirs.Count == 0 ? null : o;
            }
            catch { return null; }
        }

        public static Manifest ParseManifest(byte[] b) => b == null ? null : ParseManifest(b, 0, b.Length);

        /// The names at the top of a manifest, in order: what goes on the clipboard.
        public static List<string> TopLevel(Manifest m)
        {
            var o = new List<string>();
            foreach (var n in m.Dirs.Concat(m.Files.Select(f => f.Name)))
            {
                var t = n.Split('/')[0];
                if (t.Length > 0 && !o.Contains(t)) o.Add(t);
            }
            return o;
        }

        static void Head(Stream o, string magic, byte[] man)
        {
            o.Write(Encoding.ASCII.GetBytes(magic), 0, 4);
            o.WriteByte((byte)(man.Length >> 24)); o.WriteByte((byte)(man.Length >> 16)); o.WriteByte((byte)(man.Length >> 8)); o.WriteByte((byte)man.Length);
            o.Write(man, 0, man.Length);
        }

        /// The manifest length of a bundle that begins with `magic`, or -1.
        static int HeadLen(byte[] b, string magic)
        {
            if (b == null || b.Length < 8 || Encoding.ASCII.GetString(b, 0, 4) != magic) return -1;
            long n = (long)b[4] << 24 | (long)b[5] << 16 | (long)b[6] << 8 | b[7];
            return n <= 0 || 8 + n > b.Length ? -1 : (int)n;
        }

        /// Copied files as one bundle: "CBF1", a 4-byte big-endian manifest length, the manifest, then each file's bytes.
        public static byte[] PackFiles(List<FileEntry> files, List<string> dirs)
        {
            var man = MakeManifest(files.Select(f => new ManifestFile { Name = f.Name, Size = f.Data.Length, Mtime = f.Mtime }), dirs ?? new List<string>());
            var o = new MemoryStream();
            Head(o, "CBF1", man);
            foreach (var f in files) o.Write(f.Data, 0, f.Data.Length);
            return o.ToArray();
        }

        public static bool UnpackBundle(byte[] b, out List<FileEntry> files, out List<string> dirs)
        {
            files = null; dirs = null;
            int n = HeadLen(b, "CBF1");
            if (n < 0) return false;
            var man = ParseManifest(b, 8, n);
            if (man == null) return false;
            long at = 8 + n; var o = new List<FileEntry>();
            foreach (var f in man.Files)
            {
                if (at + f.Size > b.Length) return false;
                var d = new byte[f.Size]; Array.Copy(b, at, d, 0, f.Size); at += f.Size;
                o.Add(new FileEntry { Name = f.Name, Data = d, Mtime = f.Mtime });
            }
            if (at != b.Length) return false;
            files = o; dirs = man.Dirs;
            return true;
        }

        /// Formatted text as one bundle: "CBR1", a 4-byte big-endian manifest length, the manifest {"parts":[{"type","size"}]},
        /// then each part's bytes: text/plain (UTF-8) first, then text/html (UTF-8) and text/rtf when the copy had them.
        public static byte[] PackRich(RichText r)
        {
            var parts = new List<KeyValuePair<string, byte[]>> { new KeyValuePair<string, byte[]>("text/plain", Encoding.UTF8.GetBytes(r.Text ?? "")) };
            if (r.Html != null && r.Html.Length > 0) parts.Add(new KeyValuePair<string, byte[]>("text/html", r.Html));
            if (r.Rtf != null && r.Rtf.Length > 0) parts.Add(new KeyValuePair<string, byte[]>("text/rtf", r.Rtf));
            var man = J.Bytes(new D { ["parts"] = parts.Select(p => (object)new D { ["type"] = p.Key, ["size"] = p.Value.Length }).ToList() });
            var o = new MemoryStream();
            Head(o, "CBR1", man);
            foreach (var p in parts) o.Write(p.Value, 0, p.Value.Length);
            return o.ToArray();
        }

        public static RichText UnpackRich(byte[] b)
        {
            try
            {
                int n = HeadLen(b, "CBR1");
                if (n < 0) return null;
                var parts = J.Parse(Encoding.UTF8.GetString(b, 8, n)).List("parts");
                if (parts == null) return null;
                long at = 8 + n; var got = new Dictionary<string, byte[]>();
                foreach (var e in parts)
                {
                    if (!e.ContainsKey("size")) return null;
                    long size = e.Int("size");
                    if (size < 0 || at + size > b.Length) return null;
                    var t = e.Str("type") ?? "";
                    if (!got.ContainsKey(t)) { var d = new byte[size]; Array.Copy(b, at, d, 0, size); got[t] = d; }
                    at += size;
                }
                if (at != b.Length || !got.ContainsKey("text/plain")) return null;
                return new RichText
                {
                    Text = Encoding.UTF8.GetString(got["text/plain"]),
                    Html = got.TryGetValue("text/html", out var h) ? h : null,
                    Rtf = got.TryGetValue("text/rtf", out var x) ? x : null,
                };
            }
            catch { return null; }
        }

        /// Copied files and folders as a flat list with relative names. Links and anything unreadable are left out.
        public static Walk WalkPaths(IEnumerable<string> paths)
        {
            var w = new Walk(); var tops = new HashSet<string>(); int skipped = 0;
            Action<string, string> add = (rel, p) =>
            {
                try { var fi = new FileInfo(Long(p)); w.Files.Add(new DiskFile { Name = rel, Path = Long(p), Size = fi.Length, Mtime = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() }); }
                catch { skipped++; }
            };
            Action<string, string> dir = null;
            dir = (rel, p) =>
            {
                w.Dirs.Add(rel);
                string[] entries;
                try { entries = Directory.GetFileSystemEntries(Long(p)); } catch { skipped++; return; }
                Array.Sort(entries, StringComparer.OrdinalIgnoreCase);
                foreach (var x in entries)
                {
                    FileAttributes a;
                    try { a = File.GetAttributes(x); } catch { skipped++; continue; }
                    var name = System.IO.Path.GetFileName(x);
                    if ((a & FileAttributes.ReparsePoint) != 0) { skipped++; continue; }
                    if ((a & FileAttributes.Directory) != 0) dir(rel + "/" + name, x);
                    else if (name != ".DS_Store") add(rel + "/" + name, x);
                }
            };
            foreach (var p0 in paths)
            {
                var p = p0.TrimEnd('\\', '/');
                var top = System.IO.Path.GetFileName(p);
                FileAttributes a;
                try { a = File.GetAttributes(Long(p)); } catch { skipped++; continue; }
                if (string.IsNullOrEmpty(top) || (a & FileAttributes.ReparsePoint) != 0 || !tops.Add(top.ToLowerInvariant())) { skipped++; continue; }
                if ((a & FileAttributes.Directory) != 0) dir(top, p); else add(top, p);
            }
            if (skipped > 0) w.Note = $"{skipped} {(skipped == 1 ? "item" : "items")} left out (links or unreadable)";
            return w;
        }
    }

    /// A .zip with no compression (any size, fast), UTF-8 names, and ZIP64 when it needs it.
    sealed class ZipWriter
    {
        readonly FileStream f;
        readonly List<Tuple<byte[], uint, long, ushort, ushort, long, bool>> entries = new List<Tuple<byte[], uint, long, ushort, ushort, long, bool>>();
        static readonly uint[] Table = Enumerable.Range(0, 256).Select(i => { uint c = (uint)i; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1; return c; }).ToArray();

        public ZipWriter(string path) { f = new FileStream(FileBundle.Long(path), FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1 << 16); }

        public static uint Crc(uint start, byte[] b, int n)
        {
            uint c = ~start;
            for (int i = 0; i < n; i++) c = Table[(c ^ b[i]) & 0xff] ^ (c >> 8);
            return ~c;
        }

        static void Dos(long mtimeMs, out ushort tm, out ushort dt)
        {
            var t = (mtimeMs > 0 ? DateTimeOffset.FromUnixTimeMilliseconds(Math.Max(315532800000L, mtimeMs)) : DateTimeOffset.UtcNow).LocalDateTime;
            int y = Math.Min(Math.Max(t.Year, 1980), 2107);
            tm = (ushort)((t.Hour << 11) | (t.Minute << 5) | (t.Second / 2)); dt = (ushort)(((y - 1980) << 9) | (t.Month << 5) | t.Day);
        }

        void W16(BinaryWriter b, int v) => b.Write((ushort)v);
        void W32(BinaryWriter b, long v) => b.Write((uint)v);

        void Entry(string name, uint crc, long size, long mtime, bool dir)
        {
            var n = Encoding.UTF8.GetBytes(name);
            Dos(mtime, out var tm, out var dt);
            long off = f.Position; bool big = size >= 0xFFFFFFFF;
            var b = new BinaryWriter(f, Encoding.UTF8, true);
            W32(b, 0x04034B50); W16(b, big ? 45 : 20); W16(b, 0x0800); W16(b, 0); W16(b, tm); W16(b, dt);
            W32(b, crc); W32(b, big ? 0xFFFFFFFF : size); W32(b, big ? 0xFFFFFFFF : size); W16(b, n.Length); W16(b, big ? 20 : 0);
            b.Write(n);
            if (big) { W16(b, 1); W16(b, 16); b.Write(size); b.Write(size); }
            b.Flush();
            entries.Add(Tuple.Create(n, crc, size, tm, dt, off, dir));
        }

        public void AddDir(string name, long mtime = 0) => Entry(name.EndsWith("/") ? name : name + "/", 0, 0, mtime, true);

        public void AddFile(string name, string src, long mtime = 0)
        {
            uint crc = 0; long size = 0; var buf = new byte[1 << 20];
            using (var r = new FileStream(FileBundle.Long(src), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
            {
                int k;
                while ((k = r.Read(buf, 0, buf.Length)) > 0) { crc = Crc(crc, buf, k); size += k; }
                Entry(name, crc, size, mtime, false);
                r.Position = 0;
                while ((k = r.Read(buf, 0, buf.Length)) > 0) f.Write(buf, 0, k);
            }
        }

        public void Close()
        {
            long cdStart = f.Position;
            var b = new BinaryWriter(f, Encoding.UTF8, true);
            foreach (var e in entries)
            {
                bool bigSize = e.Item3 >= 0xFFFFFFFF, bigOff = e.Item6 >= 0xFFFFFFFF;
                var vals = new List<long>();
                if (bigSize) { vals.Add(e.Item3); vals.Add(e.Item3); }
                if (bigOff) vals.Add(e.Item6);
                W32(b, 0x02014B50); W16(b, 45); W16(b, vals.Count > 0 ? 45 : 20); W16(b, 0x0800); W16(b, 0); W16(b, e.Item4); W16(b, e.Item5);
                W32(b, e.Item2); W32(b, bigSize ? 0xFFFFFFFF : e.Item3); W32(b, bigSize ? 0xFFFFFFFF : e.Item3);
                W16(b, e.Item1.Length); W16(b, vals.Count > 0 ? 4 + 8 * vals.Count : 0); W16(b, 0); W16(b, 0); W16(b, 0);
                W32(b, e.Item7 ? 0x10 : 0); W32(b, bigOff ? 0xFFFFFFFF : e.Item6);
                b.Write(e.Item1);
                if (vals.Count > 0) { W16(b, 1); W16(b, 8 * vals.Count); foreach (var v in vals) b.Write(v); }
            }
            b.Flush();
            long cdEnd = f.Position, count = entries.Count, cdSize = cdEnd - cdStart;
            if (count >= 0xFFFF || cdStart >= 0xFFFFFFFF || cdSize >= 0xFFFFFFFF)
            {
                W32(b, 0x06064B50); b.Write(44L); W16(b, 45); W16(b, 45); W32(b, 0); W32(b, 0); b.Write(count); b.Write(count); b.Write(cdSize); b.Write(cdStart);
                W32(b, 0x07064B50); W32(b, 0); b.Write(cdEnd); W32(b, 1);
                W32(b, 0x06054B50); W16(b, 0); W16(b, 0); W16(b, 0xFFFF); W16(b, 0xFFFF); W32(b, 0xFFFFFFFF); W32(b, 0xFFFFFFFF); W16(b, 0);
            }
            else
            {
                W32(b, 0x06054B50); W16(b, 0); W16(b, 0); W16(b, (int)count); W16(b, (int)count); W32(b, cdSize); W32(b, cdStart); W16(b, 0);
            }
            b.Flush();
            f.Dispose();
        }
    }

    /// Puts received folders and files into `dest` under their exact names. Anything Windows refuses (a name it can't
    /// hold, or two names it treats as the same) goes into a .zip in the same place instead, with the exact name
    /// inside. Files arrive as finished temporary files and are moved into place. Paths of any length work.
    sealed class Placer
    {
        public const string StagingName = ".cb-staging";
        public readonly string Dest;
        public readonly HashSet<string> Created = new HashSet<string>(StringComparer.Ordinal);
        readonly Dictionary<string, Tuple<ZipWriter, string>> roots = new Dictionary<string, Tuple<ZipWriter, string>>();
        public readonly List<Tuple<string, string>> Zipped = new List<Tuple<string, string>>();
        public readonly List<string> Tops = new List<string>();

        public Placer(string dest) { Dest = dest; Directory.CreateDirectory(FileBundle.Long(System.IO.Path.Combine(dest, StagingName))); }

        public string Staging(int i) => FileBundle.Long(System.IO.Path.Combine(Dest, StagingName, i + ".part"));
        string Abs(string rel) => FileBundle.Long(System.IO.Path.Combine(new[] { Dest }.Concat(rel.Split('/')).ToArray()));
        static string Parent(string rel) { int k = rel.LastIndexOf('/'); return k < 0 ? "" : rel.Substring(0, k); }
        static string Name(string rel) { int k = rel.LastIndexOf('/'); return k < 0 ? rel : rel.Substring(k + 1); }
        static bool Exists(string p) => File.Exists(p) || Directory.Exists(p);
        void Top(string p) { p = FileBundle.Short(p); if (!Tops.Contains(p)) Tops.Add(p); }

        string RootOf(string rel)
        {
            var parts = rel.Split('/');
            for (int k = parts.Length - 1; k >= 1; k--) { var r = string.Join("/", parts.Take(k)); if (roots.ContainsKey(r)) return r; }
            return null;
        }

        static string Arc(string root, string rel) { var b = Parent(root); return b.Length == 0 ? rel : rel.Substring(b.Length + 1); }

        string FreeZip(string parent, string name)
        {
            var folder = parent.Length == 0 ? FileBundle.Long(Dest) : Abs(parent);
            var z = FileBundle.ZipName(name); var stem = z.Substring(0, z.Length - 4);
            var p = System.IO.Path.Combine(folder, z);
            for (int n = 2; Exists(p); n++) p = System.IO.Path.Combine(folder, $"{stem} ({n}).zip");
            return p;
        }

        void MakeRoot(string rel)
        {
            var parent = Parent(rel); var name = Name(rel);
            var zp = FreeZip(parent, name); ZipWriter zw;
            try { zw = new ZipWriter(zp); }
            catch
            {
                zp = System.IO.Path.Combine(parent.Length == 0 ? FileBundle.Long(Dest) : Abs(parent), $"clipbridge-{Zipped.Count + 1}.zip");
                try { zw = new ZipWriter(zp); } catch { return; }
            }
            try { zw.AddDir(name); } catch { }
            roots[rel] = Tuple.Create(zw, zp);
            Zipped.Add(Tuple.Create(rel, FileBundle.Short(zp)));
            if (parent.Length == 0) Top(zp);
        }

        /// Makes a folder under its exact name (and its parents); false if Windows refused it.
        bool EnsureDir(string rel)
        {
            if (rel.Length == 0 || Created.Contains(rel)) return true;
            if (!EnsureDir(Parent(rel))) return false;
            var p = Abs(rel);
            try
            {
                if (!FileBundle.WindowsName(Name(rel)) || Exists(p)) throw new IOException("refused");
                Directory.CreateDirectory(p);
                Created.Add(rel);
                if (rel.IndexOf('/') < 0) Top(p);
                return true;
            }
            catch { MakeRoot(rel); return false; }
        }

        public void AddDir(string rel, long mtime = 0)
        {
            if (RootOf(rel + "/x") == null) EnsureDir(rel);
            var root = RootOf(rel + "/x");
            if (root != null && root != rel) try { roots[root].Item1.AddDir(Arc(root, rel), mtime); } catch { }
        }

        /// Moves a finished temporary file into place. Returns the zip it went into, or null.
        public string AddFile(string rel, string temp, long mtime)
        {
            var parent = Parent(rel); var name = Name(rel);
            if (parent.Length > 0 && RootOf(rel) == null) EnsureDir(parent);
            var root = RootOf(rel);
            if (root != null)
            {
                roots[root].Item1.AddFile(Arc(root, rel), temp, mtime);
                File.Delete(temp);
                return FileBundle.Short(roots[root].Item2);
            }
            var p = Abs(rel);
            try
            {
                if (!FileBundle.WindowsName(name) || Exists(p)) throw new IOException("refused");
                if (mtime > 0) File.SetLastWriteTimeUtc(temp, DateTimeOffset.FromUnixTimeMilliseconds(mtime).UtcDateTime);
                File.Move(temp, p);
                Created.Add(rel);
                if (parent.Length == 0) Top(p);
                return null;
            }
            catch
            {
                var zp = FreeZip(parent, name);
                var zw = new ZipWriter(zp);
                zw.AddFile(name, temp, mtime);
                zw.Close();
                File.Delete(temp);
                Zipped.Add(Tuple.Create(rel, FileBundle.Short(zp)));
                if (parent.Length == 0) Top(zp);
                return FileBundle.Short(zp);
            }
        }

        public List<string> Close()
        {
            foreach (var r in roots.Values) try { r.Item1.Close(); } catch { }
            roots.Clear();
            var st = FileBundle.Long(System.IO.Path.Combine(Dest, StagingName));
            try { if (!Directory.EnumerateFileSystemEntries(st).Any()) Directory.Delete(st); } catch { }   // parts left are kept for reuse
            return Tops;
        }

        /// Writes a received files bundle into `dest`.
        public static Placer PlaceBundle(string dest, List<FileEntry> files, List<string> dirs)
        {
            var pl = new Placer(dest);
            foreach (var d in dirs) pl.AddDir(d);
            for (int i = 0; i < files.Count; i++)
            {
                try { File.WriteAllBytes(pl.Staging(i), files[i].Data); pl.AddFile(files[i].Name, pl.Staging(i), files[i].Mtime); } catch { }
            }
            pl.Close();
            return pl;
        }
    }
}
