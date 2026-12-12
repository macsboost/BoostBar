using System;
using System.Collections.Generic;
using System.Device.Location;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Linq;
using Timer = System.Windows.Forms.Timer;

namespace BoostBar
{
    /// Where the weather is for: this PC's location (from Windows' location service, kept to about a kilometre), or a
    /// place typed into Settings (a ZIP code, a town, or "latitude, longitude").
    class WeatherLocation
    {
        GeoCoordinateWatcher watcher;
        bool watching, unavailable;
        DateTime lastRequest = DateTime.MinValue;
        string looking;
        public string Problem { get; private set; }
        public Action OnChange;

        public string Status
        {
            get
            {
                if (Problem != null) return Problem;
                var c = Prefs.WeatherCoordinate;
                if (Prefs.WeatherStationPlace && !Prefs.WeatherResolved.StartsWith("tempest:")) return "Waiting for your station's location from Tempest…";
                if (!c.HasValue) return Prefs.WeatherManual ? (looking != null ? "Looking up “" + looking + "”…" : "Type a ZIP code, a town, or latitude, longitude.") : "Finding this PC's location…";
                var place = Prefs.WeatherPlace;
                return (place == "" ? "" : place + ", ") + c.Value.Lat.ToString("0.00", CultureInfo.InvariantCulture) + ", " + c.Value.Lon.ToString("0.00", CultureInfo.InvariantCulture);
            }
        }

        public void Refresh()
        {
            if (Prefs.WeatherStationPlace) { StopWatching(); Problem = null; }      // the place comes from Tempest (UseStation)
            else if (Prefs.WeatherManual) { StopWatching(); ResolveManual(); }
            else Locate();
        }

        /// "My Tempest station": the station's own location and name, from Tempest's online service.
        public void UseStation((double Lat, double Lon) c, string name, string id)
        {
            if (!Prefs.WeatherStationPlace) return;
            var key = "tempest:" + id;
            var old = Prefs.WeatherCoordinate;
            if (Prefs.WeatherResolved == key && old.HasValue && Math.Abs(old.Value.Lat - c.Lat) < 0.011 && Math.Abs(old.Value.Lon - c.Lon) < 0.011
                && (Prefs.WeatherPlace == name || string.IsNullOrEmpty(name))) return;
            Store(c, name ?? "", key);
        }

        async void ResolveManual()
        {
            var text = Prefs.WeatherPlaceText.Trim();
            if (text == "") { Problem = null; return; }
            if (text == Prefs.WeatherResolved && Prefs.WeatherCoordinate.HasValue) { Problem = null; return; }
            var typed = WeatherGeocoder.ParseCoordinate(text);
            if (typed.HasValue) { Store(typed.Value, "", text); return; }
            if (looking == text) return;
            looking = text; Problem = null;
            try
            {
                var hit = await WeatherGeocoder.Find(text);
                if (Prefs.WeatherPlaceText.Trim() != text || !Prefs.WeatherManual) return;        // the box was edited while this was out
                if (hit.HasValue) Store((hit.Value.Lat, hit.Value.Lon), hit.Value.Place, text);
                else { Problem = "Couldn't find “" + text + "”. Try a ZIP code, “Town, State”, or latitude, longitude."; OnChange?.Invoke(); }
            }
            catch (Exception e)
            {
                if (Prefs.WeatherPlaceText.Trim() == text) { Problem = "Couldn't look up “" + text + "” (" + e.Message + "). Latitude, longitude needs no lookup."; OnChange?.Invoke(); }
            }
            finally { if (looking == text) looking = null; }
        }

        void Locate()
        {
            if (unavailable) { Problem = "This PC has no location service. Choose “A place I type in” instead."; return; }
            if (watching || (DateTime.UtcNow - lastRequest).TotalSeconds < 60) return;
            lastRequest = DateTime.UtcNow;
            try
            {
                if (watcher == null)
                {
                    watcher = new GeoCoordinateWatcher(GeoPositionAccuracy.Default) { MovementThreshold = 500 };
                    watcher.PositionChanged += (s, e) => Found(e.Position?.Location);
                    watcher.StatusChanged += (s, e) => StatusChanged(e.Status);
                }
                watching = true;
                watcher.Start();
                StatusChanged(watcher.Status);
            }
            catch { unavailable = true; watching = false; Problem = "This PC has no location service. Choose “A place I type in” instead."; }
        }

