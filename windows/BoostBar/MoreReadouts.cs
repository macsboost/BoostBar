using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

namespace BoostBar
{
    // Extra lines for the hover panels: this PC's address and VPN, latency, the apps using the network and the GPU,
    // and Bluetooth devices' batteries. Everything here is measured only while a panel that shows it is open: each
    // call starts a fresh reading in the background if the last one is stale, and returns what is known so far.

    /// This PC's address on the network, and whether a VPN is up. Read from the adapter list; nothing is sent.
    static class NetAddresses
    {
        static readonly string[] VpnWords = { "vpn", "wireguard", "wintun", "tap-windows", "openvpn", "tailscale", "zerotier", "anyconnect", "nordlynx", "proton", "fortinet", "globalprotect", "pangp" };

        public static string Line
        {
            get
            {
                string ip = null, vpn = null;
                try
                {
                    foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                    {
                        if (n.OperationalStatus != OperationalStatus.Up || n.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                        var p = n.GetIPProperties();
                        var v4 = p.UnicastAddresses.Select(a => a.Address).FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork && !a.ToString().StartsWith("169.254."));
                        if (v4 == null) continue;
                        var text = (n.Name + " " + n.Description).ToLowerInvariant();
                        var tunnel = n.NetworkInterfaceType == NetworkInterfaceType.Ppp
                                     || (n.NetworkInterfaceType == NetworkInterfaceType.Tunnel && !text.Contains("teredo") && !text.Contains("isatap") && !text.Contains("6to4"))
                                     || VpnWords.Any(text.Contains);
                        if (tunnel) { if (vpn == null) vpn = n.Name + ", " + v4; continue; }
                        if (ip == null && p.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any))) ip = v4.ToString();
                    }
                }
                catch { }
                return "This PC: " + (ip ?? "no address") + "  ·  " + (vpn != null ? "VPN on (" + vpn + ")" : "VPN off");
            }
        }
    }

    /// What the latency is measured to: one of the presets, or an address typed in Settings ▸ Network.
    class LatencyTarget
    {
        public static readonly string[] Presets = { "google.com", "biz-cord.com", "My router", "1.1.1.1 (Cloudflare)", "Another address…" };
        public string Label, Host;
        /// The ports to try, in order: a bare name or address gets 443 and then 80 (a router usually answers on 80).
        public int[] Ports;
        public string Key => Host + "|" + string.Join(",", Ports);

        /// "example.com", "1.1.1.1", "host:22", "https://example.com:8443/path". Null if nothing usable was typed.
        public static LatencyTarget Parse(string text)
        {
            var s = (text ?? "").Trim();
            if (s == "") return null;
            if (s.Contains("://") && Uri.TryCreate(s, UriKind.Absolute, out var u) && !string.IsNullOrEmpty(u.Host))
                return new LatencyTarget { Label = u.IsDefaultPort ? u.Host : u.Host + ":" + u.Port, Host = u.Host, Ports = new[] { u.Port > 0 ? u.Port : 443 } };
            var bare = s.Split('/')[0];
            var parts = bare.Split(':');
            if (parts.Length == 2 && parts[0] != "" && int.TryParse(parts[1], out var p) && p > 0 && p < 65536) return new LatencyTarget { Label = bare, Host = parts[0], Ports = new[] { p } };
            if (bare == "" || bare.Contains(" ")) return null;
            return new LatencyTarget { Label = bare, Host = bare, Ports = new[] { 443, 80 } };
        }

        /// This network's router, as Windows has it (nothing is sent to find it).
        public static string Router
        {
            get
            {
                try
                {
                    foreach (var n in NetworkInterface.GetAllNetworkInterfaces())
                    {
                        if (n.OperationalStatus != OperationalStatus.Up || n.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                        var g = n.GetIPProperties().GatewayAddresses.Select(a => a.Address).FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork && !a.Equals(IPAddress.Any));
                        if (g != null) return g.ToString();
                    }
                }
                catch { }
                return null;
            }
        }

        public static LatencyTarget Current
        {
            get
            {
                switch (Prefs.LatencyPreset)
                {
                    case 1: return new LatencyTarget { Label = "biz-cord.com", Host = "biz-cord.com", Ports = new[] { 443, 80 } };
                    case 2: { var r = Router; return r == null ? null : new LatencyTarget { Label = "your router (" + r + ")", Host = r, Ports = new[] { 80, 443, 53 } }; }
                    case 3: return new LatencyTarget { Label = "1.1.1.1", Host = "1.1.1.1", Ports = new[] { 443, 80 } };
                    case 4: return Parse(Prefs.LatencyAddress);
                    default: return new LatencyTarget { Label = "google.com", Host = "google.com", Ports = new[] { 443, 80 } };
                }
            }
        }
    }

    /// How long a connection to the chosen address takes to open: one TCP handshake, which is about what a ping
    /// measures. Probed every 5 seconds while the network panel is open; nothing is sent otherwise.
    static class LatencyProbe
    {
        static readonly List<double?> samples = new List<double?>();
        static DateTime lastProbe = DateTime.MinValue, lastTouch = DateTime.MinValue;
        static bool probing;
        static string key;
        static int goodPort;
        static IPAddress address;
        static readonly object gate = new object();

        public static string Line
        {
            get
            {
                var now = DateTime.UtcNow;
                var t = LatencyTarget.Current;
                if (t == null) return Prefs.LatencyPreset == 2 ? "Latency: no router found on this network" : "Latency: type an address in Settings ▸ Network";
                lock (gate)
                {
                    // a new address, or a panel reopened after a while, starts a fresh run
                    if (t.Key != key) { key = t.Key; samples.Clear(); goodPort = 0; address = null; lastProbe = DateTime.MinValue; }
                    if ((now - lastTouch).TotalSeconds > 120) samples.Clear();
                    lastTouch = now;
                    if (!probing && (now - lastProbe).TotalSeconds >= 5) { probing = true; lastProbe = now; var target = t; Task.Run(() => Probe(target)); }
                    if (samples.Count == 0) return "Latency: measuring…";
                    var got = samples.Where(s => s.HasValue).Select(s => s.Value).ToList();
                    var lost = samples.Count - got.Count;
                    var last = samples[samples.Count - 1];
                    if (!last.HasValue) return "Latency: no answer from " + t.Label + " (" + lost + " of " + samples.Count + " lost)";
                    var s2 = "Latency: " + last.Value.ToString("0") + " ms";
                    if (got.Count > 1) s2 += " (average " + got.Average().ToString("0") + (lost > 0 ? ", " + lost + " of " + samples.Count + " lost)" : ")");
                    return s2 + " to " + t.Label;
                }
            }
        }

        static async Task Probe(LatencyTarget t)
        {
            double? ms = null; var port = 0;
            try
            {
                var ip = address;
                if (ip == null && !IPAddress.TryParse(t.Host, out ip))
                    ip = (await Dns.GetHostAddressesAsync(t.Host).ConfigureAwait(false)).FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork);
                if (ip != null)
                {
                    // the port that answered last time first; a reading is the first port that opens
                    var ports = t.Ports.OrderBy(p => p == goodPort ? 0 : 1).ToArray();
                    foreach (var p in ports)
                    {
                        using (var c = new TcpClient(ip.AddressFamily))
                        {
                            var sw = Stopwatch.StartNew();
                            var connect = c.ConnectAsync(ip, p);
                            try { if (await Task.WhenAny(connect, Task.Delay(2500)).ConfigureAwait(false) == connect && c.Connected) { ms = sw.Elapsed.TotalMilliseconds; port = p; } }
                            catch { }
                        }
                        if (ms.HasValue) break;
                    }
                }
                lock (gate) { if (t.Key == key) address = ms.HasValue ? ip : null; }       // look the name up again after a miss
            }
            catch { }
            lock (gate)
            {
                probing = false;
                if (t.Key != key) return;          // the setting changed meanwhile
                if (ms.HasValue) goodPort = port;
                samples.Add(ms);
                if (samples.Count > 20) samples.RemoveRange(0, samples.Count - 20);
            }
        }
    }

    /// The apps holding the most network connections. Windows only gives per-app data rates to administrators, so
    /// this counts each app's open TCP connections instead.
    static class NetTop
    {
        [DllImport("iphlpapi.dll", SetLastError = true)]
        static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool sort, int family, int tableClass, uint reserved);
        const int AF_INET = 2, TCP_TABLE_OWNER_PID_CONNECTIONS = 4;

        static List<KeyValuePair<string, int>> entries;
        static DateTime lastRun = DateTime.MinValue;
        static bool running;

        public static IEnumerable<string> Lines
        {
            get
            {
                if (!running && (DateTime.UtcNow - lastRun).TotalSeconds >= 4) { running = true; lastRun = DateTime.UtcNow; Task.Run(() => { try { entries = Read(); } catch { } running = false; }); }
                var e = entries;
                if (e == null) { yield return "Most connections: measuring…"; yield break; }
                if (e.Count == 0) yield break;
                yield return "Most connections: " + string.Join("  ·  ", e.Select(x => (x.Key.Length > 20 ? x.Key.Substring(0, 19) + "…" : x.Key) + " " + x.Value));
            }
        }

        static List<KeyValuePair<string, int>> Read()
        {
            var counts = new Dictionary<int, int>();
            int size = 0;
            GetExtendedTcpTable(IntPtr.Zero, ref size, false, AF_INET, TCP_TABLE_OWNER_PID_CONNECTIONS, 0);
            var buf = Marshal.AllocHGlobal(size + 4096);
            try
            {
                size += 4096;
                if (GetExtendedTcpTable(buf, ref size, false, AF_INET, TCP_TABLE_OWNER_PID_CONNECTIONS, 0) != 0) return new List<KeyValuePair<string, int>>();
                // DWORD count, then rows of six DWORDs: state, local address, local port, remote address, remote port, owning pid
                var n = Marshal.ReadInt32(buf);
                for (var i = 0; i < n; i++)
                {
                    var row = buf + 4 + i * 24;
                    var remote = (uint)Marshal.ReadInt32(row, 12);
                    if ((remote & 0xFF) == 127) continue;        // loopback chatter between an app's own processes
                    var pid = Marshal.ReadInt32(row, 20);
                    counts[pid] = (counts.TryGetValue(pid, out var c) ? c : 0) + 1;
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            var byName = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            foreach (var kv in counts)
            {
                string name;
                try { using (var p = Process.GetProcessById(kv.Key)) name = p.ProcessName; } catch { continue; }
                byName[name] = (byName.TryGetValue(name, out var c) ? c : 0) + kv.Value;
            }
            return byName.OrderByDescending(x => x.Value).Take(5).ToList();
        }
    }

    /// The apps keeping the GPU busiest, from Windows' "GPU Engine" counters (what Task Manager's GPU column shows).
    static class GpuTop
    {
        static List<ProcessPeek.Entry> entries;
        static Dictionary<string, CounterSample> last;
        static DateTime lastRun = DateTime.MinValue;
        static bool running;

        public static List<ProcessPeek.Entry> Entries
        {
            get
            {
                if (!running && (DateTime.UtcNow - lastRun).TotalSeconds >= 2) { running = true; lastRun = DateTime.UtcNow; Task.Run(() => { try { Read(); } catch { } running = false; }); }
                return entries;
            }
        }

        static void Read()
        {
            var cat = new PerformanceCounterCategory("GPU Engine");
            var data = cat.ReadCategory();
            if (!data.Contains("Utilization Percentage")) return;
            var now = new Dictionary<string, CounterSample>();
            foreach (InstanceData d in data["Utilization Percentage"].Values) now[d.InstanceName] = d.Sample;
            var prev = last; last = now;
            if (prev == null) return;
            // instance names look like pid_1234_luid_0x…_phys_0_eng_0_engtype_3D: add up each app's engines of one type,
            // and take its busiest type
            var use = new Dictionary<int, Dictionary<string, double>>();
            foreach (var kv in now)
            {
                if (!prev.TryGetValue(kv.Key, out var before)) continue;
                var v = CounterSample.Calculate(before, kv.Value);
                if (!(v > 0.05)) continue;
                var parts = kv.Key.Split('_');
                var pi = Array.IndexOf(parts, "pid"); var ti = Array.IndexOf(parts, "engtype");
                if (pi < 0 || pi + 1 >= parts.Length || !int.TryParse(parts[pi + 1], out var pid)) continue;
                var type = ti >= 0 && ti + 1 < parts.Length ? parts[ti + 1] : "";
                if (!use.TryGetValue(pid, out var byType)) use[pid] = byType = new Dictionary<string, double>();
                byType[type] = (byType.TryGetValue(type, out var x) ? x : 0) + v;
            }
            var list = new List<ProcessPeek.Entry>();
            foreach (var kv in use)
            {
                string name;
                try { using (var p = Process.GetProcessById(kv.Key)) name = p.ProcessName; } catch { continue; }
                list.Add(new ProcessPeek.Entry { Name = name, Value = Math.Min(1, kv.Value.Values.Max() / 100) });
            }
            entries = list.GroupBy(e => e.Name).Select(g => new ProcessPeek.Entry { Name = g.Key, Value = Math.Min(1, g.Sum(e => e.Value)) })
                          .Where(e => e.Value >= 0.005).OrderByDescending(e => e.Value).Take(5).ToList();
        }
    }

    /// Bluetooth devices' battery levels, as Windows last heard them (the same number Settings ▸ Bluetooth shows).
    /// Read only while the battery panel is open, at most once a minute.
    static class BluetoothBatteries
    {
        [StructLayout(LayoutKind.Sequential)] struct SP_DEVINFO_DATA { public uint cbSize; public Guid ClassGuid; public uint DevInst; public IntPtr Reserved; }
        [StructLayout(LayoutKind.Sequential)] struct DEVPROPKEY { public Guid fmtid; public uint pid; }
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr SetupDiGetClassDevsW(IntPtr classGuid, string enumerator, IntPtr hwnd, uint flags);
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiEnumDeviceInfo(IntPtr set, uint index, ref SP_DEVINFO_DATA data);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiGetDevicePropertyW(IntPtr set, ref SP_DEVINFO_DATA data, ref DEVPROPKEY key, out uint type, byte[] buffer, uint size, out uint required, uint flags);
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
        const uint DIGCF_PRESENT = 2, DIGCF_ALLCLASSES = 4;
        static readonly IntPtr Invalid = new IntPtr(-1);

        static string[] devices = new string[0];
        static DateTime lastRun = DateTime.MinValue;
        static bool running;

        public static string[] Lines
        {
            get
            {
                if (!running && (DateTime.UtcNow - lastRun).TotalSeconds >= 60) { running = true; lastRun = DateTime.UtcNow; Task.Run(() => { try { devices = Read(); } catch { } running = false; }); }
                return devices;
            }
        }

        static string[] Read()
        {
            var battery = new DEVPROPKEY { fmtid = new Guid("104EA319-6EE2-4701-BD47-8DDBF425BBE5"), pid = 2 };
            var friendly = new DEVPROPKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
            var nameKey = new DEVPROPKEY { fmtid = new Guid("b725f130-47ef-101a-a5f1-02608c9eebac"), pid = 10 };
            var found = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            var set = SetupDiGetClassDevsW(IntPtr.Zero, null, IntPtr.Zero, DIGCF_PRESENT | DIGCF_ALLCLASSES);
            if (set == Invalid) return new string[0];
            try
            {
                var buf = new byte[1024];
                for (uint i = 0; ; i++)
                {
                    var d = new SP_DEVINFO_DATA { cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA)) };
                    if (!SetupDiEnumDeviceInfo(set, i, ref d)) break;
                    if (!SetupDiGetDevicePropertyW(set, ref d, ref battery, out var type, buf, (uint)buf.Length, out var need, 0) || need < 1) continue;
                    int level = buf[0];
                    if (level <= 0 || level > 100) continue;
                    string name = null;
                    foreach (var k in new[] { friendly, nameKey })
                    {
                        var key = k;
                        if (SetupDiGetDevicePropertyW(set, ref d, ref key, out type, buf, (uint)buf.Length, out need, 0) && need >= 2)
                        { name = System.Text.Encoding.Unicode.GetString(buf, 0, (int)Math.Min(need, (uint)buf.Length)).TrimEnd('\0'); if (name != "") break; }
                    }
                    if (string.IsNullOrEmpty(name)) continue;
                    // a headset shows up as several services ("… Hands-Free", "… Avrcp Transport"): one line per device
                    foreach (var tail in new[] { " Hands-Free AG", " Hands-Free", " Avrcp Transport", " Stereo" }) if (name.EndsWith(tail, StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - tail.Length);
                    found[name] = level;
                }
            }
            finally { SetupDiDestroyDeviceInfoList(set); }
            return found.OrderBy(x => x.Key).Select(x => x.Key + ": " + x.Value + "%").ToArray();
        }
    }
}
