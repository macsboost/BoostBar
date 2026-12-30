// Pipes, the member session and the pairing handshake. Mirrors clipbridge/linux/clipbridge/proto.py.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Sockets;
using System.Text;
using System.Threading;

namespace ClipBridge
{
    class PipeClosed : Exception { public PipeClosed(string m) : base(m) { } }

    abstract class Pipe
    {
        public const int MaxFrame = 1 << 20;
        public const double HsTimeout = 15;
        public string PeerId;                // set once the handshake says which member is at the other end
        public abstract string Kind { get; }
        public virtual string PeerIp => null;
        public abstract void Send(byte[] b);
        /// timeout in seconds; 0 or less waits forever
        public abstract byte[] Recv(double timeout);
        public abstract void Close();
        public bool Older;                   // key pairing (0.5.5): the join on this pipe failed because the other machine has an older version
        public static byte[] Frame(byte[] b) => C.Cat(C.U32((uint)b.Length), b);
    }

    sealed class TcpPipe : Pipe
    {
        readonly Socket s;
        readonly object wl = new object();
        public override string Kind => "network";
        readonly string peerIp;
        public override string PeerIp => peerIp;
        public string RemoteListen;          // Lan.Key(ip, port) this connection was dialed to
        public TcpPipe(Socket sock) { s = sock; s.NoDelay = true; try { peerIp = NetAddr.Text(((System.Net.IPEndPoint)sock.RemoteEndPoint).Address); } catch { } }

        /// A TCP connection to an IPv4 or IPv6 address given as text ("fe80::1%12" keeps its interface), or null.
        public static TcpPipe Connect(string ip, int port, int timeoutMs = 5000)
        {
            if (!System.Net.IPAddress.TryParse(ip, out var addr)) return null;
            var sock = new Socket(addr.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                var ar = sock.BeginConnect(addr, port, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(timeoutMs) || !sock.Connected) { sock.Close(); return null; }
                sock.EndConnect(ar);
                return new TcpPipe(sock);
            }
            catch { try { sock.Close(); } catch { } return null; }
        }

        public override void Send(byte[] b)
        {
            try { lock (wl) s.Send(Frame(b)); }
            catch (Exception e) { throw new PipeClosed(e.Message); }
        }

        byte[] Read(int n)
        {
            var buf = new byte[n];
            int got = 0;
            while (got < n)
            {
                int r;
                try { r = s.Receive(buf, got, n - got, SocketFlags.None); }
                catch (SocketException e) { throw new PipeClosed(e.SocketErrorCode == SocketError.TimedOut ? "timeout" : e.Message); }
                catch (Exception e) { throw new PipeClosed(e.Message); }
                if (r == 0) throw new PipeClosed("eof");
                got += r;
            }
            return buf;
        }

        public override byte[] Recv(double timeout)
        {
            s.ReceiveTimeout = timeout > 0 ? (int)(timeout * 1000) : 0;
            int n = (int)C.ReadU32(Read(4));
            if (n > MaxFrame || n < 0) throw new PipeClosed("frame too big");
            return n == 0 ? new byte[0] : Read(n);
        }

        public override void Close() { try { s.Shutdown(SocketShutdown.Both); } catch { } try { s.Close(); } catch { } }
    }

    /// A pipe fed by callbacks (Bluetooth pieces). `output` is called with each frame to send.
    class QueuePipe : Pipe
    {
        readonly string kind;
        readonly Action<byte[]> output;
        readonly Queue<byte[]> q = new Queue<byte[]>();
        public bool Closed { get; private set; }
        public override string Kind => kind;
        public QueuePipe(string kind, Action<byte[]> output) { this.kind = kind; this.output = output; }

        public void Feed(byte[] frame) { lock (q) { q.Enqueue(frame); Monitor.PulseAll(q); } }

        public override void Send(byte[] b)
        {
            if (Closed) throw new PipeClosed("closed");
            try { output(b); }
            catch (PipeClosed) { throw; }
            catch (Exception e) { throw new PipeClosed(e.Message); }
        }

        public override byte[] Recv(double timeout)
        {
            var end = DateTime.UtcNow.AddSeconds(timeout);
            lock (q)
            {
                while (q.Count == 0)
                {
                    if (Closed) throw new PipeClosed("closed");
                    if (timeout > 0)
                    {
                        var left = end - DateTime.UtcNow;
                        if (left <= TimeSpan.Zero || !Monitor.Wait(q, left)) { if (q.Count == 0) throw new PipeClosed(Closed ? "closed" : "timeout"); }
                    }
                    else Monitor.Wait(q);
                }
                return q.Dequeue();
            }
        }

