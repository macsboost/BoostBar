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
            var end = T.Now() + 20;
            while (T.Now() < end && !b.Announced) { b.Want(true); Thread.Sleep(250); }
            if (!b.Announced) { bad.Add("not announced, status " + b.LastStatus); return bad; }
            var name = b.Name;
            bool heard = Heard(name, 10);
            report.Add("  " + (heard ? "found by asking the network" : "NOTE: announced, but no answer to a question on this network"));
            end = T.Now() + 10;
            while (T.Now() < end && b.Announced) { b.Want(false); Thread.Sleep(250); }
            for (int i = 0; i < 40; i++) { lock (b.gate) if (b.at == At.Off) return bad; Thread.Sleep(250); }
            bad.Add("not taken back");
            return bad;
        }

        /// An mDNS question for our type, answered straight to us (RFC 6762 section 6.7): does an answer name this machine?
        static bool Heard(string name, double secs)
        {
            var q = new List<byte> { 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 };
            foreach (var part in (Type + ".local").Split('.')) { q.Add((byte)part.Length); q.AddRange(Encoding.ASCII.GetBytes(part)); }
            q.AddRange(new byte[] { 0, 0, 12, 0, 1 });          // PTR, IN
            using (var u = new UdpClient(AddressFamily.InterNetwork))
            {
                u.Client.Bind(new IPEndPoint(IPAddress.Any, 0));
                u.Client.ReceiveTimeout = 1000;
                var end = T.Now() + secs;
                while (T.Now() < end)
                    try
                    {
                        u.Send(q.ToArray(), q.Count, new IPEndPoint(IPAddress.Parse("224.0.0.251"), 5353));
                        while (true)
                        {
                            IPEndPoint from = null;
                            if (Encoding.ASCII.GetString(u.Receive(ref from)).Contains(name)) return true;
                        }
                    }
                    catch (SocketException) { }
            }
            return false;
        }
    }
}