        void StopWatching()
        {
            if (!watching) return;
            watching = false;
            try { watcher?.Stop(); } catch { }
        }

        void StatusChanged(GeoPositionStatus status)
        {
            if (!Prefs.WeatherUsesPC || !watching) return;
            var before = Problem;
            if (status == GeoPositionStatus.Disabled || (watcher != null && watcher.Permission == GeoPositionPermission.Denied))
                Problem = "Location is off for this PC or for desktop apps (Windows Settings ▸ Privacy & security ▸ Location). Choose “A place I type in” instead.";
            else if (status == GeoPositionStatus.NoData && !Prefs.WeatherCoordinate.HasValue) Problem = "Windows can't tell where this PC is yet. Choose “A place I type in” instead.";
            else Problem = null;
            if (status == GeoPositionStatus.Disabled) StopWatching();
            if (before != Problem) OnChange?.Invoke();
        }

        void Found(GeoCoordinate l)
        {
            if (!Prefs.WeatherUsesPC || l == null || l.IsUnknown) return;
            StopWatching();                      // one fix is enough: no need to keep the PC's location sensor busy
            var old = Prefs.WeatherCoordinate;
            // the same spot to within a kilometre or so: keep what's stored (and its name), unless what's stored is the station's place
            if (!Prefs.WeatherResolved.StartsWith("tempest:") && old.HasValue && Math.Abs(old.Value.Lat - l.Latitude) < 0.011 && Math.Abs(old.Value.Lon - l.Longitude) < 0.011) { Problem = null; return; }
            Store((l.Latitude, l.Longitude), "", "");
        }

        void Store((double Lat, double Lon) c, string place, string resolvedFrom)
        {
            var old = Prefs.WeatherCoordinate;
            Prefs.SetWeatherPlace(c, place, resolvedFrom);
            Problem = null;
            if (!old.HasValue || Math.Abs(old.Value.Lat - c.Lat) > 0.005 || Math.Abs(old.Value.Lon - c.Lon) > 0.005 || place != "") OnChange?.Invoke();
        }
    }

    /// The weather gauge's engine: keeps a forecast, the alerts and (optionally) a local station's readings fresh,
    /// runs them through the priority ladder, and builds the hover panel. A port of the Mac's WeatherCenter.swift.
    class WeatherCenter
    {
        public readonly WeatherLocation Location = new WeatherLocation();
        public readonly WeatherRadar Radar = new WeatherRadar();
        readonly WeatherLadder ladder = new WeatherLadder();

        IWeatherProvider provider = new NwsProvider();
        string providerKey = "", stationKey = "";
        Station station;

        WeatherReport report;
        DateTime? reportAt;
        List<WeatherAlert> alerts = new List<WeatherAlert>();
        DateTime lastForecastTry = DateTime.MinValue, lastAlertTry = DateTime.MinValue, lastLocationTry = DateTime.MinValue;
        bool fetching;
        public string LastError { get; private set; }
        /// Pressure every ten minutes over the last three hours, for the trend.
        readonly List<(DateTime Time, double HPa)> pressureLog = new List<(DateTime, double)>();

        public bool Running { get; private set; }
        /// What the strip shows right now (refreshed by Tick).
        public WeatherTile Tile { get; private set; } = new WeatherTile();
        WeatherTile fullTile = new WeatherTile();

        /// Called when something Settings shows has changed (a fetch finished, the location moved, a station spoke up).
        public Action OnChange;
        /// Called (at most every few seconds) as a station's readings arrive, so Settings can show them live.
        public Action OnStationReading;
        /// Called while the hover panel is open, each time the radar loop steps.
        public Action OnHoverFrame;
        Timer hoverTimer;
        int radarStep;