        public override void Close()
        {
            bool first;
            lock (q) { first = !Closed; Closed = true; Monitor.PulseAll(q); }
            if (first) DidClose();
        }

        protected virtual void DidClose() { }
    }

    /// Turns a byte stream back into length-prefixed frames.
    sealed class Deframer
    {
        byte[] buf = new byte[0];
        public List<byte[]> Push(byte[] data)
        {
            buf = C.Cat(buf, data);
            var o = new List<byte[]>();
            while (buf.Length >= 4)
            {
                int n = (int)C.ReadU32(buf);
                if (n > Pipe.MaxFrame || n < 0) throw new ProtoError("frame too big");
                if (buf.Length < 4 + n) break;
                o.Add(C.Sub(buf, 4, n));
                buf = C.Sub(buf, 4 + n);
            }
            return o;
        }
    }

    /// A pipe with one frame pushed back onto the front.
    sealed class ReplayPipe : Pipe
    {
        readonly Pipe p; byte[] first;
        public ReplayPipe(Pipe p, byte[] first) { this.p = p; this.first = first; }
        public override string Kind => p.Kind;
        public override string PeerIp => p.PeerIp;
        public override void Send(byte[] b) => p.Send(b);
        public override byte[] Recv(double timeout) { if (first != null) { var f = first; first = null; return f; } return p.Recv(timeout); }
        public override void Close() => p.Close();
    }

    /// An authenticated, encrypted connection to one member.
    sealed class Session
    {
        public readonly Pipe Pipe; public readonly string PeerId; public readonly bool Initiator;
        readonly byte[] ks, kr; ulong ns = 1, nr = 1;
        readonly object wl = new object();
        public Tuple<string, DateTime, int> Probe;
        public long SentBytes, RecvBytes;
        public DateTime LastRecv = DateTime.UtcNow, LastPing = DateTime.UtcNow;
        public DateTime PingDone = DateTime.MinValue;    // when the last keepalive ping actually went out
        public double? RttMs;                            // 0.4.21: its round trip, for the radar
        readonly HashSet<string> copies = new HashSet<string>();    // ids of the copies started on this connection

        /// True the first time a copy is started on this connection, false after: a late hello's catch-up must not
        /// send again a copy already going, or the receiver gets both mixed into one and refuses it as too long.
        public bool ClaimCopy(string id) { lock (copies) return copies.Add(id); }
        public Action<string, string> Tracer;
        public string RemoteListen;          // "ip:port" the member at the other end listens on, from its hello      // set while a Bluetooth trace runs: Tracer(where, detail)

        /// A short label for a frame in the Bluetooth trace: the message type, or the piece size.
        public static string Describe(byte[] plain)
        {
            if (plain.Length > 0 && plain[0] == (byte)'J')
            {
                var s = Encoding.UTF8.GetString(plain, 1, plain.Length - 1);
                int i = s.IndexOf("\"t\":\"", StringComparison.Ordinal);
                if (i >= 0) { int e = s.IndexOf('"', i + 5); if (e > i) return "msg " + s.Substring(i + 5, e - i - 5); }
                return "msg ?";
            }
            return $"data {Math.Max(0, plain.Length - 9)} B";
        }

        public string Counters() => $"in {RecvBytes} B, out {SentBytes} B, last heard {(DateTime.UtcNow - LastRecv).TotalSeconds:0} s ago";
        public Session(Pipe pipe, string peerId, byte[] kSend, byte[] kRecv, bool initiator) { Pipe = pipe; PeerId = peerId; ks = kSend; kr = kRecv; Initiator = initiator; }
        public string Kind => Pipe.Kind;
        public void SendJson(Dictionary<string, object> obj) => SendPlain(C.Cat(C.U("J"), J.Bytes(obj)));
        public void SendChunk(byte[] tid, byte[] data) => SendPlain(C.Cat(C.U("C"), tid, data));
        void SendPlain(byte[] plain)
        {
            lock (wl)
            {
                var n = ns++;
                var f = C.Cat(new byte[] { 0x10 }, C.Seal(ks, n, plain));
                var t0 = DateTime.UtcNow;
                // Part of the frame may be on the wire if this fails: the stream can't be trusted any more, so the
                // connection ends (and is made again) instead of jamming silently.
                try { Pipe.Send(f); }
                catch { Tracer?.Invoke("frame out", $"#{n} {Describe(plain)} {f.Length} B FAILED after {(DateTime.UtcNow - t0).TotalMilliseconds:0} ms"); Pipe.Close(); throw; }
                SentBytes += f.Length;
                Tracer?.Invoke("frame out", $"#{n} {Describe(plain)} {f.Length} B sent in {(DateTime.UtcNow - t0).TotalMilliseconds:0.0} ms");
            }
        }

