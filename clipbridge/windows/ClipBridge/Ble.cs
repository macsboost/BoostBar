// Bluetooth Low Energy transport (Windows 10 APIs), central and peripheral. See PROTOCOL.md section 3.
// Data goes without per-piece replies (notifications one way, writes without response the other), so several
// pieces travel in each radio slot; the radio still resends anything lost, and the secure channel rejects any gap.
// As the connecting side on Windows 11 it also asks for Windows' throughput-optimized connection settings.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Threading;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Advertisement;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Foundation;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    sealed class Ble : ITransport
    {
        static readonly Guid Rx = Guid.Parse("c1b0b001-7a3c-4c1b-9b1d-626f6f737462"), Tx = Guid.Parse("c1b0b002-7a3c-4c1b-9b1d-626f6f737462");
        readonly Engine e;
        public string Note { get; private set; } = "starting";
        public bool CanAdvertise { get; private set; }
        bool ok;
        readonly object gate = new object();

        // Every Windows Bluetooth object with an event handler on it is kept here or in a local that stays in use: a
        // .NET wrapper that is only referenced by its own event gets garbage-collected, and its events stop silently.
        // (0.4.3 and earlier lost the RX characteristic and the central's TX characteristic this way: the link went
        // one-way a few seconds in.)
        sealed class Served { public GattServiceProvider Provider; public GattLocalCharacteristic TxChar, RxChar; }
        sealed class Incoming { public QueuePipe Pipe; public Deframer De = new Deframer(); public bool Knocked; public PieceSeq Seq; }

        /// The 1-byte piece numbers on a Bluetooth link, so a missing piece is caught at once instead of stalling.
        internal sealed class PieceSeq
        {
            byte outN; int? exp; public long Got;
            public PieceSeq(int? expect) { exp = expect; }
            public byte[] Tag(byte[] chunk) { var b = new byte[chunk.Length + 1]; b[0] = outN++; Buffer.BlockCopy(chunk, 0, b, 1, chunk.Length); return b; }
            public byte[] Strip(byte[] d)
            {
                if (d.Length == 0) throw new PipeClosed("empty Bluetooth piece");
                if (exp.HasValue && d[0] != exp.Value) throw new PipeClosed($"Bluetooth piece {exp.Value} missing (got {d[0]} after {Got} B)");
                exp = (d[0] + 1) & 255; Got += d.Length - 1;
                return C.Sub(d, 1, d.Length - 1);
            }
        }
        const int Barrier = 32;   // every 32nd piece a central writes asks for a reply (PROTOCOL.md)
        readonly Dictionary<string, Served> services = new Dictionary<string, Served>();
        readonly Dictionary<string, Incoming> inPipes = new Dictionary<string, Incoming>();     // "device|service"
        BluetoothLEAdvertisementWatcher watcher;
        HashSet<string> scanning = new HashSet<string>();
        readonly HashSet<ulong> connecting = new HashSet<ulong>();
        Tuple<string, ManualResetEventSlim, Func<Pipe, bool>> waiter;

        static TR Wait<TR>(IAsyncOperation<TR> op) => op.AsTask().GetAwaiter().GetResult();

        public Ble(Engine engine)
        {
            e = engine;
            e.Transports.Add(this);
            T.Spawn(() =>
            {
                try
                {
                    var adapter = Wait(BluetoothAdapter.GetDefaultAsync());
                    if (adapter == null || !adapter.IsLowEnergySupported) { Note = "This PC has no Bluetooth Low Energy"; e.UI?.StateChanged(); return; }
                    CanAdvertise = adapter.IsPeripheralRoleSupported;
                    ok = true;
                    Note = CanAdvertise ? "on" : "on (this adapter cannot advertise; it can still connect to machines that do)";
                }
                catch (Exception ex) { Note = "Bluetooth not available: " + ex.Message; }
                e.UI?.StateChanged();
                while (true) { Sync(); Thread.Sleep(15000); }
            });
        }

        void Log(string s) => e.Log(new D { ["what"] = "bluetooth", ["note"] = s });

        List<string> Wanted()
        {
            var ids = new List<string>();
            // Bluetooth switched off on this machine (BoostBar's Enable Bluetooth): advertise and scan for nothing
            if (e.Store.Get("bluetooth") is bool on && !on) return ids;
            var hu = e.HoldBleUuid();
            if (hu != null) ids.Add(hu);                    // 0.4.21: pairing screen open
            var secret = e.GroupSecret();
            if (secret != null && e.Store.Bool("enabled")) ids.Add(C.GroupBleUuid(secret));
            var inv = e.InviteOpen();
            if (inv != null) ids.Add(C.InviteBleUuid(inv.Key));
            var w = waiter;
            if (w != null && !ids.Contains(w.Item1)) ids.Add(w.Item1);      // joining: advertise too
            return ids;
        }

        string MyInviteUuid() { var hv = e.HoldInviterUuid(); if (hv != null) return hv; var inv = e.InviteOpen(); return inv == null ? null : C.InviteBleUuid(inv.Key); }

        public void GroupChanged() => T.Spawn(Sync);
        public void InviteChanged() => T.Spawn(Sync);

        void Sync()
        {
            if (!ok) return;
            lock (gate)
            {
                var want = Wanted();
                try { if (CanAdvertise) SyncPeripheral(want); } catch (Exception ex) { Log("cannot advertise: " + ex.Message); }
                try { SyncScan(want); } catch (Exception ex) { Log("cannot scan: " + ex.Message); }
            }
        }

        // ---- peripheral ----------------------------------------------------------------------------------
        void SyncPeripheral(List<string> want)
        {
            foreach (var u in services.Keys.Where(k => !want.Contains(k)).ToList())
            {
                try { services[u].Provider.StopAdvertising(); } catch { }
                services.Remove(u);
                lock (inPipes) foreach (var k in inPipes.Keys.Where(k => k.EndsWith("|" + u)).ToList()) { inPipes[k].Pipe.Close(); inPipes.Remove(k); }
            }
            foreach (var u in want.Where(x => !services.ContainsKey(x)))
            {
                var res = Wait(GattServiceProvider.CreateAsync(Guid.Parse(u)));
                if (res.Error != BluetoothError.Success) { Log("cannot create service: " + res.Error); continue; }
                var sp = res.ServiceProvider;
                var rx = Wait(sp.Service.CreateCharacteristicAsync(Rx, new GattLocalCharacteristicParameters
                {
                    CharacteristicProperties = GattCharacteristicProperties.Write | GattCharacteristicProperties.WriteWithoutResponse,
                    WriteProtectionLevel = GattProtectionLevel.Plain
                })).Characteristic;
                var tx = Wait(sp.Service.CreateCharacteristicAsync(Tx, new GattLocalCharacteristicParameters
                { CharacteristicProperties = GattCharacteristicProperties.Notify, ReadProtectionLevel = GattProtectionLevel.Plain })).Characteristic;
                var uuid = u;
                var order = new object();
                rx.WriteRequested += (s, a) =>
                {
                    // Handled in full, in order, before the next write: writes without response come quickly, and
                    // an awaited handler could let a later piece overtake an earlier one.
                    var def = a.GetDeferral();
                    try
                    {
                        lock (order)
                        {
                            var req = Wait(a.GetRequestAsync());
                            OnWrite(uuid, a.Session.DeviceId.Id, tx, req.Value.ToArray());
                            if (req.Option == GattWriteOption.WriteWithResponse) req.Respond();
                        }
                    }
                    catch { }
                    finally { def.Complete(); }
                };
                tx.SubscribedClientsChanged += (s, a) =>
                {
                    Log($"{s.SubscribedClients.Count} machine(s) subscribed to our notifications");
                    var live = new HashSet<string>(s.SubscribedClients.Select(c => c.Session.DeviceId.Id + "|" + uuid));
                    lock (inPipes) foreach (var k in inPipes.Keys.Where(k => k.EndsWith("|" + uuid) && !live.Contains(k)).ToList()) { inPipes[k].Pipe.Close(); inPipes.Remove(k); }
                };
                sp.StartAdvertising(new GattServiceProviderAdvertisingParameters { IsConnectable = true, IsDiscoverable = true });
                services[u] = new Served { Provider = sp, TxChar = tx, RxChar = rx };
            }
        }

        static readonly byte[] Knock = { 0, 0, 0, 0, 1, 0 };    // piece number 0, then the frame 00: opens a pipe

        void OnWrite(string uuid, string device, GattLocalCharacteristic tx, byte[] data)
        {
            var key = device + "|" + uuid;
            Incoming inc; bool created = false;
            // The knock opens a new pipe: whatever was left from an earlier connection by the same machine is dropped,
            // so its leftovers can't swallow the new connection's first frames.
            bool knock = C.Eq(data, Knock);
            lock (inPipes)
            {
                if (knock && inPipes.TryGetValue(key, out var old)) { old.Pipe.Close(); inPipes.Remove(key); }
                if (!inPipes.TryGetValue(key, out inc) || inc.Pipe.Closed)
                {
                    var seq = new PieceSeq(knock ? 1 : (int?)null);
                    var pipe = new QueuePipe("bluetooth", frame =>
                    {
                        var client = tx.SubscribedClients.FirstOrDefault(c => c.Session.DeviceId.Id == device);
                        if (client == null) throw new PipeClosed("not subscribed");
                        var all = Pipe.Frame(frame);
                        for (int i = 0; i < all.Length;)
                        {
                            int step = Math.Max(20, Math.Min(500, client.Session.MaxPduSize - 3)) - 1;   // one byte is its number
                            var t0 = DateTime.UtcNow; int len = Math.Min(step, all.Length - i);
                            var r = Wait(tx.NotifyValueAsync(seq.Tag(C.Sub(all, i, len)).AsBuffer(), client));
                            e.Trace("ble notify", $"{len} B {r.Status} in {(DateTime.UtcNow - t0).TotalMilliseconds:0.0} ms");
                            if (r.Status != GattCommunicationStatus.Success) throw new PipeClosed("bluetooth send failed: " + r.Status);
                            i += step;
                        }
                    });
                    inPipes[key] = inc = new Incoming { Pipe = pipe, Knocked = knock, Seq = seq };
                    created = true;
                    var cl = tx.SubscribedClients.FirstOrDefault(c => c.Session.DeviceId.Id == device);
                    Log($"connected as peripheral to {Short(device)}, piece size {(cl == null ? 0 : cl.Session.MaxPduSize - 3)} bytes, fast mode (notifications)" + (knock ? "" : ", no knock first"));
                }
            }
            if (created)
            {
                var w = waiter; var p = inc.Pipe;
                if (w != null && w.Item1 == uuid) { if (w.Item3(p)) w.Item2.Set(); }      // we are the joiner and the inviter connected to us
                else T.Spawn(() => e.HandlePipe(p, false));
            }
            if (knock) return;
            e.Trace("ble piece in", $"{data.Length} B written to us");
            try
            {
                foreach (var f in inc.De.Push(inc.Seq.Strip(data)))
                {
                    if (!inc.Knocked) { inc.Knocked = true; if (f.Length == 1 && f[0] == 0) continue; }
                    inc.Pipe.Feed(f);
                }
            }
            catch (Exception ex) { Log("closing the link: " + ex.Message); inc.Pipe.Close(); }
        }

        // ---- central -------------------------------------------------------------------------------------
        void SyncScan(List<string> want)
        {
            var set = new HashSet<string>(want);
            if (set.SetEquals(scanning) && (watcher != null || set.Count == 0)) return;
            if (watcher != null) { try { watcher.Stop(); } catch { } watcher = null; }
            scanning = set;
            if (set.Count == 0) return;
            watcher = new BluetoothLEAdvertisementWatcher { ScanningMode = BluetoothLEScanningMode.Active };
            watcher.Received += (w, a) =>
            {
                var ads = a.Advertisement.ServiceUuids.Select(g => g.ToString().ToLowerInvariant()).ToList();
                if (e.HoldOpen != null)                     // 0.4.21: machines with their pairing screen open
                    foreach (var u in ads) { var got = Hold.ParsePresence(u); if (got != null) e.HoldSeen(got.Item1, got.Item2, rssi: a.RawSignalStrengthInDBm); }
                var hit = ads.FirstOrDefault(u => scanning.Contains(u));
                if (hit == null) return;
                lock (connecting) { if (connecting.Contains(a.BluetoothAddress)) return; }
                var secret = e.GroupSecret();
                bool group = secret != null && hit == C.GroupBleUuid(secret);
                var dev = a.BluetoothAddress.ToString("X12");
                if (group && !e.BleMayDial(dev)) return;       // invitations are always dialed at once
                lock (connecting) { if (!connecting.Add(a.BluetoothAddress)) return; }
                T.Spawn(() =>
                {
                    var started = DateTime.UtcNow; Pipe made = null;
                    try { made = Connect(a.BluetoothAddress, hit); }
                    catch (Exception ex) { Log($"connect to {dev} failed: " + ex.Message); }
                    finally
                    {
                        lock (connecting) connecting.Remove(a.BluetoothAddress);
                        if (group) e.BleDialDone(dev, made, started);
                    }
                });
            };
            watcher.Start();
        }

        static readonly Dictionary<ulong, DateTime> redone = new Dictionary<ulong, DateTime>();

        /// Whether a slow link to this machine may be dropped for a fresh one now: at most once per 5 minutes.
        static bool MayRedo(ulong address)
        {
            lock (redone)
            {
                if (redone.TryGetValue(address, out var t) && (DateTime.UtcNow - t).TotalMinutes < 5) return false;
                redone[address] = DateTime.UtcNow;
                return true;
            }
        }

        static string Short(string id) => id.Length > 17 ? id.Substring(id.Length - 17) : id;

        /// Asks Windows 11 for its throughput-optimized connection settings and reports the connection interval.
        /// Both calls are newer than the Windows 10 API this app builds against, so they are found at run time;
        /// on Windows 10 they are simply missing. Returns the request, which must stay alive with the connection.
        object AskForSpeed(BluetoothLEDevice dev)
        {
            object req = null; string asked;
            try
            {
                var pt = typeof(BluetoothLEDevice).Assembly.GetType("Windows.Devices.Bluetooth.BluetoothLEPreferredConnectionParameters")
                         ?? Type.GetType("Windows.Devices.Bluetooth.BluetoothLEPreferredConnectionParameters, Windows, ContentType=WindowsRuntime");
                var fast = pt?.GetProperty("ThroughputOptimized")?.GetValue(null);
                var m = fast == null ? null : dev.GetType().GetMethod("RequestPreferredConnectionParameters");
                if (m == null) asked = "not available on this Windows (needs Windows 11)";
                else
                {
                    req = m.Invoke(dev, new[] { fast });
                    asked = "asked for, answer " + (req?.GetType().GetProperty("Status")?.GetValue(req) ?? "?");
                }
            }
            catch (Exception ex) { asked = "request failed: " + (ex.InnerException ?? ex).Message; }
            Log("throughput-optimized connection " + asked + "; " + Interval(dev));
            return req;
        }

        /// ", PHY send 2M / receive 1M" from GetConnectionPhy (Windows 11), or "" where it isn't reported.
        static string Phy(BluetoothLEDevice dev)
        {
            try
            {
                var p = dev.GetType().GetMethod("GetConnectionPhy")?.Invoke(dev, null);
                if (p == null) return "";
                string One(string side)
                {
                    var i = p.GetType().GetProperty(side)?.GetValue(p);
                    if (i == null) return "?";
                    bool Is(string n) => (bool?)i.GetType().GetProperty(n)?.GetValue(i) == true;
                    return Is("IsUncoded2MPhy") ? "2M" : Is("IsUncoded1MPhy") ? "1M" : Is("IsCodedPhy") ? "coded" : "?";
                }
                return $", PHY send {One("TransmitInfo")} / receive {One("ReceiveInfo")}";
            }
            catch { return ""; }
        }

        /// The link's connection interval in ms, or -1 where this Windows doesn't report it.
        static double IntervalMs(BluetoothLEDevice dev)
        {
            try
            {
                var p = dev.GetType().GetMethod("GetConnectionParameters")?.Invoke(dev, null);
                return p == null ? -1 : Convert.ToDouble(p.GetType().GetProperty("ConnectionInterval").GetValue(p)) * 1.25;
            }
            catch { return -1; }
        }

        static string Interval(BluetoothLEDevice dev)
        {
            try
            {
                var p = dev.GetType().GetMethod("GetConnectionParameters")?.Invoke(dev, null);
                if (p == null) return "connection interval not reported by this Windows";
                var iv = Convert.ToDouble(p.GetType().GetProperty("ConnectionInterval").GetValue(p)) * 1.25;
                var lat = p.GetType().GetProperty("ConnectionLatency")?.GetValue(p);
                return $"connection interval {iv:0.##} ms, latency {lat}{Phy(dev)}";
            }
            catch (Exception ex) { return "connection interval unknown: " + (ex.InnerException ?? ex).Message; }
        }

        Pipe Connect(ulong address, string uuid)
        {
            object speedReq = null;
            var dev = Wait(BluetoothLEDevice.FromBluetoothAddressAsync(address));
            if (dev == null) throw new Exception("device went away");
            GattDeviceService svc = null;
            GattSession session = null;
            QueuePipe made = null;
            TypedEventHandler<GattSession, object> onPdu = null;
            try
            {
                var sr = Wait(dev.GetGattServicesForUuidAsync(Guid.Parse(uuid), BluetoothCacheMode.Uncached));
                svc = sr.Status == GattCommunicationStatus.Success ? sr.Services.FirstOrDefault() : null;
                if (svc == null) throw new Exception("ClipBridge service not found on the device");
                var rx = Wait(svc.GetCharacteristicsForUuidAsync(Rx, BluetoothCacheMode.Uncached)).Characteristics.FirstOrDefault();
                var tx = Wait(svc.GetCharacteristicsForUuidAsync(Tx, BluetoothCacheMode.Uncached)).Characteristics.FirstOrDefault();
                if (rx == null || tx == null) throw new Exception("ClipBridge characteristics not found");
                // Windows agrees the piece size (MTU) with the other machine just after connecting, so it is read for
                // every frame, not once: at connect time it is still the 20-byte minimum.
                session = svc.Session;
                try { session.MaintainConnection = true; } catch { }
                // 0.4.13: unhooked and released in finally. Before, every old session kept MaintainConnection on and its
                // handler attached: BIG-PC logged each piece-size change about 20 times, once per leftover session.
                onPdu = (gs, a) => { if (made == null || !made.Closed) Log($"piece size now {gs.MaxPduSize - 3} bytes (as central)"); };
                session.MaxPduSizeChanged += onPdu;
                // Writes without response and notifications when the other side offers them (every 0.4.3 or later).
                bool fast = rx.CharacteristicProperties.HasFlag(GattCharacteristicProperties.WriteWithoutResponse);
                bool notify = tx.CharacteristicProperties.HasFlag(GattCharacteristicProperties.Notify);
                var opt = fast ? GattWriteOption.WriteWithoutResponse : GattWriteOption.WriteWithResponse;
                speedReq = AskForSpeed(dev);
                Log($"connected as central to {address:X12}, piece size {session.MaxPduSize - 3} bytes, "
                    + (fast ? "fast mode (writes without response" : "slow mode (acknowledged writes")
                    + (notify ? ", notifications)" : ", indications: older ClipBridge)"));
                QueuePipe pipe = null;
                var seq = new PieceSeq(0);
                int sentPieces = 0;
                var lastBusy = DateTime.UtcNow;      // last time a full piece went either way: the link is in use
                pipe = new QueuePipe("bluetooth", frame =>
                {
                    var all = Pipe.Frame(frame);
                    for (int i = 0; i < all.Length;)
                    {
                        int step = Math.Max(20, Math.Min(500, session.MaxPduSize - 3)) - 1;     // one byte is its number
                        var t0 = DateTime.UtcNow; int len = Math.Min(step, all.Length - i);
                        // Every 8th piece asks for a reply. Windows reports a write without response as done as soon as
                        // it is queued (0.4.3 queued 262 KB in a second, which took the Mac 14 s to receive); writes are
                        // handled in order, so the reply means the other side has taken everything before it.
                        var o = ++sentPieces % Barrier == 0 ? GattWriteOption.WriteWithResponse : opt;
                        if (len >= 200) lastBusy = DateTime.UtcNow;
                        var r = Wait(rx.WriteValueWithResultAsync(seq.Tag(C.Sub(all, i, len)).AsBuffer(), o));
                        if (o == GattWriteOption.WriteWithResponse && fast)
                            e.Trace("ble barrier", $"reply after {(DateTime.UtcNow - t0).TotalMilliseconds:0.0} ms ({sentPieces} pieces sent)");
                        e.Trace("ble write", $"{len} B {r.Status} in {(DateTime.UtcNow - t0).TotalMilliseconds:0.0} ms (piece size now {session.MaxPduSize - 3})");
                        i += step;
                        if (r.Status != GattCommunicationStatus.Success) throw new PipeClosed("bluetooth write failed: " + r.Status);
                    }
                });
                // The asked-for 15 ms interval is granted on a fresh link (at once, or within a second of asking again),
                // but a link that came up at 60 ms stayed there for its whole life however often it was asked (0.4.7
                // tests: 4 times slower). Once a second: while a trace runs, log the interval; ask again when a trace
                // starts, and while the interval is above 20 ms at 1, 5 and 35 s; still slow after that, reconnect for a
                // fresh link, once the link is idle and at most once per 5 minutes for this machine.
                T.Spawn(() =>
                {
                    var started = DateTime.UtcNow; var lastAsk = started; bool wasTracing = false; int slowAsks = 0;
                    double[] askAt = { 1, 5, 35 };
                    while (!pipe.Closed)
                    {
                        Thread.Sleep(1000);
                        try
                        {
                            var now = DateTime.UtcNow;
                            bool tr = e.Tracing; double iv = IntervalMs(dev);
                            if (tr) e.Trace("ble link", Interval(dev));
                            bool slow = iv > 20;
                            if ((tr && !wasTracing) || (slow && slowAsks < askAt.Length && (now - started).TotalSeconds >= askAt[slowAsks]))
                            {
                                if (!(tr && !wasTracing)) slowAsks++;
                                var old = speedReq;
                                speedReq = AskForSpeed(dev);
                                try { (old as IDisposable)?.Dispose(); } catch { }
                                lastAsk = now;
                            }
                            else if (slow && slowAsks >= askAt.Length && !tr && (now - lastAsk).TotalSeconds > 10
                                     && (now - lastBusy).TotalSeconds > 10 && MayRedo(address))
                            {
                                Log($"connection interval still {iv:0.##} ms after asking {slowAsks} times: reconnecting for a fresh, faster link");
                                pipe.Close();
                            }
                            wasTracing = tr;
                        }
                        catch { }
                    }
                });
                var de = new Deframer();
                tx.ValueChanged += (c, a) =>
                {
                    if (a.CharacteristicValue.Length >= 200) lastBusy = DateTime.UtcNow;
                    e.Trace("ble piece in", $"{a.CharacteristicValue.Length} B notified to us");
                    try { foreach (var f in de.Push(seq.Strip(a.CharacteristicValue.ToArray()))) pipe.Feed(f); }
                    catch (Exception ex) { Log("closing the link: " + ex.Message); pipe.Close(); }
                };
                dev.ConnectionStatusChanged += (d, a) =>
                {
                    if (d.ConnectionStatus != BluetoothConnectionStatus.Disconnected) return;
                    if (!pipe.Closed) Log($"link to {address:X12} dropped by Windows");
                    pipe.Close();
                };
                var st = Wait(tx.WriteClientCharacteristicConfigurationDescriptorAsync(notify
                    ? GattClientCharacteristicConfigurationDescriptorValue.Notify : GattClientCharacteristicConfigurationDescriptorValue.Indicate));
                if (st != GattCommunicationStatus.Success) throw new Exception("cannot subscribe: " + st);
                made = pipe;
                pipe.Send(new byte[] { 0x00 });      // knock: opens the pipe on the peripheral
                var w = waiter;
                if (w != null && w.Item1 == uuid)
                {
                    if (w.Item3(new OwningPipe(pipe, svc, dev, tx, rx))) { w.Item2.Set(); svc = null; dev = null; }      // we are the joiner; the pipe now owns the connection
                    return pipe;
                }
                // Connecting to our own open invitation means the joiner is advertising: it speaks first.
                e.HandlePipe(pipe, uuid != MyInviteUuid());
                GC.KeepAlive(tx); GC.KeepAlive(rx); GC.KeepAlive(session);    // see Served: their events must outlive the session
                Log($"session with {address:X12} over, disconnecting; {Interval(dev)}");
                return pipe;
            }
            finally
            {
                try { (speedReq as IDisposable)?.Dispose(); } catch { }
                if (session != null && svc != null)           // svc is null when the joiner's pipe took over the connection
                {
                    try { if (onPdu != null) session.MaxPduSizeChanged -= onPdu; } catch { }
                    try { session.MaintainConnection = false; } catch { }
                    try { session.Dispose(); } catch { }
                }
                try { svc?.Dispose(); } catch { } try { dev?.Dispose(); } catch { }
            }
        }

        /// Keeps the Bluetooth connection alive for as long as the joiner's pipe is in use.
        sealed class OwningPipe : Pipe
        {
            readonly QueuePipe p; readonly IDisposable a, b;
            internal readonly object[] Keep;      // Bluetooth objects whose events this connection needs (see Served)
            public OwningPipe(QueuePipe p, IDisposable a, IDisposable b, params object[] keep) { this.p = p; this.a = a; this.b = b; Keep = keep; }
            public override string Kind => p.Kind;
            public override void Send(byte[] x) => p.Send(x);
            public override byte[] Recv(double timeout) => p.Recv(timeout);
            public override void Close() { p.Close(); try { a.Dispose(); } catch { } try { b.Dispose(); } catch { } }
        }

        public Pipe FindInvite(byte[] ikey, double timeout) => FindHold(C.InviteBleUuid(ikey), timeout);

        /// Joins on this service id (an invitation's, or a pair's when pairing by holding keys).
        public Pipe FindHold(string uuid, double timeout)
        {
            if (!ok) return null;
            var ev = new ManualResetEventSlim(); Pipe got = null; var l = new object();
            waiter = Tuple.Create(uuid, ev, new Func<Pipe, bool>(p => { lock (l) { if (got == null) { got = p; return true; } return false; } }));
            Sync();
            ev.Wait(TimeSpan.FromSeconds(timeout));
            waiter = null;
            T.Spawn(Sync);
            lock (l) return got;
        }
    }
}
