// The ClipBridge core: group membership, the sync rules, transfers and their progress.
// Mirrors clipbridge/linux/clipbridge/engine.py function for function.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    static class Limits
    {
        public const int Network = 128 * 1024 * 1024, Bluetooth = 4 * 1024 * 1024;   // Network: largest copy sent at once (December 2026: fixed, no setting)
        public const int BluetoothFiles = 1024 * 1024;     // 0.4.14: files over Bluetooth (about 15 KB/s)
        // 0.4.15
        public const int EagerFiles = 8 * 1024 * 1024;     // files up to this size in all are sent at once; more are sent when pasted
        public const int EagerFileCount = 500, OfferFileCount = 20000;
        public const long OfferMax = 64L * 1024 * 1024 * 1024;   // most that one paste may fetch
        public const double CatchUp = 120;    // a copy made this recently is sent to a member that (re)connects: 2 minutes from the copy
        public const double OlderMax = 3600;  // December 2026: an older copy can still be fetched by hand for an hour (section 9b)
        public static readonly string[] OlderKinds = { "text", "rich", "image", "files" };
        public const int ManifestMax = 64 * 1024 * 1024;     // 0.4.20: room for a list of several hundred thousand files
        public const int RichMax = 2 * 1024 * 1024;        // formatting (HTML and RTF together) beyond this is left out
        public const int RichBluetooth = 32 * 1024;        // formatted text bigger than this goes as plain text over Bluetooth
        public const double FetchStall = 30;               // a fetch attempt with nothing arriving for this long is tried again
        public const double OfferWindow = 900;             // 0.4.16: an offer can be started, and a fetch can resume, for 15 min
        public const int FetchChunk = 256 * 1024;
        public const int NetworkMax = 1024 * 1024 * 1024, SpeedTestBytes = 64 * 1024;
        /// December 2026: one picture up to this goes at once, as a picture; a bigger one, or several pictures in one
        /// copy, go as files (sent at once up to EagerFiles in all, otherwise sent when pasted), so nothing big is pushed unasked.
        public const int PicturePush = 32 * 1024 * 1024;
        public static readonly string[] RouteModes = { "auto", "network", "bluetooth" };
        public const int SpeedMax = 16 * 1024 * 1024;
        public static double SpeedCheckAfter = 2.0;
        /// Speed test per path: first size, the smaller size used when the first would take too long, that limit in
        /// seconds, and the piece size.
        public static readonly Dictionary<string, Tuple<int, int, double, int>> SpeedPlans = new Dictionary<string, Tuple<int, int, double, int>>
        {
            ["network"] = Tuple.Create(10 * 1024 * 1024, 1024 * 1024, 20.0, 256 * 1024),
            ["bluetooth"] = Tuple.Create(256 * 1024, 64 * 1024, 60.0, 4 * 1024),
        };
        public const double BluetoothSeconds = 60, DefaultBleRate = 20000, Invite = 120;
        public const int InviteTries = 5, KeepDefault = 120, KeepMax = 900;     // 0.4.11: 2 min, as Apple
        public static int Chunk(string kind) => kind == "bluetooth" ? 2 * 1024 : 32 * 1024;
        public static int Order(string kind) => kind == "network" ? 0 : kind == "bluetooth" ? 1 : 9;
    }

    static class Kinds
    {
        public static readonly string[] ImageMimes = { "image/png", "image/jpeg", "image/gif", "image/heic" };    // HEIC since 0.5.4: sent as it is
        public static string ImageKey(long w, long h) => $"img:{w}x{h}";

        /// The same text with or without its formatting: a key from the plain text's hash.
        public static string TextKey(D meta)
        {
            if (meta.Str("kind") == "text") return "txt:" + meta.Str("sha256");
            if (meta.Str("kind") == "rich" && !string.IsNullOrEmpty(meta.Str("tsha"))) return "txt:" + meta.Str("tsha");
            return null;
        }

        /// Other marks a copy leaves, besides its hash, for recognising it when it comes back.
        public static List<string> EchoKeys(D meta, byte[] data)
        {
            var keys = new List<string>(); var kind = meta.Str("kind");
            if (kind == "image") keys.Add(ImageKey(meta.Int("width"), meta.Int("height")));
            var tk = TextKey(meta); if (tk != null) keys.Add(tk);
            Manifest man = null;
            if (kind == "offer") man = FileBundle.ParseManifest(data);
            else if (kind == "files" && FileBundle.UnpackBundle(data, out var fs, out var ds))
                man = new Manifest { Files = fs.Select(f => new ManifestFile { Name = f.Name }).ToList(), Dirs = ds };
            if (man != null) foreach (var t in FileBundle.TopLevel(man)) keys.Add("fname:" + t);
            return keys;
        }

        /// Text as it is compared: line endings alike, and none at the ends.
        public static string NormText(string t) => t.Replace("\r\n", "\n").Replace("\r", "\n").Trim('\n');

        /// December 2026 (PROTOCOL.md section 9a): the exact marks of a copy. Two copies with one in common are the same copy.
        public static HashSet<string> CopyMarks(D meta, byte[] data)
        {
            var kind = meta.Str("kind"); var marks = new HashSet<string> { "sha:" + meta.Str("sha256") };
            string text = null;
            if (kind == "text") text = Encoding.UTF8.GetString(data);
            else if (kind == "rich") text = FileBundle.UnpackRich(data)?.Text;
            if (text != null) marks.Add("txt:" + C.Hex(C.Sha256(Encoding.UTF8.GetBytes(NormText(text)))));
            List<string> lines = null;
            if (kind == "offer")
            {
                var man = FileBundle.ParseManifest(data);
                if (man != null) lines = man.Files.Select(f => f.Name + "\t" + f.Size).Concat(man.Dirs.Select(d => d + "\t/")).ToList();
            }
            else if (kind == "files" && FileBundle.UnpackBundle(data, out var fs, out var ds))
                lines = fs.Select(f => f.Name + "\t" + f.Data.Length).Concat(ds.Select(d => d + "\t/")).ToList();
            if (lines != null)
            {
                lines.Sort(string.CompareOrdinal);
                marks.Add("fls:" + C.Hex(C.Sha256(Encoding.UTF8.GetBytes(string.Join("\n", lines)))));
            }
            return marks;
        }

        /// A picture's small grey version, 16 by 16, one byte each: the same picture in other bytes gives nearly the same one.
        public static byte[] PictureLook(byte[] data)
        {
            try
            {
                using (var ms = new MemoryStream(data))
                using (var im = System.Drawing.Image.FromStream(ms))
                using (var bmp = new System.Drawing.Bitmap(16, 16, System.Drawing.Imaging.PixelFormat.Format24bppRgb))
                {
                    using (var g = System.Drawing.Graphics.FromImage(bmp))
                    {
                        g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBilinear;
                        g.DrawImage(im, 0, 0, 16, 16);
                    }
                    var px = new byte[256];
                    for (int y = 0; y < 16; y++)
                        for (int x = 0; x < 16; x++) { var c = bmp.GetPixel(x, y); px[y * 16 + x] = (byte)((c.R * 299 + c.G * 587 + c.B * 114) / 1000); }
                    return px;
                }
            }
            catch { return null; }
        }

        /// Two small grey versions that differ no more than re-encoding does.
        public static bool LooksAlike(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length || a.Length == 0) return false;
            int sum = 0;
            for (int i = 0; i < a.Length; i++) sum += Math.Abs(a[i] - b[i]);
            return sum < 3 * a.Length;
        }

        /// One line for the hover and the log: what a copy was, never what it said.
        public static string Describe(string kind, long size, string mime, long chars, long words, long lines, long width, long height, long total = 0)
        {
            if (kind == "offer") return $"{lines} {(lines == 1 ? "file" : "files")}, {Art.Human(total)}, sent when pasted";   // 0.4.15
            if (kind == "rich") return $"formatted text, {Art.Human(size)}, {chars} characters, {words} words, {lines} lines";
            if (kind == "files") return $"{lines} {(lines == 1 ? "file" : "files")}, {Art.Human(size)}";   // count travels in "lines" too
            if (kind == "image") return $"image ({(mime == "image/png" ? "PNG" : mime == "image/jpeg" ? "JPEG" : mime == "image/gif" ? "GIF" : "image")}), {Art.Human(size)}, {width} × {height}";
            return $"{kind}, {Art.Human(size)}, {chars} characters, {words} words, {lines} lines";
        }
    }

    static class T
    {
        public static double Now() => (DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds;
        public static long NowMs() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        public static void Spawn(Action f) { var t = new Thread(() => { try { f(); } catch { } }) { IsBackground = true }; t.Start(); }
    }

    sealed class PeerState
    {
        public string Path, State = "active", Note; public long Done;
        public long? Size;          // 0.4.15: when this member gets a different size (plain text in place of formatted)
        public PeerState(string path, long? size = null) { Path = path; Size = size; }
    }

    sealed class Transfer
    {
        public readonly string Id, Direction, Kind; public readonly long Size, Total;
        public readonly int Chars, Words, Lines, Width, Height;
        public readonly string Mime;
        public readonly Dictionary<string, PeerState> Peers = new Dictionary<string, PeerState>();
        public readonly double Started = T.Now();
        public double? Finished;
        readonly List<Tuple<double, long>> samples = new List<Tuple<double, long>>();
        public volatile string State = "active";     // active | done | failed | cancelled
        public volatile bool Cancelled;

        public Transfer(string id, string direction, D meta)
        {
            Id = id; Direction = direction; Kind = meta.Str("kind"); Size = meta.Int("size"); Total = meta.Int("total");
            Chars = (int)meta.Int("chars"); Words = (int)meta.Int("words"); Lines = (int)meta.Int("lines");
            Width = (int)meta.Int("width"); Height = (int)meta.Int("height"); Mime = meta.Str("mime");
        }
        public string Describe() => Kinds.Describe(Kind, Size, Mime, Chars, Words, Lines, Width, Height, Total);
        public long DoneBytes { get { lock (Peers) return Peers.Values.Sum(p => p.Done); } }
        public long TotalBytes { get { lock (Peers) return Peers.Count == 0 ? Size : Peers.Values.Sum(p => p.Size ?? Size); } }
        public double Fraction => TotalBytes == 0 ? 1 : Math.Min(1.0, (double)DoneBytes / TotalBytes);

        public double Rate(double over = 1.0)
        {
            lock (samples)
            {
                if (samples.Count < 2) return 0;
                var last = samples[samples.Count - 1]; var first = samples[0];
                for (int i = samples.Count - 1; i >= 0; i--) { first = samples[i]; if (last.Item1 - first.Item1 >= over) break; }
                return last.Item1 > first.Item1 ? (last.Item2 - first.Item2) / (last.Item1 - first.Item1) : 0;
            }
        }
        public double AvgRate() { var dur = (Finished ?? T.Now()) - Started; return dur > 0 ? DoneBytes / dur : 0; }
        public double? SecondsLeft() { var r = Rate(2.0); if (r <= 0) r = AvgRate(); return r > 0 ? (TotalBytes - DoneBytes) / r : (double?)null; }
        public void Sample() { lock (samples) { samples.Add(Tuple.Create(T.Now() - Started, DoneBytes)); if (samples.Count > 2400) samples.RemoveRange(0, 1200); } }
        public List<Tuple<double, long>> SamplesCopy() { lock (samples) return samples.ToList(); }
    }

    interface IEngineUI
    {
        void StateChanged();
        void TransferChanged(Transfer t);
        void JoinRequest(D peer, string sas, Action<bool> respond);
        void Log(D line);
        void RemovedFromGroup();
    }

    interface IClipboardWriter
    {
        void WriteText(string s); void WriteImage(byte[] data, string mime); void WriteFiles(byte[] bundle);
        void WriteRich(RichText r);                     // 0.4.15: text with its formatting
        void WillWrite(D meta, string from);            // 0.4.18: whose copy the next write is, for the paste notice
        void WriteOffer(D meta, byte[] manifest);       // 0.4.15: files to fetch when the user pastes
    }

    /// December 2026: a shell that shows the copy on the clipboard can restart its 2 minutes when the copy is made again.
    interface IClipboardAgain { void Again(); }

    interface ITransport
    {
        void GroupChanged();
        void InviteChanged();
        Pipe FindInvite(byte[] ikey, double timeout);
    }

    /// 0.4.21: the pairing screen is open (pairing by holding keys).
    sealed class HoldState
    {
        public sealed class Peer { public string Ip; public int Port; public byte Flag; public byte[] Sid; public double At; public bool Ble; public double? Rssi; }
        /// A machine that pressed with us and whose key and hold match ours: its connection, ready for the numbers.
        public sealed class Fit
        {
            public Pipe Pipe; public byte[] IKey, Send, Recv; public string Role; public byte Flag; public bool Old;
            public byte[][] One;         // December 2026 (section 6b): the two screen ids (joiner's, inviter's) when Pair was pressed; no invite key then
        }
        public sealed class Attempt      // Out, Fits and Open are read and changed under a lock on the attempt itself
        {
            public byte[][] Cands; public double Down, Up, Wait = Hold.LaterSecs; public byte[] Near; public Action<D, string, Action<bool>> Ask;
            public volatile bool Open = true; public readonly Dictionary<string, string> Out = new Dictionary<string, string>();
            public readonly List<Fit> Fits = new List<Fit>(); public volatile Fit Chosen;
            // December 2026 (section 6b), Pair with one machine ready: the other machine's screen id, whether our own call is
            // still out, whether the other machine's call took its place, and who to tell if it did.
            public byte[] One; public volatile bool Calling, Taken; public Action<string, string> Done;
        }
        static readonly System.Diagnostics.Stopwatch watch = System.Diagnostics.Stopwatch.StartNew();
        public static double Clock() => watch.Elapsed.TotalSeconds;
        public readonly byte[] Sid = C.Random(7);
        public int Tries = Hold.Tries;
        public readonly Dictionary<string, int> Wrong = new Dictionary<string, int>();      // under a lock on Peers
        public double Used = Clock();
        public readonly Dictionary<string, Peer> Peers = new Dictionary<string, Peer>();
        public volatile Attempt Current;
        public volatile bool Busy;
        public string Pair, Role;
        // December 2026 (section 6b): how the pairing screen shows a number when the other machine's person presses Pair
        public volatile Tuple<Action<string, string>, Action<D, string, Action<bool>>> Listen;
        public readonly HashSet<string> OneOff = new HashSet<string>();     // screen ids Pair failed with: the keys only (under a lock on Peers)
        public readonly object OneLock = new object();     // starting a try (Busy and Current change together) happens under this
        public readonly Dictionary<string, double> Codes = new Dictionary<string, double>();   // machines showing an invite code
    }

    /// 0.4.21: one machine on the radar. Kind: "member" (dim on the pairing screen), "ready" (another pairing screen),
    /// "code" (a machine showing a code). Link: "bluetooth", "network" or null (not linked).
    sealed class RadarBlip
    {
        public string Key, Label, Kind, Link; public double Radius;
    }

    sealed class Invite { public string Code; public byte[] Key; public double Until; public int Tries; }

    sealed class LastCopy
    {
        public double At, Secs, Rate; public string Direction, Kind, Mime; public List<string> Peers, Paths; public long Size, Total; public int Chars, Words, Lines, Width, Height; public string Note = "";
        public string Describe() => Kinds.Describe(Kind, Size, Mime, Chars, Words, Lines, Width, Height, Total);
    }

    sealed class Engine
    {
        public readonly Store Store;
        public IClipboardWriter Clip;
        public IEngineUI UI;
        readonly object gate = new object();
        readonly object writeGate = new object();   // clipboard writes, so an older copy never lands after a newer one
        int localPending;                           // clipboard changes on this machine reported but not yet taken in
        Tuple<long, string, D, byte[]> deferred;    // an incoming write waiting for those
        public readonly D Me;
        public string MeId => Me.Str("id");
        readonly Dictionary<string, List<Session>> sessions = new Dictionary<string, List<Session>>();
        readonly Dictionary<string, Transfer> transfers = new Dictionary<string, Transfer>();
        sealed class Recv { public D Meta; public MemoryStream Buf = new MemoryStream(); public Session Session; public Transfer Tr; public DateTime Started = DateTime.UtcNow; public bool Asked; }
        readonly Dictionary<string, Recv> recvs = new Dictionary<string, Recv>();
        // 0.4.15: files sent when pasted
        sealed class OfferEntry
        {
            public List<DiskFile> Files; public long Total; public double At = T.Now(), LastUse;
            public bool Alive => T.Now() - Math.Max(At, LastUse) <= Limits.OfferWindow;
        }
        readonly Dictionary<string, OfferEntry> offers = new Dictionary<string, OfferEntry>();   // copy id -> files offered here
        readonly Dictionary<string, Transfer> serving = new Dictionary<string, Transfer>();      // fetch id -> a fetch we are answering
        Transfer outCurrent;
        D latestMeta; byte[] latestData; double latestAt;
        // December 2026 (PROTOCOL.md section 9a): one copy goes round once, whatever else syncs the clipboards.
        double latestSeen, latestWrote; byte[] latestLook;       // when the newest copy was last seen on the clipboard here, and written here
        HashSet<string> latestMarks = new HashSet<string>(), latestLoose = new HashSet<string>();
        readonly Dictionary<string, long> seenMarks = new Dictionary<string, long>();          // mark -> when (ms), of the last copies; memory only
        readonly Dictionary<string, double> seenRemote = new Dictionary<string, double>();      // keyed marks other members told of
        Dictionary<string, double> replaced = new Dictionary<string, double>();                 // mark -> when a copy stopped being the newest
        readonly Dictionary<string, double> copyIds = new Dictionary<string, double>();         // the ids of the last copies
        readonly Dictionary<string, long> memberSince = new Dictionary<string, long>();         // member -> when it joined while this machine ran (ms)
        string againId = ""; List<double> againAt = new List<double>();
        List<double> autoSent = new List<double>(); double slowedUntil;                         // the breaker: copies made here by themselves
        readonly Dictionary<string, List<double>> recvTimes = new Dictionary<string, List<double>>();   // ... and copies written from one machine
        Tuple<long, string, D, byte[]> held;        // a copy the breaker holds back
        Action offerHeld; long offerHeldCtr; string offerHeldOrigin;   // ... and one made here that waits to be sent, and the newest copy here when it began to wait
        bool otherHere;                              // the clipboard here holds something that was not sent
        // December 2026 (section 9b): copies older than 2 minutes, fetched by hand. `older`: what other members said they
        // still hold (member id -> the note); `asked`: copy id -> the member it was asked from; `olderToldId` and
        // `olderToldWho`: this machine's own copy that members were told about, and which members.
        readonly Dictionary<string, D> older = new Dictionary<string, D>();
        readonly Dictionary<string, string> asked = new Dictionary<string, string>();
        string olderToldId; HashSet<string> olderToldWho = new HashSet<string>();
        /// How new a copy must be to be sent by itself to a member that links: 2 minutes. A field so that the self-test can shorten it.
        public double CatchUpSecs = Limits.CatchUp;
        const double SameSeconds = 120, LooseSeconds = 10, StaleSeconds = 1.5, SeenSeconds = 86400, AgainGap = 5;
        const double BurstSentSecs = 3, BurstPause = 30, BurstRecvSecs = 2, BurstHold = 1;
        const int SeenMax = 50, AgainMax = 3, BurstSent = 5, BurstRecv = 5;
        /// Before December 2026 Macs that share Apple's clipboard got one copy between them. Now every Mac gets each copy directly.
        public bool AppleShares = false;
        int bleTesting;                       // Bluetooth speed tests running here: no dialing unknown devices meanwhile
        const double RepeatSeconds = 30;      // the same content from another machine this soon isn't written again
        long appliedCtr; string appliedOrigin = "";
        // 0.5.4: earlier numbers of the newest copy ("ctr origin"): the same copy came again before it was written.
        readonly HashSet<string> also = new HashSet<string>();
        bool IsNewest(long ctr, string origin) => (appliedCtr == ctr && appliedOrigin == origin) || also.Contains(ctr + " " + origin);
        readonly Dictionary<string, double> wrote = new Dictionary<string, double>();
        public LastCopy Last { get; private set; }
        public readonly Dictionary<string, double> BleRate = new Dictionary<string, double>();
        public const string MyOs = "windows";
        public readonly Dictionary<string, string> PeerOs = new Dictionary<string, string>();   // peer id -> its OS, from its hello
        sealed class BleDial { public string Mid; public DateTime Next = DateTime.MinValue; public int Fails; public DateTime Seen = DateTime.UtcNow; public string Why; }
        /// <summary>An unknown Bluetooth device gets this many tries, then this long (seconds) left alone (PROTOCOL.md section 6).</summary>
        public const int UnknownTries = 3, UnknownRest = 600;
        readonly Dictionary<string, BleDial> bleDev = new Dictionary<string, BleDial>();          // Bluetooth device -> dialing state
        readonly Dictionary<string, List<DateTime>> bleLinks = new Dictionary<string, List<DateTime>>();   // peer id -> link times
        public string LastSpeedNote;          // why the last speed test did not run, for the window
        readonly Dictionary<string, Tuple<string, DateTime?>> roleOverride = new Dictionary<string, Tuple<string, DateTime?>>();   // peer -> who connects (testing)
        readonly Dictionary<string, ManualResetEventSlim> probes = new Dictionary<string, ManualResetEventSlim>();
        sealed class SpeedRun { public int Size, Bytes; public DateTime T0 = DateTime.UtcNow; public List<Tuple<double, int>> Samples = new List<Tuple<double, int>> { Tuple.Create(0.0, 0) }; public volatile bool Stop; public ManualResetEventSlim Done = new ManualResetEventSlim(); }
        readonly Dictionary<string, SpeedRun> speedRuns = new Dictionary<string, SpeedRun>();     // speed tests this machine runs
        readonly Dictionary<string, int[]> speedIn = new Dictionary<string, int[]>();            // another machine's sending test: bytes, size
        readonly HashSet<string> speedStop = new HashSet<string>();                              // tests another machine asked us to stop

        public sealed class SpeedResult { public double? PingMs, Up, Down; public int UpSize, DownSize; public bool Fallback; }

        /// Round trip of one small message, in milliseconds, or null.
        public double? Ping(Session s, double timeout = 10)
        {
            var n = C.Hex(C.Random(4)); var ev = new ManualResetEventSlim();
            lock (probes) probes[n] = ev;
            var t0 = T.Now(); bool ok = false;
            try { s.SendJson(new D { ["t"] = "probe", ["n"] = n, ["want"] = 0 }); ok = ev.Wait(TimeSpan.FromSeconds(timeout)); } catch { }
            lock (probes) probes.Remove(n);
            return ok ? (T.Now() - t0) * 1000 : (double?)null;
        }

        /// Tests this member's connection of the given kind: ping, then sending, then receiving. Blocks.
        /// `progress(phase, done, total, rate, elapsed, note)` is called about five times a second; phase is "ping",
        /// "up" or "down" and rate is bytes per second over the last second. Null with no such connection.
        public SpeedResult SpeedTest(string mid, string kind, Action<string, int, int, double, double, string> progress = null, Func<bool> cancelled = null, bool checkStable = true)
        {
            progress = progress ?? ((a, b, c, d, e, f) => { });
            cancelled = cancelled ?? (() => false);
            var s = SessionFor(mid, kind);
            LastSpeedNote = null;
            if (s == null || !Limits.SpeedPlans.ContainsKey(kind)) return null;
            if (kind != "bluetooth") return RunSpeedTest(s, mid, kind, progress, cancelled);
            int n;
            lock (gate) n = bleLinks.TryGetValue(mid, out var bl) ? bl.Count(t => (DateTime.UtcNow - t).TotalSeconds < 60) : 0;
            if (n >= 3 && checkStable)
            {
                LastSpeedNote = $"not tested: the Bluetooth link to {NameOf(mid)} reconnected {n} times in the last minute. Try again when it has settled.";
                Log(new D { ["what"] = "speed test", ["src"] = kind, ["peer"] = mid, ["note"] = LastSpeedNote });
                return null;
            }
            // trace this machine and the other one while the test runs
            SetTrace(300, "Bluetooth speed test with " + NameOf(mid));
            try { s.SendJson(new D { ["t"] = "trace", ["secs"] = 300 }); } catch { }
            lock (gate) bleTesting++;
            try { return RunSpeedTest(s, mid, kind, progress, cancelled); }
            finally
            {
                lock (gate) bleTesting--;
                try { s.SendJson(new D { ["t"] = "trace", ["secs"] = 0 }); } catch { }
                SetTrace(0, "speed test finished");
            }
        }

        SpeedResult RunSpeedTest(Session s, string mid, string kind, Action<string, int, int, double, double, string> progress, Func<bool> cancelled)
        {
            var plan = Limits.SpeedPlans[kind];
            var res = new SpeedResult();
            progress("ping", 0, 0, 0, 0, "measuring the round trip");
            res.PingMs = Ping(s);
            progress("ping", 0, 0, 0, 0, res.PingMs.HasValue ? $"round trip {res.PingMs.Value:0} ms" : "no answer");
            foreach (var d in new[] { "up", "down" })
            {
                if (cancelled() || !IsLive(s)) continue;
                int size = plan.Item1;
                var r = SpeedRun1(s, d, size, plan.Item4, plan.Item3, true, progress, cancelled);
                if (r == -1) { res.Fallback = true; size = plan.Item2; r = SpeedRun1(s, d, size, plan.Item4, plan.Item3 * 3, false, progress, cancelled); }
                double? v = r > 0 ? r : (double?)null;
                if (d == "up") { res.Up = v; res.UpSize = size; } else { res.Down = v; res.DownSize = size; }
            }
            if (kind == "bluetooth" && res.Up.HasValue) lock (BleRate) BleRate[mid] = res.Up.Value;
            string F(double? v) => !v.HasValue ? "failed" : v.Value >= 1048576 ? $"{v.Value / 1048576:0.00} MB/s" : $"{v.Value / 1024:0.0} KB/s";
            Log(new D { ["what"] = "speed test", ["src"] = kind, ["peer"] = mid, ["note"] = (res.PingMs.HasValue ? $"ping {res.PingMs.Value:0} ms" + (kind == "bluetooth" ? $" ({BleGrade(res.PingMs.Value)} link)" : "") : "ping failed") + $", sending {F(res.Up)}, receiving {F(res.Down)}" + (res.Fallback ? " (slow link: smaller test)" : "") });
            return res;
        }

        /// One direction. Returns bytes per second, -1 when the first size would take longer than `limit`, 0 when it failed or was stopped.
        double SpeedRun1(Session s, string direction, int size, int piece, double limit, bool mayFallBack, Action<string, int, int, double, double, string> progress, Func<bool> cancelled)
        {
            var tid = C.Random(8); var h = C.Hex(tid);
            var st = new SpeedRun { Size = size };
            lock (speedRuns) speedRuns[h] = st;
            double result = 0;
            try
            {
                s.SendJson(new D { ["t"] = "speed", ["id"] = h, ["dir"] = direction, ["size"] = size, ["piece"] = piece });
                if (direction == "up")
                    T.Spawn(() =>
                    {
                        var zeros = new byte[piece];
                        try { for (int i = 0; i < size && !st.Stop; i += piece) s.SendChunk(tid, size - i >= piece ? zeros : new byte[size - i]); }
                        catch { st.Stop = true; }
                    });
                while (true)
                {
                    bool finished = st.Done.Wait(200);
                    double el = (DateTime.UtcNow - st.T0).TotalSeconds;
                    int done; Tuple<double, int> old;
                    lock (speedRuns) { done = st.Bytes; old = st.Samples.LastOrDefault(x => el - x.Item1 >= 1.0) ?? st.Samples[0]; }
                    double rate = el > old.Item1 ? (done - old.Item2) / (el - old.Item1) : 0;
                    progress(direction, done, size, rate, el, "");
                    if (s.Kind == "bluetooth") Trace("speed", $"{direction} {done} of {size} B at {el:0.0} s, {rate / 1024:0.0} KB/s over the last second");
                    if (finished) { result = el > 0 ? size / el : 0; return result; }
                    if (cancelled() || !IsLive(s)) return 0;
                    if (mayFallBack && el > Limits.SpeedCheckAfter && done > 0 && el * size / done > limit)
                    { progress(direction, done, size, rate, el, "slow link: trying a smaller test"); return -1; }
                    if ((done == 0 && el > 15) || el > Math.Max(limit * 3, 30)) return 0;
                }
            }
            catch { return 0; }
            finally
            {
                st.Stop = true;
                lock (speedRuns) speedRuns.Remove(h);
                if (result <= 0) try { s.SendJson(new D { ["t"] = "speed_stop", ["id"] = h }); } catch { }
            }
        }

        void SpeedServe(Session s, string h, int size, int piece)
        {
            var tid = C.Unhex(h); var zeros = new byte[piece];
            try
            {
                for (int i = 0; i < size; i += piece)
                {
                    lock (speedStop) if (speedStop.Contains(h)) break;
                    s.SendChunk(tid, size - i >= piece ? zeros : new byte[size - i]);
                }
            }
            catch { }
            lock (speedStop) speedStop.Remove(h);
        }
        public Invite Invite { get; private set; }
        public HoldState HoldOpen { get; private set; }
        public PortMapper PortMap;             // the router forward (PortMap.cs), set by the shell
        string whereSent;
        public readonly List<ITransport> Transports = new List<ITransport>();
        readonly List<D> logLines = new List<D>();
        public string LogPath;
        public volatile bool ShowContent, WatchOnly;
        /// Set by the network transport; told to members so they don't dial back.
        public int ListenPort;
        /// How long after writing text to the clipboard a change with the same content counts as our own echo.
        /// Longer on Windows, where the cloud clipboard can hand the same text back a few seconds later.
        public double EchoSeconds = 1.5;

        public Engine(Store store, IClipboardWriter clip, IEngineUI ui)
        {
            Store = store; Clip = clip; UI = ui; Me = store.Me;
            T.Spawn(() => { while (true) { Thread.Sleep(2500); Keepalive(); } });
            T.Spawn(() => { while (true) { Thread.Sleep(30000); try { WhereTick(); } catch { } } });
        }

        // ---- Bluetooth trace (runs on both machines during a Bluetooth speed test) ----------------------------
        DateTime traceUntil = DateTime.MinValue;
        int traceCount;
        const int TraceMax = 6000;
        public bool Tracing => DateTime.UtcNow < traceUntil && traceCount < TraceMax;

        /// One line of the Bluetooth trace, written only while a trace runs.
        public void Trace(string where, string detail)
        {
            if (!Tracing) return;
            Interlocked.Increment(ref traceCount);
            Log(new D { ["what"] = "ble trace", ["src"] = where, ["note"] = detail });
        }

        public void SetTrace(double secs, string why)
        {
            bool on = secs > 0;
            traceUntil = on ? DateTime.UtcNow.AddSeconds(secs) : DateTime.MinValue;
            if (on) traceCount = 0;
            List<Session> ble;
            lock (gate) ble = sessions.Values.SelectMany(x => x).Where(x => x.Kind == "bluetooth").ToList();
            foreach (var s in ble) s.Tracer = on ? (Action<string, string>)Trace : null;
            Log(new D { ["what"] = "ble trace", ["src"] = "trace", ["note"] = (on ? "on: " : "off: ") + why + string.Concat(ble.Select(s => $"; link to {NameOf(s.PeerId)} {s.Counters()}")) });
        }

        // seconds: of silence on a Bluetooth link before a ping; after that ping with no answer (a one-way link);
        // of silence before the link is dropped whatever else; and even while the ping waits behind a long send
        const double KeepaliveAfter = 10, OneWayAfter = 5, DeadAfter = 40, StuckAfter = 120;

        // A copy (or unlocking, waking, opening the paperclip) is the moment a lost link matters
        const double NudgeGap = 10, NudgeQuiet = 3, NudgeAnswer = 2, NudgeUnknownGap = 120;
        DateTime nudged = DateTime.MinValue, nudgedUnknown = DateTime.MinValue;

        /// Something the person did means a link is about to be needed (PROTOCOL.md section 3, reconnecting on use).
        /// Nothing happens when every member is linked and no link has gone quiet. Otherwise, at most once in NudgeGap:
        /// the network first (beacons now, the redial pause lifted, the missing members' last addresses dialed, quiet
        /// links pinged); NudgeAnswer later a quiet link that didn't answer is closed and remade over the network; and
        /// NudgeAnswer after that, Bluetooth only for members still not linked at all.
        public bool Nudge(string why)
        {
            var now = DateTime.UtcNow;
            if (Group == null || !Store.Bool("enabled")) return false;
            var ids = Members().Select(m => m.Str("id")).ToList();
            List<string> missing; List<Session> quiet;
            lock (gate)
            {
                if ((now - nudged).TotalSeconds < NudgeGap) return false;
                missing = ids.Where(mid => !(sessions.TryGetValue(mid, out var l) && l.Any(x => (now - x.LastRecv).TotalSeconds < 20))).ToList();
                quiet = sessions.Values.SelectMany(x => x).Where(x => (now - x.LastRecv).TotalSeconds > NudgeQuiet).ToList();
                if (missing.Count == 0 && quiet.Count == 0) return false;
                nudged = now;
            }
            var parts = new List<string>();
            if (missing.Count > 0) parts.Add($"{missing.Count} member{(missing.Count == 1 ? "" : "s")} not linked, calling now");
            if (quiet.Count > 0) parts.Add($"checking {quiet.Count} quiet link{(quiet.Count == 1 ? "" : "s")}");
            Log(new D { ["what"] = "nudge", ["note"] = why + ": " + string.Join(", ", parts) });
            foreach (var l in Transports.OfType<Lan>().ToList()) { try { l.CallOut(); } catch { } }
            foreach (var mid in missing) DialWhere(mid);
            var asked = DateTime.UtcNow;
            foreach (var s in quiet)
            {
                var sp = s; sp.LastPing = asked;
                T.Spawn(() => { try { sp.SendJson(new D { ["t"] = "probe", ["n"] = "keepalive", ["want"] = 0 }); sp.PingDone = DateTime.UtcNow; } catch { } });
            }
            T.Spawn(() => NudgeAfter(quiet, asked));
            return true;
        }

        void NudgeAfter(List<Session> quiet, DateTime asked)
        {
            Thread.Sleep(TimeSpan.FromSeconds(NudgeAnswer));
            foreach (var s in quiet.Where(x => x.LastRecv < asked))
            {
                Log(new D { ["what"] = s.Kind, ["peer"] = s.PeerId, ["note"] = "no answer to a check made on use, reconnecting" });
                try { s.Close(); } catch { }
                if (s.Kind == "network" && s.PeerId != null) DialWhere(s.PeerId);
            }
            Thread.Sleep(TimeSpan.FromSeconds(NudgeAnswer));
            var now = DateTime.UtcNow;
            var ids = Members().Select(m => m.Str("id")).ToList();
            HashSet<string> still; bool extra;
            lock (gate)
            {
                still = new HashSet<string>(ids.Where(mid => !(sessions.TryGetValue(mid, out var l) && l.Any(x => (now - x.LastRecv).TotalSeconds < 20))));
                if (still.Count == 0) return;
                foreach (var d in bleDev.Values.Where(d => d.Mid != null && still.Contains(d.Mid) && d.Next > now)) { d.Next = DateTime.MinValue; d.Fails = 0; d.Why = null; }
                extra = (now - nudgedUnknown).TotalSeconds >= NudgeUnknownGap;
                if (extra)
                {
                    nudgedUnknown = now;
                    foreach (var d in bleDev.Values.Where(d => d.Mid == null && d.Next > now)) { d.Next = DateTime.MinValue; d.Why = null; }
                }
            }
            Log(new D { ["what"] = "nudge", ["note"] = $"{still.Count} member{(still.Count == 1 ? "" : "s")} still off the network: Bluetooth may try now"
                        + (extra ? " (one more try for resting unknown devices)" : "") });
        }

        /// 0.4.21: the machine woke from sleep. Its links are dead though nothing says so yet: drop them all, so they
        /// are made again from the next beacon or Bluetooth scan (about 2 seconds) instead of after the keepalive gives up.
        public void Woke()
        {
            List<Session> all;
            lock (gate) all = sessions.Values.SelectMany(x => x).ToList();
            Log(new D { ["what"] = "woke", ["note"] = $"woke from sleep: reconnecting {all.Count} link{(all.Count == 1 ? "" : "s")}" });
            foreach (var s in all) { try { s.Close(); } catch { } }
            foreach (var t in Transports.ToList()) { try { t.GroupChanged(); } catch { } }
        }

        /// Bluetooth can stop carrying data, in one direction or both, without either side being told. A quiet link
        /// gets a ping; a link that doesn't answer is closed, so it is made again and the status shown is true.
        void Keepalive()
        {
            List<Session> ble;
            lock (gate) ble = sessions.Values.SelectMany(x => x).ToList();      // 0.4.21: network links too (sleep leaves them dead)
            var now = DateTime.UtcNow;
            foreach (var s in ble)
            {
                var quiet = (now - s.LastRecv).TotalSeconds;
                bool sendingPing = s.LastPing > s.PingDone && s.LastPing > s.LastRecv;
                if (quiet > StuckAfter || (quiet > DeadAfter && !sendingPing))
                {
                    Log(new D { ["what"] = s.Kind, ["peer"] = s.PeerId, ["note"] = $"no answer for {quiet:0} s, reconnecting ({s.Counters()})" });
                    s.Close();
                }
                else if (s.PingDone > s.LastRecv && (now - s.PingDone).TotalSeconds > OneWayAfter)
                {
                    Log(new D { ["what"] = s.Kind, ["peer"] = s.PeerId, ["note"] = $"one-way link: no answer to a ping sent {(now - s.PingDone).TotalSeconds:0} s ago, reconnecting ({s.Counters()})" });
                    s.Close();
                }
                else if (quiet > KeepaliveAfter && (now - s.LastPing).TotalSeconds > KeepaliveAfter)
                {
                    s.LastPing = now;
                    var ss = s;
                    T.Spawn(() => { try { ss.SendJson(new D { ["t"] = "probe", ["n"] = "keepalive", ["want"] = 0 }); ss.PingDone = DateTime.UtcNow; } catch { } });
                }
            }
        }

        // ---- Bluetooth: who connects to whom -------------------------------------------------------------
        /// Which side of a Bluetooth link to this member should do the connecting. A Mac can't ask for a faster
        /// connection and Windows can, so a Mac lets a Windows or Linux machine connect to it; otherwise the member
        /// with the smaller id connects.
        public bool PrefersMeCentral(string mid)
        {
            lock (gate) if (RoleFixed(mid)) return roleOverride[mid].Item1 == MeId;
            string po = OsOf(mid);
            if (MyOs != "mac" && po == "mac") return true;
            if (MyOs == "mac" && po != null && po != "mac") return false;
            return string.CompareOrdinal(MeId, mid) < 0;
        }

        /// A member's OS: from its hello, else from its member entry.
        public string OsOf(string mid)
        {
            lock (gate) if (PeerOs.TryGetValue(mid, out var o)) return o;
            var g = Group;
            var p = g != null && GM(g).TryGetValue(mid, out var v) && v is D m ? m.Str("platform") : null;
            return p == "mac" || p == "windows" || p == "linux" || p == "ios" || p == "android" ? p : null;
        }

        /// 0.4.13: between two PCs Bluetooth is a fallback only. One side has to be the Windows peripheral, which
        /// backs up; with a live network link there is no Bluetooth at all, and without one only the side with the
        /// lower id connects (no "leaving it 20 s" and then both trying). Call with the gate held.
        bool PcPair(string mid) { var o = OsOf(mid); return MyOs != "mac" && o != null && o != "mac" && !RoleFixed(mid); }
        bool NetworkUp(string mid, DateTime now) =>
            sessions.TryGetValue(mid, out var l) && l.Any(x => x.Kind == "network" && (now - x.LastRecv).TotalSeconds < 60);

        const double YieldSeconds = 20;   // how long the side that shouldn't connect waits for the other one to

        /// Asked by the Bluetooth transport before it connects to a machine advertising our group: whether to connect
        /// now. Spaces out attempts after short-lived links, doesn't dial a member we already have a live link to,
        /// and lets the preferred side connect first. Logs only when the answer changes.
        bool AllBleLinked(DateTime now)      // call with gate held
        {
            var ms = Members();
            return ms.Count > 0 && ms.All(m => sessions.TryGetValue(m.Str("id"), out var ml) && ml.Any(x => (now - x.LastRecv).TotalSeconds < 20));      // Bluetooth or network
        }

        /// Asked about once a second by the Bluetooth transport while a connection it started is still being set up:
        /// false cancels it. A device not yet known to be a member is given up once every member is linked, or while a
        /// Bluetooth speed test runs, so it doesn't take radio time from the links in use.
        public bool BleKeepDialing(string dev)
        {
            lock (gate)
            {
                if (bleDev.TryGetValue(dev, out var d) && d.Mid != null) return true;
                return !(bleTesting > 0 || AllBleLinked(DateTime.UtcNow));
            }
        }

        /// How fast a Bluetooth link is running, from the round trip of a small message (about one connection interval:
        /// 18 ms at 15 ms and 63-70 ms at 60 ms in tests). The same on every system.
        public static string BleGrade(double pingMs) => pingMs < 30 ? "fast" : pingMs <= 50 ? "ok" : "slow";

        public bool BleMayDial(string dev)
        {
            var now = DateTime.UtcNow;
            string why, text, mid; bool changed;
            lock (gate)
            {
                if (!bleDev.TryGetValue(dev, out var d)) bleDev[dev] = d = new BleDial();
                mid = d.Mid;
                if (now < d.Next) { why = "wait"; text = $"waiting {(d.Next - now).TotalSeconds:0} s before connecting again"; }
                else if (mid != null && sessions.TryGetValue(mid, out var l) && l.Any(x => x.Kind == "bluetooth" && (now - x.LastRecv).TotalSeconds < 20)) { why = "linked"; text = "already linked"; }
                else if (mid == null && AllBleLinked(now)) { why = "unknown"; text = "not trying an unknown device: every member is already linked"; }
                else if (mid == null && bleTesting > 0) { why = "unknown"; text = "not trying an unknown device during a Bluetooth speed test"; }
                // The network already links this member: Bluetooth is only the fallback (any member, Dec 20; was two PCs only)
                else if (mid != null && NetworkUp(mid, now)) { why = "pcnet"; text = "not connecting: the network links us, Bluetooth is the fallback"; }
                else if (mid != null && PcPair(mid) && !PrefersMeCentral(mid)) { why = "yield"; text = "the other PC connects (the one with the lower id)"; }
                else if (mid != null && !PrefersMeCentral(mid) && RoleFixed(mid)) { why = "yield"; text = "the other side connects (Bluetooth role set for testing)"; }
                else if (mid != null && !PrefersMeCentral(mid) && (now - d.Seen).TotalSeconds < YieldSeconds) { why = "yield"; text = $"leaving it {YieldSeconds:0} s to connect to us first"; }
                else { why = "dial"; text = "connecting"; }
                changed = why != d.Why;
                d.Why = why;
            }
            if (changed) Log(new D { ["what"] = "bluetooth", ["peer"] = mid, ["note"] = $"device {Tail(dev)}: {text}" });
            return why == "dial";
        }

        static string Tail(string s) => s.Length > 8 ? s.Substring(s.Length - 8) : s;

        /// Told by the Bluetooth transport when a link it made ends (or never got going).
        public void BleDialDone(string dev, Pipe pipe, DateTime started)
        {
            var now = DateTime.UtcNow;
            var mid = pipe?.PeerId;
            var lasted = (now - started).TotalSeconds;
            int wait; bool rest = false;
            lock (gate)
            {
                if (!bleDev.TryGetValue(dev, out var d)) bleDev[dev] = d = new BleDial();
                if (mid != null) d.Mid = mid;
                // a link that got going and lasted resets the wait; a slow failure counts as a failure
                if (mid != null && lasted >= 10) { d.Fails = 0; wait = 1; } else { d.Fails++; wait = Math.Min(30, 1 << Math.Min(d.Fails, 5)); }
                // a device not known to be a member that made no link 3 times is left alone for 10 minutes, then tried
                // again only if it is still advertising
                if (d.Mid == null && mid == null && d.Fails >= UnknownTries) { wait = UnknownRest; d.Fails = 0; rest = true; }
                d.Next = now.AddSeconds(wait); d.Seen = now; d.Why = null;
            }
            Log(new D { ["what"] = "bluetooth", ["peer"] = mid, ["note"] = rest
                ? $"device {Tail(dev)}: no link made after {UnknownTries} tries, leaving it alone for {UnknownRest / 60} minutes"
                : $"device {Tail(dev)}: {(mid == null ? "no link made" : "link ended")} after {lasted:0.0} s, next try in {wait} s" });
        }

        // ---- Bluetooth roles, for testing (PROTOCOL.md: ble_role) ----------------------------------------------
        bool RoleFixed(string mid)
        {
            lock (gate) return roleOverride.TryGetValue(mid, out var o) && (!o.Item2.HasValue || DateTime.UtcNow < o.Item2.Value);
        }

        /// Which member connects over Bluetooth to `mid`: a member id, or "" for automatic; secs 0 = until changed.
        /// Both machines are told, the link in the wrong role is closed, and the side that should connect dials at once.
        public void SetBleRole(string mid, string central, double secs = 0, bool afterTest = false)
        {
            Session s;
            lock (gate)
            {
                var l = sessions.TryGetValue(mid, out var ll) ? ll : new List<Session>();
                s = l.FirstOrDefault(x => x.Kind == "network") ?? l.FirstOrDefault(x => x.Kind == "bluetooth");
            }
            var msg = new D { ["t"] = "ble_role", ["central"] = central, ["secs"] = secs };
            if (afterTest) msg["after_test"] = true;
            if (s != null) try { s.SendJson(msg); } catch { }
            ApplyRole(mid, central, secs, "set here");
        }

        void ApplyRole(string mid, string central, double secs, string why)
        {
            List<Session> wrong;
            lock (gate)
            {
                if (string.IsNullOrEmpty(central)) roleOverride.Remove(mid);
                else roleOverride[mid] = Tuple.Create(central, secs > 0 ? DateTime.UtcNow.AddSeconds(secs) : (DateTime?)null);
                foreach (var d in bleDev.Values) { d.Next = DateTime.MinValue; d.Fails = 0; d.Seen = DateTime.UtcNow; d.Why = null; }
                wrong = string.IsNullOrEmpty(central) || !sessions.TryGetValue(mid, out var l) ? new List<Session>()
                    : l.Where(x => x.Kind == "bluetooth" && x.Initiator != (central == MeId)).ToList();
            }
            var who = string.IsNullOrEmpty(central) ? "automatic" : central == MeId ? "this machine connects" : NameOf(mid) + " connects";
            Log(new D { ["what"] = "bluetooth", ["peer"] = mid, ["note"] = $"Bluetooth role: {who}" + (!string.IsNullOrEmpty(central) && secs > 0 ? $" for {secs:0} s" : "") + $" ({why})" });
            foreach (var x in wrong)
            {
                Log(new D { ["what"] = "bluetooth", ["peer"] = mid, ["note"] = "closing the Bluetooth link to swap roles" });
                x.Close();
            }
        }

        public string BleRoleSetting { get { var v = Store.Str("ble_role"); return v == "me" || v == "other" ? v : "auto"; } }

        /// The testing menu's Bluetooth role, for every member: "auto", "me" (this machine connects) or "other".
        public void SetBleRoleSetting(string v)
        {
            Store.Set("ble_role", v);
            foreach (var m in Members()) { var id = m.Str("id"); SetBleRole(id, v == "auto" ? "" : v == "me" ? MeId : id); }
        }

        /// Bluetooth speed test with the current roles, then with the other member connecting, then automatic again.
        public List<Tuple<string, SpeedResult>> SpeedTestBothRoles(string mid, Action<string, int, int, double, double, string> progress = null, Func<bool> cancelled = null)
        {
            progress = progress ?? ((a, b, c, d, e2, f) => { });
            cancelled = cancelled ?? (() => false);
            var outp = new List<Tuple<string, SpeedResult>>();
            var s = SessionFor(mid, "bluetooth");
            if (s == null) return outp;
            bool firstMe = s.Initiator;
            var order = new[] { firstMe, !firstMe };
            for (int i = 0; i < 2; i++)
            {
                bool meConnects = order[i];
                var who = (meConnects ? Me.Str("name") : NameOf(mid)) + " connects";
                if (i == 1)
                {
                    if (cancelled()) break;
                    progress("ping", 0, 0, 0, 0, "swapping roles: " + who);
                    SetBleRole(mid, meConnects ? MeId : mid, 180);
                    var t0 = DateTime.UtcNow; bool up = false;
                    while ((DateTime.UtcNow - t0).TotalSeconds < 30 && !cancelled())
                    {
                        var x = SessionFor(mid, "bluetooth");
                        if (x != null && x.Initiator == meConnects) { up = true; break; }
                        Thread.Sleep(500);
                    }
                    if (!up) { outp.Add(Tuple.Create(who, (SpeedResult)null)); LastSpeedNote = who.Replace(" connects", "") + " couldn't connect within 30 s"; break; }
                    Thread.Sleep(2000);
                }
                outp.Add(Tuple.Create(who, SpeedTest(mid, "bluetooth", progress, cancelled, false)));
            }
            // 0.4.14: a Bluetooth test always ends in automatic roles, here and on the other machine
            if (BleRoleSetting != "auto") Store.Set("ble_role", "auto");
            SetBleRole(mid, "", 0, true);
            string F(double? v) => v.HasValue && v.Value > 0 ? $"{v.Value / 1024:0.0} KB/s" : "failed";
            Log(new D { ["what"] = "speed test", ["src"] = "bluetooth", ["peer"] = mid, ["note"] = "both roles: " + string.Join(" · ", outp.Select(o =>
                o.Item2 == null ? o.Item1 + ": not tested" : $"{o.Item1}: {Me.Str("name")} sends {F(o.Item2.Up)}, receives {F(o.Item2.Down)}")) });
            return outp;
        }

        /// The menu's Bluetooth trace item: five minutes of trace on this machine, or off.
        public void TraceToggle()
        {
            if (Tracing) SetTrace(0, "stopped from the menu"); else SetTrace(300, "started from the menu for 5 minutes");
        }

        // ---- reachable from other networks (0.4.11) ----
        public bool ReachableEnabled => !(Store.Get("reachable") is bool b) || b;

        public void SetReachable(bool on) { Store.Set("reachable", on); PortMap?.Poke(); }

        public void ReachChanged(PortMapper pm)
        {
            string note;
            switch (pm.State)
            {
                case "ok": note = $"reachable from other networks at {pm.Address} ({pm.How})"; break;
                case "manual": note = $"the router did not forward a port: forward TCP {ListenPort} to this machine by hand"; break;
                case "shared": note = $"not reachable from other networks: the router's address {pm.PublicIp} is shared by the internet provider or by another router"; break;
                case "trying": note = "asking the router to forward a port"; break;
                default: note = "reachable from other networks: off"; break;
            }
            Log(new D { ["what"] = "reachable", ["note"] = note });
            SendWhere();
            UI?.StateChanged();
        }

        /// For the menu.
        public string ReachText
        {
            get
            {
                var pm = PortMap;
                if (!ReachableEnabled || pm == null) return "Off";
                switch (pm.State)
                {
                    case "ok": return "Yes, at " + pm.Address;
                    case "trying": return "Asking the router...";
                    case "manual": return $"Router won't forward: forward TCP {ListenPort} to this PC";
                    case "shared": return "No: the internet address is shared (provider or second router)";
                    default: return "Off";
                }
            }
        }

        /// The `where` note: where members can reach this machine directly (PROTOCOL.md section 8).
        public D MyWhere()
        {
            // IPv4 (up to 8) first, then up to 4 IPv6 as [addr]:port, which receivers from before IPv6 drop
            var lan = ListenPort > 0 ? ClipBridge.PortMap.LocalAddresses().Take(8).Select(a => (object)$"{a}:{ListenPort}")
                .Concat(ClipBridge.PortMap.LocalAddresses6().Select(a => (object)$"[{a}]:{ListenPort}")).ToList() : new List<object>();
            var pub = ReachableEnabled ? PortMap?.Address : null;
            return new D { ["t"] = "where", ["lan"] = lan, ["pub"] = pub };
        }

        static string WhereKey(D w) => string.Join(",", (w["lan"] as List<object> ?? new List<object>()).Select(x => x.ToString())) + "|" + (w["pub"] as string ?? "");

        // ---- extensions (PROTOCOL.md section 14) ----------------------------------------------------------
        /// Small messages of another feature of the app that hosts ClipBridge, carried on the member sessions: a
        /// name saying whose they are and a small body. Members that don't know the name ignore them.
        public Action<string, string, D> OnExt;
        /// A member's session is up and it has said hello.
        public Action<string> OnPeerUp;
        /// A member's last session has gone.
        public Action<string> OnPeerDown;

        /// Send an extension message to one member (or to every connected member when peer is null). One link per
        /// member, the network's before Bluetooth. Bodies are kept small: nothing over 1024 bytes is sent.
        public void SendExt(string ns, D body, string peer = null)
        {
            if (System.Text.Encoding.UTF8.GetByteCount(J.Write(body)) > 1024) return;
            var targets = new List<Session>();
            lock (gate)
            {
                foreach (var kv in sessions)
                {
                    if (peer != null && kv.Key != peer) continue;
                    var s = kv.Value.FirstOrDefault(x => x.Kind == "network") ?? kv.Value.FirstOrDefault();
                    if (s != null) targets.Add(s);
                }
            }
            var msg = new D { ["t"] = "ext", ["ns"] = ns, ["b"] = body };
            foreach (var s in targets) { var ss = s; T.Spawn(() => { try { ss.SendJson(msg); } catch { } }); }
        }

        void SendWhere()
        {
            var w = MyWhere();
            whereSent = WhereKey(w);
            List<Session> targets;
            lock (gate) targets = sessions.Values.Where(l => l.Count > 0).Select(l => l[0]).ToList();
            foreach (var s in targets) try { s.SendJson(w); } catch { }
        }

        static bool AddrOk(string a) => NetAddr.ParseHostPort(a) != null;

        void GotWhere(string mid, D m)
        {
            var lan = ((m.TryGetValue("lan", out var lo) ? lo : null) as System.Collections.IEnumerable)?.Cast<object>().Select(x => x as string).Where(AddrOk).ToList() ?? new List<string>();
            lan = lan.Where(x => !x.StartsWith("[")).Take(8).Concat(lan.Where(x => x.StartsWith("[")).Take(4)).ToList();
            var pub = m.Str("pub"); if (!AddrOk(pub)) pub = null;
            var addrs = Store.Get("addrs") as D ?? new D();
            var old = addrs.TryGetValue(mid, out var ov) ? ov as D : null;
            var oldLan = ((old != null && old.TryGetValue("lan", out var ol) ? ol : null) as System.Collections.IEnumerable)?.Cast<object>().Select(x => x as string).ToList() ?? new List<string>();
            if (!oldLan.SequenceEqual(lan) || (old?.Str("pub") ?? "") != (pub ?? ""))
            {
                var all = lan.Concat(pub != null ? new[] { pub } : new string[0]).ToList();
                Log(new D { ["what"] = "where", ["peer"] = mid, ["note"] = "reachable at " + (all.Count == 0 ? "no address" : string.Join(", ", all)) });
            }
            var e = new D { ["lan"] = lan.Cast<object>().ToList(), ["at"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds() };
            if (pub != null) e["pub"] = pub;
            addrs[mid] = e;
            Store.Set("addrs", addrs);
            if (!HasSession(mid, "network")) DialWhere(mid);
        }

        /// Tries a member's addresses from its last `where` note: local IPv4, then local IPv6, then the public one.
        void DialWhere(string mid)
        {
            var lanT = Transports.OfType<Lan>().FirstOrDefault();
            var a = (Store.Get("addrs") as D)?.TryGetValue(mid, out var v) == true ? v as D : null;
            if (lanT == null || a == null) return;
            var list = ((a.TryGetValue("lan", out var l) ? l : null) as System.Collections.IEnumerable)?.Cast<object>().Select(x => x as string).ToList() ?? new List<string>();
            list = list.Where(x => x != null && !x.StartsWith("[")).Concat(list.Where(x => x != null && x.StartsWith("["))).ToList();
            if (AddrOk(a.Str("pub"))) list.Add(a.Str("pub"));
            foreach (var addr in list)
            {
                var hp = NetAddr.ParseHostPort(addr);
                if (hp != null) lanT.Connect(hp.Item1, hp.Item2);
            }
        }

        /// Every 30 s: send the `where` note again if this machine's addresses changed, and dial members that have no
        /// network connection at the addresses they last gave.
        void WhereTick()
        {
            if (Group == null) return;
            if (WhereKey(MyWhere()) != whereSent) SendWhere();
            foreach (var m in Members()) if (!HasSession(m.Str("id"), "network")) DialWhere(m.Str("id"));
        }

        public double KeepSeconds { get { var v = Store.Int("keep_time"); return Math.Max(30, Math.Min(Limits.KeepMax, v == 0 ? Limits.KeepDefault : v)); } }

        static int Cmp(long c1, string o1, long c2, string o2) => c1 != c2 ? c1.CompareTo(c2) : string.CompareOrdinal(o1, o2);

        // ---- group ---------------------------------------------------------------------------------------
        public D Group => Store.Group;
        public byte[] GroupSecret() { var g = Group; return g == null ? null : C.Unb64(g.Str("secret")); }
        static D GM(D g) => g.Dict("members") ?? new D();
        static D GR(D g) => g.Dict("removed") ?? new D();

        public List<D> Members()
        {
            var g = Group; var o = new List<D>();
            if (g == null) return o;
            var rem = GR(g);
            foreach (var v in GM(g).Values) if (v is D m && !rem.ContainsKey(m.Str("id")) && m.Str("id") != MeId) o.Add(m);
            return o.OrderBy(m => m.Str("name"), StringComparer.Ordinal).ToList();
        }

        public byte[] LookupSignPub(string mid)
        {
            var g = Group;
            if (g == null || GR(g).ContainsKey(mid)) return null;
            var m = GM(g).Dict(mid);
            return m == null ? null : C.Unb64(m.Str("sign_pub"));
        }

        public void CreateGroup()
        {
            lock (gate)
            {
                if (Group == null)
                    Store.Set("group", new D { ["id"] = C.Hex(C.Random(16)), ["secret"] = C.B64(C.Random(32)), ["members"] = new D { [MeId] = Me }, ["removed"] = new D(), ["ctr"] = 0 });
            }
            GroupDidChange();
        }

        public void LeaveGroup()
        {
            List<Session> all;
            lock (gate) { Store.Set("group", null); all = sessions.Values.SelectMany(x => x).ToList(); sessions.Clear(); }
            foreach (var s in all) s.Close();
            GroupDidChange();
        }

        public void RemoveMember(string mid)
        {
            List<Session> gone;
            lock (gate)
            {
                var g = Group;
                if (g == null || mid == MeId) return;
                var rem = GR(g); rem[mid] = T.NowMs(); g["removed"] = rem;
                Store.Set("group", g);
                sessions.TryGetValue(mid, out gone); sessions.Remove(mid);
            }
            gone = gone ?? new List<Session>();
            BroadcastMembers(null, gone);
            foreach (var s in gone) s.Close();
            GroupDidChange();
        }

        D Bundle()
        {
            var g = Group;
            if (g == null) return new D();
            return new D { ["t"] = "members", ["group_id"] = g.Str("id"), ["members"] = GM(g).Values.ToList(), ["removed"] = GR(g) };
        }

        public void MergeMembers(D msg, string from)
        {
            bool changed = false, removedMe; var drop = new List<Session>();
            lock (gate)
            {
                var g = Group;
                if (g == null || msg.Str("group_id") != g.Str("id")) return;
                D mem = GM(g), rem = GR(g);
                foreach (var e in msg.List("members"))
                {
                    var id = e.Str("id"); byte[] sp = C.Unb64(e.Str("sign_pub")), ap = C.Unb64(e.Str("agree_pub"));
                    if (sp == null || ap == null || sp.Length != 65 || ap.Length != 65 || id != C.MemberId(sp, ap) || mem.ContainsKey(id)) continue;
                    mem[id] = new D { ["id"] = id, ["sign_pub"] = e.Str("sign_pub"), ["agree_pub"] = e.Str("agree_pub"), ["name"] = e.Str("name"), ["platform"] = e.Str("platform"), ["added"] = e.Int("added") };
                    if (!memberSince.ContainsKey(id)) memberSince[id] = T.NowMs();
                    changed = true;
                }
                var r = msg.Dict("removed");
                if (r != null) foreach (var kv in r) if (!rem.ContainsKey(kv.Key)) { rem[kv.Key] = Convert.ToInt64(kv.Value); changed = true; }
                if (changed) { g["members"] = mem; g["removed"] = rem; Store.Set("group", g); }
                removedMe = rem.ContainsKey(MeId);
                foreach (var mid in rem.Keys.ToList()) if (sessions.TryGetValue(mid, out var l)) { drop.AddRange(l); sessions.Remove(mid); }
            }
            foreach (var s in drop) s.Close();
            if (removedMe) { LeaveGroup(); UI?.RemovedFromGroup(); }
            else if (changed) { BroadcastMembers(from, null); GroupDidChange(); }
        }

        void BroadcastMembers(string skip, List<Session> also)
        {
            if (Group == null) return;
            var msg = Bundle();
            List<Session> targets;
            lock (gate) targets = (also ?? new List<Session>()).Concat(sessions.Where(kv => kv.Key != skip && kv.Value.Count > 0).Select(kv => kv.Value[0])).ToList();
            foreach (var s in targets) try { s.SendJson(msg); } catch { }
        }

        void GroupDidChange() { foreach (var t in Transports.ToList()) try { t.GroupChanged(); } catch { } UI?.StateChanged(); }

        // ---- pairing -------------------------------------------------------------------------------------
        public string StartInvite()
        {
            if (Group == null) CreateGroup();
            var code = C.NewCode();
            Invite = new Invite { Code = code, Key = C.InviteKey(code), Until = T.Now() + Limits.Invite };
            InviteDidChange();
            return code;
        }

        public void CancelInvite() { Invite = null; InviteDidChange(); }

        public Invite InviteOpen()
        {
            var inv = Invite;
            if (inv != null && T.Now() > inv.Until) { Invite = null; InviteDidChange(); return null; }
            return inv;
        }

        void InviteDidChange() { foreach (var t in Transports.ToList()) try { t.InviteChanged(); } catch { } UI?.StateChanged(); }

        /// Inviter side: a pipe whose first frame is 0x21. Blocks until done.
        public void HandlePairingPipe(Pipe pipe)
        {
            var inv = InviteOpen();
            if (inv == null) { pipe.Close(); return; }
            var hs = new PairingInviter(pipe, inv.Key, Me, Store.Sign);
            try { hs.Start(); }
            catch (Exception e)
            {
                if (e.Message.Contains("wrong code") && Invite != null) { Invite.Tries++; if (Invite.Tries >= Limits.InviteTries) CancelInvite(); }
                Log(new D { ["what"] = "refused", ["src"] = pipe.Kind, ["note"] = "pairing: " + e.Message });
                pipe.Close();
                return;
            }
            var done = new ManualResetEventSlim(); bool ok = false;
            if (UI != null) { UI.JoinRequest(hs.Peer, hs.Sas, a => { ok = a; done.Set(); }); done.Wait(TimeSpan.FromSeconds(Limits.Invite + 60)); }
            try
            {
                if (ok) { Admit(hs, pipe); CancelInvite(); }
                else hs.Decline();
            }
            finally { pipe.Close(); }
        }

        // ---- pairing by holding keys (0.4.21); hold.py is the reference ----
        /// Shown with the 6-digit number: whose group it will be.
        public string HoldNote()
        {
            var f = HoldOpen?.Current?.Chosen; if (f == null) return "";
            if (f.Role == "J") return f.Flag == 1 ? "This PC joins the other machine's group." : "";
            var names = Members().Select(m => m.Str("name")).Where(n => n != "").ToList();
            return names.Count == 0 ? "" : "It joins your group: " + string.Join(", ", names) + ".";
        }

        /// The pairing screen has been open with nothing pressed for too long: the shell closes it.
        public bool HoldIdle { get { var h = HoldOpen; return h != null && !h.Busy && HoldState.Clock() - h.Used > Hold.IdleSecs; } }

        public void OpenHold() { HoldOpen = new HoldState(); InviteDidChange(); }
        public void CloseHold() { HoldOpen = null; InviteDidChange(); }

        /// 1 when this machine is in a group with other machines (it then brings the other one in).
        public byte HoldFlag() => (byte)(Members().Count > 0 ? 1 : 0);

        /// A machine whose pairing screen is open: from a network beacon (with its address) or a Bluetooth
        /// advertisement (without). Counted once whichever way it was seen.
        public void HoldSeen(byte flag, byte[] sid, string ip = null, int port = 0, double? rssi = null)
        {
            var h = HoldOpen; if (h == null || C.Eq(sid, h.Sid)) return;
            bool isNew;
            lock (h.Peers)
            {
                var k = C.Hex(sid);
                h.Peers.TryGetValue(k, out var old);
                isNew = old == null || T.Now() - old.At >= Hold.ReadySecs;
                h.Peers[k] = new HoldState.Peer { Ip = ip ?? old?.Ip, Port = ip != null ? port : (old?.Port ?? 0), Flag = flag, Sid = sid, At = T.Now(), Ble = (old?.Ble ?? false) || ip == null, Rssi = rssi ?? old?.Rssi };
            }
            if (isNew) UI?.StateChanged();
        }

        public void CodeSeen(byte[] instance) { var h = HoldOpen; if (h != null) lock (h.Codes) h.Codes[C.Hex(instance)] = T.Now(); }

        /// What the radar shows. The distance comes from the last ping, or for machines not yet paired from the
        /// Bluetooth signal strength; failing both, from how the machine is linked.
        public List<RadarBlip> Radar(bool pairing)
        {
            var o = new List<RadarBlip>();
            foreach (var m in Members())
            {
                var id = m.Str("id"); List<Session> ss;
                lock (gate) ss = sessions.TryGetValue(id, out var l) ? l.ToList() : new List<Session>();
                bool ble = ss.Any(x => x.Kind == "bluetooth"), net = ss.Any(x => x.Kind == "network");
                var rtts = ss.Where(x => x.RttMs.HasValue).Select(x => x.RttMs.Value).ToList();
                o.Add(new RadarBlip { Key = id, Label = m.Str("name"), Kind = "member", Link = net ? "network" : ble ? "bluetooth" : null,
                                      Radius = rtts.Count > 0 ? Hold.RadiusForPing(rtts.Min()) : ble ? 0.34 : net ? 0.62 : 0.94 });
            }
            var h = HoldOpen;
            if (pairing && h != null)
            {
                foreach (var p in HoldReady())
                    o.Add(new RadarBlip { Key = C.Hex(p.Sid), Label = "ready to pair", Kind = "ready", Link = p.Rssi.HasValue ? "bluetooth" : "network",
                                          Radius = p.Rssi.HasValue ? Hold.RadiusForRssi(p.Rssi.Value) : 0.5 });
                lock (h.Codes)
                    foreach (var kv in h.Codes.Where(kv => T.Now() - kv.Value < Hold.ReadySecs))
                        o.Add(new RadarBlip { Key = kv.Key, Label = "showing a code", Kind = "code", Link = "network", Radius = 0.55 });
            }
            return o;
        }

        /// The Bluetooth service id to advertise while the pairing screen is open.
        public string HoldBleUuid() { var h = HoldOpen; return h == null ? null : h.Pair ?? Hold.PresenceUuid(HoldFlag(), h.Sid); }

        /// The id this machine answers as the inviter while a try runs (so it waits for the joiner to speak).
        public string HoldInviterUuid() { var h = HoldOpen; return h != null && h.Role == "V" ? h.Pair : null; }

        /// The other machines on their pairing screen right now that this one could pair with: two machines that are both in
        /// a group with others can't.
        public List<HoldState.Peer> HoldReady()
        {
            var h = HoldOpen; if (h == null) return new List<HoldState.Peer>();
            var mine = HoldFlag();
            lock (h.Peers) return h.Peers.Values.Where(p => T.Now() - p.At < Hold.ReadySecs && !(mine == 1 && p.Flag == 1)).ToList();
        }

        /// V (lets the other one in) or J, towards one other machine; null when the two can't pair.
        string HoldRole(HoldState h, byte flag, byte[] sid)
        {
            var mine = HoldFlag();
            if (mine == 1 && flag == 1) return null;
            return (mine != flag ? mine == 1 : Compare(h.Sid, sid) > 0) ? "V" : "J";
        }

        static int WrongBy(HoldState h, byte[] sid) { lock (h.Peers) return h.Wrong.TryGetValue(C.Hex(sid), out var n) ? n : 0; }

        /// The key was just let go. `done(result, note)` is called once, from another thread, with result "paired", "miss" (try
        /// again: note says why), "closed" (the pairing screen is over) or "refused" (nothing tried). A key is easy to guess, so
        /// after a match `ask(peer, number, respond)` is called on BOTH machines, from another thread, and neither pairs before
        /// its own person has said the numbers match.
        public void HoldRelease(int[] keysIn, int ms, Action<string, string> done, Action<D, string, Action<bool>> ask = null)
        {
            var h = HoldOpen;
            if (h == null) { done("refused", "The pairing screen is closed."); return; }
            if (h.Busy) return;
            h.Used = HoldState.Clock();
            var keys = keysIn.Distinct().OrderBy(x => x).ToArray();
            if (keys.Length == 2 && keys.All(Hold.Keys.Contains)) { done("refused", "Use one key: the same one on both machines."); return; }
            if (keys.Length != 1 || !keys.All(Hold.Keys.Contains)) { done("refused", "Use a number key on the top row."); return; }
            if (ms < Hold.MinMs) { done("refused", "Hold the key a little longer, then let go of both together."); return; }
            var ready = HoldReady();
            if (ready.Count == 0)
            {
                bool both; lock (h.Peers) both = h.Peers.Values.Any(p => T.Now() - p.At < Hold.ReadySecs);
                done("refused", both ? "Both machines are already in a group with other machines." : "No other machine is on its pairing screen."); return;
            }
            var up = HoldState.Clock();
            var att = new HoldState.Attempt { Cands = Hold.Candidates(keys, ms), Up = up, Down = up - ms / 1000.0, Ask = ask };
            var near = ready.Where(p => p.Ble).OrderByDescending(p => p.Rssi ?? -999).FirstOrDefault();
            if (near != null)                                   // Bluetooth: one pair at a time, the machine heard loudest
            {
                h.Pair = Hold.PairUuid(h.Sid, near.Sid); h.Role = HoldRole(h, near.Flag, near.Sid);
                if (near.Ip == null) att.Wait = Hold.WaitSecs + Hold.BleExtra;
                att.Near = near.Sid;
            }
            lock (h.OneLock)
            {
                if (h.Busy) { h.Pair = null; h.Role = null; return; }     // December 2026: Pair from the other machine got in first
                h.Current = att; h.Busy = true;
            }
            InviteDidChange();                                  // Bluetooth: advertise and scan for the pair's id
            T.Spawn(() => HoldRound(h, att, ready, done));
        }

        /// One press: finds which machine pressed with us, checks the number with the person, and pairs.
        void HoldRound(HoldState h, HoldState.Attempt att, List<HoldState.Peer> ready, Action<string, string> done)
        {
            Action<string, string, string> finish = (result, why, note) =>
            {
                h.Busy = false; h.Current = null;
                h.Pair = null; h.Role = null;
                h.Used = HoldState.Clock();
                InviteDidChange();
                if (result != "paired") Log(new D { ["what"] = "hold pairing", ["note"] = why });
                if ((result == "paired" || result == "closed") && HoldOpen == h) CloseHold();
                done(result, note ?? why);
            };
            var calls = ready.Where(p => WrongBy(h, p.Sid) < Hold.PeerTries).ToList();
            if (calls.Count == 0) { lock (att) att.Open = false; finish("closed", "too many misses", "Didn't pair. Open Pair again on both machines, or use a code."); return; }
            foreach (var c in calls.Where(q => HoldRole(h, q.Flag, q.Sid) == "J").Take(Hold.Crowd)) { var peer = c; T.Spawn(() => HoldCall(h, att, peer, calls.Count == 1)); }
            var end = att.Up + Math.Max(Hold.GatherSecs, att.Wait > Hold.LaterSecs ? att.Wait + 1 : 0);
            List<HoldState.Fit> fits; bool missed;
            lock (att)
            {
                while (HoldState.Clock() < end && !calls.All(p => att.Out.ContainsKey(C.Hex(p.Sid))))
                    Monitor.Wait(att, (int)Math.Max(10, Math.Min(250, (end - HoldState.Clock()) * 1000)));
                att.Open = false;
                fits = att.Fits.ToList(); missed = att.Out.Values.Contains("miss");
            }
            bool only = fits.Count == 1;
            var agreed = fits.Select(f => HoldVerdict(f, only, att.Wait)).ToList();
            if (!only || agreed[0] != true)
            {
                foreach (var f in fits) f.Pipe.Close();
                if (h.Tries <= 0) finish("closed", "too many wrong attempts", "Too many wrong tries here. Use a code instead.");
                else if (fits.Count > 1 || (only && agreed[0] == false)) finish("miss", "more than one machine fits", "Someone nearby pressed the same key. Try another number.");
                else if (only || missed) finish("miss", "no match", "Didn't match. Press the same key on both at the same moment, and let go together.");
                else finish("miss", "nobody pressed with us", "The other machine didn't press at the same time. Press both together.");
                return;
            }
            var fit = fits[0]; att.Chosen = fit;
            string name;
            try { name = fit.Role == "J" ? HoldJoined(fit, att) : HoldAdmitted(fit, att); }
            catch (Exception e)
            {
                fit.Pipe.Close();
                finish("closed", e.Message, "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over."); return;
            }
            finish("paired", name, null);
        }

        /// Notes how one machine turned out, once for each press. False when it came too late.
        static bool HoldOut(HoldState h, HoldState.Attempt att, byte[] sid, string what, HoldState.Fit fit)
        {
            var k = C.Hex(sid);
            lock (att)
            {
                if (!att.Open || att.Out.ContainsKey(k)) return false;
                att.Out[k] = what;
                if (fit != null) att.Fits.Add(fit);
                if (what == "miss") lock (h.Peers) { h.Wrong.TryGetValue(k, out var n); h.Wrong[k] = n + 1; h.Tries--; }
                Monitor.PulseAll(att);
                return true;
            }
        }

        /// The machine called while pairing closed the connection without a word: a version up to 0.5.2.
        sealed class OldHold : Exception { }

        /// J's side towards one machine: connects over every transport at once and keeps whichever comes first.
        void HoldCall(HoldState h, HoldState.Attempt att, HoldState.Peer peer, bool alone)
        {
            var end = att.Up + att.Wait;
            Func<Pipe> connect = () =>
            {
                var found = new ManualResetEventSlim(); Pipe got = null; bool over = false; var l = new object();
                Action<Pipe> take = p => { bool first; lock (l) { first = got == null && !over; if (first) got = p; } if (first) found.Set(); else p.Close(); };
                if (peer.Ip != null)
                    foreach (var t in Transports.OfType<Lan>())
                        T.Spawn(() =>
                        {
                            while (!found.IsSet && HoldState.Clock() < end && att.Open) { var p = t.Dial(peer.Ip, peer.Port); if (p != null) { take(p); return; } Thread.Sleep(300); }
                        });
                if (att.Near != null && C.Eq(att.Near, peer.Sid))
                {
                    var id = Hold.PairUuid(h.Sid, peer.Sid);
                    foreach (var b in Transports.OfType<Ble>()) T.Spawn(() => { var p = b.FindHold(id, Math.Max(0.5, end - HoldState.Clock())); if (p != null) take(p); });
                }
                found.Wait(TimeSpan.FromSeconds(Math.Max(0.5, end - HoldState.Clock() + 0.5)));
                lock (l) { over = true; return got; }
            };
            var pipe = connect(); if (pipe == null) return;
            string what = "gone"; HoldState.Fit fit = null;
            try { what = HoldAsk(att, h, pipe, peer, out fit); }
            catch (OldHold)
            {
                // up to 0.5.2: it knows only the older exchange, and only with one machine about
                pipe.Close();
                pipe = alone ? connect() : null; if (pipe == null) return;
                try { fit = new HoldState.Fit { Pipe = pipe, IKey = HoldJoin(pipe, att.Cands), Role = "J", Flag = peer.Flag, Old = true }; what = "fit"; }
                catch { what = "miss"; }
            }
            catch { what = "gone"; fit = null; }
            if (!HoldOut(h, att, peer.Sid, what, fit) || fit == null) pipe.Close();
        }

        static byte[] HoldAge(HoldState.Attempt att)
        {
            var ms = (uint)Math.Max(0, Math.Min(4e9, (HoldState.Clock() - att.Down) * 1000));
            return new[] { (byte)(ms >> 24), (byte)(ms >> 16), (byte)(ms >> 8), (byte)ms };
        }

        /// Whether the other key went down at about the same moment as ours: it says how long ago it was.
        static bool HoldTogether(HoldState.Attempt att, byte[] age)
        {
            if (age.Length != 4) return false;
            double ms = ((uint)age[0] << 24) | ((uint)age[1] << 16) | ((uint)age[2] << 8) | age[3];
            return Math.Abs(HoldState.Clock() - ms / 1000 - att.Down) * 1000 <= Hold.TogetherMs;
        }

        string HoldAsk(HoldState.Attempt att, HoldState h, Pipe pipe, HoldState.Peer peer, out HoldState.Fit fit)
        {
            fit = null;
            var mine = att.Cands.Select(c => new Hold.Speke(c)).ToArray();
            var body = C.Cat(new[] { HoldFlag() }, h.Sid, peer.Sid, mine[0].Pub, mine[1].Pub);
            pipe.Send(C.Cat(new byte[] { 0x45 }, body));
            byte[] r;
            try { r = pipe.Recv(att.Wait + 3); } catch { throw new OldHold(); }
            if (r.Length == 1 && r[0] == 0x44) return "gone";
            if (r.Length != 1 + 2 * Hold.Size + 64 || r[0] != 0x46) throw new ProtoError("unexpected answer");
            var their = new[] { C.Sub(r, 1, Hold.Size), C.Sub(r, 1 + Hold.Size, Hold.Size) };
            var tr = C.Cat(body, their[0], their[1]);
            for (int i = 0; i < 2; i++)
                for (int j = 0; j < 2; j++)
                {
                    var k = Hold.Key(tr, i, j, mine[i].Shared(their[j]));
                    if (!C.Eq(Hold.Tag(k, "V"), C.Sub(r, 1 + 2 * Hold.Size + (2 * i + j) * 16, 16))) continue;
                    var ks = Hold.TogetherKeys(k);
                    pipe.Send(C.Cat(new byte[] { 0x47, (byte)i, (byte)j }, Hold.Tag(k, "J"), C.Seal(ks[0], 0, HoldAge(att))));
                    var b = pipe.Recv(5);
                    if (b.Length < 1 || b[0] != 0x48 || !HoldTogether(att, C.Open(ks[1], 0, C.Sub(b, 1)))) { try { pipe.Send(new byte[] { 0x44 }); } catch { } return "miss"; }
                    fit = new HoldState.Fit { Pipe = pipe, IKey = Hold.InviteKey(k), Role = "J", Flag = peer.Flag, Send = ks[0], Recv = ks[1] };
                    return "fit";
                }
            try { pipe.Send(new byte[] { 0x44 }); } catch { }
            return "miss";
        }

        /// V's side: a pipe whose first frame is 0x45, from a machine that let go of its key just now.
        public void HandleHoldCall(Pipe pipe, byte[] first)
        {
            Action no = () => { try { pipe.Send(new byte[] { 0x44 }); } catch { } pipe.Close(); };
            var h = HoldOpen; var end = HoldState.Clock() + Hold.LaterSecs;
            if (h == null || first.Length != 16 + 2 * Hold.Size) { no(); return; }
            var flag = first[1]; var sid = C.Sub(first, 2, 7);
            if (!C.Eq(C.Sub(first, 9, 7), h.Sid) || HoldRole(h, flag, sid) != "V" || WrongBy(h, sid) >= Hold.PeerTries) { no(); return; }
            while (h.Current == null && HoldState.Clock() < end && HoldOpen == h) Thread.Sleep(20);      // our own key may come up a moment after theirs
            var att = h.Current;
            if (att == null || !att.Open) { no(); return; }
            string what = "gone"; HoldState.Fit fit = null;
            try
            {
                var their = new[] { C.Sub(first, 16, Hold.Size), C.Sub(first, 16 + Hold.Size, Hold.Size) };
                var mine = att.Cands.Select(c => new Hold.Speke(c)).ToArray();
                var tr = C.Cat(C.Sub(first, 1), mine[0].Pub, mine[1].Pub);
                var ks = new byte[2, 2][]; var tags = new List<byte[]>();
                for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) { ks[i, j] = Hold.Key(tr, i, j, mine[j].Shared(their[i])); tags.Add(Hold.Tag(ks[i, j], "V")); }
                pipe.Send(C.Cat(new[] { new byte[] { 0x46 }, mine[0].Pub, mine[1].Pub }.Concat(tags).ToArray()));
                var r = pipe.Recv(5);
                what = "miss";
                if (r.Length == 39 && r[0] == 0x47 && r[1] < 2 && r[2] < 2 && C.Eq(C.Sub(r, 3, 16), Hold.Tag(ks[r[1], r[2]], "J")))
                {
                    var k = ks[r[1], r[2]]; var two = Hold.TogetherKeys(k);
                    if (HoldTogether(att, C.Open(two[0], 0, C.Sub(r, 19))))
                    {
                        pipe.Send(C.Cat(new byte[] { 0x48 }, C.Seal(two[1], 0, HoldAge(att))));
                        fit = new HoldState.Fit { Pipe = pipe, IKey = Hold.InviteKey(k), Role = "V", Flag = flag, Send = two[1], Recv = two[0] };
                        what = "fit";
                    }
                    else pipe.Send(new byte[] { 0x44 });
                }
            }
            catch { }
            if (!HoldOut(h, att, sid, what, fit) || fit == null) pipe.Close();
        }

        /// Tells the other side whether it is the only one that fits here, and hears the same. True when both say so, false
        /// when either has more than one, null when it is gone (or found the moment didn't match).
        static bool? HoldVerdict(HoldState.Fit f, bool only, double wait)
        {
            if (f.Old) return only ? true : (bool?)null;
            try
            {
                f.Pipe.Send(C.Cat(new byte[] { 0x49 }, C.Seal(f.Send, 1, new[] { (byte)(only ? 1 : 2) })));
                var r = f.Pipe.Recv(wait + Hold.GatherSecs + 2);
                if (r.Length < 1 || r[0] != 0x49) return null;
                var said = C.Open(f.Recv, 1, C.Sub(r, 1));
                return only && said.Length == 1 && said[0] == 1;
            }
            catch { return null; }
        }

        string HoldJoined(HoldState.Fit f, HoldState.Attempt att)
        {
            if (!JoinWithPipe(f.Pipe, f.IKey, (a, b) => { }, (sas, who) => AskNumber(att.Ask, who, sas), f.One)) throw new ProtoError("joining failed");
            var names = Members().Select(m => m.Str("name")).Where(n => n != "").ToList();
            return names.Count == 0 ? "the other machine" : string.Join(", ", names);
        }

        string HoldAdmitted(HoldState.Fit f, HoldState.Attempt att)
        {
            if (Group == null) CreateGroup();
            PairingInviter hs;
            if (f.One != null) hs = new OneInviter(f.Pipe, f.One[0], f.One[1], Me, Store.Sign);     // December 2026 (section 6b)
            else hs = new PairingInviter(f.Pipe, f.IKey, Me, Store.Sign);
            hs.Start();
            if (!AskNumber(att.Ask, hs.Peer, hs.Sas)) { hs.Decline(); throw new ProtoError("the numbers were not confirmed here"); }
            bool joined;
            try { joined = Admit(hs, f.Pipe, Hold.ConfirmSecs + 10); } catch { joined = false; }        // the joiner answers once its person confirms
            if (!joined)
            {
                RemoveMember(hs.Peer.Str("id"));
                throw new ProtoError("the numbers were not confirmed on the other machine");
            }
            f.Pipe.Close();
            return hs.Peer.Str("name") == "" ? "the other machine" : hs.Peer.Str("name");
        }

        // ---- December 2026 (section 6b): only one machine is ready: Pair, then the number ----
        // With exactly one other machine on its pairing screen, and that on both screens, the person presses Pair on either
        // one. Both show the 6-digit number at once and both people must say it matches; the key press, which only ever
        // served to pick the right machine out of several, is skipped. Over the network only: a machine seen by Bluetooth
        // alone keeps the keys.

        /// A second machine became ready while Pair was under way.
        sealed class Crowd : Exception { }

        /// The pairing screen says how it shows a number when the OTHER machine's person presses Pair: `ask(peer, number,
        /// respond)` and `done(result, note)` as for HoldRelease. Without this, Pair from the other machine is refused and
        /// its page shows the keys.
        public void HoldListen(Action<string, string> done, Action<D, string, Action<bool>> ask)
        {
            var h = HoldOpen;
            if (h != null) h.Listen = Tuple.Create(done, ask);
        }

        /// The one machine Pair would pair with, or null: exactly one other machine is ready, it was seen on the network,
        /// and nothing is being tried.
        public HoldState.Peer HoldOne()
        {
            var h = HoldOpen;
            if (h == null || h.Busy) return null;
            var ready = HoldReady();
            if (ready.Count != 1 || ready[0].Ip == null || WrongBy(h, ready[0].Sid) >= Hold.PeerTries) return null;
            if (OneOffFor(h, ready[0].Sid)) return null;         // Pair failed with it before: the keys only
            return ready[0];
        }

        static bool OneOffFor(HoldState h, byte[] sid) { lock (h.Peers) return h.OneOff.Contains(C.Hex(sid)); }

        void OneFinish(HoldState h, Action<string, string> done, string result, string why, string note = null)
        {
            h.Busy = false; h.Current = null;
            h.Pair = null; h.Role = null;
            h.Used = HoldState.Clock();
            InviteDidChange();
            if (result != "paired") Log(new D { ["what"] = "hold pairing", ["note"] = why });
            if ((result == "paired" || result == "closed") && HoldOpen == h) CloseHold();
            if (done != null) done(result, note ?? why);
        }

        /// Both sides, once Pair was asked and answered: the number, both people, and the group.
        void OnePair(HoldState h, HoldState.Attempt att, Pipe pipe, HoldState.Peer peer, Action<string, string> done)
        {
            var role = HoldRole(h, peer.Flag, peer.Sid);
            var sids = role == "J" ? new[] { h.Sid, peer.Sid } : new[] { peer.Sid, h.Sid };
            var f = new HoldState.Fit { Pipe = pipe, Role = role, Flag = peer.Flag, One = sids };
            att.Chosen = f;
            bool sawCrowd = false, sawNumber = false;        // sawNumber: this machine's person was shown a number
            var ask = att.Ask;
            if (ask != null)
                att.Ask = (who, sas, respond) =>
                {
                    // a second machine may have become ready while the exchange ran: then no number is shown
                    if (HoldReady().Count != 1) { sawCrowd = true; respond(false); return; }
                    sawNumber = true;
                    ask(who, sas, respond);
                };
            string name = null; Exception failed = null;
            try
            {
                if (role == null || HoldReady().Count != 1) throw new Crowd();
                name = role == "J" ? HoldJoined(f, att) : HoldAdmitted(f, att);
            }
            catch (Exception e) { failed = e; }
            if (failed == null) { OneFinish(h, done, "paired", name); return; }
            pipe.Close();
            const string keys = " Press the same number key on both instead.";
            if (failed is Crowd || (sawCrowd && !sawNumber))
            {
                OneFinish(h, done, "miss", "a second machine became ready", "Another machine is ready too." + keys);
                return;
            }
            // a run that ends without both people confirming counts as a wrong attempt against that screen id, and Pair is
            // off for it on this pairing screen: the keys only
            bool spent; var k = C.Hex(peer.Sid);
            lock (h.Peers) { h.Wrong.TryGetValue(k, out var n); h.Wrong[k] = n + 1; h.Tries--; h.OneOff.Add(k); spent = h.Tries <= 0; }
            if (!sawNumber && !spent)
            {
                // nothing was shown here, so nothing was refused by a person: the screen stays open (anyone on the network
                // can make a call fail)
                OneFinish(h, done, "miss", "Pair failed before a number: " + failed.Message, "Pair didn't work." + keys);
                return;
            }
            OneFinish(h, done, "closed", failed.Message, "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over.");
        }

        /// Pair was pressed here. `done(result, note)` and `ask(peer, number, respond)` as for HoldRelease.
        public void HoldPairOne(Action<string, string> done, Action<D, string, Action<bool>> ask)
        {
            var h = HoldOpen;
            if (h == null) { done("refused", "The pairing screen is closed."); return; }
            HoldState.Peer peer; HoldState.Attempt att = null;
            lock (h.OneLock)
            {
                if (h.Busy) return;
                peer = HoldOne();
                if (peer != null)
                {
                    h.Used = HoldState.Clock();
                    att = new HoldState.Attempt { Ask = ask, Done = done, Open = false, One = peer.Sid, Calling = true };
                    h.Current = att; h.Busy = true;
                }
            }
            if (peer == null || att == null) { done("refused", "Press the same number key on both machines instead."); return; }
            InviteDidChange();
            var callAtt = att;
            T.Spawn(() => OneCall(h, callAtt, peer, done));
        }

        void OneCall(HoldState h, HoldState.Attempt att, HoldState.Peer peer, Action<string, string> done)
        {
            const string keys = "The other machine didn't answer Pair. Press the same number key on both instead.";
            Pipe pipe = null; var end = HoldState.Clock() + Hold.WaitSecs;
            while (pipe == null && HoldState.Clock() < end && !att.Taken)
            {
                foreach (var t in Transports.OfType<Lan>().ToList()) { pipe = t.Dial(peer.Ip, peer.Port); if (pipe != null) break; }
                if (pipe == null) Thread.Sleep(300);
            }
            if (att.Taken) { if (pipe != null) pipe.Close(); return; }       // the other person pressed Pair too, and theirs goes ahead
            if (pipe == null) { OneFinish(h, done, "miss", "could not connect for Pair", keys); return; }
            byte[] r;
            try { pipe.Send(C.Cat(new byte[] { 0x4a, HoldFlag() }, h.Sid, peer.Sid)); r = pipe.Recv(5); }
            catch { r = new byte[0]; }                                        // closed without a word: a version that doesn't know Pair
            bool taken;
            if (r == null || r.Length != 1 || r[0] != 0x4b)
            {
                pipe.Close();
                // Pair may have been pressed on both at the same moment: then the larger screen id's call goes ahead, and it
                // reaches this machine within a moment of refusing ours
                var until = HoldState.Clock() + 2.0;
                while (Compare(h.Sid, peer.Sid) < 0 && !att.Taken && HoldState.Clock() < until) Thread.Sleep(20);
                lock (h.OneLock) { att.Calling = false; taken = att.Taken; }
                if (taken) return;
                OneFinish(h, done, "miss", "Pair was not answered", keys);
                return;
            }
            lock (h.OneLock) { att.Calling = false; taken = att.Taken; }
            if (taken) { pipe.Close(); return; }                              // (their call was taken while ours was being answered)
            OnePair(h, att, pipe, peer, done);
        }

        /// A pipe whose first frame is 0x4a: the other machine's person pressed Pair, and says this is the only machine it
        /// sees. Answered only when this one sees only that machine too.
        public void HandleOneCall(Pipe pipe, byte[] first)
        {
            Action no = () => { try { pipe.Send(new byte[] { 0x44 }); } catch { } pipe.Close(); };
            var h = HoldOpen;
            if (h == null || first.Length != 16 || pipe.Kind != "network") { no(); return; }       // 16 bytes, and over the network only
            var flag = (byte)(first[1] != 0 ? 1 : 0); var sid = C.Sub(first, 2, 7);
            if (!C.Eq(C.Sub(first, 9, 7), h.Sid) || HoldRole(h, flag, sid) == null || WrongBy(h, sid) >= Hold.PeerTries || OneOffFor(h, sid)) { no(); return; }
            HoldState.Peer peer = null; HoldState.Attempt att = null; Action<string, string> done = null;
            lock (h.OneLock)
            {
                var ready = HoldReady();
                // else: not the only machine seen here, or not in a group the way its beacon says
                if (ready.Count == 1 && C.Eq(ready[0].Sid, sid) && ready[0].Flag == flag)
                {
                    Action<D, string, Action<bool>> ask = null; bool go = false;
                    var cur = h.Current;
                    if (h.Busy)
                    {
                        // Pair was pressed on both at the same moment: the larger screen id's call goes ahead
                        if (cur != null && cur.One != null && C.Eq(cur.One, sid) && cur.Calling && !cur.Taken && Compare(h.Sid, sid) < 0)
                        {
                            cur.Taken = true;
                            done = cur.Done; ask = cur.Ask; go = true;
                        }
                    }
                    else
                    {
                        var listen = h.Listen;                            // without it this screen can't show a number unasked
                        if (listen != null) { done = listen.Item1; ask = listen.Item2; go = true; }
                    }
                    if (go)
                    {
                        peer = ready[0];
                        att = new HoldState.Attempt { Ask = ask, Open = false, One = sid };
                        h.Current = att; h.Busy = true;
                        h.Used = HoldState.Clock();
                    }
                }
            }
            if (att == null) { no(); return; }
            InviteDidChange();
            try { pipe.Send(new byte[] { 0x4b }); }
            catch { pipe.Close(); OneFinish(h, done, "miss", "the caller went away"); return; }
            OnePair(h, att, pipe, peer, done);
        }

        static int Compare(byte[] a, byte[] b)
        {
            for (int i = 0; i < Math.Min(a.Length, b.Length); i++) if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
            return a.Length.CompareTo(b.Length);
        }

        /// One-key pairing: whether this machine's person says the other machine shows the same number.
        static bool AskNumber(Action<D, string, Action<bool>> ask, D peer, string sas)
        {
            if (ask == null) return false;
            var done = new ManualResetEventSlim(); bool? answer = null; var l = new object();
            ask(peer, sas, yes => { lock (l) { if (answer == null) answer = yes; } done.Set(); });
            done.Wait(TimeSpan.FromSeconds(Hold.ConfirmSecs));
            lock (l) return answer ?? false;
        }

        /// The exchange of 0.4.23 to 0.5.2, with one machine about: no check of when the key went down.
        byte[] HoldJoin(Pipe pipe, byte[][] cands)
        {
            var mine = cands.Select(c => new Hold.Speke(c)).ToArray();
            pipe.Send(C.Cat(new byte[] { 0x41 }, mine[0].Pub, mine[1].Pub));
            var r = Handshake.Expect(pipe, 0x42, 2 * Hold.Size + 64);
            var their = new[] { C.Sub(r, 0, Hold.Size), C.Sub(r, Hold.Size, Hold.Size) };
            var tr = C.Cat(mine[0].Pub, mine[1].Pub, their[0], their[1]);
            for (int i = 0; i < 2; i++)
                for (int j = 0; j < 2; j++)
                {
                    var k = Hold.Key(tr, i, j, mine[i].Shared(their[j]));
                    if (C.Eq(Hold.Tag(k, "V"), C.Sub(r, 2 * Hold.Size + (2 * i + j) * 16, 16)))
                    {
                        pipe.Send(C.Cat(new byte[] { 0x43, (byte)i, (byte)j }, Hold.Tag(k, "J")));
                        return Hold.InviteKey(k);
                    }
                }
            try { pipe.Send(new byte[] { 0x44 }); } catch { }
            throw new ProtoError("the keys or the timing didn't match");
        }

        /// The same older exchange, called by a machine up to 0.5.2: a pipe whose first frame is 0x41. It doesn't say who it is,
        /// so it is answered only while one other machine is about.
        public void HandleHoldPipe(Pipe pipe)
        {
            var end = HoldState.Clock() + Hold.WaitSecs + Hold.BleExtra;
            var h = HoldOpen; if (h == null) { pipe.Close(); return; }
            while (h.Current == null && HoldState.Clock() < end && HoldOpen == h) Thread.Sleep(50);      // our own key may come up a moment after theirs
            var att = h.Current; var ready = HoldReady();
            if (att == null || !att.Open || ready.Count != 1 || HoldRole(h, ready[0].Flag, ready[0].Sid) != "V") { pipe.Close(); return; }
            HoldState.Fit fit = null;
            try
            {
                var r = Handshake.Expect(pipe, 0x41, 2 * Hold.Size);
                var their = new[] { C.Sub(r, 0, Hold.Size), C.Sub(r, Hold.Size, Hold.Size) };
                var mine = att.Cands.Select(c => new Hold.Speke(c)).ToArray();
                var tr = C.Cat(their[0], their[1], mine[0].Pub, mine[1].Pub);
                var ks = new byte[2, 2][]; var tags = new List<byte[]>();
                for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) { ks[i, j] = Hold.Key(tr, i, j, mine[j].Shared(their[i])); tags.Add(Hold.Tag(ks[i, j], "V")); }
                pipe.Send(C.Cat(new[] { new byte[] { 0x42 }, mine[0].Pub, mine[1].Pub }.Concat(tags).ToArray()));
                var a = pipe.Recv(Pipe.HsTimeout);
                if (a.Length == 19 && a[0] == 0x43 && a[1] < 2 && a[2] < 2 && C.Eq(C.Sub(a, 3), Hold.Tag(ks[a[1], a[2]], "J")))
                    fit = new HoldState.Fit { Pipe = pipe, IKey = Hold.InviteKey(ks[a[1], a[2]]), Role = "V", Flag = ready[0].Flag, Old = true };
            }
            catch { }
            if (!HoldOut(h, att, ready[0].Sid, fit == null ? "miss" : "fit", fit) || fit == null) pipe.Close();
        }

        bool Admit(PairingInviter hs, Pipe pipe, double timeout = 10)
        {
            D g;
            lock (gate)
            {
                g = Group ?? new D();
                D mem = GM(g), rem = GR(g); var pid = hs.Peer.Str("id");
                mem[pid] = hs.Peer; rem.Remove(pid); g["members"] = mem; g["removed"] = rem;
                Store.Set("group", g);
            }
            var b = Bundle(); b["secret"] = g.Str("secret");
            bool got = hs.Approve(b, timeout);
            if (timeout > 10 && !got) return false;
            lock (gate) if (!memberSince.ContainsKey(hs.Peer.Str("id"))) memberSince[hs.Peer.Str("id")] = T.NowMs();
            Log(new D { ["what"] = "member added", ["src"] = pipe.Kind, ["note"] = hs.Peer.Str("name") });
            BroadcastMembers(null, null);
            GroupDidChange();
            return true;
        }

        /// Joiner side. `onSas` lets the shell show the number. Blocks until decided.
        /// `one`: the two screen ids (joiner's, inviter's) for section 6b, where there is no invite key.
        public bool JoinWithPipe(Pipe pipe, byte[] ikey, Action<string, D> onSas, Func<string, D, bool> confirm = null, byte[][] one = null)
        {
            PairingJoiner hs;
            if (one != null) hs = new OneJoiner(pipe, one[0], one[1], Me, Store.Sign);
            else hs = new PairingJoiner(pipe, ikey, Me, Store.Sign);
            try
            {
                var sas = hs.Start();
                onSas(sas, hs.Peer);
                if (confirm != null && !confirm(sas, hs.Peer)) throw new ProtoError("the numbers were not confirmed here");     // one-key pairing
                var b = hs.Finish();
                var mem = new D();
                foreach (var e in b.List("members")) mem[e.Str("id")] = e;
                mem[MeId] = Me;
                Store.Set("group", new D { ["id"] = b.Str("group_id"), ["secret"] = b.Str("secret"), ["members"] = mem, ["removed"] = b.Dict("removed") ?? new D(), ["ctr"] = 0 });
                Log(new D { ["what"] = "joined group", ["src"] = pipe.Kind, ["note"] = hs.Peer.Str("name") });
                GroupDidChange();
                return true;
            }
            catch (Exception e) { Log(new D { ["what"] = "join failed", ["src"] = pipe.Kind, ["note"] = e.Message }); return false; }
            finally { pipe.Close(); }
        }

        /// Finds the inviting machine on every transport and joins. Returns "ok", "not found" or "failed".
        public string Join(string code, Action<string, D> onSas, double timeout = 10)
        {
            var ikey = C.InviteKey(code);
            var found = new ManualResetEventSlim(); var l = new object(); Pipe winner = null;
            foreach (var t in Transports.ToList())
                T.Spawn(() =>
                {
                    var p = t.FindInvite(ikey, timeout);
                    if (p == null) return;
                    bool first;
                    lock (l) { first = winner == null; if (first) winner = p; }
                    if (first) found.Set(); else p.Close();
                });
            found.Wait(TimeSpan.FromSeconds(timeout + 1));
            Pipe pipe; lock (l) pipe = winner;
            if (pipe == null) return "not found";
            return JoinWithPipe(pipe, ikey, onSas) ? "ok" : "failed";
        }

        // ---- sessions ------------------------------------------------------------------------------------
        /// Run by a transport for every new connection. Blocks for the life of the connection.
        /// Returns whether the connection became a member session or a pairing attempt (the network transport counts the
        /// others against the address, since the port may be forwarded from the internet).
        public bool HandlePipe(Pipe pipe, bool initiator)
        {
            var orig = pipe;
            if (!initiator)
            {
                byte[] first;
                try { first = pipe.Recv(Pipe.HsTimeout); } catch { pipe.Close(); return false; }
                var replay = new ReplayPipe(pipe, first);
                if (first.Length > 0 && first[0] == 0x21) { HandlePairingPipe(replay); return true; }
                if (first.Length > 0 && first[0] == 0x41) { HandleHoldPipe(replay); return true; }     // pairing by holding a key, up to 0.5.2
                if (first.Length > 0 && first[0] == 0x4a) { HandleOneCall(pipe, first); return true; }       // December 2026: Pair with one machine ready (section 6b)
                if (first.Length > 0 && first[0] == 0x45) { HandleHoldCall(pipe, first); return true; }      // and since
                pipe = replay;
            }
            var secret = GroupSecret();
            if (secret == null) { pipe.Close(); return false; }
            Session s;
            try { s = Handshake.Member(pipe, initiator, MeId, Store.Sign, secret, LookupSignPub); }
            catch (Exception e) { Log(new D { ["what"] = "refused", ["src"] = pipe.Kind, ["note"] = e.Message }); pipe.Close(); return false; }
            orig.PeerId = s.PeerId;       // tells the transport which member was at the other end
            RunSession(s);
            return true;
        }

        string InitiatorId(Session s) => s.Initiator ? MeId : s.PeerId;

        void RunSession(Session s)
        {
            Session loser = null;
            lock (gate)
            {
                if (!sessions.TryGetValue(s.PeerId, out var lst)) sessions[s.PeerId] = lst = new List<Session>();
                var twin = lst.FirstOrDefault(x => x.Kind == s.Kind);
                if (twin != null && s.Kind == "bluetooth")
                {
                    // A link not heard from for 10 s is replaced; otherwise the link whose connecting side is the
                    // preferred one stays (see PrefersMeCentral), and between equals the older one.
                    bool me = PrefersMeCentral(s.PeerId);
                    Func<Session, bool> pref = x => x.Initiator == me;
                    loser = (DateTime.UtcNow - twin.LastRecv).TotalSeconds > 10 || (pref(s) && !pref(twin)) ? twin : s;
                }
                else if (twin != null) loser = string.CompareOrdinal(InitiatorId(twin), InitiatorId(s)) <= 0 ? s : twin;
                if (loser != s && s.Kind == "bluetooth")
                {
                    if (!bleLinks.TryGetValue(s.PeerId, out var bl)) bleLinks[s.PeerId] = bl = new List<DateTime>();
                    bl.RemoveAll(t => (DateTime.UtcNow - t).TotalSeconds > 300);
                    bl.Add(DateTime.UtcNow);
                }
                if (loser != s)
                {
                    lst.Add(s);
                    lst.Sort((a, b) => Limits.Order(a.Kind) != Limits.Order(b.Kind) ? Limits.Order(a.Kind).CompareTo(Limits.Order(b.Kind)) : string.CompareOrdinal(InitiatorId(a), InitiatorId(b)));
                }
            }
            if (loser == s) { s.Close(); return; }
            loser?.Close();
            Log(new D { ["what"] = "connected", ["src"] = s.Kind, ["peer"] = s.PeerId, ["note"] = s.Kind == "bluetooth" ? (s.Initiator ? "we connected to it" : "it connected to us") : null });
            if (s.Kind == "network" && BleRoleSetting != "auto")     // a fixed testing role survives restarts
            {
                var v = BleRoleSetting; var pid = s.PeerId;
                T.Spawn(() => SetBleRole(pid, v == "me" ? MeId : pid));
            }
            UI?.StateChanged();
            string reason = "";
            try
            {
                s.SendJson(Bundle());
                long c; string o; lock (gate) { c = appliedCtr; o = appliedOrigin; }
                s.SendJson(new D { ["t"] = "hello", ["ctr"] = c, ["origin"] = o, ["port"] = ListenPort, ["os"] = MyOs });
                s.SendJson(MyWhere());
                SendSeen(s);
                var pairs = PairsJson();
                if (pairs.Count > 0) s.SendJson(new D { ["t"] = "apple_pairs", ["pairs"] = pairs });
                if (s.Kind == "bluetooth") { if (Tracing) s.Tracer = Trace; if (s.Initiator) Probe(s); }
                while (true)
                {
                    var m = s.Recv(0);
                    if (m is D json) OnJson(s, json);
                    else if (m is Tuple<byte[], byte[]> ch) OnChunk(s, ch.Item1, ch.Item2);
                }
            }
            catch (Exception e) { reason = e.Message; }
            List<string> dead;
            bool down;
            lock (gate)
            {
                if (sessions.TryGetValue(s.PeerId, out var l)) { l.Remove(s); if (l.Count == 0) sessions.Remove(s.PeerId); }
                down = !sessions.ContainsKey(s.PeerId);
                if (down)
                {
                    unlinked[s.PeerId] = T.Now();
                    older.Remove(s.PeerId);         // it is told again when it links, if the copy is still there
                }
                dead = recvs.Where(kv => kv.Value.Session == s).Select(kv => kv.Key).ToList();
            }
            foreach (var tid in dead) FailRecv(tid, "connection lost");
            s.Close();
            Log(new D { ["what"] = "disconnected", ["src"] = s.Kind, ["peer"] = s.PeerId, ["note"] = reason + (s.Kind == "bluetooth" ? $" ({s.Counters()})" : "") });
            UI?.StateChanged();
            if (down) try { OnPeerDown?.Invoke(s.PeerId); } catch { }
        }

        /// Whether a live network connection already goes to the member listening at this "ip:port".
        public bool NetworkLinkTo(string key)
        {
            lock (gate) return sessions.Values.Any(l => l.Any(x => x.Kind == "network" && (x.RemoteListen == key || (x.Pipe as TcpPipe)?.RemoteListen == key)));
        }

        public bool IsLive(Session s) { lock (gate) return sessions.TryGetValue(s.PeerId, out var l) && l.Contains(s); }

        public bool HasSession(string mid, string kind = null) { lock (gate) return sessions.TryGetValue(mid, out var l) && l.Any(x => kind == null || x.Kind == kind); }
        Session First(string mid) { lock (gate) return sessions.TryGetValue(mid, out var l) && l.Count > 0 ? l[0] : null; }

        public string RouteMode { get { var m = Store.Str("route_mode"); return Limits.RouteModes.Contains(m) ? m : "auto"; } }
        /// The largest copy sent on the network at once. December 2026: fixed at 128 MB (it was a setting).
        public int NetworkLimit => Limits.Network;

        /// The path a copy to this member takes: the fastest one connected, or only the one the user chose.
        public string Route(string mid)
        {
            var mode = RouteMode;
            if (mode == "network" || mode == "bluetooth") return SessionFor(mid, mode) != null ? mode : null;
            if (mode == "auto") { var s = First(mid); if (s != null) return s.Kind; }
            return null;
        }

        public Session SessionFor(string mid, string kind) { lock (gate) return sessions.TryGetValue(mid, out var l) ? l.FirstOrDefault(x => x.Kind == kind) : null; }

        // ---- receiving -----------------------------------------------------------------------------------
        void OnJson(Session s, D m)
        {
            var id = m.Str("id");
            switch (m.Str("t"))
            {
                case "members": MergeMembers(m, s.PeerId); break;
                case "where": GotWhere(s.PeerId, m); break;
                case "ack":                                 // 0.4.9: the receiver's counter, so a copy dropped as old isn't repeated
                    {
                        Transfer acked; lock (gate) { BumpCtr(m.Int("ctr")); transfers.TryGetValue(id, out acked); }
                        // December 2026: it had this copy already, so there is nothing more to send it
                        if (m.Str("what") == "dropped as repeat" && acked != null && acked.Direction == "send")
                            lock (acked.Peers) if (acked.Peers.TryGetValue(s.PeerId, out var aps)) aps.State = "have";
                    }
                    break;
                case "again": GotAgain(s, m); break;
                case "older": GotOlder(s, m); break;        // December 2026 (section 9b)
                case "get": T.Spawn(() => ServeGet(s, m)); break;
                case "seen": GotSeen(m); break;
                case "hello":
                    { var os = m.Str("os"); if (os == "mac" || os == "windows" || os == "linux" || os == "ios" || os == "android") lock (gate) PeerOs[s.PeerId] = os; }
                    {   // 0.4.21: a first ping now, so the radar has a distance at once
                        var sp = s; sp.LastPing = DateTime.UtcNow;
                        T.Spawn(() => { try { sp.SendJson(new D { ["t"] = "probe", ["n"] = "keepalive", ["want"] = 0 }); sp.PingDone = DateTime.UtcNow; } catch { } });
                    }
                    {
                        // 0.4.13: a Bluetooth link between two PCs that the network already covers is closed by the side
                        // that made it
                        bool drop; lock (gate) drop = s.Kind == "bluetooth" && s.Initiator && PcPair(s.PeerId) && NetworkUp(s.PeerId, DateTime.UtcNow);
                        if (drop) { Log(new D { ["what"] = "bluetooth", ["peer"] = s.PeerId, ["note"] = "closing: the network already links these two PCs" }); s.Close(); return; }
                    }
                    lock (gate) BumpCtr(m.Int("ctr"));      // learn the group's copy counter (a new member starts at 0)
                    if (s.Kind == "network" && s.Pipe.PeerIp != null && m.Int("port") > 0)
                        foreach (var tp in Transports.ToList()) (tp as Lan)?.PeerListening(s.Pipe.PeerIp, (int)m.Int("port"), s);
                    D lm; byte[] ld;
                    lock (gate) { lm = latestMeta; ld = latestData; }
                    // newer, or made on the same counter while apart: the receiver keeps whichever was made later
                    if (lm != null && (lm.Int("ctr") > m.Int("ctr") || (lm.Int("ctr") == m.Int("ctr") && lm.Str("origin") != m.Str("origin")))
                        && ForPath(lm, ld, s.Kind, out var hm, out var hd))
                    {
                        if (T.NowMs() - lm.Int("ts") < CatchUpSecs * 1000) T.Spawn(() => SendToSession(s, hm, hd, null));
                        // December 2026 (section 9b): too old to be sent by itself; the member is told that it exists
                        else TellOlder(s, lm, hd.Length <= LimitFor(s.PeerId, s.Kind));
                    }
                    try { OnPeerUp?.Invoke(s.PeerId); } catch { }
                    break;
                case "ext":                                 // another feature's small message (section 14)
                    { var eb = m.Dict("b"); if (eb != null && m.Str("ns") != "") try { OnExt?.Invoke(s.PeerId, m.Str("ns"), eb); } catch { } }
                    break;
                case "start":
                    var size = (int)m.Int("size");
                    bool okKind = new[] { "text", "files", "rich", "offer" }.Contains(m.Str("kind")) || (m.Str("kind") == "image" && Kinds.ImageMimes.Contains(m.Str("mime")));
                    long startLimit = s.Kind == "network" ? Limits.NetworkMax : m.Str("kind") == "files" ? Limits.BluetoothFiles : Limits.Bluetooth;
                    if (m.Str("kind") == "offer") startLimit = s.Kind == "network" ? Limits.ManifestMax : 0;     // 0.4.15: network only
                    if (size > startLimit || !okKind)
                    { try { s.SendJson(new D { ["t"] = "cancel", ["id"] = id }); } catch { } return; }
                    // December 2026 (section 9b): a copy sent because it was asked for with Get
                    bool saysAsked = m.TryGetValue("asked", out var av) && av != null && !(av is bool avb && !avb);
                    bool wasAsked;
                    lock (gate) wasAsked = m.Bool("asked") && asked.TryGetValue(id, out var askedOf) && askedOf == s.PeerId;
                    if (!wasAsked && saysAsked)             // nobody here asked for it
                    { try { s.SendJson(new D { ["t"] = "cancel", ["id"] = id }); } catch { } return; }
                    if (!wasAsked && HaveIt(s, m)) return;
                    // The same copy offered by a second member while it still arrives from the first (catch-up from two
                    // at once): the first goes on. Replacing it mid-way made the first one's end check a half-filled copy.
                    lock (gate) { if (recvs.TryGetValue(id, out var cur) && cur.Session != s && (DateTime.UtcNow - cur.Started).TotalSeconds < 30) return; }
                    var tr = new Transfer(id, "recv", m);
                    tr.Peers[s.PeerId] = new PeerState(s.Kind);
                    lock (gate) { recvs[id] = new Recv { Meta = m, Session = s, Tr = tr, Asked = wasAsked }; transfers[id] = tr; }
                    tr.Sample();
                    UI?.TransferChanged(tr);
                    break;
                case "end": { bool mine; lock (gate) mine = recvs.TryGetValue(id, out var er) && er.Session == s; if (mine) FinishRecv(id); } break;
                case "fetch":                               // a member pasted files we offered (0.4.16: resumable)
                    { var fm = m; T.Spawn(() => ServeFetch(s, fm)); }
                    break;
                case "fstart": case "ffile": case "fdone": case "fsame": case "fskip": case "fend":
                    FetchMsg(s, m.Str("t"), m);
                    break;
                case "fcancel":
                    {
                        FetchMsg(s, "fcancel", m);
                        Transfer st; lock (gate) serving.TryGetValue(m.Str("fid") ?? "", out st);
                        if (st != null) st.Cancelled = true;
                    }
                    break;
                case "apple_pairs": MergePairs(m.Dict("pairs")); break;          // 0.4.16
                case "expect_ok":
                    lock (gate) { if (!appleOk.TryGetValue(m.Str("id") ?? "", out var set)) appleOk[m.Str("id") ?? ""] = set = new HashSet<string>(); set.Add(s.PeerId); }
                    break;
                case "cancel":
                    bool has; Transfer t2;
                    lock (gate) { has = recvs.TryGetValue(id, out var cr) && cr.Session == s; transfers.TryGetValue(id, out t2); }   // only its own
                    if (has) FailRecv(id, "cancelled", "cancelled");
                    if (t2 != null && t2.Direction == "send") lock (t2.Peers) if (t2.Peers.TryGetValue(s.PeerId, out var ps) && ps.State != "have") ps.State = "cancelled";
                    break;
                case "speed":
                    {
                        var sid = m.Str("id"); var ssize = (int)Math.Max(0, Math.Min(m.Int("size"), Limits.SpeedMax));
                        var spiece = (int)Math.Max(512, Math.Min(m.Int("piece") == 0 ? 2048 : m.Int("piece"), 256 * 1024));
                        if (sid.Length != 16) break;
                        if (m.Str("dir") == "up") lock (speedRuns) speedIn[sid] = new[] { 0, ssize };
                        else T.Spawn(() => SpeedServe(s, sid, ssize, spiece));
                        break;
                    }
                case "ble_role":
                    {
                        var c = m.Str("central") ?? "";
                        if (c == "" && m.TryGetValue("after_test", out var at) && at is bool atb && atb && BleRoleSetting != "auto")
                        {
                            Store.Set("ble_role", "auto");      // 0.4.14: the other machine's test is over: back to automatic
                            Log(new D { ["what"] = "bluetooth", ["peer"] = s.PeerId, ["note"] = "Bluetooth role setting back to automatic after a speed test" });
                        }
                        if (c == "" || c == MeId || c == s.PeerId)
                            ApplyRole(s.PeerId, c, Math.Max(0, Math.Min(m.Num("secs"), 3600)), "asked by " + NameOf(s.PeerId));
                    }
                    break;
                case "trace":
                    {
                        var secs = Math.Max(0, Math.Min(m.Num("secs"), 300));
                        SetTrace(secs, secs > 0 ? "asked by " + NameOf(s.PeerId) : NameOf(s.PeerId) + " finished its test");
                        break;
                    }
                case "speed_got":
                    lock (speedRuns)
                        if (speedRuns.TryGetValue(m.Str("id"), out var sr))
                        {
                            sr.Bytes = (int)m.Int("bytes");
                            sr.Samples.Add(Tuple.Create((DateTime.UtcNow - sr.T0).TotalSeconds, sr.Bytes));
                            if (sr.Bytes >= sr.Size) sr.Done.Set();
                        }
                    break;
                case "speed_stop":
                    lock (speedStop) speedStop.Add(m.Str("id"));
                    lock (speedRuns) speedIn.Remove(m.Str("id"));
                    break;
                case "probe":
                    var want = (int)Math.Max(0, Math.Min(m.Int("want"), Limits.SpeedTestBytes));
                    try { s.SendJson(new D { ["t"] = "probe_ack", ["n"] = m.Str("n"), ["pad"] = new string('0', want) }); } catch { }
                    break;
                case "probe_ack":
                    if (m.Str("n") == "keepalive" && s.PingDone != DateTime.MinValue) s.RttMs = (DateTime.UtcNow - s.PingDone).TotalMilliseconds;   // 0.4.21: for the radar
                    ManualResetEventSlim pev; lock (probes) probes.TryGetValue(m.Str("n"), out pev);
                    pev?.Set();
                    var p = s.Probe;
                    if (p != null && p.Item1 == m.Str("n"))
                    {
                        var dt = (DateTime.UtcNow - p.Item2).TotalSeconds;
                        if (dt > 0) lock (BleRate) BleRate[s.PeerId] = p.Item3 / dt;
                        s.Probe = null;
                    }
                    break;
            }
        }

        void OnChunk(Session s, byte[] tidRaw, byte[] data)
        {
            var tid = C.Hex(tidRaw);
            int got = -1;
            lock (speedRuns)
            {
                if (speedIn.TryGetValue(tid, out var inc))          // another machine's sending test
                {
                    inc[0] += data.Length; got = inc[0];
                    if (inc[0] >= inc[1]) speedIn.Remove(tid);
                }
                else if (speedRuns.TryGetValue(tid, out var st))    // our receiving test
                {
                    st.Bytes += data.Length;
                    st.Samples.Add(Tuple.Create((DateTime.UtcNow - st.T0).TotalSeconds, st.Bytes));
                    if (st.Bytes >= st.Size) st.Done.Set();
                    return;
                }
            }
            if (got >= 0) { try { s.SendJson(new D { ["t"] = "speed_got", ["id"] = tid, ["bytes"] = got }); } catch { } return; }
            Attempt fa; lock (gate) attempts.TryGetValue(tid, out fa);
            if (fa != null)                                 // files being fetched for a paste, written as they arrive
            {
                if (fa.Session == s && fa.End == null) FetchChunk(fa, data);
                return;
            }
            Recv r; int n;
            lock (gate)
            {
                if (!recvs.TryGetValue(tid, out r) || r.Session != s) return;
                r.Buf.Write(data, 0, data.Length);
                n = (int)r.Buf.Length;
            }
            if (n > r.Tr.Size) { FailRecv(tid, "too long"); return; }
            lock (r.Tr.Peers) if (r.Tr.Peers.TryGetValue(s.PeerId, out var ps)) ps.Done = n;
            r.Tr.Sample();
            UI?.TransferChanged(r.Tr);
        }

        void FailRecv(string tid, string note, string state = "failed")
        {
            Recv r;
            lock (gate) { if (!recvs.TryGetValue(tid, out r)) return; recvs.Remove(tid); }
            r.Tr.State = state; r.Tr.Finished = T.Now();
            UI?.TransferChanged(r.Tr);
            Log(new D { ["what"] = state, ["src"] = r.Session.Kind, ["peer"] = r.Session.PeerId, ["size"] = r.Tr.Size, ["note"] = note });
            if (state == "failed") UndBroke(r.Meta, r.Session.PeerId);
        }

        void FinishRecv(string tid)
        {
            Recv r;
            lock (gate) { if (!recvs.TryGetValue(tid, out r)) return; recvs.Remove(tid); }
            var tr = r.Tr; var s = r.Session; var data = r.Buf.ToArray();
            tr.Finished = T.Now();
            if (data.Length != tr.Size || C.Hex(C.Sha256(data)) != r.Meta.Str("sha256"))
            {
                tr.State = "failed"; UI?.TransferChanged(tr);
                Log(new D { ["what"] = "failed", ["src"] = s.Kind, ["peer"] = s.PeerId, ["size"] = tr.Size, ["note"] = "hash mismatch" });
                UndBroke(r.Meta, s.PeerId);
                return;
            }
            var what = r.Asked ? ApplyAsked(r.Meta, data, s.Kind, s.PeerId, tr) : Apply(r.Meta, data, s.Kind, s.PeerId, tr);
            tr.State = "done";
            lock (tr.Peers) if (tr.Peers.TryGetValue(s.PeerId, out var ps)) ps.State = "done";
            UI?.TransferChanged(tr);
            long ac; lock (gate) ac = appliedCtr;
            try { s.SendJson(new D { ["t"] = "ack", ["id"] = tid, ["what"] = what, ["ctr"] = ac }); } catch { }
        }

        /// Whether a copy from another member comes after the newest one here. Order is (ctr, origin), except that
        /// between two copies with the same counter (made on two machines while they were apart) the one made later
        /// wins, so a copy just made here isn't replaced by an older one when the link comes back. Call with gate held.
        bool BeatsApplied(D meta)
        {
            long ctr = meta.Int("ctr"); string origin = meta.Str("origin");
            if (ctr == appliedCtr && origin == appliedOrigin) return false;
            if (latestMeta != null && ctr == appliedCtr && latestMeta.Int("ctr") == appliedCtr && latestMeta.Str("origin") == appliedOrigin)
            {
                long ta = meta.Int("ts"), tb = latestMeta.Int("ts");
                if (ta != tb) return ta > tb;
            }
            return Cmp(ctr, origin, appliedCtr, appliedOrigin) > 0;
        }

        /// Applies a complete, verified copy from another member. Returns what was done.
        string Apply(D meta, byte[] data, string path, string peer, Transfer tr)
        {
            long ctr = meta.Int("ctr"); string origin = meta.Str("origin"), sha = meta.Str("sha256"), what = "applied";
            bool again = false, hold = false;
            lock (gate)
            {
                if (!BeatsApplied(meta))
                    what = latestMeta != null && latestMeta.Str("sha256") == sha ? "dropped as echo" : "dropped as old";
                else if (Math.Abs(T.NowMs() - meta.Int("ts")) > KeepSeconds * 1000) what = "dropped as old";
                else if (latestMeta != null && !otherHere && (latestMarks.Overlaps(Kinds.CopyMarks(meta, data)) || Twin(meta, data)))
                {
                    // December 2026 (section 9a): the same copy again, from any machine and however much later. It is still
                    // this machine's newest, so nothing is written, shown or announced; it takes the new number.
                    what = "dropped as repeat";
                    also.Add(appliedCtr + " " + appliedOrigin);     // a write of it that still waits goes ahead under the new number
                    appliedCtr = ctr; appliedOrigin = origin;
                    BumpCtr(ctr);
                    if (latestMeta.Str("sha256") == sha) { latestMeta = meta; latestAt = T.Now(); latestSeen = T.Now(); again = true; }   // the very same bytes: that copy, made again
                }
                else
                {
                    appliedCtr = ctr; appliedOrigin = origin;
                    BumpCtr(ctr);
                    SetLatest(meta, data, null, true);
                    wrote[sha] = T.Now();
                    foreach (var ek in Kinds.EchoKeys(meta, data)) wrote[ek] = T.Now();
                }
            }
            if (again) (Clip as IClipboardAgain)?.Again();
            bool isText = meta.Str("kind") == "text";
            var text = isText ? Encoding.UTF8.GetString(data) : "";
            if (what == "applied" && !WatchOnly)
                lock (writeGate)
                {
                    bool current, pending;
                    lock (gate)
                    {
                        current = IsNewest(ctr, origin); pending = localPending > 0;
                        if (current && pending) deferred = Tuple.Create(ctr, origin, meta, data);
                        else if (current) hold = Burst(ctr, origin, meta, data);
                    }
                    if (!current) what = "dropped as old";     // a newer copy was applied while this one waited
                    else if (!pending && !hold) Write(meta, data);
                    // else: a copy just made on this machine is being taken in; it decides (see FinishLocal)
                }
            if (what == "applied" && !WatchOnly) { SetLastCopy(meta, "received", new List<string> { peer }, new List<string> { path }, tr); }
            double dur = tr != null && tr.Finished.HasValue ? tr.Finished.Value - tr.Started : 0;
            var line = new D { ["what"] = what, ["src"] = path, ["peer"] = peer, ["size"] = data.Length, ["sha"] = sha.Substring(0, Math.Min(12, sha.Length)), ["ctr"] = ctr, ["secs"] = Math.Round(dur, 3), ["rate"] = dur > 0 ? (int)(data.Length / dur) : 0 };
            line["kind"] = meta.Str("kind");
            if (ShowContent && isText) line["content"] = text;
            Log(line);
            return what;
        }

        void Write(D meta, byte[] data)
        {
            Clip?.WillWrite(meta, NameOf(meta.Str("origin")));
            var k = meta.Str("kind");
            if (k == "text") Clip?.WriteText(Encoding.UTF8.GetString(data));
            else if (k == "files") Clip?.WriteFiles(data);
            // 0.5.4: a HEIC photo arrives as it was taken. Windows' own picture code can't open one, so it pastes as a file.
            else if (k == "image" && meta.Str("mime") == "image/heic")
                Clip?.WriteFiles(FileBundle.PackFiles(new List<FileEntry> { new FileEntry { Name = "Photo.heic", Data = data, Mtime = T.NowMs() } }, new List<string>()));
            else if (k == "rich") { var u = FileBundle.UnpackRich(data); if (u != null) Clip?.WriteRich(u); }
            else if (k == "offer")
            {
                if (SessionFor(meta.Str("origin"), "network") == null)
                    Log(new D { ["what"] = "note", ["peer"] = meta.Str("origin"), ["note"] = "files offered for pasting can't be fetched: no network link to that machine" });
                else Clip?.WriteOffer(meta, data);
            }
            else Clip?.WriteImage(data, meta.Str("mime"));
        }

        /// The clipboard watcher calls this the moment it sees a change, before reading it. Each call is matched by one
        /// ClipboardChanged or ClipboardImage call.
        public void LocalChangeStarted() { lock (gate) localPending++; }

        /// A reported local change turned out not to be a new copy: write any incoming copy that waited for it.
        void FinishLocal()
        {
            Tuple<long, string, D, byte[]> d = null;
            lock (gate) { localPending = Math.Max(0, localPending - 1); if (localPending == 0) { d = deferred; deferred = null; } }
            if (d == null) return;
            lock (writeGate)
            {
                bool ok; lock (gate) ok = IsNewest(d.Item1, d.Item2) && localPending == 0;
                if (ok) Write(d.Item3, d.Item4);
            }
        }

        void BumpCtr(long seen) { var g = Group; if (g != null && seen > g.Int("ctr")) { g["ctr"] = seen; Store.Set("group", g); } }

        // ---- December 2026: one copy goes round once (PROTOCOL.md section 9a) -------------------------------
        /// A mark made with the group's secret: outside the group it means nothing and can't be tested against guesses.
        public string Keyed(string mark) => C.Hex(C.Hmac(GroupSecret() ?? Encoding.UTF8.GetBytes("no group"), Encoding.UTF8.GetBytes(mark))).Substring(0, 32);

        /// 0.5.4: a picture from another machine that is the newest picture in other bytes, within 10 s of it: two machines
        /// were handed the same picture by another system (two Macs by Apple's clipboard) and both sent it. Counts only
        /// when the size is the same and both small grey versions are there and alike. Call with the gate held.
        bool Twin(D meta, byte[] data)
        {
            if (latestMeta == null || meta.Str("kind") != "image" || latestMeta.Str("kind") != "image") return false;
            if (latestMeta.Str("origin") == meta.Str("origin") || T.Now() - latestAt >= LooseSeconds || latestLook == null) return false;
            if (meta.Int("width") <= 0 || meta.Int("width") != latestMeta.Int("width") || meta.Int("height") != latestMeta.Int("height")) return false;
            var look = Kinds.PictureLook(data);
            return look != null && Kinds.LooksAlike(look, latestLook);
        }

        /// This is the newest copy now. Call with the gate held.
        void SetLatest(D meta, byte[] data, byte[] look, bool wroteHere)
        {
            double t = T.Now();
            var marks = Kinds.CopyMarks(meta, data);
            if (latestMeta != null)
            {
                foreach (var m in latestMarks) if (!marks.Contains(m)) replaced[m] = t;
                replaced = replaced.Where(kv => t - kv.Value < LooseSeconds).ToDictionary(kv => kv.Key, kv => kv.Value);
            }
            if (look == null && meta.Str("kind") == "image") look = Kinds.PictureLook(data);
            latestMeta = meta; latestData = data; latestAt = t;
            also.Clear();
            latestSeen = t; latestMarks = marks; latestLoose = new HashSet<string>(Kinds.EchoKeys(meta, data)); latestLook = look; latestWrote = wroteHere ? t : 0;
            otherHere = false;
            undIn = null;                                   // whatever was coming here and broke off is behind this copy now
            if (olderToldId != meta.Str("id")) { olderToldId = null; olderToldWho = new HashSet<string>(); }    // the older copy members were told about isn't the newest any more
            if (meta.Str("origin") != MeId) und = null;     // and so is a copy made here that didn't get everywhere
            copyIds[meta.Str("id") ?? ""] = t;
            if (copyIds.Count > SeenMax) copyIds.Remove(copyIds.OrderBy(kv => kv.Value).First().Key);
            long ts = meta.Int("ts") == 0 ? T.NowMs() : meta.Int("ts");
            foreach (var m in marks) seenMarks[m] = ts;
            if (seenMarks.Count > SeenMax * 3)
                foreach (var k in seenMarks.OrderBy(kv => kv.Value).Take(seenMarks.Count - SeenMax * 3).Select(kv => kv.Key).ToList()) seenMarks.Remove(k);
        }

        /// Whether this content is the newest copy. Exact marks always count; the looser ones (a picture's size and look,
        /// files' names) only where another system may have changed the bytes. Call with the gate held.
        bool SameCopy(D meta, byte[] data, byte[] look, bool loose)
        {
            if (latestMeta == null) return false;
            if (latestMarks.Overlaps(Kinds.CopyMarks(meta, data))) return true;
            string kind = meta.Str("kind"), was = latestMeta.Str("kind");
            bool files = (kind == "files" || kind == "offer") && (was == "files" || was == "offer");
            if (!loose || !(kind == was || files)) return false;
            if (kind == "image")
            {
                if (meta.Int("width") <= 0 || meta.Int("width") != latestMeta.Int("width") || meta.Int("height") != latestMeta.Int("height")) return false;
                if (look == null || latestLook == null) return false;      // it may be another picture of that size
                return Kinds.LooksAlike(look, latestLook);
            }
            return Kinds.EchoKeys(meta, data).Any(k => k.StartsWith("fname:") && latestLoose.Contains(k));
        }

        /// Why a clipboard change isn't a new copy, or null when it is one.
        string NotNew(D meta, byte[] data, byte[] look, string source)
        {
            double t = T.Now(); string why = null; D again = null; List<string> ids;
            bool mine = source == "this machine";
            var marks = Kinds.CopyMarks(meta, data);
            lock (gate)
            {
                ids = Members().Select(m => m.Str("id")).ToList();
                if (latestMeta != null && t - latestSeen < SameSeconds && SameCopy(meta, data, look, !mine || t - latestWrote < LooseSeconds))
                {
                    latestSeen = t;
                    why = "the newest copy again";
                    var id = latestMeta.Str("id");
                    if (latestMeta.Str("origin") == MeId && mine)
                    {
                        var ts = againId == id ? againAt.Where(x => t - x < SameSeconds).ToList() : new List<double>();
                        if (ts.Count < AgainMax && t - Math.Max(ts.Count > 0 ? ts.Max() : 0, latestAt) >= AgainGap)
                        {
                            ts.Add(t); againId = id; againAt = ts;
                            latestMeta = new D(latestMeta) { ["ts"] = T.NowMs() }; latestAt = t;
                            again = new D { ["t"] = "again", ["id"] = id, ["ts"] = latestMeta.Int("ts") };
                        }
                    }
                }
                // another system's sync delivered a copy that was replaced a moment ago, late
                double stale = mine ? StaleSeconds : LooseSeconds;
                if (why == null && marks.Any(m => replaced.TryGetValue(m, out var at) && t - at < stale)) why = "an earlier copy coming round";
            }
            if (again != null)
            {
                foreach (var mid in ids) { var p = Route(mid); var s = p == null ? null : SessionFor(mid, p); if (s != null) try { s.SendJson(again); } catch { } }
                (Clip as IClipboardAgain)?.Again();
            }
            return why;
        }

        /// Copies made here by themselves, too many too fast: for a while they go out at most one a second, the newest
        /// one each time. Returns whether this one must wait.
        bool Breaker()
        {
            double t = T.Now(); string note = null; bool wait;
            lock (gate)
            {
                autoSent = autoSent.Where(x => t - x < BurstSentSecs).ToList();
                if (t >= slowedUntil && autoSent.Count >= BurstSent)
                {
                    slowedUntil = t + BurstPause;
                    note = $"ClipBridge slowed itself for {(int)BurstPause} s: the clipboard here changed {BurstSent + 1} times in {(int)BurstSentSecs} seconds";
                }
                wait = t < slowedUntil && autoSent.Count > 0 && t - autoSent[autoSent.Count - 1] < BurstHold;
                if (!wait) autoSent.Add(t);
            }
            if (note != null) { Log(new D { ["what"] = "slowed", ["note"] = note }); UI?.StateChanged(); }
            return wait;
        }

        /// For the hover: whether the breaker is on now.
        public bool SlowedItself { get { lock (gate) return T.Now() < slowedUntil; } }
        public void ResumeItself() { lock (gate) { slowedUntil = 0; autoSent.Clear(); } UI?.StateChanged(); }

        /// A copy the breaker made wait: only the newest waiting one goes, after a moment.
        void HoldOffer(Action f)
        {
            bool first;
            lock (gate) { first = offerHeld == null; offerHeld = f; offerHeldCtr = appliedCtr; offerHeldOrigin = appliedOrigin; }
            if (!first) return;
            T.Spawn(() =>
            {
                Thread.Sleep((int)(BurstHold * 1000));
                Action g; bool stale;
                lock (gate) { g = offerHeld; offerHeld = null; stale = offerHeldCtr != appliedCtr || offerHeldOrigin != appliedOrigin; }
                // a newer copy came from another machine meanwhile: this one is older
                if (g != null && stale) Log(new D { ["what"] = "not sent", ["note"] = "it waited, and a newer copy arrived meanwhile" });
                else g?.Invoke();
            });
        }

        /// Too many copies from one machine in a moment: they are held, and only the last one is written. Call with the gate held.
        bool Burst(long ctr, string origin, D meta, byte[] data)
        {
            double t = T.Now();
            var ts = (recvTimes.TryGetValue(origin, out var old) ? old : new List<double>()).Where(x => t - x < BurstRecvSecs).ToList();
            ts.Add(t);
            recvTimes[origin] = ts;
            if (ts.Count <= BurstRecv) return false;
            bool first = held == null;
            held = Tuple.Create(ctr, origin, meta, data);
            if (!first) return true;
            Log(new D { ["what"] = "held", ["peer"] = origin, ["note"] = $"more than {BurstRecv} copies in {(int)BurstRecvSecs} s: only the last one is written" });
            T.Spawn(() =>
            {
                Thread.Sleep((int)(BurstHold * 1000));
                lock (writeGate)
                {
                    Tuple<long, string, D, byte[]> h; bool ok;
                    lock (gate) { h = held; held = null; ok = h != null && IsNewest(h.Item1, h.Item2) && localPending == 0; }
                    if (ok) Write(h.Item3, h.Item4);
                }
            });
            return true;
        }

        // ---- December 2026 (PROTOCOL.md section 9b): a copy older than 2 minutes, fetched by hand ----
        // Everything that happens by itself keeps its 2 minutes. A member that links later is only told that a copy exists
        // (kind, size, which machine, when), never its content; the person there can press Get, and only then is it sent.
        static readonly string[] OlderFields = { "id", "ctr", "origin", "kind", "size", "ts", "chars", "words", "lines", "mime", "width", "height", "count" };
        /// For the shells: an older copy another machine still holds. Ts in ms, Age in seconds.
        public sealed class OlderInfo { public string Id, From, Name, Kind; public long Size, Ts; public double Age; }

        D OlderNote(D meta, bool get)
        {
            var note = new D();
            foreach (var k in OlderFields) if (meta.TryGetValue(k, out var v) && v != null) note[k] = v;
            note["t"] = "older"; note["get"] = get;
            return note;
        }

        /// This machine's own newest copy is too old to be sent by itself: say that it exists, if it is still on the
        /// clipboard here, under an hour old, and was made after that member joined.
        void TellOlder(Session s, D meta, bool fits)
        {
            long age = T.NowMs() - meta.Int("ts");
            bool mine; long since;
            lock (gate)
            {
                mine = meta.Str("origin") == MeId && !otherHere;
                since = memberSince.TryGetValue(s.PeerId, out var ms0) ? ms0 : 0;
            }
            if (!mine || age >= Limits.OlderMax * 1000 || meta.Int("ts") <= since) return;
            bool get = fits && Limits.OlderKinds.Contains(meta.Str("kind"));
            try { s.SendJson(OlderNote(meta, get)); } catch { }
            if (!get) return;
            lock (gate)
            {
                if (olderToldId != meta.Str("id")) { olderToldId = meta.Str("id"); olderToldWho = new HashSet<string>(); }
                olderToldWho.Add(s.PeerId);
            }
            Log(new D { ["what"] = "older copy", ["peer"] = s.PeerId, ["src"] = s.Kind, ["size"] = meta.Int("size"), ["kind"] = meta.Str("kind"), ["note"] = "told that it can be fetched" });
        }

        /// The clipboard here moved on to something that isn't shared: the members told about the older copy are told it
        /// can't be fetched any more. Call without the gate.
        void OlderGone()
        {
            string cid; List<string> who;
            lock (gate)
            {
                cid = olderToldId; who = olderToldWho.ToList();
                olderToldId = null; olderToldWho = new HashSet<string>();
            }
            if (cid == null || who.Count == 0) return;
            T.Spawn(() =>
            {
                foreach (var mid in who)
                {
                    var path = Route(mid); var ses = path == null ? null : SessionFor(mid, path);
                    if (ses != null) try { ses.SendJson(new D { ["t"] = "older", ["id"] = cid, ["gone"] = true }); } catch { }
                }
            });
        }

        void GotOlder(Session s, D m)
        {
            var cid = m.Str("id");
            if (m.Bool("gone"))
            {
                lock (gate)
                {
                    if (older.TryGetValue(s.PeerId, out var had) && had.Str("id") == cid) older.Remove(s.PeerId);
                    asked.Remove(cid);
                }
                UI?.StateChanged();
                return;
            }
            long ctr = m.Int("ctr"), ts = m.Int("ts"), size = m.Int("size");
            bool ok;
            lock (gate)
            {
                BumpCtr(ctr);                       // its number counts even when the copy never comes
                long ago = T.NowMs() - ts;
                ok = m.Bool("get") && cid.Length == 16 && m.Str("origin") == s.PeerId && Limits.OlderKinds.Contains(m.Str("kind"))
                    && ago >= 0 && ago < Limits.OlderMax * 1000 && size > 0 && size <= Limits.NetworkMax
                    && !(latestMeta != null && latestMeta.Str("id") == cid);
                if (!ok) older.Remove(s.PeerId);    // a newer copy there that can't be fetched: the one before it is gone
                else
                {
                    var note = new D();
                    foreach (var k in OlderFields) if (m.TryGetValue(k, out var v) && v != null) note[k] = v;
                    older[s.PeerId] = note;
                }
            }
            if (ok) Log(new D { ["what"] = "older copy", ["peer"] = s.PeerId, ["src"] = s.Kind, ["size"] = size, ["kind"] = m.Str("kind"), ["note"] = "can be fetched with Get" });
            UI?.StateChanged();
        }

        /// For the shells: null, or the newest older copy another machine still holds and this one can fetch. Not while
        /// this machine has a copy made after it, and only while that machine is linked.
        public OlderInfo OlderOffer()
        {
            lock (gate)
            {
                long latTs = latestMeta != null ? latestMeta.Int("ts") : 0, now = T.NowMs();
                string mid = null; D o = null;
                foreach (var kv in older)
                {
                    long ts = kv.Value.Int("ts");
                    if (ts > latTs && now - ts < Limits.OlderMax * 1000 && sessions.ContainsKey(kv.Key) && (o == null || ts > o.Int("ts"))) { mid = kv.Key; o = kv.Value; }
                }
                if (o == null) return null;
                return new OlderInfo { Id = o.Str("id"), From = mid, Name = NameOf(mid), Kind = o.Str("kind"), Size = o.Int("size"), Ts = o.Int("ts"),
                                       Age = Math.Max(0.0, (now - o.Int("ts")) / 1000.0) };
            }
        }

        /// Get was pressed: ask the machine that holds the older copy for it. Returns what to tell the person.
        public string GetOlder()
        {
            var o = OlderOffer();
            if (o == null) return "That copy is no longer there.";
            var path = Route(o.From); var ses = path == null ? null : SessionFor(o.From, path);
            if (ses == null) return o.Name + " isn't connected now.";
            lock (gate) asked[o.Id] = o.From;
            Log(new D { ["what"] = "get", ["peer"] = o.From, ["src"] = ses.Kind, ["size"] = o.Size, ["kind"] = o.Kind, ["note"] = "asked for an older copy" });
            try { ses.SendJson(new D { ["t"] = "get", ["id"] = o.Id }); } catch { }
            return "Getting it from " + o.Name + "\u2026";
        }

        /// A member's person pressed Get for this machine's older copy: send it, if it is still the newest copy here,
        /// still on the clipboard and under an hour old. Otherwise say it has gone.
        void ServeGet(Session s, D m)
        {
            var cid = m.Str("id");
            D lm; byte[] ld; bool ok;
            lock (gate)
            {
                lm = latestMeta; ld = latestData;
                ok = lm != null && lm.Str("id") == cid && lm.Str("origin") == MeId && !otherHere && T.NowMs() - lm.Int("ts") < Limits.OlderMax * 1000
                    && Limits.OlderKinds.Contains(lm.Str("kind")) && !Store.Bool("paused") && Store.Bool("enabled");
            }
            D pm = null; byte[] pd = null;
            bool can = ok && ForPath(lm, ld, s.Kind, out pm, out pd) && pd.Length <= LimitFor(s.PeerId, s.Kind);
            if (!can)
            {
                Log(new D { ["what"] = "get refused", ["peer"] = s.PeerId, ["src"] = s.Kind, ["note"] = !ok ? "that copy is no longer here" : "too big for this link" });
                try { s.SendJson(new D { ["t"] = "older", ["id"] = cid, ["gone"] = true }); } catch { }
                return;
            }
            Log(new D { ["what"] = "get", ["peer"] = s.PeerId, ["src"] = s.Kind, ["size"] = pd.Length, ["kind"] = pm.Str("kind"), ["note"] = "sending an older copy that was asked for" });
            try
            {
                s.SendJson(new D(pm) { ["t"] = "start", ["asked"] = true });
                int step = Limits.Chunk(s.Kind); var tid = C.Unhex(pm.Str("id"));
                for (int i = 0; i < pd.Length; i += step) s.SendChunk(tid, C.Sub(pd, i, Math.Min(step, pd.Length - i)));
                s.SendJson(new D { ["t"] = "end", ["id"] = pm.Str("id") });
            }
            catch { }
        }

        /// A copy the person here asked for with Get: it goes on the clipboard whatever its age and place in the order
        /// (they chose it). It becomes this machine's newest copy; the order's number only ever goes up.
        string ApplyAsked(D got, byte[] data, string path, string peer, Transfer tr)
        {
            var meta = new D(got); meta.Remove("asked");
            long ctr = meta.Int("ctr"); string origin = meta.Str("origin"), sha = meta.Str("sha256");
            bool pending;
            lock (gate)
            {
                asked.Remove(meta.Str("id"));
                older.Remove(peer);
                if (BeatsApplied(meta)) { appliedCtr = ctr; appliedOrigin = origin; }
                BumpCtr(ctr);
                SetLatest(meta, data, null, true);
                wrote[sha] = T.Now();
                foreach (var ek in Kinds.EchoKeys(meta, data)) wrote[ek] = T.Now();
                pending = localPending > 0;
            }
            if (!WatchOnly && !pending)
                lock (writeGate) Write(meta, data);
            SetLastCopy(meta, "received", new List<string> { peer }, new List<string> { path }, tr);
            double dur = tr != null && tr.Finished.HasValue ? tr.Finished.Value - tr.Started : 0;
            Log(new D { ["what"] = "applied", ["src"] = path, ["peer"] = peer, ["size"] = data.Length, ["sha"] = sha.Substring(0, Math.Min(12, sha.Length)), ["ctr"] = ctr,
                        ["secs"] = Math.Round(dur, 3), ["kind"] = meta.Str("kind"), ["note"] = "an older copy, fetched with Get" });
            return "applied";
        }

        /// A copy is announced whose bytes are this machine's newest copy already: it says so, and the body isn't sent.
        bool HaveIt(Session s, D m)
        {
            long ctr;
            lock (gate)
            {
                if (latestMeta == null || otherHere || string.IsNullOrEmpty(m.Str("sha256")) || latestMeta.Str("sha256") != m.Str("sha256") || !BeatsApplied(m)
                    || Math.Abs(T.NowMs() - m.Int("ts")) > KeepSeconds * 1000) return false;
                also.Add(appliedCtr + " " + appliedOrigin);
                appliedCtr = m.Int("ctr"); appliedOrigin = m.Str("origin");
                BumpCtr(appliedCtr);
                var meta = new D(m); meta.Remove("t");
                latestMeta = meta; latestAt = T.Now(); latestSeen = T.Now();
                ctr = appliedCtr;
            }
            var id = m.Str("id");
            try { s.SendJson(new D { ["t"] = "ack", ["id"] = id, ["what"] = "dropped as repeat", ["ctr"] = ctr }); s.SendJson(new D { ["t"] = "cancel", ["id"] = id }); } catch { }
            var sha = m.Str("sha256");
            Log(new D { ["what"] = "dropped as repeat", ["src"] = s.Kind, ["peer"] = s.PeerId, ["size"] = m.Int("size"), ["sha"] = sha.Substring(0, Math.Min(12, sha.Length)),
                        ["ctr"] = ctr, ["kind"] = m.Str("kind"), ["note"] = "have it: not sent again" });
            (Clip as IClipboardAgain)?.Again();
            return true;
        }

        /// The machine that made the newest copy copied the same thing again: its 2 minutes start afresh here.
        void GotAgain(Session s, D m)
        {
            lock (gate)
            {
                if (latestMeta == null || latestMeta.Str("id") != m.Str("id") || latestMeta.Str("origin") != s.PeerId) return;
                latestMeta = new D(latestMeta) { ["ts"] = T.NowMs() }; latestAt = T.Now(); latestSeen = T.Now();
            }
            Log(new D { ["what"] = "again", ["peer"] = s.PeerId, ["note"] = "the same copy was made again: its time starts afresh" });
            (Clip as IClipboardAgain)?.Again();
        }

        /// The marks of the last copies, for a member that was away: only copies made since it joined.
        void SendSeen(Session s)
        {
            List<string> marks;
            lock (gate)
            {
                long since = memberSince.TryGetValue(s.PeerId, out var ms0) ? ms0 : 0, now = T.NowMs();
                marks = seenMarks.Where(kv => kv.Value > since && now - kv.Value < SeenSeconds * 1000).Select(kv => Keyed(kv.Key)).Take(SeenMax * 3).ToList();
            }
            if (marks.Count > 0) s.SendJson(new D { ["t"] = "seen", ["marks"] = marks.Cast<object>().ToList() });
        }

        void GotSeen(D m)
        {
            double t = T.Now();
            lock (gate)
            {
                if (m.TryGetValue("marks", out var v) && v is System.Collections.IEnumerable list && !(v is string))
                    foreach (var k in list.Cast<object>().Take(SeenMax * 3)) if (k is string ks && ks.Length <= 64) seenRemote[ks] = t;
                if (seenRemote.Count > 1000)
                    foreach (var k in seenRemote.OrderBy(kv => kv.Value).Take(500).Select(kv => kv.Key).ToList()) seenRemote.Remove(k);
            }
        }

        // ---- sending -------------------------------------------------------------------------------------
        /// Called by the shell's clipboard watcher for every text change it sees.
        public void ClipboardChanged(string text, bool secret = false, string source = "this machine", D extra = null)
        {
            if (text == null)
            {
                lock (gate) otherHere = true;       // something is here that ClipBridge doesn't carry
                OlderGone();
                FinishLocal();
                var l = new D { ["what"] = "seen", ["src"] = source, ["note"] = "no text or picture" };
                if (extra != null) foreach (var kv in extra) l[kv.Key] = kv.Value;
                Log(l); return;
            }
            Offer("text", Encoding.UTF8.GetBytes(text), C.TextSummary(text), secret, source, extra, ShowContent && !secret ? text : null);
        }

        /// Called by the shell's clipboard watcher for a change that holds a picture and no text.
        public void ClipboardImage(byte[] data, string mime, int width, int height, string source = "this machine", D extra = null)
        {
            if (!Kinds.ImageMimes.Contains(mime) || data == null || data.Length == 0)
            { FinishLocal(); Log(new D { ["what"] = "seen", ["src"] = source, ["note"] = "picture in a format not sent (" + mime + ")" }); return; }
            if (data.Length > Limits.PicturePush) { ClipboardPictures(new[] { Tuple.Create(data, mime) }, source, extra); return; }
            Offer("image", data, new D { ["mime"] = mime, ["width"] = width, ["height"] = height }, false, source, extra, null);
        }

        /// Where pictures copied here are kept as files while they are offered: beside the store, one folder per copy.
        public string CopiedDir => Path.Combine(Store.Dir, "Copied");

        /// Removes the files of pictures copied here longer ago than `olderThan` seconds (offers last 15 minutes after
        /// their last progress; a day leaves room for a fetch that keeps going).
        public void CleanCopied(double olderThan = 86400)
        {
            try
            {
                if (!Directory.Exists(CopiedDir)) return;
                foreach (var d in Directory.GetDirectories(CopiedDir))
                    try { if ((DateTime.Now - Directory.GetLastWriteTime(d)).TotalSeconds > olderThan) Directory.Delete(d, true); } catch { }
            }
            catch { }
        }

        /// December 2026: one big picture, or several pictures copied together, go as files: written here as
        /// "Picture.png" (or "Picture 1.png", "Picture 2.jpg", ...) and copied like files on disk, so they are sent at
        /// once when small and when pasted otherwise (PROTOCOL.md sections 9 and 11; nothing new on the wire).
        public void ClipboardPictures(IEnumerable<Tuple<byte[], string>> pics, string source = "this machine", D extra = null)
        {
            var ok = pics.Where(p => p.Item1 != null && p.Item1.Length > 0 && Kinds.ImageMimes.Contains(p.Item2)).ToList();
            if (ok.Count == 0) { FinishLocal(); Log(new D { ["what"] = "seen", ["src"] = source, ["note"] = "no picture in a format that is sent" }); return; }
            CleanCopied();
            var folder = Path.Combine(CopiedDir, DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" + C.Hex(C.Random(3)));
            var paths = new List<string>();
            try
            {
                Directory.CreateDirectory(folder);
                for (int i = 0; i < ok.Count; i++)
                {
                    var ext = ok[i].Item2 == "image/jpeg" ? "jpg" : ok[i].Item2 == "image/gif" ? "gif" : "png";
                    var p = Path.Combine(folder, (ok.Count == 1 ? "Picture" : "Picture " + (i + 1)) + "." + ext);
                    File.WriteAllBytes(p, ok[i].Item1);
                    paths.Add(p);
                }
            }
            catch (Exception x) { FinishLocal(); Log(new D { ["what"] = "seen", ["src"] = source, ["note"] = "the picture could not be kept to send: " + x.Message }); return; }
            var ex = extra != null ? new D(extra) : new D();
            ex["note"] = ok.Count > 1 ? ok.Count + " pictures sent as files" : "picture sent as a file: over " + Art.Human(Limits.PicturePush);
            ClipboardPaths(paths, source, ex);
        }

        public bool PlainOnly => Store.Bool("plain_only");
        /// 0.4.20: files sent when pasted, with no limit on their size or number (the receiving disk still has to fit them)
        public bool UnlimitedFiles => Store.Bool("unlimited_files");

        /// 0.4.18: the paste notice: "every" paste (the default), only "slow" ones (a transfer still running after 1 s), or "off".
        public string PasteNotice { get { var v = Store.Str("paste_notice"); return v == "slow" || v == "off" ? v : "every"; } }

        /// 0.4.15: a text copy that also has formatting. Formatting that is too big, or switched off, is left out and
        /// the copy goes as plain text.
        public void ClipboardRich(string text, byte[] html, byte[] rtf, string source = "this machine", D extra = null)
        {
            long more = (html?.Length ?? 0) + (rtf?.Length ?? 0);
            if (more == 0 || more > Limits.RichMax || PlainOnly) { ClipboardChanged(text, false, source, extra); return; }
            var summary = new D(C.TextSummary(text)) { ["tsha"] = C.Hex(C.Sha256(Encoding.UTF8.GetBytes(text))) };
            Offer("rich", FileBundle.PackRich(new RichText { Text = text, Html = html, Rtf = rtf }), summary, false, source, extra, ShowContent ? text : null);
        }

        /// 0.4.15: called by the shell's clipboard watcher for a copy of files and folders on disk. A small copy is sent
        /// at once; a bigger one is offered, and sent to a machine when it is pasted there.
        public void ClipboardPaths(IEnumerable<string> paths, string source = "this machine", D extra = null)
        {
            var w = FileBundle.WalkPaths(paths);
            long total = w.Files.Sum(f => f.Size);
            var x = extra != null ? new D(extra) : new D();
            if (w.Note != null) x["note"] = w.Note;
            if (w.Files.Count == 0 && w.Dirs.Count == 0)
            {
                if (!x.ContainsKey("note")) x["note"] = "no files to send";
                ClipboardChanged(null, false, source, x); return;
            }
            if (ShowContent) x["names"] = string.Join(", ", w.Files.Take(10).Select(f => f.Name));
            if (total <= Math.Min(Limits.EagerFiles, NetworkLimit) && w.Files.Count <= Limits.EagerFileCount)
            {
                var loaded = new List<FileEntry>();
                foreach (var f in w.Files)
                    try { loaded.Add(new FileEntry { Name = f.Name, Data = File.ReadAllBytes(f.Path), Mtime = f.Mtime }); } catch { }
                Offer("files", FileBundle.PackFiles(loaded, w.Dirs), new D { ["count"] = loaded.Count, ["lines"] = loaded.Count }, false, source, x, null);
                return;
            }
            if (!UnlimitedFiles && (total > Limits.OfferMax || w.Files.Count > Limits.OfferFileCount))
            {
                x["note"] = $"too much to copy: {w.Files.Count} files, {Art.Human(total)}";
                ClipboardChanged(null, false, source, x); return;
            }
            var man = FileBundle.MakeManifest(w.Files.Select(f => new ManifestFile { Name = f.Name, Size = f.Size, Mtime = f.Mtime }), w.Dirs);
            var off = new OfferEntry { Files = w.Files, Total = total };
            Offer("offer", man, new D { ["count"] = w.Files.Count, ["lines"] = w.Files.Count, ["total"] = total }, false, source, x, null, meta =>
            {
                // called with the gate held
                LoadSide();
                offers[meta.Str("id")] = off;
                PruneOffers();
            });
        }

        void Offer(string kind, byte[] data, D summary, bool secret, string source, D extra, string content, Action<D> after = null, bool heldBefore = false)
        {
            Nudge("a copy");
            var sha = C.Hex(C.Sha256(data));
            var b0 = new D { ["src"] = source, ["kind"] = kind, ["size"] = data.Length, ["sha"] = sha.Substring(0, 12) };
            if (kind == "files" || kind == "offer") b0["files"] = summary.Int("count");
            string tkey = Kinds.TextKey(new D(summary) { ["kind"] = kind, ["sha256"] = sha });
            if (extra != null) foreach (var kv in extra) b0[kv.Key] = kv.Value;
            if (content != null) b0["content"] = content;
            string ikey = kind == "image" ? Kinds.ImageKey(summary.Int("width"), summary.Int("height")) : null;
            double t = T.Now(), w = -1;
            lock (gate)
            {
                foreach (var k in wrote.Where(kv => t - kv.Value > KeepSeconds).Select(kv => kv.Key).ToList()) wrote.Remove(k);
                if (wrote.TryGetValue(sha, out var ww)) w = ww;
                else if (ikey != null && source != "this machine" && wrote.TryGetValue(ikey, out var wi)) w = wi;
                else if (tkey != null && wrote.TryGetValue(tkey, out var wt)) w = wt;      // the same text with or without its formatting
            }
            if (w >= 0 && (t - w < EchoSeconds || source != "this machine")) { FinishLocal(); b0["what"] = "dropped as echo"; Log(b0); return; }
            if (secret) { lock (gate) otherHere = true; OlderGone(); FinishLocal(); b0.Remove("sha"); b0["what"] = "skipped as secret"; Log(b0); return; }
            if (data.Length == 0) { FinishLocal(); return; }
            if (WatchOnly || Group == null || Store.Bool("paused") || !Store.Bool("enabled")) { lock (gate) otherHere = true; FinishLocal(); b0["what"] = "seen"; Log(b0); return; }
            // December 2026 (section 9a): the group's newest copy again, or an earlier one another system carried here late
            var meta0 = new D(summary) { ["kind"] = kind, ["sha256"] = sha };
            var look = kind == "image" ? Kinds.PictureLook(data) : null;
            var why = NotNew(meta0, data, look, source);
            if (why != null) { FinishLocal(); b0["what"] = "the same copy again, not sent"; b0["note"] = why; Log(b0); return; }
            if (!heldBefore && Breaker())
            {
                FinishLocal();
                HoldOffer(() => { LocalChangeStarted(); Offer(kind, data, summary, secret, source, extra, content, after, true); });
                b0["what"] = "held"; b0["note"] = "the clipboard here keeps changing: the newest copy goes in a moment"; Log(b0); return;
            }
            D meta;
            lock (gate)
            {
                // A new copy made here: newer than anything applied so far, so a waiting incoming write is dropped.
                localPending = Math.Max(0, localPending - 1); deferred = null;
                offerHeld = null;                    // anything the breaker made wait is older than this
                var g = Group ?? new D();
                long ctr = Math.Max(g.Int("ctr"), appliedCtr) + 1;
                g["ctr"] = ctr; Store.Set("group", g);
                meta = new D { ["id"] = C.Hex(C.Random(8)), ["ctr"] = ctr, ["origin"] = MeId, ["kind"] = kind, ["size"] = data.Length, ["sha256"] = sha, ["ts"] = T.NowMs() };
                foreach (var kv in summary) meta[kv.Key] = kv.Value;
                appliedCtr = ctr; appliedOrigin = MeId;
                SetLatest(meta, data, look, false);
                foreach (var ek in Kinds.EchoKeys(meta, data)) wrote[ek] = t;
                after?.Invoke(meta);
                if (outCurrent != null && outCurrent.State == "active") outCurrent.Cancelled = true;
            }
            SendCopy(meta, data, b0);
        }

        int LimitFor(string mid, string path)
        {
            if (path == "network") return NetworkLimit;
            return Limits.Bluetooth;
        }

        /// What to send for this copy on this kind of connection; false when it can't go. Formatted text that is big
        /// goes as its plain text over Bluetooth; an offer of files needs the network.
        bool ForPath(D meta, byte[] data, string path, out D m, out byte[] d)
        {
            m = meta; d = data;
            if (path == "network") return true;
            var kind = meta.Str("kind");
            if (kind == "offer") return false;
            if (kind == "rich" && data.Length > Limits.RichBluetooth)
            {
                var u = FileBundle.UnpackRich(data);
                if (u == null) return false;
                d = Encoding.UTF8.GetBytes(u.Text);
                m = new D(meta) { ["kind"] = "text", ["size"] = d.Length, ["sha256"] = C.Hex(C.Sha256(d)) };
                m.Remove("tsha");
            }
            return d.Length <= (kind == "files" ? Limits.BluetoothFiles : Limits.Bluetooth);
        }

        void SendCopy(D meta, byte[] data, D b0)
        {
            var tr = new Transfer(meta.Str("id"), "send", meta);
            var plan = new List<Tuple<D, string, D, byte[]>>();
            var cid = meta.Str("id");
            lock (gate) und = new Und { Id = cid, Kind = meta.Str("kind"), Size = meta.Int("size"), At = T.Now() };
            var expected = ApplePlan(meta);         // Macs that Apple's clipboard should reach: mid -> the Mac it comes from
            foreach (var kv in expected) SendExpect(kv.Key, kv.Value, meta, data);
            foreach (var m in Members())
            {
                var mid = m.Str("id"); var path = Route(mid);
                if (path == null && !expected.ContainsKey(mid))
                {
                    double went; lock (gate) unlinked.TryGetValue(mid, out went);
                    if (T.Now() - went < Limits.CatchUp) UndAdd(cid, mid, "gone");      // it was here a moment ago: the person counts on it
                }
                if (path == null || expected.ContainsKey(mid)) continue;
                if (!ForPath(meta, data, path, out var pm, out var pd) || (path == "network" && data.Length > LimitFor(mid, path)))
                {
                    Log(new D { ["what"] = "too big for " + path, ["peer"] = mid, ["src"] = b0.Str("src"), ["size"] = data.Length });
                    UndAdd(cid, mid, path == "network" ? "over the limit" : meta.Str("kind") == "offer" ? "needs the network" : "too big for bluetooth");
                    // December 2026: it still learns the copy's number, so its next copy isn't taken for old
                    var ses = SessionFor(mid, path);
                    if (ses != null) try { ses.SendJson(OlderNote(meta, false)); } catch { }
                    continue;
                }
                tr.Peers[mid] = new PeerState(path, pd.Length);
                plan.Add(Tuple.Create(m, path, pm, pd));
            }
            if (expected.Count > 0) T.Spawn(() => AwaitApple(meta, data, b0, expected, tr));
            if (plan.Count == 0)
            {
                if (expected.Count == 0) { var l0 = new D(b0) { ["what"] = "no one reachable" }; Log(l0); SetLastCopy(meta, "not sent", new List<string>(), new List<string>(), tr); }
                return;
            }
            lock (gate)
            {
                transfers[tr.Id] = tr; outCurrent = tr;
                if (transfers.Count > 20) foreach (var old in transfers.Values.OrderBy(x => x.Started).Take(transfers.Count - 20).ToList()) transfers.Remove(old.Id);
            }
            tr.Sample();
            UI?.TransferChanged(tr);
            var left = new CountdownEvent(plan.Count);
            foreach (var pl in plan)
            {
                var m = pl.Item1; var path = pl.Item2; var mid = m.Str("id"); var pm = pl.Item3; var pd = pl.Item4;
                T.Spawn(() =>
                {
                    try
                    {
                        var s = SessionFor(mid, path); if (s != null) SendToSession(s, pm, pd, tr); else { tr.Peers[mid].State = "failed"; UndAdd(cid, mid, "failed"); }
                    }
                    finally { left.Signal(); }
                });
            }
            T.Spawn(() =>
            {
                left.Wait();
                tr.Finished = T.Now();
                List<PeerState> ps; lock (tr.Peers) ps = tr.Peers.Values.ToList();
                tr.State = tr.Cancelled ? "cancelled" : ps.Any(p => p.State == "done" || p.State == "have") ? "done" : "failed";
                tr.Sample();
                UI?.TransferChanged(tr);
                var dur = tr.Finished.Value - tr.Started;
                var line = new D(b0) { ["what"] = tr.State == "done" ? "sent" : tr.State, ["ctr"] = meta.Int("ctr"), ["secs"] = Math.Round(dur, 3), ["rate"] = dur > 0 ? (int)(tr.DoneBytes / dur) : 0 };
                var to = new D();
                lock (tr.Peers) foreach (var kv in tr.Peers) to[NameOf(kv.Key)] = kv.Value.Path + ":" + kv.Value.State + (kv.Value.Note != null ? " (" + kv.Value.Note + ")" : "");
                line["to"] = J.Write(to);
                Log(line);
                lock (tr.Peers) SetLastCopy(meta, "sent", tr.Peers.Keys.ToList(), tr.Peers.Values.Select(p => p.Path).ToList(), tr);
            });
        }

        void SendToSession(Session s, D meta, byte[] data, Transfer tr)
        {
            PeerState peer = null;
            if (tr != null) lock (tr.Peers) tr.Peers.TryGetValue(s.PeerId, out peer);
            if (!s.ClaimCopy(meta.Str("id")))
            {
                // already going on this connection (a catch-up got there first): the copy arrives once, from that send
                if (peer != null) { peer.Done = data.Length; peer.State = "done"; }
                return;
            }
            var t0 = T.Now();
            try
            {
                s.SendJson(new D(meta) { ["t"] = "start" });
                int step = Limits.Chunk(s.Kind); var tid = C.Unhex(meta.Str("id"));
                for (int i = 0; i < data.Length; i += step)
                {
                    if (peer?.State == "have") { UndDone(meta.Str("id"), s.PeerId); return; }
                    if (tr != null && (tr.Cancelled || peer?.State == "cancelled"))
                    {
                        s.SendJson(new D { ["t"] = "cancel", ["id"] = meta.Str("id") });
                        if (peer != null) peer.State = "cancelled";
                        return;
                    }
                    s.SendChunk(tid, C.Sub(data, i, Math.Min(step, data.Length - i)));
                    if (peer != null) { peer.Done = Math.Min(data.Length, i + step); tr.Sample(); UI?.TransferChanged(tr); }
                }
                s.SendJson(new D { ["t"] = "end", ["id"] = meta.Str("id") });
                if (peer != null && peer.State != "have") { peer.Done = data.Length; peer.State = "done"; }
                UndDone(meta.Str("id"), s.PeerId);
                var dt = T.Now() - t0;
                if (s.Kind == "bluetooth" && data.Length >= 8192 && dt > 0)
                    lock (BleRate) { var r = data.Length / dt; BleRate[s.PeerId] = BleRate.TryGetValue(s.PeerId, out var old) ? 0.5 * old + 0.5 * r : r; }
            }
            catch { if (peer != null) peer.State = "failed"; UndAdd(meta.Str("id"), s.PeerId, "failed"); }
        }

        // ---- December 2026: saying when a copy didn't go across ----
        // One fact for the shells, so that a paste of old content on another machine never comes as a surprise: the last
        // copy made here didn't reach a member the person counts on, or a copy that was coming here broke off. Nothing
        // of this goes between machines. The same rules in all four cores:
        //   too big for bluetooth / needs the network / over the limit: this core didn't send it on that link. At once.
        //   failed: the transfer broke.          gone: no link now, but one in the 2 minutes before the copy.
        //     Both can come right by themselves (the link returns and the copy catches up), so they count only after
        //     5 seconds, and stop counting when the copy does arrive.
        //   A member not linked for longer, a secret copy, a cancelled one and the same copy again never count.
        //   It ends with the next copy made here or arriving, when the shell says the person has looked, or 2 minutes
        //   after the copy.
        public sealed class NotDeliveredPeer { public string Id, Name, Why; }
        /// Direction "out": the last copy made here. "in": a copy that was coming here, from the one machine in Peers, why "broke off".
        public sealed class NotDeliveredInfo { public string Direction, Id, Kind; public long Size; public double At; public List<NotDeliveredPeer> Peers; }
        sealed class UndEntry { public string Why; public double At; }
        sealed class Und { public string Id, Kind; public long Size; public double At; public bool Seen; public readonly Dictionary<string, UndEntry> To = new Dictionary<string, UndEntry>(); }
        sealed class UndIn { public string Id, Kind, From; public long Size; public double At; public bool Seen; }
        Und und;
        UndIn undIn;
        readonly Dictionary<string, double> unlinked = new Dictionary<string, double>();    // member id -> when its last link went
        /// A transfer that broke, or a member that just went, has this long to come right before it counts.
        public double NotDeliveredGrace = 5;
        static readonly HashSet<string> NotDeliveredHeals = new HashSet<string> { "failed", "gone" };

        void UndAdd(string cid, string mid, string why)
        {
            lock (gate)
            {
                var u = und;
                if (u == null || u.Id != cid || mid == MeId) return;
                if (u.To.TryGetValue(mid, out var old) && old.Why == why) return;
                u.To[mid] = new UndEntry { Why = why, At = T.Now() };
                u.Seen = false;
            }
            Log(new D { ["what"] = "didn't go across", ["peer"] = mid, ["note"] = why });
            UndTell(NotDeliveredHeals.Contains(why));
        }

        void UndDone(string cid, string mid)
        {
            bool gone;
            lock (gate) gone = und != null && und.Id == cid && und.To.Remove(mid);
            if (gone) UI?.StateChanged();
        }

        void UndBroke(D meta, string mid)
        {
            lock (gate) undIn = new UndIn { Id = meta.Str("id"), Kind = meta.Str("kind"), From = mid, Size = meta.Int("size"), At = T.Now() };
            UndTell(true);
        }

        /// The shells draw from StateChanged: now, or when the 5 seconds are up.
        void UndTell(bool later)
        {
            if (!later) { UI?.StateChanged(); return; }
            var ms = (int)((NotDeliveredGrace + 0.05) * 1000);
            T.Spawn(() => { Thread.Sleep(ms); UI?.StateChanged(); });
        }

        /// For the shells (the "!" in place of the paperclip, and the hover's first line): null, or where the last copy
        /// made here didn't get to, or the machine a copy was coming from when it broke off.
        public NotDeliveredInfo NotDelivered()
        {
            double t = T.Now();
            lock (gate)
            {
                var u = und; var g = Group;
                if (u != null && !u.Seen && t - u.At < Limits.CatchUp && g != null)
                {
                    var known = GM(g);
                    var peers = u.To.Where(kv => known.Dict(kv.Key) != null && (!NotDeliveredHeals.Contains(kv.Value.Why) || t - kv.Value.At >= NotDeliveredGrace))
                        .OrderBy(kv => kv.Value.At).ThenBy(kv => kv.Key, StringComparer.Ordinal)
                        .Select(kv => new NotDeliveredPeer { Id = kv.Key, Name = NameOf(kv.Key), Why = kv.Value.Why }).ToList();
                    if (peers.Count > 0) return new NotDeliveredInfo { Direction = "out", Id = u.Id, Kind = u.Kind, Size = u.Size, At = u.At, Peers = peers };
                }
                var i = undIn;
                if (i != null && !i.Seen && t - i.At >= NotDeliveredGrace && t - i.At < Limits.CatchUp)
                    return new NotDeliveredInfo { Direction = "in", Id = i.Id, Kind = i.Kind, Size = i.Size, At = i.At,
                        Peers = new List<NotDeliveredPeer> { new NotDeliveredPeer { Id = i.From, Name = NameOf(i.From), Why = "broke off" } } };
            }
            return null;
        }

        /// The person has looked (the hover opened): the "!" goes, until there is something new to say.
        public void NotDeliveredSeen()
        {
            lock (gate) { if (und != null) und.Seen = true; if (undIn != null) undIn.Seen = true; }
            UI?.StateChanged();
        }

        // ---- 0.4.16: Macs that share Apple's clipboard get one copy between them ----
        sealed class ApplePair { public double Seen, Delay = 2, At; public int Misses; }
        readonly Dictionary<string, ApplePair> applePairs = new Dictionary<string, ApplePair>();
        readonly Dictionary<string, HashSet<string>> appleOk = new Dictionary<string, HashSet<string>>();
        static readonly HashSet<string> AppleKinds = new HashSet<string> { "text", "rich", "image", "files" };

        static string PairKey(string a, string b) => string.CompareOrdinal(a, b) < 0 ? a + "|" + b : b + "|" + a;

        D PairsJson()
        {
            lock (gate)
            {
                var o = new D();
                foreach (var kv in applePairs) o[kv.Key] = new D { ["seen"] = kv.Value.Seen, ["delay"] = kv.Value.Delay, ["misses"] = kv.Value.Misses, ["at"] = kv.Value.At };
                return o;
            }
        }

        void MergePairs(D pairs)
        {
            if (pairs == null) return;
            lock (gate)
                foreach (var kv in pairs)
                {
                    if (!(kv.Value is D v) || kv.Key.Split('|').Length != 2) continue;
                    double at = v.Num("at");
                    applePairs.TryGetValue(kv.Key, out var cur);
                    if (cur == null || at > cur.At)
                        applePairs[kv.Key] = new ApplePair { Seen = Math.Max(v.Num("seen"), cur?.Seen ?? 0), Delay = v.Num("delay", 2), Misses = (int)v.Int("misses"), At = at };
                }
        }

        void PairMiss(string a, string b)
        {
            var k = PairKey(a, b); ApplePair p; List<Session> ss;
            lock (gate)
            {
                if (!applePairs.TryGetValue(k, out p)) applePairs[k] = p = new ApplePair();
                p.Misses++; p.At = T.Now();
                ss = sessions.Values.Select(l => l.FirstOrDefault()).Where(x => x != null).ToList();
            }
            var msg = new D { ["t"] = "apple_pairs", ["pairs"] = new D { [k] = new D { ["seen"] = p.Seen, ["delay"] = p.Delay, ["misses"] = p.Misses, ["at"] = p.At } } };
            foreach (var x in ss) try { x.SendJson(msg); } catch { }
        }

        bool PairActive(string k) => applePairs.TryGetValue(k, out var p) && T.Now() - p.Seen <= 3600 && p.Misses < 2;

        /// Which Macs get this copy from Apple's clipboard instead: mid -> the Mac it comes from. Macs Apple has been seen
        /// linking lately form a set; the one with the best connection gets the copy, the rest a short note to expect it.
        Dictionary<string, string> ApplePlan(D meta)
        {
            var o = new Dictionary<string, string>();
            if (!AppleShares || !AppleKinds.Contains(meta.Str("kind") ?? "")) return o;
            var macs = Members().Select(m => m.Str("id")).Where(x => OsOf(x) == "mac" && Route(x) != null).ToList();
            var parent = macs.ToDictionary(x => x, x => x);
            Func<string, string> find = null;
            find = x => parent[x] == x ? x : (parent[x] = find(parent[x]));
            lock (gate)
                foreach (var k in applePairs.Keys.ToList())
                {
                    var p = k.Split('|');
                    if (PairActive(k) && parent.ContainsKey(p[0]) && parent.ContainsKey(p[1])) parent[find(p[0])] = find(p[1]);
                }
            foreach (var g in macs.GroupBy(x => find(x)))
            {
                var list = g.ToList();
                if (list.Count < 2) continue;
                var relay = list.OrderBy(x => Limits.Order(Route(x))).First();
                foreach (var x in list) if (x != relay) o[x] = relay;
            }
            return o;
        }

        void SendExpect(string mid, string via, D meta, byte[] data)
        {
            var path = Route(mid); var s = path == null ? null : SessionFor(mid, path);
            if (s == null) return;
            var keys = new[] { meta.Str("sha256") }.Concat(Kinds.EchoKeys(meta, data)).Distinct().OrderBy(x => x, StringComparer.Ordinal).Cast<object>().ToList();
            try { s.SendJson(new D { ["t"] = "expect", ["id"] = meta.Str("id"), ["ctr"] = meta.Int("ctr"), ["origin"] = meta.Str("origin"), ["kind"] = meta.Str("kind"), ["keys"] = keys, ["via"] = via }); } catch { }
        }

        /// Waits for each Mac to say Apple's clipboard brought the copy; any that hasn't gets it directly.
        void AwaitApple(D meta, byte[] data, D b0, Dictionary<string, string> expected, Transfer tr)
        {
            var cid = meta.Str("id"); var t0 = T.Now();
            Func<string, string> state = x => { lock (tr.Peers) return tr.Peers.TryGetValue(x, out var ps) ? ps.State : null; };
            while (expected.Values.Distinct().Any(v => state(v) == "active") && T.Now() - t0 < 60) Thread.Sleep(100);
            var start = T.Now(); var waits = new Dictionary<string, double>();
            lock (gate)
                foreach (var kv in expected)
                {
                    double d = applePairs.TryGetValue(PairKey(kv.Key, kv.Value), out var p) ? p.Delay : 2;
                    waits[kv.Key] = state(kv.Value) == "done" ? Math.Min(8, Math.Max(2, 2 * d + 0.5)) : 0;
                }
            var pending = new Dictionary<string, string>(expected);
            while (pending.Count > 0)
            {
                HashSet<string> got; lock (gate) got = appleOk.TryGetValue(cid, out var g) ? new HashSet<string>(g) : new HashSet<string>();
                foreach (var mid in pending.Keys.Where(got.Contains).ToList())
                {
                    pending.Remove(mid);
                    Log(new D(b0) { ["what"] = "sent", ["peer"] = mid, ["note"] = "delivered by Apple from " + NameOf(expected[mid]) });
                }
                foreach (var kv in pending.Where(kv => T.Now() - start >= waits[kv.Key]).ToList())
                {
                    pending.Remove(kv.Key);
                    string why;
                    if (state(kv.Value) != "done") why = NameOf(kv.Value) + " didn't get it";
                    else { why = "Apple's clipboard missed it"; PairMiss(kv.Key, kv.Value); }
                    bool ok = false;
                    var path = Route(kv.Key); var s = path == null ? null : SessionFor(kv.Key, path);
                    if (s != null && ForPath(meta, data, path, out var pm, out var pd))
                    {
                        lock (tr.Peers) tr.Peers[kv.Key] = new PeerState(path, pd.Length);
                        SendToSession(s, pm, pd, tr);
                        ok = state(kv.Key) == "done";
                    }
                    Log(new D(b0) { ["what"] = ok ? "sent" : "failed", ["peer"] = kv.Key, ["note"] = why + ": sent directly" });
                }
                if (pending.Count > 0) Thread.Sleep(100);
            }
            lock (gate) appleOk.Remove(cid);
        }

        // ---- 0.4.15/0.4.16: files sent when pasted, resumable ----
        [System.Runtime.InteropServices.DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);
        const uint EsContinuous = 0x80000000, EsSystemRequired = 0x00000001;

        /// A fetch of offered files running here, over all its attempts. Read by the clipboard's file streams too.
        public sealed class FetchJob
        {
            public List<ManifestFile> Files; public List<string> Dirs; public Placer Pl; public string StagingDir; public Transfer Tr; public string Origin;
            public long[] Have; public string[] State; public string[] Notes; public int[] Tries, Gen;
            public double Last = T.Now();
            public volatile bool Ended; public bool Ok;
            public readonly object Lock = new object();
            public string Staging(int i) => FileBundle.Long(Path.Combine(StagingDir, i + ".part"));
            public bool Todo { get { lock (Lock) return State.Contains("todo"); } }
        }

        sealed class Attempt
        {
            public Session Session; public FetchJob Job;
            public readonly ManualResetEventSlim Ev = new ManualResetEventSlim(false);
            public volatile string End; public int CurI = -1; public FileStream CurF; public double Last = T.Now();
        }

        readonly Dictionary<string, Attempt> attempts = new Dictionary<string, Attempt>();   // fetch attempt id -> an attempt running here
        readonly Dictionary<string, FetchJob> jobs = new Dictionary<string, FetchJob>();      // transfer id -> a fetch running here
        List<D> recent = new List<D>();                                                       // files received lately, for reuse
        bool sideLoaded;

        string SidePath(string name) => Path.Combine(Store.Dir, name);

        /// Offers made here, and files received lately, survive a restart for their 15 minutes. Call with the gate held.
        void LoadSide()
        {
            if (sideLoaded) return;
            sideLoaded = true;
            try
            {
                foreach (var kv in J.Parse(File.ReadAllText(SidePath("offers.json"))))
                    if (kv.Value is D d)
                    {
                        var files = new List<DiskFile>();
                        if (d.TryGetValue("files", out var fv) && fv is System.Collections.IEnumerable fe)
                            foreach (var x in fe)
                                if (x is object[] a && a.Length == 4) files.Add(new DiskFile { Name = a[0] as string, Path = a[1] as string, Size = Convert.ToInt64(a[2]), Mtime = Convert.ToInt64(a[3]) });
                                else if (x is System.Collections.ArrayList al && al.Count == 4) files.Add(new DiskFile { Name = al[0] as string, Path = al[1] as string, Size = Convert.ToInt64(al[2]), Mtime = Convert.ToInt64(al[3]) });
                        offers[kv.Key] = new OfferEntry { Files = files, Total = files.Sum(f => f.Size), At = d.Num("at"), LastUse = d.Num("last") };
                    }
            }
            catch { }
            try { recent = J.Parse(File.ReadAllText(SidePath("recent.json"))).List("recent"); } catch { recent = new List<D>(); }
            PruneOffers();
        }

        /// Call with the gate held.
        void PruneOffers()
        {
            foreach (var k in offers.Where(kv => !kv.Value.Alive).Select(kv => kv.Key).ToList()) offers.Remove(k);
            recent = recent.Where(e => T.Now() - e.Num("at") <= Limits.OfferWindow && File.Exists(FileBundle.Long(e.Str("path")))).ToList();
            SaveSide();
        }

        /// Call with the gate held.
        void SaveSide()
        {
            try
            {
                var o = new D();
                foreach (var kv in offers)
                    o[kv.Key] = new D { ["files"] = kv.Value.Files.Select(f => (object)new object[] { f.Name, f.Path, f.Size, f.Mtime }).ToList(), ["at"] = kv.Value.At, ["last"] = kv.Value.LastUse };
                File.WriteAllText(SidePath("offers.json.tmp"), J.Write(o));
                File.Copy(SidePath("offers.json.tmp"), SidePath("offers.json"), true);
                File.WriteAllText(SidePath("recent.json.tmp"), J.Write(new D { ["recent"] = recent }));
                File.Copy(SidePath("recent.json.tmp"), SidePath("recent.json"), true);
            }
            catch { }
        }

        /// A member pasted files this machine offered: send what it still needs, from where it stopped. Each file is
        /// checked against what was copied; a changed one is skipped, the rest still go.
        void ServeFetch(Session s, D m)
        {
            var oid = m.Str("id") ?? ""; var fid = m.Str("fid") ?? "";
            if (fid.Length != 16) return;
            Action<string> refuse = n =>
            {
                try { s.SendJson(new D { ["t"] = "fcancel", ["fid"] = fid, ["note"] = n }); } catch { }
                Log(new D { ["what"] = "fetch refused", ["src"] = s.Kind, ["peer"] = s.PeerId, ["note"] = n });
            };
            OfferEntry o; lock (gate) { LoadSide(); offers.TryGetValue(oid, out o); }
            if (s.Kind != "network") { refuse("files are only sent over the network"); return; }
            if (o == null || !o.Alive) { refuse("that copy is no longer available"); return; }
            var need = new List<Tuple<int, long, string>>();
            if (m.TryGetValue("need", out var nv) && nv is System.Collections.IEnumerable ne && !(nv is string))
            {
                foreach (var x in ne)
                {
                    var a = (x as System.Collections.IEnumerable)?.Cast<object>().ToList();
                    if (a == null || a.Count < 2) continue;
                    need.Add(Tuple.Create(Convert.ToInt32(a[0]), Convert.ToInt64(a[1]), a.Count > 2 ? a[2] as string : null));
                }
            }
            else need = Enumerable.Range(0, o.Files.Count).Select(i => Tuple.Create(i, 0L, (string)null)).ToList();
            need = need.Where(n => n.Item1 >= 0 && n.Item1 < o.Files.Count).ToList();
            lock (gate) { o.LastUse = T.Now(); SaveSide(); }
            long left = need.Sum(n => Math.Max(0, o.Files[n.Item1].Size - n.Item2));
            var tr = new Transfer(fid, "send", new D { ["kind"] = "files", ["size"] = left, ["lines"] = need.Count, ["count"] = need.Count });
            var peer = new PeerState(s.Kind);
            lock (tr.Peers) tr.Peers[s.PeerId] = peer;
            lock (gate) { transfers[fid] = tr; serving[fid] = tr; }
            UI?.TransferChanged(tr);
            SetThreadExecutionState(EsContinuous | EsSystemRequired);
            string note = null; int skipped = 0; double lastSave = T.Now();
            try
            {
                s.SendJson(new D { ["t"] = "fstart", ["fid"] = fid });
                var tid = C.Unhex(fid); var buf = new byte[Limits.FetchChunk];
                foreach (var n in need)
                {
                    if (tr.Cancelled) { note = "cancelled"; break; }
                    var f = o.Files[n.Item1]; long off = n.Item2;
                    Action<string> skip = why => { skipped++; s.SendJson(new D { ["t"] = "fskip", ["fid"] = fid, ["i"] = n.Item1, ["note"] = f.Name + " " + why }); };
                    FileInfo fi;
                    try { fi = new FileInfo(FileBundle.Long(f.Path)); } catch { skip("could not be read"); continue; }
                    if (!fi.Exists || fi.Length != f.Size || new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() != f.Mtime || off < 0 || off > f.Size)
                    { skip("changed after it was copied"); continue; }
                    FileStream r;
                    try { r = new FileStream(FileBundle.Long(f.Path), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16); }
                    catch { skip("could not be read"); continue; }
                    using (r)
                    using (var sha = System.Security.Cryptography.SHA256.Create())
                    {
                        long got = 0; int k;
                        while (got < off && (k = r.Read(buf, 0, (int)Math.Min(buf.Length, off - got))) > 0) { sha.TransformBlock(buf, 0, k, null, 0); got += k; }
                        if (off > 0)
                        {
                            var copy = System.Security.Cryptography.SHA256.Create();
                            // the hash of the first `off` bytes, to check against the other machine's
                            r.Position = 0; long g2 = 0;
                            while (g2 < off && (k = r.Read(buf, 0, (int)Math.Min(buf.Length, off - g2))) > 0) { copy.TransformBlock(buf, 0, k, null, 0); g2 += k; }
                            copy.TransformFinalBlock(new byte[0], 0, 0);
                            bool same = got == off && C.Hex(copy.Hash) == n.Item3;
                            copy.Dispose();
                            if (!same) { skip("changed after it was copied"); continue; }
                            r.Position = off;
                        }
                        if (off == f.Size && f.Size > 0) { s.SendJson(new D { ["t"] = "fsame", ["fid"] = fid, ["i"] = n.Item1 }); continue; }
                        s.SendJson(new D { ["t"] = "ffile", ["fid"] = fid, ["i"] = n.Item1, ["off"] = off });
                        long at = off; bool shortRead = false;
                        while (at < f.Size && !tr.Cancelled)
                        {
                            k = r.Read(buf, 0, (int)Math.Min(buf.Length, f.Size - at));
                            if (k <= 0) { shortRead = true; break; }
                            var piece = k == buf.Length ? buf : C.Sub(buf, 0, k);
                            s.SendChunk(tid, piece);
                            sha.TransformBlock(piece, 0, k, null, 0);
                            at += k; peer.Done += k;
                            tr.Sample(); UI?.TransferChanged(tr);
                            if (T.Now() - lastSave > 60) { lastSave = T.Now(); lock (gate) { o.LastUse = lastSave; SaveSide(); } }
                        }
                        if (tr.Cancelled) { note = "cancelled"; break; }
                        if (shortRead) { skip("changed after it was copied"); continue; }
                        sha.TransformFinalBlock(new byte[0], 0, 0);
                        s.SendJson(new D { ["t"] = "fdone", ["fid"] = fid, ["i"] = n.Item1, ["sha256"] = C.Hex(sha.Hash) });
                    }
                }
                if (note != null) s.SendJson(new D { ["t"] = "fcancel", ["fid"] = fid, ["note"] = note });
                else s.SendJson(new D { ["t"] = "fend", ["fid"] = fid });
            }
            catch (Exception ex) { if (note == null) note = "could not send: " + ex.Message; }
            SetThreadExecutionState(EsContinuous);
            lock (gate) { o.LastUse = T.Now(); SaveSide(); serving.Remove(fid); }
            tr.Finished = T.Now();
            tr.State = tr.Cancelled ? "cancelled" : note != null ? "failed" : "done";
            peer.State = tr.State;
            tr.Sample(); UI?.TransferChanged(tr);
            double dur = tr.Finished.Value - tr.Started;
            var line = new D { ["what"] = note == null ? "files sent" : "files not sent", ["src"] = s.Kind, ["peer"] = s.PeerId, ["size"] = peer.Done, ["files"] = need.Count, ["secs"] = Math.Round(dur, 3), ["rate"] = dur > 0 ? (long)(peer.Done / dur) : 0 };
            if (skipped > 0) line["skipped"] = skipped;
            if (note != null) line["note"] = note;
            Log(line);
            if (note == null) SetLastCopy(new D { ["kind"] = "files", ["size"] = peer.Done, ["lines"] = need.Count }, "sent", new List<string> { s.PeerId }, new List<string> { s.Kind }, tr);
        }

        Tuple<string, long> Reuse(ManifestFile f)
        {
            lock (gate)
            {
                LoadSide();
                for (int k = recent.Count - 1; k >= 0; k--)
                {
                    var e = recent[k];
                    if (e.Str("rel") == f.Name && e.Int("size") == f.Size && e.Int("mtime") == f.Mtime)
                        try { var fi = new FileInfo(FileBundle.Long(e.Str("path"))); if (fi.Exists) return Tuple.Create(fi.FullName, Math.Min(fi.Length, f.Size)); } catch { }
                }
            }
            return null;
        }

        void Remember(ManifestFile f, string path)
        {
            lock (gate)
            {
                recent.RemoveAll(e => e.Str("path") == path);
                recent.Add(new D { ["rel"] = f.Name, ["size"] = f.Size, ["mtime"] = f.Mtime, ["path"] = path, ["at"] = T.Now() });
                if (recent.Count > 5000) recent.RemoveRange(0, recent.Count - 5000);
            }
        }

        /// Fetches offered files from the machine that copied them into the folder `dest` (empty). With `place`, they
        /// are put under their exact names, and anything Windows refuses goes into a .zip in its place; without, they
        /// stay as numbered parts for the clipboard's file streams (see VirtualFiles). Interruptions are retried,
        /// resuming where they stopped, for up to 15 minutes without progress. Blocks until done. Returns the top-level
        /// files and folders (with `place`), or null with why not in `note`. `only`: just that file, for the preview; it
        /// shows no transfer.
        public List<string> FetchOffer(D meta, byte[] manifest, string dest, out string note, bool place = true, Action<FetchJob> started = null, int only = -1)
        {
            note = null;
            var man = FileBundle.ParseManifest(manifest);
            if (man == null) { note = "the list of files could not be read"; return null; }
            var origin = meta.Str("origin") ?? "";
            long total = man.Files.Sum(f => f.Size);
            var xid = C.Hex(C.Random(8));
            var tr = new Transfer(xid, "recv", new D { ["kind"] = "files", ["size"] = total, ["lines"] = man.Files.Count, ["count"] = man.Files.Count });
            var peer = new PeerState("network");
            lock (tr.Peers) tr.Peers[origin] = peer;
            int nf = man.Files.Count;
            var job = new FetchJob
            {
                Files = man.Files, Dirs = man.Dirs, Tr = tr, Origin = origin, Have = new long[nf], State = Enumerable.Repeat("todo", nf).ToArray(),
                Notes = new string[nf], Tries = new int[nf], Gen = new int[nf], StagingDir = Path.Combine(dest, Placer.StagingName),
            };
            try
            {
                if (place) { job.Pl = new Placer(dest); if (only < 0) foreach (var d in man.Dirs) job.Pl.AddDir(d); }
                else Directory.CreateDirectory(FileBundle.Long(job.StagingDir));
            }
            catch (Exception ex) { note = "could not write the files: " + ex.Message; return null; }
            long reused = 0;
            for (int i = 0; i < nf; i++)
            {
                var got = Reuse(man.Files[i]);
                if (got == null) continue;
                try { File.Copy(FileBundle.Long(got.Item1), job.Staging(i), true); job.Have[i] = got.Item2; reused += got.Item2; } catch { }
            }
            peer.Done = job.Have.Sum();
            if (only >= 0) for (int i = 0; i < nf; i++) if (i != only) job.State[i] = "left";
            lock (gate) { jobs[xid] = job; if (only < 0) transfers[xid] = tr; }
            UI?.TransferChanged(tr);
            started?.Invoke(job);
            SetThreadExecutionState(EsContinuous | EsSystemRequired);
            int tries = 0;
            while (job.Todo)
            {
                if (tr.Cancelled) { note = "cancelled here"; break; }
                if (T.Now() - job.Last > Limits.OfferWindow) { note = $"nothing arrived for {Limits.OfferWindow / 60:0} minutes"; break; }
                var s = SessionFor(origin, "network");
                if (s == null) { peer.Note = $"waiting for {NameOf(origin)}, canceled in {Math.Max(1, (int)((Limits.OfferWindow - (T.Now() - job.Last)) / 60) + 1)} min"; UI?.TransferChanged(tr); Thread.Sleep(1000); continue; }
                long needed; lock (job.Lock) needed = Enumerable.Range(0, nf).Where(i => job.State[i] == "todo").Sum(i => job.Files[i].Size - job.Have[i]);
                try
                {
                    var free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(dest))).AvailableFreeSpace;
                    if (free < needed + 64L * 1024 * 1024) { peer.Note = "paused: not enough room on this disk for " + Art.Human(needed); UI?.TransferChanged(tr); Thread.Sleep(5000); continue; }
                }
                catch { }
                tries++;
                peer.Note = tries > 1 ? "reconnected, resuming" : null;
                var fid = C.Hex(C.Random(8));
                var needList = new List<object>();
                for (int i = 0; i < nf; i++)
                {
                    if (job.State[i] != "todo") continue;
                    string h = null;
                    if (job.Have[i] > 0) { h = FileBundle.PrefixSha(job.Staging(i), job.Have[i]); if (h == null) job.Have[i] = 0; }
                    needList.Add(new object[] { i, job.Have[i], h });
                }
                var a = new Attempt { Session = s, Job = job };
                lock (gate) attempts[fid] = a;
                try
                {
                    s.SendJson(new D { ["t"] = "fetch", ["id"] = meta.Str("id"), ["fid"] = fid, ["need"] = needList });
                    while (!a.Ev.Wait(500))
                    {
                        bool alive; lock (gate) alive = sessions.TryGetValue(origin, out var l) && l.Contains(s);
                        if (tr.Cancelled) { try { s.SendJson(new D { ["t"] = "fcancel", ["fid"] = fid }); } catch { } break; }
                        if (!alive) { a.End = "connection lost"; break; }
                        if (T.Now() - a.Last > Limits.FetchStall) { try { s.SendJson(new D { ["t"] = "fcancel", ["fid"] = fid }); } catch { } a.End = $"nothing arrived for {Limits.FetchStall:0} s"; break; }
                    }
                }
                catch (Exception ex) { a.End = ex.Message; }
                lock (gate) attempts.Remove(fid);
                lock (job.Lock) { a.CurF?.Dispose(); a.CurF = null; a.CurI = -1; }
                var end = a.End;
                if (end != null && end != "ok" && job.Todo)
                {
                    if (end.Contains("no longer available") || end.Contains("only sent over the network")) { note = end; break; }
                    peer.Note = $"interrupted ({end}), reconnecting";
                    UI?.TransferChanged(tr);
                    Log(new D { ["what"] = "fetch interrupted", ["peer"] = origin, ["note"] = end, ["done"] = job.Have.Sum(), ["size"] = total });
                    Thread.Sleep(1000);
                }
            }
            SetThreadExecutionState(EsContinuous);
            lock (gate) jobs.Remove(xid);
            var tops = job.Pl?.Close();
            var done = Enumerable.Range(0, nf).Where(i => job.State[i] == "done").ToList();
            var skipped = Enumerable.Range(0, nf).Where(i => job.State[i] == "skip").Select(i => job.Files[i].Name + ": " + (job.Notes[i] ?? "skipped")).ToList();
            for (int i = 0; i < nf; i++)                 // what is here now can be used again if the same files come again
            {
                var f = job.Files[i];
                string p = job.State[i] == "todo" || job.Pl == null ? job.Staging(i)
                    : job.Pl.Created.Contains(f.Name) ? FileBundle.Long(Path.Combine(new[] { dest }.Concat(f.Name.Split('/')).ToArray())) : null;
                if (p != null && File.Exists(p) && (job.State[i] == "done" || job.Have[i] > 0)) Remember(f, p);
            }
            lock (gate) PruneOffers();
            bool ok = note == null && (done.Count > 0 || nf == 0);
            lock (job.Lock) { job.Ok = ok; job.Ended = true; }
            tr.Finished = T.Now();
            tr.State = ok ? "done" : tr.Cancelled ? "cancelled" : "failed";
            peer.State = tr.State; peer.Note = null;
            tr.Sample(); UI?.TransferChanged(tr);
            long gotBytes = done.Sum(i => job.Files[i].Size);
            double dur = tr.Finished.Value - tr.Started;
            var line = new D { ["what"] = only >= 0 ? "picture fetched to show" : ok ? "files fetched" : "fetch failed", ["src"] = "network", ["peer"] = origin, ["size"] = gotBytes, ["files"] = done.Count, ["secs"] = Math.Round(dur, 3), ["rate"] = dur > 0 ? (long)(gotBytes / dur) : 0 };
            if (note != null) line["note"] = note;
            if (reused > 0) line["reused"] = reused;
            if (tries > 1) line["attempts"] = tries;
            if (skipped.Count > 0) line["skipped"] = string.Join("; ", skipped);
            if (job.Pl != null && job.Pl.Zipped.Count > 0) line["zipped"] = string.Join("; ", job.Pl.Zipped.Select(z => z.Item1 + " -> " + Path.GetFileName(z.Item2)));
            Log(line);
            if (!ok) { if (note == null) note = "nothing arrived"; return null; }
            if (only >= 0) return tops ?? new List<string>();
            SetLastCopy(new D { ["kind"] = "files", ["size"] = gotBytes, ["lines"] = done.Count }, "received", new List<string> { origin }, new List<string> { "network" }, tr);
            return tops ?? new List<string>();
        }

        /// Messages of a fetch attempt running here.
        void FetchMsg(Session s, string t, D m)
        {
            Attempt a; lock (gate) attempts.TryGetValue(m.Str("fid") ?? "", out a);
            if (a == null || a.Session != s) return;
            var job = a.Job;
            a.Last = T.Now();
            if (t == "fend") { a.End = "ok"; a.Ev.Set(); return; }
            if (t == "fcancel") { a.End = string.IsNullOrEmpty(m.Str("note")) ? "cancelled on the other machine" : m.Str("note"); a.Ev.Set(); return; }
            if (t == "fstart") return;
            int i = (int)m.Int("i"); bool endNow = false;
            lock (job.Lock)
            {
                if (i < 0 || i >= job.Files.Count || job.State[i] != "todo") return;
                var f = job.Files[i];
                a.CurF?.Dispose(); a.CurF = null; a.CurI = -1;
                switch (t)
                {
                    case "ffile":
                        long off = m.Int("off");
                        if (off != job.Have[i]) { if (off != 0) { endNow = true; break; } job.Have[i] = 0; job.Gen[i]++; }
                        try
                        {
                            a.CurF = new FileStream(job.Staging(i), off == 0 ? FileMode.Create : FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete, 1 << 16);
                            a.CurF.SetLength(off); a.CurF.Position = off; a.CurI = i;
                        }
                        catch { endNow = true; }
                        break;
                    case "fdone":
                    case "fsame":
                        bool ok = job.Have[i] == f.Size;
                        if (ok && f.Size == 0) try { using (new FileStream(job.Staging(i), FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) { } } catch { }
                        if (ok && t == "fdone") ok = FileBundle.PrefixSha(job.Staging(i), f.Size) == m.Str("sha256");
                        if (ok)
                        {
                            job.State[i] = "done";
                            if (job.Pl != null) try { job.Pl.AddFile(f.Name, job.Staging(i), f.Mtime); } catch (Exception ex) { job.State[i] = "skip"; job.Notes[i] = "could not be written: " + ex.Message; }
                        }
                        else
                        {
                            job.Tries[i]++; job.Have[i] = 0; job.Gen[i]++;
                            if (job.Tries[i] >= 2) { job.State[i] = "skip"; job.Notes[i] = "did not arrive whole"; }
                        }
                        break;
                    case "fskip":
                        job.State[i] = "skip"; job.Notes[i] = string.IsNullOrEmpty(m.Str("note")) ? "skipped" : m.Str("note");
                        job.Have[i] = 0; job.Gen[i]++;
                        try { File.Delete(job.Staging(i)); } catch { }
                        break;
                }
                job.Last = T.Now();
            }
            if (endNow) { a.End = "out of step"; a.Ev.Set(); return; }
            var tr = job.Tr; lock (tr.Peers) if (tr.Peers.TryGetValue(job.Origin, out var ps)) ps.Done = job.Have.Sum();
            UI?.TransferChanged(tr);
        }

        void FetchChunk(Attempt a, byte[] data)
        {
            var job = a.Job;
            lock (job.Lock)
            {
                if (a.CurF == null || a.CurI < 0) return;
                int i = a.CurI;
                if (job.Have[i] + data.Length > job.Files[i].Size) { a.End = "more arrived than was offered"; a.Ev.Set(); return; }
                try { a.CurF.Write(data, 0, data.Length); a.CurF.Flush(); }
                catch (Exception ex) { a.End = "could not write: " + ex.Message; a.Ev.Set(); return; }
                job.Have[i] += data.Length;
                a.Last = job.Last = T.Now();
            }
            var tr = job.Tr; lock (tr.Peers) if (tr.Peers.TryGetValue(job.Origin, out var ps)) ps.Done = job.Have.Sum();
            tr.Sample(); UI?.TransferChanged(tr);
        }

        public void CancelTransfer(string tid)
        {
            Transfer tr; Recv r; bool streaming;
            lock (gate) { transfers.TryGetValue(tid, out tr); recvs.TryGetValue(tid, out r); streaming = jobs.ContainsKey(tid) || serving.ContainsKey(tid); }
            if (tr == null || tr.State != "active") return;
            if (streaming) { tr.Cancelled = true; return; }
            if (tr.Direction == "send") tr.Cancelled = true;
            else if (r != null) { try { r.Session.SendJson(new D { ["t"] = "cancel", ["id"] = tid }); } catch { } FailRecv(tid, "cancelled here", "cancelled"); }
        }

        /// Measures a Bluetooth link's speed with one padded message.
        public void Probe(Session s, int size = 8192)
        {
            var n = C.Hex(C.Random(4));
            s.Probe = Tuple.Create(n, DateTime.UtcNow, size);
            try { s.SendJson(new D { ["t"] = "probe", ["n"] = n, ["pad"] = new string('0', size) }); } catch { }
        }

        // ---- status for the shell ------------------------------------------------------------------------
        void SetLastCopy(D meta, string direction, List<string> peers, List<string> paths, Transfer tr)
        {
            Last = new LastCopy
            {
                At = T.Now(), Direction = direction, Peers = peers, Paths = paths.Distinct().OrderBy(x => x).ToList(), Kind = meta.Str("kind"),
                Size = meta.Int("size"), Total = meta.Int("total"), Chars = (int)meta.Int("chars"), Words = (int)meta.Int("words"), Lines = (int)meta.Int("lines"),
                Mime = meta.Str("mime"), Width = (int)meta.Int("width"), Height = (int)meta.Int("height"),
                Secs = tr != null && tr.Finished.HasValue ? tr.Finished.Value - tr.Started : 0, Rate = tr?.AvgRate() ?? 0,
            };
            UI?.StateChanged();
        }

        /// 0.4.21: each member and how it is linked now, for the hover panel's radar.
        public List<Tuple<string, string, bool, bool>> LinkKinds()
        {
            var o = new List<Tuple<string, string, bool, bool>>();
            foreach (var m in Members())
            {
                var id = m.Str("id"); List<Session> ss;
                lock (gate) ss = sessions.TryGetValue(id, out var l) ? l.ToList() : new List<Session>();
                o.Add(Tuple.Create(id, m.Str("name"), ss.Any(x => x.Kind == "bluetooth"), ss.Any(x => x.Kind == "network")));
            }
            return o;
        }

        public Transfer ActiveTransfer() { lock (gate) return transfers.Values.Where(t => t.State == "active").OrderByDescending(t => t.Started).FirstOrDefault(); }
        public List<Transfer> RecentTransfers() { lock (gate) return transfers.Values.ToList(); }

        /// "off" | "paused" | "alone" (no member reachable) | "ready"
        public string Status()
        {
            if (!Store.Bool("enabled") || Group == null) return "off";
            if (Store.Bool("paused")) return "paused";
            return Members().Any(m => Route(m.Str("id")) != null) ? "ready" : "alone";
        }

        public string NameOf(string mid)
        {
            var g = Group; var m = g == null ? null : GM(g).Dict(mid);
            return m != null ? m.Str("name") : mid.Substring(0, Math.Min(8, mid.Length));
        }

        public void Log(D fields)
        {
            var line = new D { ["time"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss.fff"), ["machine"] = Me.Str("name") };
            foreach (var kv in fields) if (kv.Value != null) line[kv.Key] = kv.Value;
            // never the plain fingerprint: a short text could be guessed from it
            if (line.TryGetValue("sha", out var plain) && plain is string hs && hs.Length > 0) line["sha"] = Keyed("log:" + hs).Substring(0, 12);
            if (line.TryGetValue("peer", out var p) && p is string ps) line["peer_name"] = NameOf(ps);
            lock (logLines) { logLines.Add(line); if (logLines.Count > 5000) logLines.RemoveRange(0, 1000); }
            if (LogPath != null) try { lock (logLines) File.AppendAllText(LogPath, J.Write(line) + "\n"); } catch { }
            UI?.Log(line);
        }

        public List<D> LogSnapshot() { lock (logLines) return logLines.ToList(); }
    }
}
