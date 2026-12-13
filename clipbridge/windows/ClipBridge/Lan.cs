// Local network transport: UDP beacon plus TCP. Mirrors clipbridge/linux/clipbridge/lan.py.
// Beacon (19 bytes): "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | tcp port (u16 BE) | instance (4)
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    sealed class Lan : ITransport
    {
        public const string Mcast = "239.255.77.66";
        public const int Port = 47866;
        readonly Engine e;
        readonly byte[] instance = C.Random(4);
        readonly Socket tcp, udp;
        public readonly int TcpPort;
        readonly Dictionary<string, object> active = new Dictionary<string, object>();   // "ip:port" -> "up" or time of last failure
        readonly List<Tuple<byte[], Action<string, int>>> waiters = new List<Tuple<byte[], Action<string, int>>>();

        public Lan(Engine engine)
        {
            e = engine;
            tcp = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            try { tcp.Bind(new IPEndPoint(IPAddress.Any, Port)); } catch { tcp.Bind(new IPEndPoint(IPAddress.Any, 0)); }
            tcp.Listen(16);
            TcpPort = ((IPEndPoint)tcp.LocalEndPoint).Port;
            engine.ListenPort = TcpPort;
            udp = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            udp.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            udp.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.Broadcast, true);
            udp.Bind(new IPEndPoint(IPAddress.Any, Port));
            try
            {
                udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(IPAddress.Parse(Mcast)));
                udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastLoopback, true);
                udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 1);
            }
            catch { }
            e.Transports.Add(this);
            T.Spawn(AcceptLoop);
            T.Spawn(ListenLoop);
            T.Spawn(() => { while (true) { SendBeacons(); Thread.Sleep(e.HoldOpen != null ? 1000 : 2000); } });
        }

        public void GroupChanged() => SendBeacons();
        public void InviteChanged() => SendBeacons();

        byte[] Packet(byte typ, byte[] tag) => C.Cat(C.U("CBR1"), new[] { typ }, tag, C.U16((ushort)TcpPort), instance);

        void SendBeacons()
        {
            var pkts = new List<byte[]>();
            var secret = e.GroupSecret();
            if (secret != null && e.Store.Bool("enabled")) pkts.Add(Packet(1, C.GroupTag(secret, C.Window())));
            var inv = e.InviteOpen();
            if (inv != null) pkts.Add(Packet(2, C.InviteTag(inv.Key)));
            var h = e.HoldOpen;
            if (h != null) pkts.Add(Packet(3, C.Cat(new[] { e.HoldFlag() }, h.Sid)));     // 0.4.21: pairing screen open
            foreach (var p in pkts)
                foreach (var dest in new[] { Mcast, "255.255.255.255" })
                    try { lock (udp) udp.SendTo(p, new IPEndPoint(IPAddress.Parse(dest), Port)); } catch { }
        }

        void ListenLoop()
        {
            var buf = new byte[64];
            while (true)
            {
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                int n;
                try { n = udp.ReceiveFrom(buf, ref from); } catch { Thread.Sleep(1000); continue; }
                if (n != 19 || buf[0] != 'C' || buf[1] != 'B' || buf[2] != 'R' || buf[3] != '1' || C.Eq(C.Sub(buf, 15, 4), instance)) continue;
                byte typ = buf[4]; var tag = C.Sub(buf, 5, 8); int port = buf[13] << 8 | buf[14];
                var ip = ((IPEndPoint)from).Address.ToString();
                if (typ == 3) e.HoldSeen(tag[0], C.Sub(tag, 1), ip, port);
                else if (typ == 2)
                {
                    e.CodeSeen(C.Sub(buf, 15, 4));
                    List<Tuple<byte[], Action<string, int>>> ws; lock (waiters) ws = waiters.ToList();
                    foreach (var w in ws) if (C.Eq(w.Item1, tag)) w.Item2(ip, port);
                }
                else if (typ == 1)
                {
                    var secret = e.GroupSecret();
                    if (secret == null || !e.Store.Bool("enabled")) continue;
                    var win = C.Window();
                    if (C.Eq(tag, C.GroupTag(secret, win)) || C.Eq(tag, C.GroupTag(secret, win - 1)) || C.Eq(tag, C.GroupTag(secret, win + 1))) MaybeConnect(ip, port);
                }
            }
        }

        void MaybeConnect(string ip, int port)
        {
            var key = ip + ":" + port;
            lock (active)
            {
                if (active.TryGetValue(key, out var st) && (st is string || (st is double d && T.Now() - d < 10))) return;
                if (e.NetworkLinkTo(key)) return;      // already connected to that address, whoever dialed
                active[key] = "up";
            }
            T.Spawn(() =>
            {
                try { var p = TcpPipe.Connect(ip, port); if (p != null) { p.RemoteListen = key; e.HandlePipe(p, true); } }
                finally { lock (active) active[key] = T.Now(); }
            });
        }

        /// A member connected to us and said where it listens: don't dial it while that connection lives.
        public void PeerListening(string ip, int port, Session s) { s.RemoteListen = ip + ":" + port; }

        /// Add by IP address.
        public void Connect(string ip, int port = Port) => MaybeConnect(ip, port);

        void AcceptLoop()
        {
            while (true)
            {
                Socket s;
                try { s = tcp.Accept(); } catch { Thread.Sleep(1000); continue; }
                var ip = (s.RemoteEndPoint as IPEndPoint)?.Address.ToString() ?? "";
                if (Blocked(ip)) { try { s.Close(); } catch { } continue; }
                T.Spawn(() => { if (!e.HandlePipe(new TcpPipe(s), false)) Failed(ip); });
            }
        }

        // The port may be forwarded from the internet (PortMap.cs): a connection that does not become a member session
        // counts as a failure, and an address with 5 failures in 10 minutes is refused for that long.
        readonly Dictionary<string, List<DateTime>> fails = new Dictionary<string, List<DateTime>>();

        bool Blocked(string ip)
        {
            lock (fails)
            {
                var f = fails.TryGetValue(ip, out var l) ? l.Where(t => (DateTime.UtcNow - t).TotalMinutes < 10).ToList() : new List<DateTime>();
                fails[ip] = f;
                return f.Count >= 5;
            }
        }

        void Failed(string ip)
        {
            lock (fails) { if (!fails.ContainsKey(ip)) fails[ip] = new List<DateTime>(); fails[ip].Add(DateTime.UtcNow); }
            if (Blocked(ip)) e.Log(new D { ["what"] = "refused", ["src"] = "network", ["note"] = $"{ip}: 5 failed connections, refusing it for 10 minutes" });
        }

        public Pipe FindInvite(byte[] ikey, double timeout) => FindInvite(ikey, timeout, null);

        /// Pairing by holding keys: a connection to a machine whose pairing screen is open, or null.
        public Pipe Dial(string ip, int port) { try { return TcpPipe.Connect(ip, port, 3000); } catch { return null; } }

        public Pipe FindInvite(byte[] ikey, double timeout, string address)
        {
            if (!string.IsNullOrEmpty(address)) return TcpPipe.Connect(address, Port);
            var tag = C.InviteTag(ikey);
            var got = new ManualResetEventSlim(); string ip = null; int port = 0; var l = new object();
            var w = Tuple.Create(tag, new Action<string, int>((i, p) => { lock (l) { if (ip == null) { ip = i; port = p; } } got.Set(); }));
            lock (waiters) waiters.Add(w);
            bool ok = got.Wait(TimeSpan.FromSeconds(timeout));
            lock (waiters) waiters.Remove(w);
            return ok ? TcpPipe.Connect(ip, port) : null;
        }
    }
}
