// Announces this machine on Bonjour (mDNS) with Windows 10's own service, while it sends beacons: PROTOCOL.md section 3,
// Bonjour. An iPhone may not hear our beacons, so it looks for this and sends its own to the address it finds. Only a
// random name and the beacon port are told. Windows takes the announcement back when the app ends.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace ClipBridge
{
    sealed class Bonjour
    {
        public const string Type = "_clipbridge._udp";
        const uint Pending = 9506;                      // DNS_REQUEST_PENDING: the answer comes to the callback

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        delegate void Done(uint status, IntPtr context, IntPtr instance);

        [StructLayout(LayoutKind.Sequential)]
        struct Request                                   // DNS_SERVICE_REGISTER_REQUEST
        {
            public uint Version, InterfaceIndex;
            public IntPtr Instance, Callback, Context, Credentials;
            public int UnicastEnabled;                   // 0: mDNS
        }

        [DllImport("dnsapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        static extern IntPtr DnsServiceConstructInstance(string name, string host, IntPtr ip4, IntPtr ip6, ushort port, ushort priority,
            ushort weight, uint count, IntPtr keys, IntPtr values);
        [DllImport("dnsapi.dll", ExactSpelling = true)] static extern void DnsServiceFreeInstance(IntPtr instance);
        [DllImport("dnsapi.dll", ExactSpelling = true)] static extern uint DnsServiceRegister(IntPtr request, IntPtr cancel);
        [DllImport("dnsapi.dll", ExactSpelling = true)] static extern uint DnsServiceDeRegister(IntPtr request, IntPtr cancel);

        enum At { Off, Starting, On, Stopping, Never }

        readonly ushort port;
        readonly Action<string> log;
        readonly Done registered, removed;               // kept: Windows calls them later
        readonly object gate = new object();
        readonly HashSet<string> said = new HashSet<string>();
        At at = At.Off;
        IntPtr request = IntPtr.Zero;
        double since, waitUntil, movedAt;
        public string Name { get; private set; }
        public uint LastStatus { get; private set; }
        public bool Announced { get { lock (gate) return at == At.On; } }

        public Bonjour(int port, Action<string> log)
        {
            this.port = (ushort)port; this.log = log;
            registered = (s, c, i) =>
            {
                if (i != IntPtr.Zero) DnsServiceFreeInstance(i);
                lock (gate)
                {
                    LastStatus = s;
                    if (at != At.Starting) return;
                    if (s == 0) { at = At.On; Say("announced on Bonjour"); } else Failed(s);
                }
            };
            removed = (s, c, i) =>
            {
                if (i != IntPtr.Zero) DnsServiceFreeInstance(i);
                lock (gate) if (at == At.Stopping) { Free(); at = At.Off; }
            };
            // an announcement holds the addresses of its time: made again a moment after they change
            NetworkChange.NetworkAddressChanged += (s, a) => { lock (gate) movedAt = T.Now(); };
        }

        void Say(string s) { if (said.Add(s)) T.Spawn(() => log(s)); }

        void Failed(uint s)
        {
            Say("not announced on Bonjour: Windows says " + s);
            Free(); at = At.Off; waitUntil = T.Now() + 30;
        }

        void Free()
        {
            if (request == IntPtr.Zero) return;
            var r = (Request)Marshal.PtrToStructure(request, typeof(Request));
            if (r.Instance != IntPtr.Zero) DnsServiceFreeInstance(r.Instance);
            Marshal.FreeHGlobal(request); request = IntPtr.Zero;
        }

        /// Called at every beacon: should this machine be announced now?
        public void Want(bool on)
        {
            lock (gate)
            {
                var now = T.Now();
                try
                {
                    bool moved = movedAt > 0 && now - movedAt > 3;
                    if (at == At.On && (!on || moved)) Stop();
                    // Windows never answered: that request is left alone (its memory may still be used) and a new one is made
                    else if ((at == At.Starting || at == At.Stopping) && now - since > 30) { request = IntPtr.Zero; at = At.Off; }
                    else if (at == At.Off && on && now >= waitUntil) Start();
                }
                catch (EntryPointNotFoundException) { at = At.Never; Say("not announced on Bonjour: this Windows has no service for it"); }
                catch (DllNotFoundException) { at = At.Never; }
            }
        }

        void Start()
        {
            movedAt = 0; since = T.Now();
            Name = "cb-" + C.Hex(C.Random(4));          // new each time, so it says nothing about the machine
            var inst = DnsServiceConstructInstance(Name + "." + Type + ".local", Dns.GetHostName() + ".local", IntPtr.Zero, IntPtr.Zero, port, 0, 0, 0, IntPtr.Zero, IntPtr.Zero);
            if (inst == IntPtr.Zero) { Failed((uint)Marshal.GetLastWin32Error()); return; }
            request = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(Request)));
            Put(inst, registered);
            at = At.Starting;
            var r = DnsServiceRegister(request, IntPtr.Zero);
            if (r != Pending) { LastStatus = r; Failed(r); }
        }

        void Stop()
        {
            since = T.Now();
            Put(((Request)Marshal.PtrToStructure(request, typeof(Request))).Instance, removed);
            at = At.Stopping;
            if (DnsServiceDeRegister(request, IntPtr.Zero) != Pending) { Free(); at = At.Off; }
        }

        void Put(IntPtr inst, Done done) => Marshal.StructureToPtr(new Request { Version = 1, Instance = inst, Callback = Marshal.GetFunctionPointerForDelegate(done) }, request, false);

        /// ClipBridge.exe --bonjour-check FILE: announces, asks the network for it as an iPhone would, and takes it back.
        public static List<string> Check(List<string> report)
        {
            var bad = new List<string>();
            var b = new Bonjour(Lan.Port, s => { lock (report) report.Add("  " + s); });
            using (var ear = new Ear())
            {
                var end = T.Now() + 20;
                while (T.Now() < end && !b.Announced) { b.Want(true); Thread.Sleep(250); }
                if (!b.Announced) { bad.Add("not announced, status " + b.LastStatus); return bad; }
                string host = Dns.GetHostName(), full = b.Name + "." + Type + ".local";
                var mine = Dns.GetHostAddresses(host).Where(a => a.AddressFamily == AddressFamily.InterNetwork).ToList();
                bool ptr = false, srv = false, addr = false;
                for (end = T.Now() + 15; T.Now() < end && !(ptr && srv && addr); Thread.Sleep(500))
                {
                    ear.Ask(Type + ".local", 12); ear.Ask(full, 33); ear.Ask(host + ".local", 1);
                    foreach (var p in ear.Answers())
                    {
                        var text = Encoding.ASCII.GetString(p);
                        ptr |= Has(p, new byte[] { 0, 12 }) && text.Contains(b.Name);
                        srv |= Has(p, new byte[] { 0, 33 }) && Has(p, C.U16((ushort)Lan.Port)) && text.Contains(b.Name);
                        addr |= mine.Any(m => Has(p, C.Cat(new byte[] { 0, 4 }, m.GetAddressBytes())));
                    }
                }
                report.Add($"  heard on the network: name {(ptr ? "yes" : "no")}, port {(srv ? "yes" : "no")}, address {(addr ? "yes" : "no")} ({ear.Count} packets)");
                if (ear.Count > 0 && !(ptr && srv && addr)) bad.Add("announced, but an iPhone could not use it");
                for (end = T.Now() + 10; T.Now() < end && b.Announced;) { b.Want(false); Thread.Sleep(250); }
                for (int i = 0; i < 40; i++) { lock (b.gate) if (b.at == At.Off) return bad; Thread.Sleep(250); }
                bad.Add("not taken back");
                return bad;
            }
        }

        static bool Has(byte[] p, byte[] what)
        {
            for (int i = 12; i + what.Length <= p.Length; i++) { int k = 0; while (k < what.Length && p[i + k] == what[k]) k++; if (k == what.Length) return true; }
            return false;
        }

        /// Listens to and asks questions of mDNS on every interface, beside Windows' own service (the check only).
        sealed class Ear : IDisposable
        {
            readonly Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            readonly List<IPAddress> on = new List<IPAddress>();
            readonly List<byte[]> got = new List<byte[]>();
            static readonly IPAddress Group = IPAddress.Parse("224.0.0.251");
            public int Count { get; private set; }

            public Ear()
            {
                s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                s.Bind(new IPEndPoint(IPAddress.Any, 5353));
                foreach (var n in NetworkInterface.GetAllNetworkInterfaces().Where(n => n.OperationalStatus == OperationalStatus.Up && n.SupportsMulticast))
                    foreach (var a in n.GetIPProperties().UnicastAddresses.Select(u => u.Address).Where(a => a.AddressFamily == AddressFamily.InterNetwork))
                        try { s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(Group, a)); on.Add(a); } catch (SocketException) { }
                T.Spawn(() =>
                {
                    var buf = new byte[9000];
                    try
                    {
                        while (true)
                        {
                            EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                            int n = s.ReceiveFrom(buf, ref from);
                            if (n > 12 && (buf[2] & 0x80) != 0) lock (got) { got.Add(C.Sub(buf, 0, n)); Count++; }      // answers, not questions
                        }
                    }
                    catch (Exception) { }                   // closed
                });
            }

            public void Ask(string name, byte type)
            {
                var q = new List<byte> { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 };
                foreach (var part in name.Split('.')) { q.Add((byte)part.Length); q.AddRange(Encoding.ASCII.GetBytes(part)); }
                q.AddRange(new byte[] { 0, 0, type, 0, 1 });
                foreach (var a in on)
                    try
                    {
                        s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, a.GetAddressBytes());
                        s.SendTo(q.ToArray(), new IPEndPoint(Group, 5353));
                    }
                    catch (SocketException) { }
            }

            public List<byte[]> Answers() { lock (got) { var r = got.ToList(); got.Clear(); return r; } }
            public void Dispose() => s.Close();
        }
    }
}
