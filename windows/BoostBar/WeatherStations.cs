using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;

namespace BoostBar
{
    // Personal weather stations on the local network (a port of the Mac's WeatherStations.swift). A station's
    // readings replace the forecast provider's for "now"; the provider still supplies the forecast, the alerts and
    // the radar.

    enum StationKind { None = 0, Tempest, Ecowitt, Davis }

    static class StationKinds
    {
        public static readonly StationKind[] All = { StationKind.None, StationKind.Tempest, StationKind.Ecowitt, StationKind.Davis };
        public static string Title(StationKind k)
        {
            switch (k)
            {
                case StationKind.Tempest: return "Tempest (found automatically)";
                case StationKind.Ecowitt: return "Ecowitt (also Ambient Weather, Froggit)";
                case StationKind.Davis: return "Davis WeatherLink Live";
                default: return "None";
            }
        }
        public static bool NeedsHost(StationKind k) => k == StationKind.Ecowitt || k == StationKind.Davis;
        public static Station Make(StationKind k, string host)
        {
            switch (k)
            {
                case StationKind.Tempest: return new TempestStation();
                case StationKind.Ecowitt: return new EcowittStation(host);
                case StationKind.Davis: return new DavisStation(host);
                default: return null;
            }
        }
    }

    abstract class Station
    {
        public abstract string Name { get; }
        public abstract StationCaps Capabilities { get; }
        /// The latest readings (SI units); fields the station hasn't reported yet are null.
        public abstract WeatherNow Reading { get; }
        public virtual List<LightningStrike> Strikes => new List<LightningStrike>();
        /// When the station was last heard from.
        public abstract DateTime? LastHeard { get; }
        /// One line for Settings ("Listening on UDP 50222 — last reading 4 s ago").
        public abstract string Status { get; }
        /// Called on the UI thread whenever a reading arrives.
        public Action OnUpdate;
        public abstract void Start();
        public abstract void Stop();

        protected static string Ago(DateTime? d)
        {
            if (!d.HasValue) return "nothing heard yet";
            var s = (int)(DateTime.UtcNow - d.Value).TotalSeconds;
            return s < 90 ? "last reading " + Math.Max(0, s) + " s ago" : "last reading " + s / 60 + " min ago";
        }
    }

    // ---------------------------------------------------------------- Tempest: JSON broadcasts on UDP port 50222

    /// The Tempest hub's packets, folded into a running state. Separate from the socket so it can be tested.
    class TempestState
    {
        public WeatherNow Reading = new WeatherNow();
        public List<LightningStrike> Strikes = new List<LightningStrike>();
        public DateTime? LastHeard;
        public string Serial;
        DateTime? rainDay;

        static DateTime Unix(double t) => new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(t);