        /// Returns a dictionary (a control message) or a Tuple of transfer id and data (a piece of a copy).
        public object Recv(double timeout)
        {
            var f = Pipe.Recv(timeout);
            var gap = (DateTime.UtcNow - LastRecv).TotalMilliseconds;
            LastRecv = DateTime.UtcNow; RecvBytes += f.Length;
            if (f.Length < 1 || f[0] != 0x10) throw new ProtoError("unexpected frame");
            byte[] plain;
            try { plain = C.Open(kr, nr, C.Sub(f, 1)); } catch { throw new ProtoError("bad seal"); }
            nr++;
            Tracer?.Invoke("frame in", $"#{nr - 1} {Describe(plain)} {f.Length} B, {gap:0} ms after the last");
            if (plain.Length >= 1 && plain[0] == (byte)'J') return J.Parse(C.Sub(plain, 1));
            if (plain.Length >= 9 && plain[0] == (byte)'C') return Tuple.Create(C.Sub(plain, 1, 8), C.Sub(plain, 9));
            throw new ProtoError("bad payload");
        }
        public void Close() => Pipe.Close();
    }

    static class Handshake
    {
        public static byte[] Expect(Pipe pipe, byte typ, int length = -1, double timeout = Pipe.HsTimeout)
        {
            var f = pipe.Recv(timeout);
            if (f.Length < 1 || f[0] != typ || (length >= 0 && f.Length != 1 + length)) throw new ProtoError("expected frame " + typ);
            return C.Sub(f, 1);
        }

        public static Session Member(Pipe pipe, bool initiator, string meId, Key sign, byte[] groupSecret, Func<string, byte[]> lookup)
        {
            var e = new Key(); var n = C.Random(16);
            byte[] eI, nI, eR, nR, peerE;
            if (initiator)
            {
                pipe.Send(C.Cat(new byte[] { 0x01 }, e.Pub, n));
                var r = Expect(pipe, 0x02, 81);
                eI = e.Pub; nI = n; eR = C.Sub(r, 0, 65); nR = C.Sub(r, 65, 16); peerE = eR;
            }
            else
            {
                var r = Expect(pipe, 0x01, 81);
                pipe.Send(C.Cat(new byte[] { 0x02 }, e.Pub, n));
                eI = C.Sub(r, 0, 65); nI = C.Sub(r, 65, 16); eR = e.Pub; nR = n; peerE = eI;
            }
            var th = C.Sha256(C.Cat(C.U("CB1 session"), eI, nI, eR, nR));
            byte[] k;
            try { k = C.Hkdf(e.Dh(peerE), groupSecret, th, 64); } catch { throw new ProtoError("bad key"); }
            byte[] kI = C.Sub(k, 0, 32), kR = C.Sub(k, 32, 32);
            var mine = C.U(initiator ? "CB1 auth I" : "CB1 auth R"); var theirs = C.U(initiator ? "CB1 auth R" : "CB1 auth I");
            byte[] kSend = initiator ? kI : kR, kRecv = initiator ? kR : kI;
            var auth = J.Bytes(new Dictionary<string, object> { ["id"] = meId, ["sig"] = C.B64(sign.Sign(C.Cat(mine, th))) });
            pipe.Send(C.Cat(new byte[] { 0x03 }, C.Seal(kSend, 0, auth)));
            var boxed = Expect(pipe, 0x03);
            string pid; byte[] sig;
            try { var peer = J.Parse(C.Open(kRecv, 0, boxed)); pid = peer.Str("id"); sig = C.Unb64(peer.Str("sig")); }
            catch { throw new ProtoError("not a member of this group"); }
            var pub = lookup(pid);
            if (pub == null || pid == meId || !C.Verify(pub, C.Cat(theirs, th), sig)) throw new ProtoError("not a member of this group");
            return new Session(pipe, pid, kSend, kRecv, initiator);
        }

