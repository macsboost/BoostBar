// 0.4.16: big copies of files on the clipboard as Explorer's own "virtual files" (the format phones and cloud drives
// use). Explorer lists them at once and, when they are pasted, copies them in its own copy window, reading each file
// from a stream while ClipBridge fetches it from the other machine. Interruptions are retried underneath; Explorer
// just waits. Names Windows can't hold are given as a .zip with the exact name inside.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    /// One entry in Explorer's list: a folder, a received file, or a .zip standing in for a name Windows refuses.
    [ComVisible(false)]
    public sealed class VItem
    {
        public string Path;             // relative, with backslashes, as Explorer creates it
        public bool IsDir;
        public int File = -1;           // the manifest file it streams, or -1
        public string ZipRoot;          // for a .zip: the manifest path it holds (a file or a folder with everything in it)
        public long Size = -1;          // -1: not known ahead (a .zip)
        public long Mtime;
    }

    [ComVisible(true)]
    public sealed class VirtualFiles : System.Runtime.InteropServices.ComTypes.IDataObject
    {
        [DllImport("shell32.dll")] static extern int SHCreateStdEnumFmtEtc(uint cfmt, [In] FORMATETC[] afmt, out IEnumFORMATETC ppenumFormatEtc);
        [DllImport("ole32.dll")] public static extern int OleSetClipboard(System.Runtime.InteropServices.ComTypes.IDataObject pDataObj);
        [DllImport("ole32.dll")] public static extern int OleIsCurrentClipboard(System.Runtime.InteropServices.ComTypes.IDataObject pDataObj);
        [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
        [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr h);
        [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr h);
        [DllImport("ole32.dll")] static extern void ReleaseStgMedium(ref STGMEDIUM medium);

        static readonly short CfDescriptor = (short)System.Windows.Forms.DataFormats.GetFormat("FileGroupDescriptorW").Id;
        static readonly short CfContents = (short)System.Windows.Forms.DataFormats.GetFormat("FileContents").Id;
        static readonly short CfEffect = (short)System.Windows.Forms.DataFormats.GetFormat("Preferred DropEffect").Id;
        const int DV_E_FORMATETC = unchecked((int)0x80040064), DV_E_TYMED = unchecked((int)0x80040069), E_NOTIMPL = unchecked((int)0x80004001);
        const int OLE_E_ADVISENOTSUPPORTED = unchecked((int)0x80040003), DATA_S_SAMEFORMATETC = 0x00040130;

        readonly Engine engine;
        public readonly D Meta; public readonly byte[] Manifest; public readonly string Dir;
        internal readonly List<VItem> Items;
        readonly Manifest man;
        readonly object gate = new object();
        Engine.FetchJob job;
        bool started;
        public volatile bool Over;
        internal Action<Transfer> OnStarted;    // 0.4.18: for the paste notice
        internal DateTime SetAt = DateTime.UtcNow;

        internal VirtualFiles(Engine e, D meta, byte[] manifest, string dir)
        {
            engine = e; Meta = meta; Manifest = manifest; Dir = dir;
            man = FileBundle.ParseManifest(manifest);
            Items = man == null ? new List<VItem>() : Plan(man);
        }

        /// Explorer's list for a manifest. Every path part must be a name Windows can hold, unique (ignoring case) in
        /// its folder, and the whole path under 260 characters; where one isn't, that file or folder (with everything
        /// in it) becomes one .zip in its place.
        internal static List<VItem> Plan(Manifest m)
        {
            var items = new List<VItem>();
            var zipRoots = new List<string>();
            var names = new Dictionary<string, HashSet<string>>();          // folder (relative) -> names in it, any case
            var made = new HashSet<string>(StringComparer.Ordinal);        // folders listed, by manifest path
            Func<string, string> parent = p => { int k = p.LastIndexOf('/'); return k < 0 ? "" : p.Substring(0, k); };
            Func<string, string> name = p => { int k = p.LastIndexOf('/'); return k < 0 ? p : p.Substring(k + 1); };
            Func<string, bool> zipped = p => zipRoots.Any(r => p == r || p.StartsWith(r + "/"));
            Func<string, string, bool> take = (folder, n) =>
            {
                if (!names.TryGetValue(folder, out var set)) names[folder] = set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                return set.Add(n);
            };
            Action<string> addZip = null;
            addZip = root =>
            {
                var folder = parent(root);
                var z = FileBundle.ZipName(name(root)); var stem = z.Substring(0, z.Length - 4);
                for (int n = 2; !take(folder, z); n++) z = $"{stem} ({n}).zip";
                var path = (folder.Length > 0 ? folder.Replace('/', '\\') + "\\" : "") + z;
                if (path.Length >= 260) path = (folder.Length > 0 ? folder.Replace('/', '\\') + "\\" : "") + $"clipbridge-{zipRoots.Count + 1}.zip";
                zipRoots.Add(root);
                items.Add(new VItem { Path = path, ZipRoot = root });
            };
            Action<string> addDir = null;
            addDir = rel =>
            {
                if (rel.Length == 0 || made.Contains(rel) || zipped(rel)) return;
                addDir(parent(rel));
                if (zipped(rel)) return;
                if (!FileBundle.WindowsName(name(rel)) || rel.Length >= 260 || !take(parent(rel), name(rel))) { addZip(rel); return; }
                made.Add(rel);
                items.Add(new VItem { Path = rel.Replace('/', '\\'), IsDir = true });
            };
            foreach (var d in m.Dirs) addDir(d);
            for (int i = 0; i < m.Files.Count; i++)
            {
                var f = m.Files[i];
                addDir(parent(f.Name));
                if (zipped(f.Name)) continue;
                if (!FileBundle.WindowsName(name(f.Name)) || f.Name.Length >= 260 || !take(parent(f.Name), name(f.Name))) { addZip(f.Name); continue; }
                items.Add(new VItem { Path = f.Name.Replace('/', '\\'), File = i, Size = f.Size, Mtime = f.Mtime });
            }
            return items;
        }

        readonly ManualResetEventSlim ready = new ManualResetEventSlim(false);

        /// Starts the fetch the first time Explorer asks for a file, and waits until it is under way. (0.4.17: the wait
        /// no longer holds the lock the fetch needs to report back; in 0.4.16 the first paste timed out on it, and only
        /// a second paste worked.)
        Engine.FetchJob Job()
        {
            bool start;
            lock (gate) { start = !started; started = true; }
            if (start)
                T.Spawn(() =>
                {
                    try { engine.FetchOffer(Meta, Manifest, Dir, out _, false, j => { lock (gate) job = j; ready.Set(); OnStarted?.Invoke(j.Tr); }); }
                    finally { ready.Set(); }
                });
            ready.Wait(30000);
            lock (gate) return job;
        }

        public bool Started { get { lock (gate) return started; } }
        internal Engine.FetchJob CurrentJob { get { lock (gate) return job; } }

        // ---- IDataObject ----
        static bool Is(FORMATETC f, short cf, TYMED t) => f.cfFormat == cf && (f.tymed & t) != 0 && f.dwAspect == DVASPECT.DVASPECT_CONTENT;

        public void GetData(ref FORMATETC format, out STGMEDIUM medium)
        {
            medium = new STGMEDIUM();
            if (Is(format, CfDescriptor, TYMED.TYMED_HGLOBAL))
            {
                medium.tymed = TYMED.TYMED_HGLOBAL; medium.unionmember = Descriptor(); return;
            }
            if (Is(format, CfEffect, TYMED.TYMED_HGLOBAL))
            {
                var h = GlobalAlloc(0x0042, (UIntPtr)4);           // GHND
                var p = GlobalLock(h); Marshal.WriteInt32(p, 1); GlobalUnlock(h);   // DROPEFFECT_COPY
                medium.tymed = TYMED.TYMED_HGLOBAL; medium.unionmember = h; return;
            }
            if (Is(format, CfContents, TYMED.TYMED_ISTREAM) && format.lindex >= 0 && format.lindex < Items.Count && !Items[format.lindex].IsDir)
            {
                // 0.4.18: a program reading every copy as it lands gets nothing, and no transfer starts: only a paste does
                if (!Started && (DateTime.UtcNow - SetAt).TotalSeconds < LiveClip.Grace) Marshal.ThrowExceptionForHR(DV_E_FORMATETC);
                var it = Items[format.lindex];
                var j = Job();
                if (j == null) throw new COMException("the files could not be fetched", unchecked((int)0x80004005));
                IStream st = it.ZipRoot != null ? (IStream)new ZipItemStream(j, it, this) : new FileItemStream(j, it.File);
                medium.tymed = TYMED.TYMED_ISTREAM;
                medium.unionmember = Marshal.GetComInterfaceForObject(st, typeof(IStream));
                return;
            }
            Marshal.ThrowExceptionForHR(DV_E_FORMATETC);
        }

        IntPtr Descriptor()
        {
            const int size = 592;
            var h = GlobalAlloc(0x0042, (UIntPtr)(4 + size * Items.Count));
            var p = GlobalLock(h);
            Marshal.WriteInt32(p, Items.Count);
            for (int k = 0; k < Items.Count; k++)
            {
                var it = Items[k]; var b = p + 4 + size * k;
                uint flags = 0x80000000 | 0x4000 | 0x4;           // FD_UNICODE | FD_PROGRESSUI | FD_ATTRIBUTES
                if (it.Mtime > 0) flags |= 0x20;                  // FD_WRITESTIME
                if (it.Size >= 0 && !it.IsDir) flags |= 0x40;     // FD_FILESIZE
                Marshal.WriteInt32(b, 0, unchecked((int)flags));
                Marshal.WriteInt32(b, 36, it.IsDir ? 0x10 : 0x80); // FILE_ATTRIBUTE_DIRECTORY / NORMAL
                if (it.Mtime > 0) Marshal.WriteInt64(b, 56, DateTimeOffset.FromUnixTimeMilliseconds(it.Mtime).UtcDateTime.ToFileTimeUtc());
                if (it.Size >= 0) { Marshal.WriteInt32(b, 64, (int)(it.Size >> 32)); Marshal.WriteInt32(b, 68, unchecked((int)(it.Size & 0xFFFFFFFF))); }
                var n = it.Path.Length > 259 ? it.Path.Substring(0, 259) : it.Path;
                var chars = (n + "\0").ToCharArray();
                Marshal.Copy(chars, 0, b + 72, chars.Length);
            }
            GlobalUnlock(h);
            return h;
        }

        public void GetDataHere(ref FORMATETC format, ref STGMEDIUM medium) { Marshal.ThrowExceptionForHR(E_NOTIMPL); }

        public int QueryGetData(ref FORMATETC format) =>
            Is(format, CfDescriptor, TYMED.TYMED_HGLOBAL) || Is(format, CfEffect, TYMED.TYMED_HGLOBAL) || Is(format, CfContents, TYMED.TYMED_ISTREAM) ? 0 : DV_E_FORMATETC;

        public int GetCanonicalFormatEtc(ref FORMATETC formatIn, out FORMATETC formatOut) { formatOut = formatIn; formatOut.ptd = IntPtr.Zero; return DATA_S_SAMEFORMATETC; }

        public void SetData(ref FORMATETC formatIn, ref STGMEDIUM medium, bool release) { if (release) ReleaseStgMedium(ref medium); }

        public IEnumFORMATETC EnumFormatEtc(DATADIR direction)
        {
            if (direction != DATADIR.DATADIR_GET) Marshal.ThrowExceptionForHR(E_NOTIMPL);
            var f = new[]
            {
                new FORMATETC { cfFormat = CfDescriptor, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL },
                new FORMATETC { cfFormat = CfContents, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_ISTREAM },
                new FORMATETC { cfFormat = CfEffect, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL },
            };
            Marshal.ThrowExceptionForHR(SHCreateStdEnumFmtEtc((uint)f.Length, f, out var e));
            return e;
        }

        public int DAdvise(ref FORMATETC pFormatetc, ADVF advf, IAdviseSink adviseSink, out int connection) { connection = 0; return OLE_E_ADVISENOTSUPPORTED; }
        public void DUnadvise(int connection) { Marshal.ThrowExceptionForHR(OLE_E_ADVISENOTSUPPORTED); }
        public int EnumDAdvise(out IEnumSTATDATA enumAdvise) { enumAdvise = null; return OLE_E_ADVISENOTSUPPORTED; }

        /// Builds the .zip for an item once every file in it has arrived (or been skipped); null while some still come.
        internal string ZipFor(Engine.FetchJob j, VItem it)
        {
            var root = it.ZipRoot;
            var idx = Enumerable.Range(0, j.Files.Count).Where(i => j.Files[i].Name == root || j.Files[i].Name.StartsWith(root + "/")).ToList();
            lock (j.Lock)
            {
                if (idx.Any(i => j.State[i] == "todo") && !j.Ended) return null;
            }
            var zp = Path.Combine(j.StagingDir, "z" + Items.IndexOf(it) + ".zip");
            lock (gate)
            {
                if (File.Exists(FileBundle.Long(zp))) return zp;
                var tmp = zp + ".tmp";
                try { File.Delete(FileBundle.Long(tmp)); } catch { }
                var zw = new ZipWriter(tmp);
                int cut = root.LastIndexOf('/') + 1;
                foreach (var d in man.Dirs.Where(d => d == root || d.StartsWith(root + "/"))) zw.AddDir(d.Substring(cut));
                foreach (var i in idx)
                {
                    bool ok; lock (j.Lock) ok = j.State[i] == "done";
                    if (ok) zw.AddFile(j.Files[i].Name.Substring(cut), j.Staging(i), j.Files[i].Mtime);
                }
                zw.Close();
                File.Move(FileBundle.Long(tmp), FileBundle.Long(zp));
                return zp;
            }
        }
    }

    /// One received file for Explorer: its bytes as they arrive, waiting while more are on the way.
    [ComVisible(true)]
    public sealed class FileItemStream : IStream
    {
        readonly Engine.FetchJob job; readonly int i; readonly int gen;
        long pos;
        FileStream f;

        internal FileItemStream(Engine.FetchJob job, int i) { this.job = job; this.i = i; lock (job.Lock) gen = job.Gen[i]; }

        static void Fail(string why) => throw new COMException("ClipBridge: " + why, unchecked((int)0x80004005));

        public void Read(byte[] pv, int cb, IntPtr pcbRead)
        {
            int got = 0;
            while (true)
            {
                long have, size = job.Files[i].Size; string state; bool ended;
                lock (job.Lock) { have = job.Have[i]; state = job.State[i]; ended = job.Ended; if (job.Gen[i] != gen) state = "restarted"; }
                if (state == "restarted") Fail("the file had to start again");
                if (pos < have)
                {
                    if (f == null) f = new FileStream(job.Staging(i), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16);
                    f.Position = pos;
                    got = f.Read(pv, 0, (int)Math.Min(cb, have - pos));
                    pos += got;
                    if (got > 0) break;
                }
                else if (pos >= size && state == "done") break;
                else if (state == "skip") Fail("the file changed on the other machine, or could not be read");
                else if (ended) Fail("the transfer stopped");
                Thread.Sleep(50);
            }
            if (pcbRead != IntPtr.Zero) Marshal.WriteInt32(pcbRead, got);
            if (got == 0) f?.Dispose();
        }

        public void Write(byte[] pv, int cb, IntPtr pcbWritten) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030005)); }
        public void Seek(long dlibMove, int dwOrigin, IntPtr plibNewPosition)
        {
            long to = dwOrigin == 0 ? dlibMove : dwOrigin == 1 ? pos + dlibMove : job.Files[i].Size + dlibMove;
            if (to < 0) Marshal.ThrowExceptionForHR(unchecked((int)0x80030019));
            pos = to;
            if (plibNewPosition != IntPtr.Zero) Marshal.WriteInt64(plibNewPosition, pos);
        }
        public void SetSize(long libNewSize) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030005)); }
        public void CopyTo(IStream pstm, long cb, IntPtr pcbRead, IntPtr pcbWritten) { Marshal.ThrowExceptionForHR(unchecked((int)0x80004001)); }
        public void Commit(int grfCommitFlags) { }
        public void Revert() { }
        public void LockRegion(long libOffset, long cb, int dwLockType) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030001)); }
        public void UnlockRegion(long libOffset, long cb, int dwLockType) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030001)); }
        public void Stat(out System.Runtime.InteropServices.ComTypes.STATSTG pstatstg, int grfStatFlag)
        {
            pstatstg = new System.Runtime.InteropServices.ComTypes.STATSTG { type = 2, cbSize = job.Files[i].Size };
        }
        public void Clone(out IStream ppstm) { ppstm = null; Marshal.ThrowExceptionForHR(unchecked((int)0x80004001)); }
    }

    /// A .zip standing in for a name Windows refuses: made once everything in it has arrived, then read.
    [ComVisible(true)]
    public sealed class ZipItemStream : IStream
    {
        readonly Engine.FetchJob job; readonly VItem it; readonly VirtualFiles owner;
        FileStream f;
        internal ZipItemStream(Engine.FetchJob job, VItem it, VirtualFiles owner) { this.job = job; this.it = it; this.owner = owner; }

        FileStream Open()
        {
            while (f == null)
            {
                var zp = owner.ZipFor(job, it);
                if (zp != null) { f = new FileStream(FileBundle.Long(zp), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16); break; }
                Thread.Sleep(100);
            }
            return f;
        }

        public void Read(byte[] pv, int cb, IntPtr pcbRead)
        {
            int got = Open().Read(pv, 0, cb);
            if (pcbRead != IntPtr.Zero) Marshal.WriteInt32(pcbRead, got);
        }
        public void Write(byte[] pv, int cb, IntPtr pcbWritten) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030005)); }
        public void Seek(long dlibMove, int dwOrigin, IntPtr plibNewPosition)
        {
            var s = Open();
            long to = s.Seek(dlibMove, dwOrigin == 0 ? SeekOrigin.Begin : dwOrigin == 1 ? SeekOrigin.Current : SeekOrigin.End);
            if (plibNewPosition != IntPtr.Zero) Marshal.WriteInt64(plibNewPosition, to);
        }
        public void SetSize(long libNewSize) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030005)); }
        public void CopyTo(IStream pstm, long cb, IntPtr pcbRead, IntPtr pcbWritten) { Marshal.ThrowExceptionForHR(unchecked((int)0x80004001)); }
        public void Commit(int grfCommitFlags) { }
        public void Revert() { }
        public void LockRegion(long libOffset, long cb, int dwLockType) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030001)); }
        public void UnlockRegion(long libOffset, long cb, int dwLockType) { Marshal.ThrowExceptionForHR(unchecked((int)0x80030001)); }
        public void Stat(out System.Runtime.InteropServices.ComTypes.STATSTG pstatstg, int grfStatFlag)
        {
            pstatstg = new System.Runtime.InteropServices.ComTypes.STATSTG { type = 2, cbSize = Open().Length };
        }
        public void Clone(out IStream ppstm) { ppstm = null; Marshal.ThrowExceptionForHR(unchecked((int)0x80004001)); }
    }
}