        const double ForecastEvery = 600, RetryEvery = 120, AlertsEvery = 180, StationSilence = 180;

        public WeatherCenter()
        {
            Location.OnChange = LocationChanged;
            Radar.OnUpdate = () => OnHoverFrame?.Invoke();
        }

        public WFormat Format => new WFormat(Prefs.WeatherUnits);

        // ---------------- settings ----------------

        public void ApplySettings()
        {
            if (!Prefs.ShowWeather)
            {
                if (Running) { station?.Stop(); station = null; stationKey = ""; HoverEnded(); }
                Running = false;
                return;
            }
            var starting = !Running;
            Running = true;

            ladder.Settings = new LadderSettings
            {
                Units = Prefs.WeatherUnits, Disabled = Prefs.WeatherRungsOff, TemperatureOnly = Prefs.WeatherTempOnly,
                GustMS = Prefs.WeatherGust / WMath.MphPerMS, LightningKm = Prefs.WeatherLightning / WMath.MiPerKm, PopPercent = Prefs.WeatherPop,
            };

            var pk = Prefs.WeatherProvider + "|" + Prefs.WeatherOpenMeteoKey;
            if (pk != providerKey)
            {
                providerKey = pk;
                provider = Prefs.WeatherProvider == 1 ? (IWeatherProvider)new OpenMeteoProvider(Prefs.WeatherOpenMeteoKey) : new NwsProvider();
                report = null; reportAt = null; LastError = null;
                lastForecastTry = DateTime.MinValue;
            }

            // "My Tempest station" is always the Tempest, with its ID and token for when the hub isn't on this network
            var follow = Prefs.WeatherFollowStation;
            var kind = follow ? StationKind.Tempest : Prefs.WeatherStation;
            var tempestId = Prefs.WeatherTempestID.Trim();
            var tempestToken = follow ? Prefs.WeatherTempestToken : "";
            var sk = follow ? "follow|" + tempestId + "|" + tempestToken.GetHashCode() : (int)kind + "|" + (StationKinds.NeedsHost(kind) ? Prefs.WeatherStationHost : "");
            if (sk != stationKey)
            {
                stationKey = sk;
                station?.Stop();
                if (follow)
                {
                    var ts = new TempestStation(tempestId, tempestToken);
                    ts.OnPlace = (c, name) => Location.UseStation(c, name, tempestId);
                    station = ts;
                }
                else station = StationKinds.Make(kind, Prefs.WeatherStationHost);
                if (station != null)
                {
                    var first = true; var told = DateTime.MinValue;
                    station.OnUpdate = () =>
                    {
                        if (first) { first = false; OnChange?.Invoke(); }       // Settings shows "last reading …"
                        // …and the readings themselves, kept current (a Tempest speaks every three seconds; that's often enough)
                        if ((DateTime.UtcNow - told).TotalSeconds >= 3) { told = DateTime.UtcNow; OnStationReading?.Invoke(); }
                    };
                    station.Start();
                }
            }

            Location.Refresh();
            if (starting) lastLocationTry = DateTime.UtcNow;
            Tick();
        }

        void LocationChanged()
        {
            report = null; reportAt = null; alerts = new List<WeatherAlert>(); LastError = null;
            lastForecastTry = DateTime.MinValue; lastAlertTry = DateTime.MinValue;
            ladder.Reset();
            if (Running) Tick();
            OnChange?.Invoke();
        }

        // ---------------- once a second ----------------

        public void Tick()
        {
            if (!Running) return;
            var now = DateTime.UtcNow;
            if (Prefs.WeatherUsesPC && (now - lastLocationTry).TotalSeconds > 3 * 3600) { lastLocationTry = now; Location.Refresh(); }
            var c = Prefs.WeatherCoordinate;
            if (c.HasValue)
            {
                var due = report == null || LastError != null ? RetryEvery : ForecastEvery;
                if (!fetching && (now - lastForecastTry).TotalSeconds >= due) FetchForecast(c.Value);
                if ((now - lastAlertTry).TotalSeconds >= AlertsEvery) FetchAlerts(c.Value);
            }
            Evaluate(now);
        }