        /// Validates a member entry received during pairing and returns it without the signature.
        public static Dictionary<string, object> CheckEntry(Dictionary<string, object> e, byte[] signed)
        {
            byte[] sp = C.Unb64(e.Str("sign_pub")), ap = C.Unb64(e.Str("agree_pub")), sig = C.Unb64(e.Str("sig"));
            if (sp == null || ap == null || sp.Length != 65 || ap.Length != 65 || e.Str("id") != C.MemberId(sp, ap) || !C.Verify(sp, signed, sig))
                throw new ProtoError("bad identity");
            string name = e.Str("name"), plat = e.Str("platform");
            return new Dictionary<string, object>
            {
                ["id"] = e.Str("id"), ["sign_pub"] = e.Str("sign_pub"), ["agree_pub"] = e.Str("agree_pub"),
                ["name"] = name.Length > 64 ? name.Substring(0, 64) : name, ["platform"] = plat.Length > 16 ? plat.Substring(0, 16) : plat,
                ["added"] = e.Int("added"),
            };
        }
    }

    class PairingJoiner
    {
        protected readonly Pipe pipe; protected readonly byte[] ikey; protected readonly Dictionary<string, object> me; protected readonly Key sign;
        protected byte[] kV;
        public string Sas = ""; public Dictionary<string, object> Peer;
        public PairingJoiner(Pipe pipe, byte[] ikey, Dictionary<string, object> me, Key sign) { this.pipe = pipe; this.ikey = ikey; this.me = me; this.sign = sign; }

        public virtual string Start()
        {
            var e = new Key(); var n = C.Random(16);
            var commit = C.Sha256(C.Cat(e.Pub, n));
            pipe.Send(C.Cat(new byte[] { 0x21 }, commit, C.Hmac(ikey, C.Cat(C.U("CB1 pair"), commit))));
            var r = Handshake.Expect(pipe, 0x22, 81);
            byte[] eV = C.Sub(r, 0, 65), nV = C.Sub(r, 65, 16);
            pipe.Send(C.Cat(new byte[] { 0x23 }, e.Pub, n));
            var th = C.Sha256(C.Cat(C.U("CB1 pairing"), commit, eV, nV, e.Pub, n));
            var k = C.Hkdf(e.Dh(eV), ikey, th, 64);
            var kJ = C.Sub(k, 0, 32); kV = C.Sub(k, 32, 32);
            var mine = new Dictionary<string, object>(me) { ["sig"] = C.B64(sign.Sign(C.Cat(C.U("CB1 pair J"), th))) };
            pipe.Send(C.Cat(new byte[] { 0x24 }, C.Seal(kJ, 0, J.Bytes(mine))));
            Peer = Handshake.CheckEntry(J.Parse(C.Open(kV, 0, Handshake.Expect(pipe, 0x24))), C.Cat(C.U("CB1 pair V"), th));
            Sas = C.Sas(th, C.Unb64(me.Str("sign_pub")), C.Unb64(Peer.Str("sign_pub")));
            return Sas;
        }

        public virtual Dictionary<string, object> Finish(double timeout = 180)
        {
            var f = pipe.Recv(timeout);
            if (f.Length < 1 || f[0] != 0x25) throw new ProtoError("declined");
            var bundle = J.Parse(C.Open(kV, 1, C.Sub(f, 1)));
            try { pipe.Send(new byte[] { 0x27 }); } catch { }
            return bundle;
        }
    }

    class PairingInviter
    {
        protected readonly Pipe pipe; protected readonly byte[] ikey; protected readonly Dictionary<string, object> me; protected readonly Key sign;
        protected byte[] kV;
        public string Sas = ""; public Dictionary<string, object> Peer;
        public PairingInviter(Pipe pipe, byte[] ikey, Dictionary<string, object> me, Key sign) { this.pipe = pipe; this.ikey = ikey; this.me = me; this.sign = sign; }

