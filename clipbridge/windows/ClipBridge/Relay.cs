// The optional biz-cord account: linking, the relay and remote joining. Mirrors clipbridge/linux/clipbridge/relay.py.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    class RelayError : Exception { public readonly int Code; public RelayError(int code, string error) : base(error) { Code = code; } }

    sealed class RelayClient : ITransport, IRelay
    {
        readonly Engine e;
        Dictionary<string, D> machines = new Dictionary<string, D>();
        public D Usage { get; private set; }
        readonly Dictionary<string, RelayPipe> pipes = new Dictionary<string, RelayPipe>();
        readonly Dictionary<string, Tuple<ManualResetEventSlim, Action<string>>> probes = new Dictionary<string, Tuple<ManualResetEventSlim, Action<string>>>();
        public Tuple<string, string> LinkState { get; private set; }     // code, url
        public string Error { get; private set; }
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        int busy; double refreshed;
        readonly object gate = new object();

        public RelayClient(Engine engine)
        {
            e = engine;
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            e.Relay = this;
            e.Transports.Add(this);
            T.Spawn(Loop);
        }

        string Base => e.Store.Str("relay_url").TrimEnd('/');
        public bool Linked => e.Store.Bool("linked");

        public D Call(string method, string path, D obj = null, bool auth = true, int timeoutMs = 45000)
        {
            var url = new Uri(Base + path);
            var body = obj != null ? J.Bytes(obj) : new byte[0];
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method; req.ContentType = "application/json"; req.Timeout = timeoutMs; req.ReadWriteTimeout = timeoutMs;
            if (auth)
            {
                long t = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                var sig = e.Store.Sign.Sign(C.HttpSigMessage(method, url.PathAndQuery, t, body));
                req.Headers["X-CB-Machine"] = e.MeId; req.Headers["X-CB-Time"] = t.ToString(); req.Headers["X-CB-Sig"] = C.B64(sig);
            }
            HttpWebResponse resp;
            try
            {
                if (method == "POST") { req.ContentLength = body.Length; using (var s = req.GetRequestStream()) s.Write(body, 0, body.Length); }
                resp = (HttpWebResponse)req.GetResponse();
            }
            catch (WebException ex) when (ex.Response is HttpWebResponse r) { resp = r; }
            catch (Exception ex) { throw new RelayError(0, "offline: " + ex.Message); }
            D d;
            using (resp)
            using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                var text = sr.ReadToEnd();
                try { d = J.Parse(text.Length == 0 ? "{}" : text); } catch { d = new D(); }
                var u = d.Dict("usage");
                if (u != null) Usage = u;
                if ((int)resp.StatusCode != 200)
                {
                    if ((int)resp.StatusCode == 401 && auth) { e.Store.Set("linked", false); e.UI?.StateChanged(); }
                    var err = d.Str("error");
                    throw new RelayError((int)resp.StatusCode, err.Length > 0 ? err : "http " + (int)resp.StatusCode);
                }
            }
            return d;
        }

        // ---- linking -------------------------------------------------------------------------------------
        /// Starts linking; `openUrl` opens the browser. Returns the code shown on the web page.
        public string Link(Action<string> openUrl)
        {
            var me = e.Me;
            var r = Call("POST", "/link/start", new D { ["machine_id"] = e.MeId, ["sign_pub"] = me.Str("sign_pub"), ["agree_pub"] = me.Str("agree_pub"), ["name"] = me.Str("name"), ["platform"] = me.Str("platform") }, false);
            string code = r.Str("code"), linkId = r.Str("link_id");
            LinkState = Tuple.Create(code, r.Str("url"));
            e.UI?.StateChanged();
            openUrl(r.Str("url"));
            double expires = Math.Max(60, r.Int("expires_in")), interval = Math.Max(1, r.Int("interval"));
            T.Spawn(() =>
            {
                var end = T.Now() + expires;
                while (T.Now() < end && LinkState != null)
                {
                    Thread.Sleep((int)(interval * 1000));
                    string st;
                    try { st = Call("GET", "/link/status?link_id=" + linkId, null, false).Str("status"); } catch { continue; }
                    if (st == "approved") { e.Store.Set("linked", true); e.Log(new D { ["what"] = "linked to account", ["src"] = "relay" }); break; }
                    if (st == "denied" || st == "expired") break;
                }
                LinkState = null;
                Refresh(true);
                wake.Set();
                e.UI?.StateChanged();
            });
            return code;
        }

        public void Unlink()
        {
            try { Call("POST", "/unlink", new D()); } catch { }
            e.Store.Set("linked", false);
            lock (gate) machines = new Dictionary<string, D>();
            e.UI?.StateChanged();
        }

        public void Refresh(bool force = false)
        {
            if (!Linked || (!force && T.Now() - refreshed < 60)) return;
            refreshed = T.Now();
            try
            {
                var r = Call("GET", "/machines");
                var m = new Dictionary<string, D>();
                foreach (var x in r.List("machines")) m[x.Str("machine_id")] = x;
                lock (gate) machines = m;
                Error = null;
            }
            catch (Exception ex) { Error = ex.Message; }
            e.UI?.StateChanged();
        }

        bool Known(string mid) { lock (gate) return machines.ContainsKey(mid); }
        public bool CanReach(string mid) => Linked && Known(mid);

        // ---- sending -------------------------------------------------------------------------------------
        byte[] Sealed(D member, D obj)
        {
            var pub = C.Unb64(member.Str("agree_pub"));
            if (pub == null) throw new ProtoError("bad member");
            return C.SealTo(e.Store.Agree, e.MeId, pub, member.Str("id"), J.Bytes(obj));
        }

        public void SendCopy(D member, D obj) =>
            Call("POST", "/send", new D { ["to"] = new[] { member.Str("id") }, ["kind"] = "copy", ["payload"] = C.B64(Sealed(member, obj)) });

        public void SendMembers(D msg)
        {
            if (!Linked) return;
            foreach (var m in e.Members())
                if (Known(m.Str("id")) && !e.HasSession(m.Str("id")))
                    try { Call("POST", "/send", new D { ["to"] = new[] { m.Str("id") }, ["kind"] = "control", ["payload"] = C.B64(C.Cat(new byte[] { 0x43 }, Sealed(m, msg))) }); } catch { }
        }

        internal void Control(IEnumerable<string> to, byte[] payload) =>
            Call("POST", "/send", new D { ["to"] = to.ToArray(), ["kind"] = "control", ["payload"] = C.B64(payload) });

        // ---- polling -------------------------------------------------------------------------------------
        bool Needed()
        {
            if (!Linked || !e.Store.Bool("enabled")) return false;
            lock (gate) if (busy > 0 || pipes.Count > 0) return true;
            if (e.InviteOpen() != null) return true;
            return e.Members().Any(m => Known(m.Str("id")) && !e.HasSession(m.Str("id")));
        }

        public void GroupChanged() => wake.Set();
        public void InviteChanged() => wake.Set();

        void Loop()
        {
            while (true)
            {
                if (!Linked) { wake.WaitOne(5000); continue; }
                Refresh();
                if (!Needed()) { wake.WaitOne(5000); continue; }
                try
                {
                    var r = Call("GET", "/inbox?wait=20");
                    Error = null;
                    foreach (var m in r.List("messages")) try { OnMessage(m); } catch (Exception ex) { e.Log(new D { ["what"] = "failed", ["src"] = "relay", ["note"] = "bad relay message: " + ex.Message }); }
                    var wait = r.Num("retry_after", 3);
                    if (wait > 0) wake.WaitOne((int)(wait * 1000));
                }
                catch (Exception ex) { Error = ex.Message; wake.WaitOne(10000); }
            }
        }

        void OnMessage(D m)
        {
            string from = m.Str("from"), kind = m.Str("kind");
            var payload = C.Unb64(m.Str("payload"));
            if (payload == null || payload.Length == 0) return;
            if (kind == "copy" || payload[0] == 0x43)
            {
                var boxed = payload[0] == 0x43 ? C.Sub(payload, 1) : payload;
                var entry = e.Members().FirstOrDefault(x => x.Str("id") == from);
                var pub = entry == null ? null : C.Unb64(entry.Str("agree_pub"));
                D obj;
                try { if (pub == null) throw new ProtoError("unknown"); obj = J.Parse(C.OpenFrom(e.Store.Agree, e.MeId, pub, from, boxed)); }
                catch { e.Log(new D { ["what"] = "refused", ["src"] = "relay", ["note"] = "not a member of this group" }); return; }
                if (obj.Str("t") == "copy" && kind == "copy") e.OnRelayCopy(from, obj);
                else if (obj.Str("t") == "members") e.MergeMembers(obj, from);
                return;
            }
            if (payload.Length < 9) return;
            var pid = C.Hex(C.Sub(payload, 1, 8));
            switch (payload[0])
            {
                case 0x41:
                    var inv = e.InviteOpen();
                    if (payload.Length < 17 || inv == null || !C.Eq(C.Sub(payload, 9, 8), C.InviteTag(inv.Key))) return;
                    RelayPipe pipe;
                    lock (gate) { if (pipes.ContainsKey(pid)) return; pipes[pid] = pipe = new RelayPipe(this, from, pid); }
                    try { Control(new[] { from }, C.Cat(new byte[] { 0x42 }, C.Unhex(pid))); } catch { }
                    T.Spawn(() =>
                    {
                        byte[] first;
                        try { first = pipe.Recv(Pipe.HsTimeout); } catch { pipe.Close(); return; }
                        e.HandlePairingPipe(new ReplayPipe(pipe, first));
                    });
                    break;
                case 0x42:
                    Tuple<ManualResetEventSlim, Action<string>> w;
                    lock (gate) probes.TryGetValue(pid, out w);
                    if (w != null) { w.Item2(from); w.Item1.Set(); }
                    break;
                case 0x40:
                    RelayPipe p;
                    lock (gate) pipes.TryGetValue(pid, out p);
                    if (p != null && p.Peer == from && payload.Length >= 13) p.Arrived(C.ReadU32(payload, 9), C.Sub(payload, 13));
                    break;
            }
        }

        public Pipe FindInvite(byte[] ikey, double timeout)
        {
            if (!Linked) return null;
            Refresh(true);
            List<string> others; lock (gate) others = machines.Keys.Where(k => k != e.MeId).ToList();
            if (others.Count == 0) return null;
            var pid = C.Random(8); var pidHex = C.Hex(pid);
            var ev = new ManualResetEventSlim(); string from = null;
            lock (gate) { probes[pidHex] = Tuple.Create(ev, new Action<string>(f => { if (from == null) from = f; })); busy++; }
            wake.Set();
            try
            {
                Control(others, C.Cat(new byte[] { 0x41 }, pid, C.InviteTag(ikey)));
                if (!ev.Wait(TimeSpan.FromSeconds(timeout)) || from == null) return null;
                var pipe = new RelayPipe(this, from, pidHex);
                lock (gate) pipes[pidHex] = pipe;
                return pipe;
            }
            catch { return null; }
            finally { lock (gate) { probes.Remove(pidHex); busy--; } }
        }

        internal void PipeClosed(string pid) { lock (gate) pipes.Remove(pid); wake.Set(); }
    }

    /// An ordered pipe carried as relay control messages: 0x40 | pipe id (8) | seq (u32) | frame.
    sealed class RelayPipe : QueuePipe
    {
        readonly RelayClient c; public readonly string Peer, Pid;
        uint sseq, rseq; readonly Dictionary<uint, byte[]> held = new Dictionary<uint, byte[]>();
        readonly object l = new object();

        public RelayPipe(RelayClient client, string peer, string pid) : base("relay", null) { c = client; Peer = peer; Pid = pid; }

        public override void Send(byte[] frame)
        {
            if (Closed) throw new PipeClosed("closed");
            uint seq; lock (l) seq = sseq++;
            try { c.Control(new[] { Peer }, C.Cat(new byte[] { 0x40 }, C.Unhex(Pid), C.U32(seq), frame)); }
            catch (Exception ex) { throw new PipeClosed(ex.Message); }
        }

        public void Arrived(uint seq, byte[] frame)
        {
            var ready = new List<byte[]>();
            lock (l) { held[seq] = frame; while (held.TryGetValue(rseq, out var f)) { held.Remove(rseq); ready.Add(f); rseq++; } }
            foreach (var f in ready) Feed(f);
        }

        protected override void DidClose() => c.PipeClosed(Pid);
    }
}
