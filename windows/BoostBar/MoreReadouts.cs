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

    /// How long a connection to biz-cord.com takes to open: one TCP handshake, which is about what a ping measures.
    /// Probed every 5 seconds while the network panel is open; nothing is sent otherwise.
    static class LatencyProbe
    {
        const string Host = "biz-cord.com";
        static readonly List<double?> samples = new List<double?>();
        static DateTime lastProbe = DateTime.MinValue, lastTouch = DateTime.MinValue;
        static bool probing;
        static IPAddress address;
        static readonly object gate = new object();

        public static string Line
        {
            get
            {
                var now = DateTime.UtcNow;
                lock (gate)
                {
                    if ((now - lastTouch).TotalSeconds > 120) samples.Clear();     // a panel reopened after a while starts a fresh run
                    lastTouch = now;
                    if (!probing && (now - lastProbe).TotalSeconds >= 5) { probing = true; lastProbe = now; Task.Run(Probe); }
                    if (samples.Count == 0) return "Latency: measuring…";
                    var got = samples.Where(s => s.HasValue).Select(s => s.Value).ToList();
                    var lost = samples.Count - got.Count;
                    var last = samples[samples.Count - 1];
                    if (!last.HasValue) return "Latency: no answer from " + Host + " (" + lost + " of " + samples.Count + " lost)";
                    var s2 = "Latency: " + last.Value.ToString("0") + " ms";
                    if (got.Count > 1) s2 += " (average " + got.Average().ToString("0") + (lost > 0 ? ", " + lost + " of " + samples.Count + " lost)" : ")");
                    return s2 + " to " + Host;
                }
            }
        }

        static async Task Probe()
        {
            double? ms = null;
            try
            {
                if (address == null) address = (await Dns.GetHostAddressesAsync(Host).ConfigureAwait(false)).FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork);
                if (address != null)
                    using (var c = new TcpClient(AddressFamily.InterNetwork))
                    {
                        var sw = Stopwatch.StartNew();
                        var connect = c.ConnectAsync(address, 443);
                        if (await Task.WhenAny(connect, Task.Delay(3000)).ConfigureAwait(false) == connect && c.Connected) ms = sw.Elapsed.TotalMilliseconds;
                        else address = null;       // look the name up again next time
                    }
            }
            catch { address = null; }
            lock (gate)
            {
                samples.Add(ms);
                if (samples.Count > 20) samples.RemoveRange(0, samples.Count - 20);
                probing = false;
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