        async void FetchForecast((double Lat, double Lon) c)
        {
            fetching = true;
            lastForecastTry = DateTime.UtcNow;
            var key = providerKey; var from = provider;
            WeatherReport rep = null; string error = null;
            try { rep = await from.Fetch(c.Lat, c.Lon); }
            catch (Exception e) { error = e.Message; }
            fetching = false;
            if (key != providerKey) return;         // the provider was switched while this was in flight
            if (rep == null) LastError = error ?? "No forecast";
            else
            {
                report = rep; reportAt = DateTime.UtcNow; LastError = null;
                if (!string.IsNullOrEmpty(rep.Place) && Prefs.WeatherPlace == "") Prefs.SetWeatherPlaceName(rep.Place);
            }
            Evaluate(DateTime.UtcNow);
            OnChange?.Invoke();
        }

        async void FetchAlerts((double Lat, double Lon) c)
        {
            lastAlertTry = DateTime.UtcNow;
            // the Weather Service only covers the US and its territories; don't ask about anywhere else
            if (!(c.Lat > 13 && c.Lat < 72 && (c.Lon < -64 || c.Lon > 144))) { alerts = new List<WeatherAlert>(); return; }
            try { alerts = await NwsProvider.Alerts(c.Lat, c.Lon); } catch { }
        }

        bool StationIsLive => station?.LastHeard != null && (DateTime.UtcNow - station.LastHeard.Value).TotalSeconds < StationSilence;

        /// Current conditions: the provider's, with a station's readings laid over them while the station is talking.
        /// The weather station, while it is talking, for the radar window.
        public (string Name, WeatherNow Reading, List<LightningStrike> Strikes, DateTime? LastHeard)? StationSnapshot =>
            StationIsLive ? (station.Name, station.Reading, station.Strikes, station.LastHeard) : ((string, WeatherNow, List<LightningStrike>, DateTime?)?)null;
        public WeatherNow Current => StationIsLive ? (report?.Now ?? new WeatherNow()).Overlaid(station.Reading) : report?.Now;

        DateTime? UpdatedAt
        {
            get
            {
                var live = StationIsLive ? station.LastHeard : null;
                if (reportAt.HasValue && live.HasValue) return reportAt.Value > live.Value ? reportAt : live;
                return reportAt ?? live;
            }
        }

        /// The chance of precipitation over the hour ahead.
        double? NextHourPop(DateTime now)
        {
            var pops = (report?.Hours ?? new List<WeatherHour>()).Where(h => h.Time.AddHours(1) > now && h.Time <= now.AddHours(1) && h.Pop.HasValue).Select(h => h.Pop.Value).ToList();
            return pops.Count > 0 ? pops.Max() : (double?)null;
        }

        void Evaluate(DateTime now)
        {
            var cur = Current;
            if (cur?.PressureHPa != null && (pressureLog.Count == 0 || (now - pressureLog[pressureLog.Count - 1].Time).TotalSeconds >= 600))
            {
                pressureLog.Add((now, cur.PressureHPa.Value));
                pressureLog.RemoveAll(p => (now - p.Time).TotalSeconds > 3 * 3600 + 60);
            }
            var i = new LadderInput { Now = now, Current = cur, UpdatedAt = UpdatedAt, Alerts = alerts, NextHourPop = NextHourPop(now) };
            if (report?.MinutesToRain != null && reportAt.HasValue)
            {
                var left = report.MinutesToRain.Value - (int)((now - reportAt.Value).TotalSeconds / 60);
                if (left > 0) i.MinutesToRain = left;
            }
            if (StationIsLive) { i.Station = station.Capabilities; i.Strikes = station.Strikes; }
            fullTile = ladder.Evaluate(i);
            var t = fullTile.Clone();
            // opt-in: alternate the urgent reading with the temperature every four seconds (the glyph stays)
            if (Prefs.WeatherCycle && t.Rung != WeatherRung.Baseline && (long)(now.Ticks / TimeSpan.TicksPerSecond / 4) % 2 == 1 && cur?.TempC != null)
                t.Text = Format.Temp(cur.TempC.Value);
            Tile = t;
        }