        /// Returns true when the packet changed something worth redrawing for.
        public bool Apply(string json, DateTime now)
        {
            var j = J.Parse(json);
            var type = j["type"].Str;
            if (type == null) return false;
            switch (type)
            {
                case "obs_st":
                {
                    // [time, lull, avg, gust, direction, sample interval, pressure mb, air °C, humidity %, lux, UV, solar,
                    //  rain mm in the last interval, precipitation type, strike distance km, strike count, battery V, interval min]
                    var ob = j["obs"][0];
                    if (ob.Count < 13) return false;
                    var t = ob[0].Num.HasValue ? Unix(ob[0].Num.Value) : now;
                    Reading.WindMS = ob[2].Num ?? Reading.WindMS;
                    Reading.GustMS = ob[3].Num;
                    Reading.WindDir = ob[4].Num ?? Reading.WindDir;
                    Reading.PressureHPa = ob[6].Num;
                    Reading.TempC = ob[7].Num;
                    Reading.Humidity = ob[8].Num;
                    if (Reading.TempC.HasValue) Reading.FeelsC = WMath.FeelsLike(Reading.TempC.Value, Reading.Humidity, Reading.WindMS);
                    var minutes = Math.Max(1, ob[17].Num ?? 1);
                    if (ob[12].Num.HasValue)
                    {
                        var mm = ob[12].Num.Value;
                        Reading.RainRateMMH = mm / minutes * 60;
                        var day = t.ToLocalTime().Date;
                        if (day != rainDay) { rainDay = day; Reading.RainTodayMM = 0; }       // a new day (or the first packet): start counting
                        Reading.RainTodayMM = (Reading.RainTodayMM ?? 0) + mm;
                    }
                    Reading.ObservedAt = t;
                    Serial = j["serial_number"].Str;
                    LastHeard = now;
                    return true;
                }
                case "rapid_wind":
                {
                    // [time, speed m/s, direction]
                    var ob = j["ob"];
                    if (!ob[1].Num.HasValue) return false;
                    var v = ob[1].Num.Value;
                    Reading.WindMS = v;
                    Reading.WindDir = ob[2].Num ?? Reading.WindDir;
                    Reading.GustMS = Math.Max(Reading.GustMS ?? 0, v);
                    LastHeard = now;
                    return true;
                }
                case "evt_strike":
                {
                    // [time, distance km, energy]
                    var e = j["evt"];
                    if (!e[1].Num.HasValue) return false;
                    Strikes.Add(new LightningStrike { Time = e[0].Num.HasValue ? Unix(e[0].Num.Value) : now, Km = e[1].Num.Value });
                    Strikes.RemoveAll(k => (now - k.Time).TotalSeconds > 3600);
                    LastHeard = now;
                    return true;
                }
                case "evt_precip":
                    if ((Reading.RainRateMMH ?? 0) <= 0) Reading.RainRateMMH = 0.1;       // rain has begun; the amount comes with the next observation
                    LastHeard = now;
                    return true;
                case "hub_status":
                case "device_status":
                    LastHeard = now;
                    return false;
                default:
                    return false;
            }
        }
    }

    class TempestStation : Station
    {
        public const int Port = 50222;
        readonly TempestState state = new TempestState();
        UdpClient udp;
        SynchronizationContext ui;
        bool listening;

        public override string Name => "Tempest";
        public override StationCaps Capabilities => StationCaps.Temperature | StationCaps.Wind | StationCaps.Rain | StationCaps.Lightning | StationCaps.Pressure;
        public override WeatherNow Reading => state.Reading;
        public override List<LightningStrike> Strikes => state.Strikes;
        public override DateTime? LastHeard => state.LastHeard;
        public override string Status
        {
            get
            {
                if (!listening) return "Couldn't open UDP port " + Port + " on this PC.";
                if (!state.LastHeard.HasValue)
                    return "Listening on UDP port " + Port + " — nothing heard yet. The hub must be on this network, and Windows Firewall must let BoostBar receive (answer Allow when it asks, on Private networks).";
                return "Tempest " + (state.Serial ?? "station") + " — " + Ago(state.LastHeard) + ".";
            }
        }

        public override void Start()
        {
            Stop();
            ui = SynchronizationContext.Current;
            try
            {
                // shares the port, so the Tempest app's own listener (or another tool) can run alongside
                var u = new UdpClient(AddressFamily.InterNetwork);
                u.ExclusiveAddressUse = false;
                u.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                u.Client.Bind(new IPEndPoint(IPAddress.Any, Port));
                udp = u;
                listening = true;
                Receive(u);
            }
            catch { listening = false; udp = null; }
        }

        void Receive(UdpClient u)
        {
            try
            {
                u.BeginReceive(ar =>
                {
                    string text = null;
                    try { IPEndPoint from = null; text = System.Text.Encoding.UTF8.GetString(u.EndReceive(ar, ref from)); }
                    catch (ObjectDisposedException) { return; }
                    catch { }
                    if (!ReferenceEquals(u, udp)) return;
                    if (text != null)
                    {
                        void Handle() { if (ReferenceEquals(u, udp) && state.Apply(text, DateTime.UtcNow)) OnUpdate?.Invoke(); }
                        if (ui != null) ui.Post(_ => Handle(), null); else Handle();
                    }
                    Receive(u);
                }, null);
            }
            catch { }
        }

