// Reachable from other networks (0.4.11): asks the home router to forward ClipBridge's TCP port to this PC with
// UPnP IGD and then NAT-PMP, and finds the router's public address. Mirrors clipbridge/linux/clipbridge/portmap.py.
// Every request goes to the router on the local network; nothing here talks to the internet.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace ClipBridge
{
    static class PortMap
    {
        public static readonly string[] Services = { "urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANIPConnection:1",
                                                     "urn:schemas-upnp-org:service:WANPPPConnection:1" };
        public const int Lease = 3600, PortTries = 10;
        public static readonly TimeSpan Renew = TimeSpan.FromMinutes(30);
        static readonly HttpClient http = new HttpClient { Timeout = TimeSpan.FromSeconds(4) };

        /// The router's "public" address is itself private or the provider's shared range (100.64/10): double NAT or
        /// carrier-grade NAT, so a forward on this router does not reach this machine from outside.
        public static bool Shared(string ip)
        {
            if (!IPAddress.TryParse(ip, out var a) || a.AddressFamily != AddressFamily.InterNetwork) return true;
            var b = a.GetAddressBytes();
            return b[0] == 10 || b[0] == 127 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 100 && b[1] >= 64 && b[1] <= 127) || (b[0] == 169 && b[1] == 254);
        }

        /// This PC's IPv4 addresses on interfaces that are up (not loopback, not link-local).
        public static List<string> LocalAddresses()
        {
            var o = new List<string>();
            try
            {
                foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (n.OperationalStatus != OperationalStatus.Up || n.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    foreach (var u in n.GetIPProperties().UnicastAddresses)
                    {
                        if (u.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        var s = u.Address.ToString();
                        // 192.0.0.0/24: 464XLAT stand-ins on IPv6-only networks, which no other machine can reach
                        if (!s.StartsWith("169.254.") && !s.StartsWith("192.0.0.") && !o.Contains(s)) o.Add(s);
                    }
                }
            }
            catch { }
            return o;
        }

        /// This PC's IPv6 addresses others on its networks might reach: global and unique-local, stable ones before
        /// temporary (privacy) ones, not deprecated. At most 4.
        public static List<string> LocalAddresses6()
        {
            var stable = new List<string>(); var temp = new List<string>();
            try
            {
                foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (n.OperationalStatus != OperationalStatus.Up || n.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    foreach (var u in n.GetIPProperties().UnicastAddresses)
                    {
                        var a = u.Address;
                        if (a.AddressFamily != AddressFamily.InterNetworkV6 || a.IsIPv6LinkLocal || a.IsIPv6SiteLocal || a.IsIPv6Multicast
                            || System.Net.IPAddress.IsLoopback(a) || a.IsIPv4MappedToIPv6 || a.IsIPv6Teredo) continue;
                        try { if (u.DuplicateAddressDetectionState != DuplicateAddressDetectionState.Preferred) continue; } catch { }
                        var s = NetAddr.Bare(a.ToString());
                        bool isTemp = false;
                        try { isTemp = u.SuffixOrigin == SuffixOrigin.Random; } catch { }
                        var list = isTemp ? temp : stable;
                        if (!stable.Contains(s) && !temp.Contains(s)) list.Add(s);
                    }
                }
            }
            catch { }
            return stable.Concat(temp).Take(4).ToList();
        }

        public static string DefaultGateway()
        {
            try
            {
                foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (n.OperationalStatus != OperationalStatus.Up) continue;
                    var g = n.GetIPProperties().GatewayAddresses.FirstOrDefault(x => x.Address.AddressFamily == AddressFamily.InterNetwork && !x.Address.Equals(IPAddress.Any));
                    if (g != null) return g.Address.ToString();
                }
            }
            catch { }
            return null;
        }

        // ---- NAT-PMP (RFC 6886) ----
        public static byte[] NatpmpMapRequest(int internalPort, int externalPort, uint lease) => new byte[] {
            0, 2, 0, 0, (byte)(internalPort >> 8), (byte)internalPort, (byte)(externalPort >> 8), (byte)externalPort,
            (byte)(lease >> 24), (byte)(lease >> 16), (byte)(lease >> 8), (byte)lease };

        public static string NatpmpParseExternal(byte[] d) =>
            d != null && d.Length >= 12 && d[0] == 0 && d[1] == 128 && d[2] == 0 && d[3] == 0 ? $"{d[8]}.{d[9]}.{d[10]}.{d[11]}" : null;

        public static int NatpmpParseMap(byte[] d) =>
            d != null && d.Length >= 16 && d[0] == 0 && d[1] == 130 && d[2] == 0 && d[3] == 0 ? d[10] << 8 | d[11] : -1;

        public static byte[] UdpAsk(string host, int port, byte[] pkt, int tries = 3)
        {
            using (var u = new UdpClient())
            {
                var ep = new IPEndPoint(IPAddress.Parse(host), port);
                for (int i = 0; i < tries; i++)
                {
                    try
                    {
                        u.Client.ReceiveTimeout = 1000 * (i + 1);
                        u.Send(pkt, pkt.Length, ep);
                        IPEndPoint from = null;
                        var d = u.Receive(ref from);
                        if (from.Address.Equals(ep.Address)) return d;
                    }
                    catch { }
                }
            }
            return null;
        }

        // ---- UPnP IGD ----
        public static string SsdpFind()
        {
            try
            {
                using (var u = new UdpClient())
                {
                    u.Client.ReceiveTimeout = 2000;
                    var ep = new IPEndPoint(IPAddress.Parse("239.255.255.250"), 1900);
                    foreach (var st in new[] { "urn:schemas-upnp-org:device:InternetGatewayDevice:1" }.Concat(Services))
                    {
                        var m = Encoding.ASCII.GetBytes($"M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: {st}\r\n\r\n");
                        u.Send(m, m.Length, ep);
                    }
                    var end = DateTime.UtcNow.AddSeconds(2);
                    while (DateTime.UtcNow < end)
                    {
                        IPEndPoint from = null;
                        byte[] d;
                        try { d = u.Receive(ref from); } catch { break; }
                        var mm = Regex.Match(Encoding.ASCII.GetString(d), @"(?im)^location:\s*(\S+)");
                        if (mm.Success) return mm.Groups[1].Value;
                    }
                }
            }
            catch { }
            return null;
        }

        public static Tuple<string, string> UpnpControl(string xml, string baseUrl)
        {
            foreach (Match m in Regex.Matches(xml, "<service>(.*?)</service>", RegexOptions.Singleline | RegexOptions.IgnoreCase))
            {
                var t = Regex.Match(m.Groups[1].Value, @"<serviceType>\s*(.*?)\s*</serviceType>", RegexOptions.IgnoreCase);
                var c = Regex.Match(m.Groups[1].Value, @"<controlURL>\s*(.*?)\s*</controlURL>", RegexOptions.IgnoreCase);
                if (t.Success && c.Success && Services.Contains(t.Groups[1].Value))
                {
                    var b = Regex.Match(xml, @"<URLBase>\s*(.*?)\s*</URLBase>", RegexOptions.IgnoreCase);
                    return Tuple.Create(t.Groups[1].Value, new Uri(new Uri(b.Success ? b.Groups[1].Value : baseUrl), c.Groups[1].Value).ToString());
                }
            }
            return null;
        }

        public static string SoapBody(string service, string action, IEnumerable<Tuple<string, string>> args) =>
            "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " +
            "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>" +
            $"<u:{action} xmlns:u=\"{service}\">" + string.Concat(args.Select(a => $"<{a.Item1}>{a.Item2}</{a.Item1}>")) + $"</u:{action}></s:Body></s:Envelope>";

        public static Tuple<int, string> Soap(string url, string service, string action, params Tuple<string, string>[] args)
        {
            try
            {
                var req = new HttpRequestMessage(HttpMethod.Post, url) { Content = new StringContent(SoapBody(service, action, args), Encoding.UTF8, "text/xml") };
                req.Headers.TryAddWithoutValidation("SOAPAction", $"\"{service}#{action}\"");
                var r = http.SendAsync(req).GetAwaiter().GetResult();
                return Tuple.Create((int)r.StatusCode, r.Content.ReadAsStringAsync().GetAwaiter().GetResult());
            }
            catch { return Tuple.Create(0, ""); }
        }

        public static string ErrorCode(string xml) { var m = Regex.Match(xml ?? "", @"<errorCode>\s*(\d+)\s*</errorCode>"); return m.Success ? m.Groups[1].Value : null; }

        public static string Get(string url)
        {
            try { return http.GetStringAsync(url).GetAwaiter().GetResult(); } catch { return null; }
        }
    }

    /// Keeps a forward on the router while enabled. State for the menu: off, trying, ok, manual, shared.
    sealed class PortMapper
    {
        readonly Engine e; readonly int port;
        public string State = "off", PublicIp, How; public int External;
        Tuple<string, string, int> upnp;
        readonly AutoResetEvent wake = new AutoResetEvent(false);

        public PortMapper(Engine engine, int port)
        {
            e = engine; this.port = port;
            new Thread(Loop) { IsBackground = true }.Start();
        }

        public void Poke() => wake.Set();
        public string Address => State == "ok" ? $"{PublicIp}:{External}" : null;

        void Loop()
        {
            while (true)
            {
                try
                {
                    if (e.ReachableEnabled) Refresh();
                    else if (State != "off") { Remove(); Set("off", null, null, 0); }
                }
                catch { }
                wake.WaitOne(State == "ok" ? PortMap.Renew : TimeSpan.FromMinutes(5));
            }
        }

        void Set(string st, string ip, string how, int ext)
        {
            bool changed = st != State || ip != PublicIp || ext != External;
            State = st; PublicIp = ip; How = how; External = ext;
            if (changed) e.ReachChanged(this);
        }

        void Refresh()
        {
            if (State == "off") Set("trying", null, null, 0);
            var got = TryUpnp() ?? TryNatpmp();
            if (got != null) Set(PortMap.Shared(got.Item1) ? "shared" : "ok", got.Item1, got.Item3, got.Item2);
            else Set("manual", null, null, 0);
        }

        Tuple<string, int, string> TryUpnp()
        {
            var loc = PortMap.SsdpFind();
            if (loc == null) return null;
            var desc = PortMap.Get(loc);
            var sc = desc == null ? null : PortMap.UpnpControl(desc, loc);
            if (sc == null) return null;
            string service = sc.Item1, url = sc.Item2;
            var host = new Uri(loc).Host;
            var mine = PortMap.LocalAddresses();
            var me = mine.FirstOrDefault(a => string.Join(".", a.Split('.').Take(3)) == string.Join(".", host.Split('.').Take(3))) ?? mine.FirstOrDefault() ?? "";
            var ipr = PortMap.Soap(url, service, "GetExternalIPAddress");
            var m = Regex.Match(ipr.Item2, @"<NewExternalIPAddress>\s*([\d.]+)\s*</NewExternalIPAddress>");
            if (ipr.Item1 != 200 || !m.Success) return null;
            int lease = PortMap.Lease;
            for (int ext = port; ext < port + PortMap.PortTries; ext++)
            {
                Func<int, Tuple<string, string>[]> args = l => new[] {
                    Tuple.Create("NewRemoteHost", ""), Tuple.Create("NewExternalPort", ext.ToString()), Tuple.Create("NewProtocol", "TCP"),
                    Tuple.Create("NewInternalPort", port.ToString()), Tuple.Create("NewInternalClient", me), Tuple.Create("NewEnabled", "1"),
                    Tuple.Create("NewPortMappingDescription", "ClipBridge"), Tuple.Create("NewLeaseDuration", l.ToString()) };
                var r = PortMap.Soap(url, service, "AddPortMapping", args(lease));
                if (r.Item1 != 200 && PortMap.ErrorCode(r.Item2) == "725") { lease = 0; r = PortMap.Soap(url, service, "AddPortMapping", args(0)); }
                if (r.Item1 == 200) { upnp = Tuple.Create(service, url, ext); return Tuple.Create(m.Groups[1].Value, ext, "UPnP"); }
                if (PortMap.ErrorCode(r.Item2) != "718") return null;      // 718: that external port is taken
            }
            return null;
        }

        Tuple<string, int, string> TryNatpmp()
        {
            var gw = PortMap.DefaultGateway();
            if (gw == null) return null;
            var ip = PortMap.NatpmpParseExternal(PortMap.UdpAsk(gw, 5351, new byte[] { 0, 0 }));
            if (ip == null) return null;
            var ext = PortMap.NatpmpParseMap(PortMap.UdpAsk(gw, 5351, PortMap.NatpmpMapRequest(port, port, PortMap.Lease)));
            return ext > 0 ? Tuple.Create(ip, ext, "NAT-PMP") : null;
        }

        public void Remove()
        {
            try
            {
                if (upnp != null)
                {
                    var u = upnp; upnp = null;
                    PortMap.Soap(u.Item2, u.Item1, "DeletePortMapping", Tuple.Create("NewRemoteHost", ""), Tuple.Create("NewExternalPort", u.Item3.ToString()), Tuple.Create("NewProtocol", "TCP"));
                }
                else if (How == "NAT-PMP") { var gw = PortMap.DefaultGateway(); if (gw != null) PortMap.UdpAsk(gw, 5351, PortMap.NatpmpMapRequest(port, 0, 0), 1); }
            }
            catch { }
        }
    }
}