        // ---------------- Settings read-outs ----------------

        string SourceName => StationIsLive ? "your " + station.Name + " station and " + provider.Name : provider.Name;

        public string Summary
        {
            get
            {
                if (!Running || !Prefs.WeatherCoordinate.HasValue) return "";
                if (LastError != null && report == null) return "No forecast yet: " + LastError;
                var c = Current;
                if (c == null) return "Fetching the forecast…";
                var parts = new List<string>();
                if (c.TempC.HasValue) parts.Add(Format.Temp(c.TempC.Value));
                if (c.Sky != Sky.Unknown) parts.Add(c.Sky.Title().ToLowerInvariant());
                if (c.WindMS.HasValue) parts.Add("wind " + Format.Speed(c.WindMS.Value));
                var s = "Now: " + string.Join(", ", parts) + " (from " + SourceName + ").";
                if (LastError != null) s += " Last update failed: " + LastError;
                return s;
            }
        }

        public string StationStatus => Running ? (station?.Status ?? "") : "";

        string WindText(WeatherNow c, double gustMargin)
        {
            var f = Format; var w = c.WindMS.Value;
            var s = "Wind " + (w < 0.5 ? "calm" : (c.WindDir.HasValue ? WMath.Compass(c.WindDir.Value) + " " : "") + f.Speed(w));
            if (c.GustMS.HasValue && c.GustMS.Value > w + gustMargin) s += ", gusts " + WMath.N(f.SpeedValue(c.GustMS.Value));
            return s;
        }

        /// What the station itself is reporting right now, for Settings (empty unless it is being received).
        public string StationReadings
        {
            get
            {
                if (!Running || !StationIsLive) return "";
                var f = Format; var r = station.Reading;
                List<string> a = new List<string>(), b = new List<string>();
                if (r.TempC.HasValue) a.Add("Temperature " + f.Temp(r.TempC.Value));
                if (r.FeelsC.HasValue && r.TempC.HasValue && Math.Abs(r.FeelsC.Value - r.TempC.Value) >= 1) a.Add("feels " + f.Temp(r.FeelsC.Value));
                if (r.Humidity.HasValue) a.Add("Humidity " + WMath.N(r.Humidity.Value) + "%");
                if (r.WindMS.HasValue) a.Add(WindText(r, 0.5));
                if (r.PressureHPa.HasValue) b.Add("Pressure " + f.Pressure(r.PressureHPa.Value));
                if (r.RainRateMMH.HasValue) b.Add(r.RainRateMMH.Value > 0.05 ? "Raining " + f.Rate(r.RainRateMMH.Value) : "No rain");
                if (r.RainTodayMM.HasValue) b.Add("Rain today " + f.Rain(r.RainTodayMM.Value));
                if ((station.Capabilities & StationCaps.Lightning) != 0)
                {
                    var recent = station.Strikes.Where(k => (DateTime.UtcNow - k.Time).TotalSeconds < 3600).ToList();
                    b.Add(recent.Count > 0 ? "Lightning: " + recent.Count + " strike" + (recent.Count == 1 ? "" : "s") + " in the last hour, nearest " + f.Distance(recent.Min(k => k.Km))
                                           : "No lightning in the last hour");
                }
                var lines = new[] { a, b }.Where(x => x.Count > 0).Select(x => string.Join("  ·  ", x)).ToList();
                return lines.Count == 0 ? "" : "Receiving from your " + station.Name + ":\n" + string.Join("\n", lines);
            }
        }

        // ---------------- radar ----------------