        public override void Stop()
        {
            var u = udp; udp = null; listening = false;
            try { u?.Close(); } catch { }
        }
    }

    // ---------------------------------------------------------------- stations polled over HTTP on the local network

    abstract class PolledStation : Station
    {
        protected readonly string Host;
        readonly int intervalSeconds;
        DateTime? lastHeard;
        string lastError;
        System.Windows.Forms.Timer timer;
        bool polling;

        protected PolledStation(string raw, int intervalSeconds)
        {
            var h = (raw ?? "").Trim();
            foreach (var p in new[] { "http://", "https://" }) if (h.StartsWith(p, StringComparison.OrdinalIgnoreCase)) h = h.Substring(p.Length);
            Host = h.TrimEnd('/');
            this.intervalSeconds = intervalSeconds;
        }

        public override DateTime? LastHeard => lastHeard;
        protected abstract string Url { get; }
        /// Subclasses fold the reply into their reading; false = not the reply expected.
        protected abstract bool Ingest(J o, DateTime now);

        public override void Start()
        {
            Stop();
            if (Host == "") { lastError = "Enter the station's address."; return; }
            timer = new System.Windows.Forms.Timer { Interval = intervalSeconds * 1000 };
            timer.Tick += (s, e) => Poll();
            timer.Start();
            Poll();
        }

        public override void Stop() { timer?.Stop(); timer?.Dispose(); timer = null; }

        async void Poll()
        {
            if (polling) return;
            if (!Uri.IsWellFormedUriString(Url, UriKind.Absolute)) { lastError = "“" + Host + "” isn't an address BoostBar can use."; return; }
            polling = true;
            try
            {
                var o = await WeatherHttp.Get(Url);
                var now = DateTime.UtcNow;
                if (Ingest(o, now)) { lastHeard = now; lastError = null; OnUpdate?.Invoke(); }
                else lastError = Host + " answered, but not like this kind of station.";
            }
            catch (Exception e) { lastError = e.Message; }
            finally { polling = false; }
        }

        protected string StatusLine(string what)
        {
            if (Host == "") return "Enter the station's address on your network (for example 192.168.1.50).";
            if (lastError != null && (!lastHeard.HasValue || (DateTime.UtcNow - lastHeard.Value).TotalSeconds > intervalSeconds * 3)) return what + " at " + Host + ": " + lastError;
            return what + " at " + Host + " — " + Ago(lastHeard) + ".";
        }
    }

    /// Ecowitt gateways and consoles: GET /get_livedata_info. Values come as text in whatever units the gateway is set to.
    class EcowittState
    {
        public WeatherNow Reading = new WeatherNow();
        public List<LightningStrike> Strikes = new List<LightningStrike>();
        public bool HasLightning;
        string lastStrikeKey;

        /// "17.7", "79%", "1.6 m/s", "0.0 mm/Hr", "29.92 inHg" → the number and whatever follows it.
        public static (double Value, string Unit)? SplitMeasure(string s)
        {
            var t = (s ?? "").Trim();
            var end = 0;
            for (var i = 0; i < t.Length; i++)
            {
                var ch = t[i];
                if (char.IsDigit(ch) || ch == '.' || (ch == '-' && i == 0)) end = i + 1; else break;
            }
            if (end == 0 || !double.TryParse(t.Substring(0, end), NumberStyles.Float, CultureInfo.InvariantCulture, out var v)) return null;
            return (v, t.Substring(end).Trim().ToLowerInvariant());
        }

