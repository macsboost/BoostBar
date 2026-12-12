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
        static readonly string[] Reserved = { "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "LPT1", "LPT2" };

        /// One part of a received path, without characters any of the three systems refuse.
        public static string SafeComponent(string c)
        {
            var sb = new StringBuilder();
            foreach (var ch in c ?? "") sb.Append("<>:\"|?*".IndexOf(ch) >= 0 || ch < 32 ? '_' : ch);
            var n = sb.ToString().Trim().TrimEnd('.', ' ');
            if (n.Length == 0 || n == "." || n == "..") return "_";
            if (Reserved.Contains(n.Split('.')[0].ToUpperInvariant())) n = "_" + n;
            return n.Length > 200 ? n.Substring(0, 200) : n;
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
                var seen = new HashSet<string>();
                if (m.TryGetValue("dirs", out var dv) && dv is IEnumerable de && !(dv is string))
                    foreach (var x in de)
                    {
                        var p = SafeRelPath(x as string);
                        if (p != null && seen.Add(p.ToLowerInvariant())) o.Dirs.Add(p);
                    }
                var dset = new HashSet<string>(seen);
                var list = m.List("files");
                if (list == null) return null;
                foreach (var e in list)
                {
                    var p = SafeRelPath(e.Str("name"));
                    if (p == null || !e.ContainsKey("size")) return null;
                    long size = e.Int("size");
                    if (size < 0 || !seen.Add(p.ToLowerInvariant())) return null;
                    o.Files.Add(new ManifestFile { Name = p, Size = size, Mtime = e.Int("mtime") });
                }
                foreach (var f in o.Files)                       // a file can't sit inside another file
                {
                    var parts = f.Name.ToLowerInvariant().Split('/');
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
                try { var fi = new FileInfo(p); w.Files.Add(new DiskFile { Name = rel, Path = p, Size = fi.Length, Mtime = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() }); }
                catch { skipped++; }
            };
            Action<string, string> dir = null;
            dir = (rel, p) =>
            {
                w.Dirs.Add(rel);
                string[] entries;
                try { entries = Directory.GetFileSystemEntries(p); } catch { skipped++; return; }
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
                try { a = File.GetAttributes(p); } catch { skipped++; continue; }
                if (string.IsNullOrEmpty(top) || (a & FileAttributes.ReparsePoint) != 0 || !tops.Add(top.ToLowerInvariant())) { skipped++; continue; }
                if ((a & FileAttributes.Directory) != 0) dir(top, p); else add(top, p);
            }
            if (skipped > 0) w.Note = $"{skipped} {(skipped == 1 ? "item" : "items")} left out (links or unreadable)";
            return w;
        }
    }

    /// Writes a fetched stream (every file's bytes, in manifest order) into a folder as it arrives.
    sealed class FileSink
    {
        readonly string dest; readonly List<ManifestFile> files;
        public readonly long Total;
        int i; long left, written; FileStream fs; bool failed; string hex;
        readonly SHA256 sha = SHA256.Create();
        readonly object gate = new object();

        public FileSink(string dest, Manifest man)
        {
            this.dest = dest; files = man.Files; Total = files.Sum(f => f.Size);
            foreach (var d in man.Dirs) Directory.CreateDirectory(Place(d));
            OpenNext();
        }

        string Place(string rel) => System.IO.Path.Combine(new[] { dest }.Concat(rel.Split('/')).ToArray());

        /// Opens files until one still needs bytes (empty files are made at once).
        void OpenNext()
        {
            while (fs == null && i < files.Count)
            {
                var p = Place(files[i].Name);
                Directory.CreateDirectory(System.IO.Path.GetDirectoryName(p));
                fs = new FileStream(p, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16);
                left = files[i].Size;
                if (left == 0) CloseCurrent();
            }
        }

        void CloseCurrent()
        {
            fs.Dispose(); fs = null;
            var f = files[i];
            if (f.Mtime > 0) try { File.SetLastWriteTimeUtc(Place(f.Name), DateTimeOffset.FromUnixTimeMilliseconds(f.Mtime).UtcDateTime); } catch { }
            i++;
        }

        /// False if more arrived than the manifest promised, or the disk refused it.
        public bool Write(byte[] data)
        {
            lock (gate)
            {
                if (failed) return false;
                try
                {
                    sha.TransformBlock(data, 0, data.Length, null, 0);
                    written += data.Length;
                    int at = 0;
                    while (at < data.Length)
                    {
                        if (fs == null) { failed = true; return false; }
                        int n = (int)Math.Min(left, data.Length - at);
                        fs.Write(data, at, n);
                        at += n; left -= n;
                        if (left == 0) { CloseCurrent(); OpenNext(); }
                    }
                    return true;
                }
                catch { failed = true; return false; }
            }
        }

        public long Done { get { lock (gate) return written; } }
        public bool Complete { get { lock (gate) return !failed && fs == null && i == files.Count && written == Total; } }

        /// The hash of everything written. Ends the stream: call it once it is all in.
        public string ShaHex()
        {
            lock (gate)
            {
                if (hex == null) { sha.TransformFinalBlock(new byte[0], 0, 0); hex = C.Hex(sha.Hash); }
                return hex;
            }
        }

        public void Abort() { lock (gate) { try { fs?.Dispose(); } catch { } fs = null; failed = true; } }
    }
}