        public virtual string Start()
        {
            var r = Handshake.Expect(pipe, 0x21, 64);
            byte[] commit = C.Sub(r, 0, 32), proof = C.Sub(r, 32, 32);
            if (!C.Eq(proof, C.Hmac(ikey, C.Cat(C.U("CB1 pair"), commit)))) throw new ProtoError("wrong code");
            var e = new Key(); var n = C.Random(16);
            pipe.Send(C.Cat(new byte[] { 0x22 }, e.Pub, n));
            var r2 = Handshake.Expect(pipe, 0x23, 81);
            byte[] eJ = C.Sub(r2, 0, 65), nJ = C.Sub(r2, 65, 16);
            if (!C.Eq(C.Sha256(C.Cat(eJ, nJ)), commit)) throw new ProtoError("commit mismatch");
            var th = C.Sha256(C.Cat(C.U("CB1 pairing"), commit, e.Pub, n, eJ, nJ));
            var k = C.Hkdf(e.Dh(eJ), ikey, th, 64);
            var kJ = C.Sub(k, 0, 32); kV = C.Sub(k, 32, 32);
            Peer = Handshake.CheckEntry(J.Parse(C.Open(kJ, 0, Handshake.Expect(pipe, 0x24))), C.Cat(C.U("CB1 pair J"), th));
            var mine = new Dictionary<string, object>(me) { ["sig"] = C.B64(sign.Sign(C.Cat(C.U("CB1 pair V"), th))) };
            pipe.Send(C.Cat(new byte[] { 0x24 }, C.Seal(kV, 0, J.Bytes(mine))));
            Sas = C.Sas(th, C.Unb64(Peer.Str("sign_pub")), C.Unb64(me.Str("sign_pub")));
            return Sas;
        }

        /// Send the group. True once the joiner says it has it (in one-key pairing, only after its person confirms).
        public virtual bool Approve(Dictionary<string, object> bundle, double timeout = 10)
        {
            try { pipe.Send(C.Cat(new byte[] { 0x25 }, C.Seal(kV, 1, J.Bytes(bundle)))); Handshake.Expect(pipe, 0x27, 0, timeout); return true; } catch { return false; }
        }

        public void Decline() { try { pipe.Send(new byte[] { 0x26 }); } catch { } }
    }

    // ---- December 2026: the number in key pairing (section 6a) ----------------------------------------------------
    // The 6-digit number is made from the two signing keys. Here both are fixed before the joiner opens its commitment
    // (its own is inside the commitment, the inviter's comes in 4D), so neither side can choose a key afterwards to make
    // the number come out as it likes. The joiner's "received" is sealed, so nobody on the path can say it.
    static class KeyPair
    {
        public const string Older = "the other machine has an older version";

        public static byte[] Commit(byte[] ePub, byte[] n, byte[] signPub) => C.Sha256(C.Cat(C.U("CB1 key commit"), ePub, n, signPub));

        public static byte[] Th(byte[] sidJ, byte[] sidV, byte[] commit, byte[] eV, byte[] nV, byte[] spV, byte[] eJ, byte[] nJ, byte[] spJ) =>
            C.Sha256(C.Cat(C.U("CB1 pairing key"), sidJ, sidV, commit, eV, nV, spV, eJ, nJ, spJ));

        /// Whether two byte strings are the same, in a time that doesn't depend on where they differ.
        public static bool Same(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            int diff = 0;
            for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
            return diff == 0;
        }
    }

    /// Joiner side after the key check. Start(), show Sas, then Finish() which blocks until the inviter approves.
    sealed class KeyJoiner : PairingJoiner
    {
        readonly byte[] sidJ, sidV;
        byte[] kJ;
        public KeyJoiner(Pipe pipe, byte[] ikey, byte[] sidJ, byte[] sidV, Dictionary<string, object> me, Key sign) : base(pipe, ikey, me, sign) { this.sidJ = sidJ; this.sidV = sidV; }

        public override string Start()
        {
            var e = new Key(); var n = C.Random(16);
            var spJ = C.Unb64(me.Str("sign_pub"));
            var commit = KeyPair.Commit(e.Pub, n, spJ);
            pipe.Send(C.Cat(new byte[] { 0x4F }, commit, C.Hmac(ikey, C.Cat(C.U("CB1 key"), commit))));
            byte[] r;
            try { r = Handshake.Expect(pipe, 0x4D, 65 + 16 + 65); }
            catch { throw new ProtoError(KeyPair.Older); }         // a version that expects the earlier exchange hangs up here
            byte[] eV = C.Sub(r, 0, 65), nV = C.Sub(r, 65, 16), spV = C.Sub(r, 81, 65);
            pipe.Send(C.Cat(new byte[] { 0x4E }, e.Pub, n, spJ));
            var th = KeyPair.Th(sidJ, sidV, commit, eV, nV, spV, e.Pub, n, spJ);
            var k = C.Hkdf(e.Dh(eV), ikey, th, 64);
            kJ = C.Sub(k, 0, 32); kV = C.Sub(k, 32, 32);
            var mine = new Dictionary<string, object>(me) { ["sig"] = C.B64(sign.Sign(C.Cat(C.U("CB1 key J"), th))) };
            pipe.Send(C.Cat(new byte[] { 0x24 }, C.Seal(kJ, 0, J.Bytes(mine))));
            var peer = Handshake.CheckEntry(J.Parse(C.Open(kV, 0, Handshake.Expect(pipe, 0x24))), C.Cat(C.U("CB1 key V"), th));
            if (!KeyPair.Same(C.Unb64(peer.Str("sign_pub")), spV)) throw new ProtoError("not the identity it showed first");
            Peer = peer;
            Sas = C.Sas(th, spJ, spV);
            return Sas;
        }