        /// What makes the automatic radar view close in: raining, snowing or storming here now, or rain on the way
        /// (an even chance or better, or a wet sky, in any of the next twelve hours).
        RadarOutlook Outlook
        {
            get
            {
                if (fullTile.Active.Any(a => a.Rung == WeatherRung.Warning || a.Rung == WeatherRung.Lightning || a.Rung == WeatherRung.HeavyRain)) return RadarOutlook.Raining;
                var c = Current;
                if (c != null && (c.Sky.IsWet() || (c.RainRateMMH ?? 0) > 0.1)) return RadarOutlook.Raining;
                var now = DateTime.UtcNow;
                var ahead = (report?.Hours ?? new List<WeatherHour>()).Where(h => h.Time.AddHours(1) > now && h.Time <= now.AddHours(12));
                return ahead.Any(h => (h.Pop ?? 0) >= 50 || h.Sky.IsWet()) ? RadarOutlook.RainForecast : RadarOutlook.Clear;
            }
        }

        async void RefreshRadar()
        {
            var c = Prefs.WeatherCoordinate;
            if (!Prefs.WeatherRadar || !c.HasValue) return;
            try { await Radar.RefreshIfNeeded(c.Value.Lat, c.Value.Lon, WeatherRadar.WidthFor(Prefs.WeatherRadarSpan, Outlook), Prefs.WeatherRadarStyle); } catch { }
        }

        public void HoverBegan()
        {
            if (!Running || hoverTimer != null) return;
            RefreshRadar();
            hoverTimer = new Timer { Interval = 500 };
            hoverTimer.Tick += (s, e) =>
            {
                radarStep++;
                if (radarStep % 600 == 0) RefreshRadar();
                if (ShowsRadar) OnHoverFrame?.Invoke();
            };
            hoverTimer.Start();
        }

        public void HoverEnded()
        {
            hoverTimer?.Stop(); hoverTimer?.Dispose();
            hoverTimer = null;
        }

        bool ShowsRadar { get { var c = Prefs.WeatherCoordinate; return Prefs.WeatherRadar && c.HasValue && WeatherRadar.Covers(Prefs.WeatherRadarStyle, c.Value.Lat, c.Value.Lon); } }

        /// The loop plays through, then rests on the newest frame for a moment.
        int RadarFrame { get { var n = Radar.FrameCount; return n > 0 ? Math.Min(n - 1, radarStep % (n + 4)) : 0; } }

        string PressureTrend(double now)
        {
            if (pressureLog.Count < 2 || (pressureLog[pressureLog.Count - 1].Time - pressureLog[0].Time).TotalSeconds < 3000) return "";
            var d = now - pressureLog[0].HPa;
            return d > 1 ? " rising" : d < -1 ? " falling" : " steady";
        }

        // ---------------- hover panel ----------------

        static HoverContent Panel(string title, List<string> lines, float height, Action<Graphics, RectangleF> draw)
        {
            var none = new HoverContent.Series { Label = "", Values = new double[0], Color = Color.Transparent, Format = v => "" };
            return new HoverContent { Title = title, Lines = lines.ToArray(), Top = none, Bottom = none, Timespan = "", ShowsChart = false, CustomHeight = height, Custom = draw };
        }

        static readonly Font CreditFont = new Font("Segoe UI", 9.5f, GraphicsUnit.Pixel);

        static Action<Graphics, RectangleF> Drawer(List<WeatherHour> hours, WFormat f, WeatherRadar radar, int frame, List<string> credits, out float height)
        {
            float chartH = hours.Count > 1 ? 92 : 0, radarH = radar != null ? WeatherRadar.Height + 8 : 0, creditH = credits.Count * 12 + 4;
            height = chartH + radarH + creditH;
            return (g, r) =>
            {
                var y = r.Y;
                if (chartH > 0) { DrawForecast(g, hours, new RectangleF(r.X, y, r.Width, chartH - 8), f); y += chartH; }
                if (radar != null) { radar.Draw(g, new RectangleF(r.X, y, r.Width, WeatherRadar.Height), frame, f.Units == WeatherUnits.Metric); y += radarH; }
                using (var b = new SolidBrush(Color.FromArgb(115, 255, 255, 255)))
                    foreach (var line in credits) { g.DrawString(line, CreditFont, b, r.X, y + 1); y += 12; }
            };
        }