        public static double TempC(double v, string unit) => unit.Contains("f") ? WMath.FToC(v) : v;
        public static double SpeedMS(double v, string unit)
        {
            if (unit.Contains("mph")) return v / WMath.MphPerMS;
            if (unit.Contains("km")) return v / WMath.KmhPerMS;
            if (unit.Contains("kn")) return v * 0.514444;
            if (unit.Contains("ft")) return v * 0.3048;
            return v;
        }
        public static double Mm(double v, string unit) => unit.StartsWith("in") ? v * WMath.MmPerInch : v;
        public static double HPa(double v, string unit) => unit.Contains("inhg") ? v * WMath.HPaPerInHg : unit.Contains("mmhg") ? v * 1.3332239 : v;
        public static double Km(double v, string unit) => unit.Contains("mi") ? v / WMath.MiPerKm : v;

        static readonly string[] StampFormats = { "MM/dd/yyyy HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "dd/MM/yyyy HH:mm:ss" };
        public static DateTime? Stamp(string s)
        {
            foreach (var f in StampFormats)
                if (DateTime.TryParseExact(s, f, CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var d)) return d.ToUniversalTime();
            return null;
        }

        static string Text(J v) => v.Str ?? (v.Num.HasValue ? v.Num.Value.ToString(CultureInfo.InvariantCulture) : null);

        static (double Value, string Unit)? Item(J[] list, string id)
        {
            foreach (var e in list)
            {
                if (!string.Equals(e["id"].Str ?? "", id, StringComparison.OrdinalIgnoreCase)) continue;
                var m = SplitMeasure(Text(e["val"]));
                if (!m.HasValue) return null;
                return m.Value.Unit == "" && e["unit"].Str != null ? (m.Value.Value, e["unit"].Str.ToLowerInvariant()) : m;
            }
            return null;
        }

        public bool Apply(J j, DateTime now)
        {
            var common = j["common_list"].Arr;
            if (common.Length == 0 && !j["rain"].Exists && !j["piezoRain"].Exists && !j["wh25"].Exists) return false;
            var t = Item(common, "0x02"); if (t.HasValue) Reading.TempC = TempC(t.Value.Value, t.Value.Unit);
            var h = Item(common, "0x07"); if (h.HasValue) Reading.Humidity = h.Value.Value;
            var d = Item(common, "0x0A"); if (d.HasValue) Reading.WindDir = d.Value.Value;
            var w = Item(common, "0x0B"); if (w.HasValue) Reading.WindMS = SpeedMS(w.Value.Value, w.Value.Unit);
            var g = Item(common, "0x0C"); if (g.HasValue) Reading.GustMS = SpeedMS(g.Value.Value, g.Value.Unit);
            // a tipping-bucket gauge reports under "rain", the newer haptic one under "piezoRain"
            foreach (var key in new[] { "rain", "piezoRain" })
            {
                var list = j[key].Arr;
                var r = Item(list, "0x0E"); if (r.HasValue) Reading.RainRateMMH = Mm(r.Value.Value, r.Value.Unit);
                var day = Item(list, "0x10"); if (day.HasValue) Reading.RainTodayMM = Mm(day.Value.Value, day.Value.Unit);
            }
            var rel = SplitMeasure(j["wh25"][0]["rel"].Str) ?? SplitMeasure(j["wh25"][0]["abs"].Str);
            if (rel.HasValue) Reading.PressureHPa = HPa(rel.Value.Value, rel.Value.Unit);
            if (Reading.TempC.HasValue) Reading.FeelsC = WMath.FeelsLike(Reading.TempC.Value, Reading.Humidity, Reading.WindMS);
            Reading.ObservedAt = now;

            // lightning (the optional WH57 sensor): a strike is a change in what the gateway last reported
            var l = j["lightning"][0];
            var dist = l["distance"].Str;
            if (dist != null)
            {
                HasLightning = true;
                var when = l["timestamp"].Str ?? l["date"].Str ?? "";
                var key = dist + "|" + when + "|" + (l["count"].Str ?? "");
                var m = SplitMeasure(dist);
                if (m.HasValue)
                {
                    var parsed = Stamp(when);
                    if (key != lastStrikeKey && (lastStrikeKey != null || parsed.HasValue))
                        Strikes.Add(new LightningStrike { Time = parsed ?? now, Km = Km(m.Value.Value, m.Value.Unit) });
                }
                lastStrikeKey = key;
                Strikes.RemoveAll(k => (now - k.Time).TotalSeconds > 3600);
            }
            return true;
        }
    }

