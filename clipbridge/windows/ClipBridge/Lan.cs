// Local network transport: UDP beacon plus TCP, over IPv4 and IPv6. Mirrors clipbridge/linux/clipbridge/lan.py.
// Beacon (19 bytes): "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | tcp port (u16 BE) | instance (4)
// Sent every 2 s to 239.255.77.66 and broadcast, and to ff02::7766 on every interface with an IPv6 link-local address
// (plus ff02::1 every 10 s). Every beacon heard is answered with ours sent straight back (PROTOCOL.md section 3, IPv6).
// While there are beacons to send the machine is announced on Bonjour too, for iPhones (Bonjour.cs).
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    /// Addresses as text, both families.
    static class NetAddr
    {
        /// IPv4 as "a.b.c.d"; IPv6 as text, link-local with its interface ("fe80::1%12"); IPv4-mapped as IPv4.
        public static string Text(IPAddress a) => a == null ? "" : (a.IsIPv4MappedToIPv6 ? a.MapToIPv4().ToString() : a.ToString());
        public static string Bare(string ip) { var i = ip.IndexOf('%'); return i < 0 ? ip : ip.Substring(0, i); }
        public static bool IsV6(string ip) => ip.Contains(":");
        /// 192.0.0.0/24: 464XLAT stand-ins on IPv6-only networks. Beacons come from them; TCP can't reach them.
        public static bool IsXlat(string ip) => ip.StartsWith("192.0.0.");
        public static string HostPort(string ip, int port) => IsV6(ip) ? $"[{ip}]:{port}" : $"{ip}:{port}";

        /// An address typed by the person: "ip", "ip:port", "[v6]:port" or a bare IPv6 address (any address, the
        /// loopback and link-local ones too). Port 47866 when none is given.
        public static Tuple<string, int> Typed(string a)
        {
            a = (a ?? "").Trim();
            if (a.StartsWith("["))
            {
                int end = a.IndexOf(']');
                if (end < 0) return null;
                var host = a.Substring(1, end - 1);
                int port = Lan.Port;
                if (end + 1 < a.Length && (a[end + 1] != ':' || !int.TryParse(a.Substring(end + 2), out port))) return null;
                return IPAddress.TryParse(host, out _) ? Tuple.Create(host, port) : null;
            }
            if (IPAddress.TryParse(a, out var whole) && (whole.AddressFamily == AddressFamily.InterNetworkV6 || !a.Contains(":"))) return Tuple.Create(a, Lan.Port);
            var parts = a.Split(':');
            if (parts.Length == 2 && IPAddress.TryParse(parts[0], out _) && int.TryParse(parts[1], out var p2)) return Tuple.Create(parts[0], p2);
            return null;
        }

        /// (ip, port) from "a.b.c.d:port" or "[v6]:port" in a `where` note, or null. Link-local, loopback and
        /// multicast IPv6 are refused (meaningless off one interface), and so is 192.0.0.0/24.
        public static Tuple<string, int> ParseHostPort(string a)
        {
            if (a == null || a.Length >= 64) return null;
            if (a.StartsWith("["))
            {
                int end = a.IndexOf("]:", StringComparison.Ordinal);
                if (end < 0) return null;
                var host = a.Substring(1, end - 1);
                if (!ushort.TryParse(a.Substring(end + 2), out var p) || p == 0 || host.Length == 0 || host.Contains("%")) return null;
                if (!IPAddress.TryParse(host, out var ad) || ad.AddressFamily != AddressFamily.InterNetworkV6) return null;
                if (ad.IsIPv6LinkLocal || ad.IsIPv6Multicast || IPAddress.IsLoopback(ad) || ad.Equals(IPAddress.IPv6Any) || ad.IsIPv4MappedToIPv6) return null;
                return Tuple.Create(host, (int)p);
            }
            var parts = a.Split(':');
            if (parts.Length != 2 || parts[0].Length == 0 || !ushort.TryParse(parts[1], out var port) || port == 0) return null;
            if (IsXlat(parts[0])) return null;
            return Tuple.Create(parts[0], (int)port);
        }
    }

    sealed class Lan : ITransport
    {
        public const string Mcast = "239.255.77.66";
        public const string Mcast6 = "ff02::7766";
        public const string AllNodes = "ff02::1";
        public const int Port = 47866;
        const double PreferV4 = 6;      // an IPv6 address waits if the same machine's IPv4 beacon came this recently
        readonly Engine e;
        readonly byte[] instance = C.Random(4);
        readonly bool loopbackOnly, ipv4;
        readonly List<Socket> tcps = new List<Socket>();
        readonly Socket udp, udp6;
        public readonly int TcpPort;
        readonly Dictionary<string, object> active = new Dictionary<string, object>();   // key -> "up" or time it ended
        readonly Dictionary<string, double> failedAt = new Dictionary<string, double>();  // key -> time a dial failed
        readonly Dictionary<string, Dictionary<string, Tuple<string, double>>> heard =      // instance -> key -> (ip, when)
            new Dictionary<string, Dictionary<string, Tuple<string, double>>>();
        readonly Dictionary<string, double> answered = new Dictionary<string, double>();  // sender -> when answered
        readonly List<Tuple<byte[], Action<string, int>>> waiters = new List<Tuple<byte[], Action<string, int>>>();
        Dictionary<string, int> ifaces6 = new Dictionary<string, int>();                  // interface id -> index
        double ifacesAt, allNodesAt, xlatLogged;
        readonly Bonjour bonjour;                       // null in the self-test, whose machines are on the loopback

        public static string Key(string ip, int port) => NetAddr.HostPort(ip, port);

        /// loopbackOnly keeps everything on 127.0.0.1 and ::1, and ipv4: false leaves IPv4 out (the self-test).
        public Lan(Engine engine, bool loopbackOnly = false, bool ipv4 = true)
        {
            e = engine;
            this.loopbackOnly = loopbackOnly;
            this.ipv4 = ipv4;
            // TCP on both families, one socket each, same port
            int port = Port;
            if (ipv4)
            {
                var t = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
                var host = loopbackOnly ? IPAddress.Loopback : IPAddress.Any;
                try { t.Bind(new IPEndPoint(host, port)); } catch { t.Bind(new IPEndPoint(host, 0)); }
                t.Listen(16);
                port = ((IPEndPoint)t.LocalEndPoint).Port;
                tcps.Add(t);
            }
            if (Socket.OSSupportsIPv6)
            {
                try
                {
                    var t = new Socket(AddressFamily.InterNetworkV6, SocketType.Stream, ProtocolType.Tcp);
                    t.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.IPv6Only, true);
                    var host = loopbackOnly ? IPAddress.IPv6Loopback : IPAddress.IPv6Any;
                    try { t.Bind(new IPEndPoint(host, port)); }
                    catch { if (ipv4) { t.Close(); t = null; } else t.Bind(new IPEndPoint(host, 0)); }
                    if (t != null)
                    {
                        t.Listen(16);
                        if (!ipv4) port = ((IPEndPoint)t.LocalEndPoint).Port;
                        tcps.Add(t);
                    }
                }
                catch { }
            }
            TcpPort = port;
            engine.ListenPort = TcpPort;
            if (ipv4)
            {
                udp = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
                udp.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.Broadcast, true);
                udp.Bind(new IPEndPoint(IPAddress.Any, Port));
                try
                {
                    udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership,
                        loopbackOnly ? new MulticastOption(IPAddress.Parse(Mcast), IPAddress.Loopback) : new MulticastOption(IPAddress.Parse(Mcast)));
                    udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastLoopback, true);
                    udp.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 1);
                }
                catch { }
            }
            if (Socket.OSSupportsIPv6)
            {
                try
                {
                    var u = new Socket(AddressFamily.InterNetworkV6, SocketType.Dgram, ProtocolType.Udp);
                    u.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    u.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.IPv6Only, true);
                    u.Bind(new IPEndPoint(IPAddress.IPv6Any, Port));
                    try
                    {
                        u.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.MulticastLoopback, true);
                        u.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.MulticastTimeToLive, 1);
                    }
                    catch { }
                    udp6 = u;
                }
                catch { udp6 = null; }
            }
            Join6();
            if (!loopbackOnly) bonjour = new Bonjour(Port, s => e.Log(new D { ["what"] = "network", ["note"] = s }));
            e.Transports.Add(this);
            foreach (var t in tcps) { var tt = t; T.Spawn(() => AcceptLoop(tt)); }
            if (udp != null) T.Spawn(() => ListenLoop(udp));
            if (udp6 != null) T.Spawn(() => ListenLoop(udp6));
            T.Spawn(() =>
            {
                while (true)
                {
                    if (T.Now() - ifacesAt >= 30) Join6();
                    SendBeacons();
                    Thread.Sleep(e.HoldOpen != null ? 1000 : 2000);
                }
            });
        }

        // ---- IPv6 interfaces ----------------------------------------------------------------------------
        /// Interfaces that are up, can multicast and have an IPv6 link-local address (the loopback in the self-test).
        Dictionary<string, int> Interfaces6()
        {
            var o = new Dictionary<string, int>();
            try
            {
                foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                {
                    try
                    {
                        if (n.OperationalStatus != OperationalStatus.Up) continue;
                        bool loop = n.NetworkInterfaceType == NetworkInterfaceType.Loopback;
                        if (loop != loopbackOnly) continue;
                        if (!loop && !n.SupportsMulticast) continue;
                        // never a local network to find machines on: tunnels, VPNs, dial-up and cellular data
                        var ty = n.NetworkInterfaceType;
                        if (!loop && (ty == NetworkInterfaceType.Tunnel || ty == NetworkInterfaceType.Ppp || ty == NetworkInterfaceType.Wwanpp
                            || ty == NetworkInterfaceType.Wwanpp2 || n.Description.IndexOf("Teredo", StringComparison.OrdinalIgnoreCase) >= 0)) continue;
                        var props = n.GetIPProperties();
                        if (!loop && !props.UnicastAddresses.Any(u => u.Address.AddressFamily == AddressFamily.InterNetworkV6 && u.Address.IsIPv6LinkLocal)) continue;
                        var v6 = props.GetIPv6Properties();
                        if (v6 != null && v6.Index > 0) o[n.Id] = v6.Index;
                    }
                    catch { }
                }
            }
            catch { }
            return o;
        }

        void Join6()
        {
            ifacesAt = T.Now();
            if (udp6 == null) return;
            var found = Interfaces6();
            Dictionary<string, int> old;
            lock (active) old = ifaces6;
            foreach (var kv in found)
            {
                if (old.ContainsKey(kv.Key)) continue;
                try { udp6.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.AddMembership, new IPv6MulticastOption(IPAddress.Parse(Mcast6), kv.Value)); }
                catch { }       // the interface can't multicast: answers still reach us
            }
            lock (active) ifaces6 = found;
            if (!new HashSet<string>(found.Keys).SetEquals(old.Keys))
                e.Log(new D { ["what"] = "network", ["note"] = "IPv6 beacons on " + (found.Count == 0 ? "no interface" : found.Count + " interface" + (found.Count == 1 ? "" : "s") + " (index " + string.Join(", ", found.Values.OrderBy(x => x)) + ")") });
        }

        public void GroupChanged() => T.Spawn(SendBeacons);

        /// A nudge (Engine.Nudge): beacons now, and the 10 s pause before redialing an address whose connection just
        /// ended or failed is lifted, so a member's next beacon or answer is dialed at once.
        public void CallOut()
        {
            lock (active) foreach (var k in active.Where(kv => kv.Value is double).Select(kv => kv.Key).ToList()) active.Remove(k);
            T.Spawn(SendBeacons);
        }
        public void InviteChanged() => T.Spawn(SendBeacons);

        byte[] Packet(byte typ, byte[] tag) => C.Cat(C.U("CBR1"), new[] { typ }, tag, C.U16((ushort)TcpPort), instance);

        List<byte[]> Packets()
        {
            var pkts = new List<byte[]>();
            var secret = e.GroupSecret();
            if (secret != null && e.Store.Bool("enabled")) pkts.Add(Packet(1, C.GroupTag(secret, C.Window())));
            var inv = e.InviteOpen();
            if (inv != null) pkts.Add(Packet(2, C.InviteTag(inv.Key)));
            var h = e.HoldOpen;
            if (h != null) pkts.Add(Packet(3, C.Cat(new[] { e.HoldFlag() }, h.Sid)));     // 0.4.21: pairing screen open
            return pkts;
        }

        void SendBeacons()
        {
            var pkts = Packets();
            bonjour?.Want(pkts.Count > 0);
            if (pkts.Count == 0) return;
            if (udp != null)
                foreach (var p in pkts)
                    foreach (var dest in loopbackOnly ? new[] { Mcast } : new[] { Mcast, "255.255.255.255" })
                        try { lock (udp) udp.SendTo(p, new IPEndPoint(IPAddress.Parse(dest), Port)); } catch { }
            if (udp6 != null)
            {
                Dictionary<string, int> ifs;
                var groups = new List<string> { Mcast6 };
                lock (active)
                {
                    ifs = ifaces6;
                    if (T.Now() - allNodesAt >= 10) { allNodesAt = T.Now(); groups.Add(AllNodes); }
                }
                foreach (var idx in ifs.Values)
                    foreach (var g in groups)
                    {
                        var to = new IPEndPoint(new IPAddress(IPAddress.Parse(g).GetAddressBytes(), idx), Port);
                        foreach (var p in pkts) try { lock (udp6) udp6.SendTo(p, to); } catch { }
                    }
            }
        }

        /// Our beacons sent straight back to a machine whose beacon we heard, to port 47866, at most once in 2 s per
        /// address. Reaches machines whose multicast doesn't: an Android phone's hotspot interface is hidden from apps.
        void Answer(Socket sock, IPEndPoint from, string ip)
        {
            var now = T.Now();
            lock (answered)
            {
                if (answered.TryGetValue(ip, out var last) && now - last < 2) return;
                answered[ip] = now;
                if (answered.Count > 256) foreach (var k in answered.Where(kv => now - kv.Value > 60).Select(kv => kv.Key).ToList()) answered.Remove(k);
            }
            var to = new IPEndPoint(from.Address, Port);
            foreach (var p in Packets()) try { lock (sock) sock.SendTo(p, to); } catch { }
        }

        void ListenLoop(Socket sock)
        {
            var buf = new byte[64];
            while (true)
            {
                EndPoint from = sock.AddressFamily == AddressFamily.InterNetworkV6 ? new IPEndPoint(IPAddress.IPv6Any, 0) : new IPEndPoint(IPAddress.Any, 0);
                int n;
                try { n = sock.ReceiveFrom(buf, ref from); } catch { Thread.Sleep(1000); continue; }
                if (n != 19 || buf[0] != 'C' || buf[1] != 'B' || buf[2] != 'R' || buf[3] != '1' || C.Eq(C.Sub(buf, 15, 4), instance)) continue;
                byte typ = buf[4]; var tag = C.Sub(buf, 5, 8); int port = buf[13] << 8 | buf[14];
                var fromEp = (IPEndPoint)from;
                var ip = NetAddr.Text(fromEp.Address);
                Answer(sock, fromEp, ip);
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
                    if (C.Eq(tag, C.GroupTag(secret, win)) || C.Eq(tag, C.GroupTag(secret, win - 1)) || C.Eq(tag, C.GroupTag(secret, win + 1)))
                    {
                        var inst = C.Hex(C.Sub(buf, 15, 4));
                        lock (active)
                        {
                            if (!heard.TryGetValue(inst, out var rec)) heard[inst] = rec = new Dictionary<string, Tuple<string, double>>();
                            rec[Key(ip, port)] = Tuple.Create(ip, T.Now());
                            if (heard.Count > 64)
                                foreach (var k in heard.Where(kv => kv.Value.Values.Max(x => x.Item2) < T.Now() - 120).Select(kv => kv.Key).ToList()) heard.Remove(k);
                        }
                        MaybeConnect(ip, port, inst);
                    }
                }
            }
        }

        void MaybeConnect(string ip, int port, string inst = null)
        {
            if (NetAddr.IsXlat(ip))
            {
                bool say;
                lock (active) { say = T.Now() - xlatLogged > 60; if (say) xlatLogged = T.Now(); }
                if (say) e.Log(new D { ["what"] = "network", ["note"] = $"not dialing {ip}: a stand-in address on an IPv6-only network; its IPv6 address is used" });
                return;
            }
            var key = Key(ip, port);
            lock (active)
            {
                if (active.TryGetValue(key, out var st) && (st is string || (st is double d && T.Now() - d < 10))) return;
                if (e.NetworkLinkTo(key)) return;      // already connected to that address, whoever dialed
                if (inst != null && heard.TryGetValue(inst, out var rec))
                {
                    var now = T.Now();
                    foreach (var kv in rec)
                    {
                        if (kv.Key == key) continue;
                        if ((active.TryGetValue(kv.Key, out var s2) && s2 is string) || e.NetworkLinkTo(kv.Key)) return;   // linked at its other address
                        var kip = kv.Value.Item1;
                        double failed = failedAt.TryGetValue(kv.Key, out var f) ? f : 0;
                        if (NetAddr.IsV6(ip) && !NetAddr.IsV6(kip) && !NetAddr.IsXlat(kip) && now - kv.Value.Item2 < PreferV4 && now - failed > 30) return;
                    }
                }
                active[key] = "up";
            }
            T.Spawn(() =>
            {
                try
                {
                    var p = TcpPipe.Connect(ip, port);
                    if (p != null) { p.RemoteListen = key; e.HandlePipe(p, true); }
                    else lock (active) failedAt[key] = T.Now();
                }
                finally { lock (active) active[key] = T.Now(); }
            });
        }

        /// A member connected to us and said where it listens: don't dial it while that connection lives.
        public void PeerListening(string ip, int port, Session s) { s.RemoteListen = Key(ip, port); }

        /// Add by IP address, or an address from a `where` note.
        public void Connect(string ip, int port = Port) => MaybeConnect(ip, port);

        void AcceptLoop(Socket tcp)
        {
            while (true)
            {
                Socket s;
                try { s = tcp.Accept(); } catch { Thread.Sleep(1000); continue; }
                var ip = NetAddr.Bare(NetAddr.Text((s.RemoteEndPoint as IPEndPoint)?.Address));
                if (Blocked(ip)) { try { s.Close(); } catch { } continue; }
                T.Spawn(() => { if (!e.HandlePipe(new TcpPipe(s), false)) Failed(ip); });
            }
        }

        // The port may be forwarded from the internet (PortMap.cs): a connection that does not become a member session
        // counts as a failure, and an address with 5 failures in 10 minutes is refused for the 10 minutes after the fifth,
        // closed on arrival with no handshake. Then it starts again from none. (Until Dec 21 the 10 minutes slid along
        // with the oldest failure, so after the first block every try 30 s apart got in and was refused again.)
        readonly Dictionary<string, List<DateTime>> fails = new Dictionary<string, List<DateTime>>();
        readonly Dictionary<string, DateTime> refusedUntil = new Dictionary<string, DateTime>();

        public bool Blocked(string ip)
        {
            lock (fails)
            {
                if (!refusedUntil.TryGetValue(ip, out var until)) return false;
                if (DateTime.UtcNow < until) return true;
                refusedUntil.Remove(ip);
                return false;
            }
        }

        void Failed(string ip)
        {
            var now = DateTime.UtcNow; bool block;
            lock (fails)
            {
                var f = fails.TryGetValue(ip, out var l) ? l.Where(t => (now - t).TotalMinutes < 10).ToList() : new List<DateTime>();
                f.Add(now);
                block = f.Count >= 5;
                if (block) { refusedUntil[ip] = now.AddMinutes(10); f.Clear(); }
                fails[ip] = f;
            }
            if (block) e.Log(new D { ["what"] = "refused", ["src"] = "network", ["note"] = $"{ip}: 5 failed connections, refusing it for 10 minutes" });
        }

        public Pipe FindInvite(byte[] ikey, double timeout) => FindInvite(ikey, timeout, null);

        /// Pairing by holding keys: a connection to a machine whose pairing screen is open, or null.
        public Pipe Dial(string ip, int port) { try { return TcpPipe.Connect(ip, port, 3000); } catch { return null; } }

        /// address: "ip" (port 47866), "ip:port" or "[v6]:port" typed by the person, or null to look for the beacon.
        public Pipe FindInvite(byte[] ikey, double timeout, string address)
        {
            if (!string.IsNullOrEmpty(address))
            {
                var hp = NetAddr.Typed(address);
                return hp == null ? null : TcpPipe.Connect(hp.Item1, hp.Item2);
            }
            var tag = C.InviteTag(ikey);
            var got = new ManualResetEventSlim(); var found = new List<Tuple<string, int>>(); var l = new object();
            var w = Tuple.Create(tag, new Action<string, int>((i, p) =>
            {
                if (NetAddr.IsXlat(i)) return;
                lock (l) { if (!found.Any(x => x.Item1 == i && x.Item2 == p)) found.Add(Tuple.Create(i, p)); }
                got.Set();
            }));
            lock (waiters) waiters.Add(w);
            bool ok = got.Wait(TimeSpan.FromSeconds(timeout));
            if (ok) Thread.Sleep(300);          // the same beacon may come on the other family too
            lock (waiters) waiters.Remove(w);
            if (!ok) return null;
            List<Tuple<string, int>> cands;
            lock (l) cands = found.OrderBy(x => NetAddr.IsV6(x.Item1) ? 1 : 0).ToList();     // IPv4 first
            foreach (var c in cands) { var p = TcpPipe.Connect(c.Item1, c.Item2); if (p != null) return p; }
            return null;
        }
    }
}