        public HoverContent BuildHover()
        {
            if (!Running) return null;
            var f = Format; var cur = Current; var t = fullTile;
            var title = "Weather";
            if (cur != null)
            {
                var bits = new List<string>();
                if (cur.TempC.HasValue) bits.Add(f.Temp(cur.TempC.Value));
                if (cur.Sky != Sky.Unknown) bits.Add(cur.Sky.Title());
                if (bits.Count > 0) title += ", " + string.Join(" ", bits);
            }
            if (Prefs.WeatherPlace != "") title += "  ·  " + Prefs.WeatherPlace;

            var lines = new List<string>();
            if (t.Reason != "") lines.Add(t.Reason);
            foreach (var a in t.Active) if (a.Rung != t.Rung) lines.Add("• " + a.Text);
            if (!Prefs.WeatherCoordinate.HasValue) lines.Add(Location.Status);
            else if (cur == null) lines.Add(LastError != null ? "No forecast yet: " + LastError : "Fetching the forecast…");
            if (cur != null)
            {
                var a = new List<string>();
                if (cur.FeelsC.HasValue && cur.TempC.HasValue && Math.Abs(cur.FeelsC.Value - cur.TempC.Value) >= 1) a.Add("Feels " + f.Temp(cur.FeelsC.Value));
                if (cur.Humidity.HasValue) a.Add("Humidity " + WMath.N(cur.Humidity.Value) + "%");
                if (cur.WindMS.HasValue) a.Add(WindText(cur, 1.5));
                if (a.Count > 0) lines.Add(string.Join("  ·  ", a));
                var b = new List<string>();
                if (cur.PressureHPa.HasValue) b.Add("Pressure " + f.Pressure(cur.PressureHPa.Value) + PressureTrend(cur.PressureHPa.Value));
                if (cur.RainRateMMH.HasValue && cur.RainRateMMH.Value > 0.05) b.Add("Rain " + f.Rate(cur.RainRateMMH.Value));
                if (cur.RainTodayMM.HasValue) b.Add("Today " + f.Rain(cur.RainTodayMM.Value));
                if (b.Count > 0) lines.Add(string.Join("  ·  ", b));
            }

            var hours = (report?.Hours ?? new List<WeatherHour>()).Take(25).ToList();
            var withRadar = ShowsRadar;
            var credits = new List<string> { provider.Attribution };
            if (StationIsLive) credits.Insert(0, "Now: your " + station.Name + " station");
            if (withRadar) credits.Add(WeatherRadar.Attribution);
            var draw = Drawer(hours, f, withRadar ? Radar : null, RadarFrame, credits, out var height);
            return Panel(title, lines, height, draw);
        }

        /// A made-up stormy afternoon, for the snapshots that check the panel's layout.
        public static HoverContent SampleHover(WeatherRadar radar)
        {
            var f = new WFormat(WeatherUnits.US);
            var start = new DateTime(2026, 11, 28, 18, 0, 0, DateTimeKind.Utc);
            var hours = Enumerable.Range(0, 25).Select(i => new WeatherHour
            {
                Time = start.AddHours(i), TempC = 22 + 6 * Math.Sin((i - 3) / 24.0 * 2 * Math.PI), Pop = Math.Max(0, 85 - Math.Abs(i - 5) * 22), Sky = Sky.Rain,
            }).ToList();
            var credits = new List<string> { "Now: your Tempest station", "Forecast and alerts: US National Weather Service", WeatherRadar.Attribution };
            var lines = new List<string>
            {
                "Showing lightning: 4 mi, 3 min ago", "• Rain likely within the hour: 80%", "• Wind Advisory",
                "Feels 77°  ·  Humidity 78%  ·  Wind SW 14 mph, gusts 26", "Pressure 29.71 inHg falling  ·  Today 0.12 in",
            };
            var draw = Drawer(hours, f, radar, Math.Max(0, radar.FrameCount - 1), credits, out var height);
            return Panel("Weather: 74° Thunderstorm  ·  Myrtle Beach, SC", lines, height, draw);
        }