        public override Dictionary<string, object> Finish(double timeout = 180)
        {
            var f = pipe.Recv(timeout);
            if (f.Length < 1 || f[0] != 0x25) throw new ProtoError("declined");
            var bundle = J.Parse(C.Open(kV, 1, C.Sub(f, 1)));
            pipe.Send(C.Cat(new byte[] { 0x27 }, C.Seal(kJ, 1, new byte[0])));      // sealed: only the joiner itself can say "received"; a failed send fails the join
            return bundle;
        }
    }

    /// Inviter side after the key check. Start(), show Sas and Peer, then Approve(bundle) or Decline().
    sealed class KeyInviter : PairingInviter
    {
        readonly byte[] sidJ, sidV;
        byte[] kJ;
        public KeyInviter(Pipe pipe, byte[] ikey, byte[] sidJ, byte[] sidV, Dictionary<string, object> me, Key sign) : base(pipe, ikey, me, sign) { this.sidJ = sidJ; this.sidV = sidV; }

        public override string Start()
        {
            var f = pipe.Recv(Pipe.HsTimeout);
            if (f.Length > 0 && f[0] == 0x21) throw new ProtoError(KeyPair.Older);
            if (f.Length != 65 || f[0] != 0x4F) throw new ProtoError("expected frame 0x4f");
            byte[] commit = C.Sub(f, 1, 32), proof = C.Sub(f, 33, 32);
            if (!KeyPair.Same(proof, C.Hmac(ikey, C.Cat(C.U("CB1 key"), commit)))) throw new ProtoError("wrong key");
            var e = new Key(); var n = C.Random(16);
            var spV = C.Unb64(me.Str("sign_pub"));
            pipe.Send(C.Cat(new byte[] { 0x4D }, e.Pub, n, spV));
            var r = Handshake.Expect(pipe, 0x4E, 65 + 16 + 65);
            byte[] eJ = C.Sub(r, 0, 65), nJ = C.Sub(r, 65, 16), spJ = C.Sub(r, 81, 65);
            if (!KeyPair.Same(KeyPair.Commit(eJ, nJ, spJ), commit)) throw new ProtoError("commit mismatch");
            var th = KeyPair.Th(sidJ, sidV, commit, e.Pub, n, spV, eJ, nJ, spJ);
            var k = C.Hkdf(e.Dh(eJ), ikey, th, 64);
            kJ = C.Sub(k, 0, 32); kV = C.Sub(k, 32, 32);
            var peer = Handshake.CheckEntry(J.Parse(C.Open(kJ, 0, Handshake.Expect(pipe, 0x24))), C.Cat(C.U("CB1 key J"), th));
            if (!KeyPair.Same(C.Unb64(peer.Str("sign_pub")), spJ)) throw new ProtoError("not the identity it committed to");
            Peer = peer;
            var mine = new Dictionary<string, object>(me) { ["sig"] = C.B64(sign.Sign(C.Cat(C.U("CB1 key V"), th))) };
            pipe.Send(C.Cat(new byte[] { 0x24 }, C.Seal(kV, 0, J.Bytes(mine))));
            Sas = C.Sas(th, spJ, spV);
            return Sas;
        }

        /// As in section 6, but only a 27 sealed with the joiner's key counts: a bare 27, a timeout or anything else is a no.
        public override bool Approve(Dictionary<string, object> bundle, double timeout = 10)
        {
            try
            {
                pipe.Send(C.Cat(new byte[] { 0x25 }, C.Seal(kV, 1, J.Bytes(bundle))));
                var f = pipe.Recv(timeout);
                return f.Length >= 1 && f[0] == 0x27 && C.Open(kJ, 1, C.Sub(f, 1)).Length == 0;
            }
            catch { return false; }
        }
    }
}