    class EcowittStation : PolledStation
    {
        readonly EcowittState state = new EcowittState();
        public EcowittStation(string host) : base(host, 30) { }
        public override string Name => "Ecowitt";
        public override StationCaps Capabilities =>
            StationCaps.Temperature | StationCaps.Wind | StationCaps.Rain | StationCaps.Pressure | (state.HasLightning ? StationCaps.Lightning : StationCaps.None);
        public override WeatherNow Reading => state.Reading;
        public override List<LightningStrike> Strikes => state.Strikes;
        public override string Status => StatusLine("Ecowitt");
        protected override string Url => "http://" + Host + "/get_livedata_info?";
        protected override bool Ingest(J o, DateTime now) => state.Apply(o, now);
    }

    /// Davis WeatherLink Live: GET /v1/current_conditions (US units: °F, mph, inHg, rain in bucket counts).
    static class DavisParser
    {
        public static WeatherNow Parse(J o, DateTime now)
        {
            var conditions = o["data"]["conditions"].Arr;
            if (conditions.Length == 0) return null;
            var n = new WeatherNow();
            var found = false;
            foreach (var c in conditions)
            {
                switch (c["data_structure_type"].Int ?? 0)
                {
                    case 1:     // the outdoor sensor suite
                        if (n.TempC.HasValue) continue;
                        var f = c["temp"].Num;
                        if (f.HasValue) { n.TempC = WMath.FToC(f.Value); found = true; }
                        n.Humidity = c["hum"].Num;
                        n.WindMS = (c["wind_speed_last"].Num ?? c["wind_speed_avg_last_1_min"].Num) / WMath.MphPerMS;
                        n.GustMS = c["wind_speed_hi_last_10_min"].Num / WMath.MphPerMS;
                        n.WindDir = c["wind_dir_last"].Num;
                        var hi = c["thsw_index"].Num ?? c["heat_index"].Num;
                        if (hi.HasValue && f.HasValue && f.Value >= 80) n.FeelsC = WMath.FToC(hi.Value);
                        else if (c["wind_chill"].Num.HasValue) n.FeelsC = WMath.FToC(c["wind_chill"].Num.Value);
                        // rain comes in bucket tips: the size of a tip depends on the collector fitted
                        double tip;
                        switch (c["rain_size"].Int ?? 1)
                        {
                            case 2: tip = 0.2; break;
                            case 3: tip = 0.1; break;
                            case 4: tip = 0.001 * WMath.MmPerInch; break;
                            default: tip = 0.01 * WMath.MmPerInch; break;
                        }
                        n.RainRateMMH = c["rain_rate_last"].Num * tip;
                        n.RainTodayMM = c["rainfall_daily"].Num * tip;
                        break;
                    case 3:     // the barometer
                        var p = c["bar_sea_level"].Num;
                        if (p.HasValue) { n.PressureHPa = p.Value * WMath.HPaPerInHg; found = true; }
                        break;
                }
            }
            if (!found) return null;
            n.ObservedAt = now;
            return n;
        }
    }

    class DavisStation : PolledStation
    {
        WeatherNow reading = new WeatherNow();
        public DavisStation(string host) : base(host, 10) { }
        public override string Name => "Davis WeatherLink Live";
        public override StationCaps Capabilities => StationCaps.Temperature | StationCaps.Wind | StationCaps.Rain | StationCaps.Pressure;
        public override WeatherNow Reading => reading;
        public override string Status => StatusLine("WeatherLink Live");
        protected override string Url => "http://" + Host + "/v1/current_conditions";
        protected override bool Ingest(J o, DateTime now)
        {
            var n = DavisParser.Parse(o, now);
            if (n == null) return false;
            reading = n;
            return true;
        }
    }
}