        static readonly Font TinyFont = new Font("Segoe UI Semibold", 9.5f, GraphicsUnit.Pixel);

        /// The next 24 hours: the temperature as a line, the chance of rain as bars behind it.
        public static void DrawForecast(Graphics g, List<WeatherHour> hours, RectangleF r, WFormat f)
        {
            using (var back = new SolidBrush(Color.FromArgb(15, 255, 255, 255)))
            using (var p = new GraphicsPath())
            {
                const float d = 12;
                p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
                p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
                p.CloseFigure();
                g.FillPath(back, p);
            }
            if (hours.Count < 2) return;
            var plot = new RectangleF(r.X + 6, r.Y + 17, r.Width - 12, r.Height - 34);
            var step = plot.Width / (hours.Count - 1);

            // chance of rain: bars from the bottom, full height = 100%
            using (var rain = new SolidBrush(Color.FromArgb(102, 48, 176, 199)))
                for (var i = 0; i < hours.Count; i++)
                {
                    var pop = hours[i].Pop ?? 0;
                    if (pop < 5) continue;
                    var bh = plot.Height * (float)(Math.Min(100, pop) / 100);
                    var bw = Math.Max(2, step - 2);
                    g.FillRectangle(rain, plot.X + i * step - bw / 2, plot.Bottom - bh, bw, bh);
                }

            // temperature
            var temps = hours.Select(h => h.TempC).ToList();
            double lo = temps.Min(), hi = temps.Max(), range = Math.Max(hi - lo, 2);
            PointF Pt(int i) => new PointF(plot.X + i * step, plot.Bottom - plot.Height * (float)((temps[i] - lo) / range));
            using (var pen = new Pen(Palette.SystemOrange, 1.5f) { LineJoin = LineJoin.Round })
                g.DrawLines(pen, Enumerable.Range(0, temps.Count).Select(Pt).ToArray());

            // labels: the high and the low where they fall, the clock along the bottom
            using (var white = new SolidBrush(Color.White))
            using (var dim = new SolidBrush(Color.FromArgb(153, 255, 255, 255)))
            {
                int iHi = temps.IndexOf(hi), iLo = temps.IndexOf(lo);
                foreach (var (i, above) in new[] { (iHi, true), (iLo, false) })
                {
                    if (!(hi - lo >= 1 || above)) continue;
                    var s = f.Temp(temps[i]);
                    var w = g.MeasureString(s, TinyFont).Width;
                    var pt = Pt(i);
                    var x = Math.Min(Math.Max(pt.X - w / 2, r.X + 3), r.Right - w - 3);
                    g.DrawString(s, TinyFont, white, x, above ? pt.Y - 14 : pt.Y + 1);
                }
                var twentyFour = CultureInfo.CurrentCulture.DateTimeFormat.ShortTimePattern.Contains("H");
                for (var i = 0; i < hours.Count; i += 6)
                {
                    var local = hours[i].Time.ToLocalTime();
                    var label = i == 0 ? "now" : twentyFour ? local.ToString("HH", CultureInfo.InvariantCulture) + ":00" : local.ToString("h tt", CultureInfo.InvariantCulture);
                    var w = g.MeasureString(label, TinyFont).Width;
                    var x = Math.Min(Math.Max(plot.X + i * step - w / 2, r.X + 3), r.Right - w - 3);
                    g.DrawString(label, TinyFont, dim, x, r.Bottom - 15);
                }
                var maxPop = hours.Where(h => h.Pop.HasValue).Select(h => h.Pop.Value).DefaultIfEmpty(0).Max();
                var legend = "rain chance up to " + WMath.N(maxPop) + "%";
                g.DrawString(legend, TinyFont, dim, r.Right - 5 - g.MeasureString(legend, TinyFont).Width, r.Y + 2);
                g.DrawString("next 24 hours", TinyFont, dim, r.X + 5, r.Y + 2);
            }
        }
    }
}
