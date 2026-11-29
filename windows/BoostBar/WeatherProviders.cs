using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Threading.Tasks;

namespace BoostBar
{
    /// Digs through decoded JSON without a tower of casts.
    struct J
    {
        public readonly object V;
        public J(object v) { V = v; }
        public static J Parse(string text) => new J(Json.ParseAny(text));
        public J this[string key] => new J(V is Dictionary<string, object> d && d.TryGetValue(key, out var x) ? x : null);
        public J this[int index] { get { var a = V as object[]; return new J(a != null && index >= 0 && index < a.Length ? a[index] : null); } }
        public bool Exists => V != null;
        public int Count => (V as object[])?.Length ?? 0;
        public J[] Arr => V is object[] a ? a.Select(x => new J(x)).ToArray() : new J[0];
        public string Str => V as string;
        public bool? Bool => V is bool b ? b : (bool?)null;
        public double? Num
        {
            get
            {
                if (V == null || V is bool) return null;
                if (V is string s) return double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : (double?)null;
                try { return Convert.ToDouble(V, CultureInfo.InvariantCulture); } catch { return null; }
            }
        }
        public int? Int => Num.HasValue ? (int)Num.Value : (int?)null;
    }

    class WeatherException : Exception { public WeatherException(string m) : base(m) { } }

    /// What a forecast source hands back for one place.
    class WeatherReport
    {
        public WeatherNow Now = new WeatherNow();
        public List<WeatherHour> Hours = new List<WeatherHour>();
        /// Minutes until rain starts, when the source has 15-minute data.
        public int? MinutesToRain;
        public string Place;
    }

    /// Small JSON-over-HTTP helper shared by the providers, the station polls and the radar.
    static class WeatherHttp
    {
        static readonly HttpClient client = Make();
        static HttpClient Make()
        {
            try { System.Net.ServicePointManager.SecurityProtocol |= System.Net.SecurityProtocolType.Tls12; } catch { }
            var c = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            // the Weather Service asks every client to say who it is
            c.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "BoostBar/" + Updater.CurrentVersion + " (https://github.com/macsboost/BoostBar)");
            return c;
        }

        public static async Task<byte[]> Bytes(string url, string accept = null)
        {
            using (var req = new HttpRequestMessage(HttpMethod.Get, url))
            {
                if (accept != null) req.Headers.TryAddWithoutValidation("Accept", accept);
                HttpResponseMessage resp;
                try { resp = await client.SendAsync(req).ConfigureAwait(false); }
                catch (TaskCanceledException) { throw new WeatherException("No answer from " + Host(url)); }
                catch (HttpRequestException e) { throw new WeatherException("Couldn't reach " + Host(url) + (e.InnerException != null ? " (" + e.InnerException.Message + ")" : "")); }
                using (resp)
                {
                    if (!resp.IsSuccessStatusCode) throw new WeatherException("HTTP " + (int)resp.StatusCode + " from " + Host(url));
                    return await resp.Content.ReadAsByteArrayAsync().ConfigureAwait(false);
                }
            }
        }

        public static async Task<J> Get(string url, string accept = null)
        {
            var bytes = await Bytes(url, accept).ConfigureAwait(false);
            var j = J.Parse(System.Text.Encoding.UTF8.GetString(bytes));
            if (!(j.V is Dictionary<string, object>)) throw new WeatherException("Unreadable reply from " + Host(url));
            return j;
        }

        static string Host(string url) { try { return new Uri(url).Host; } catch { return "the server"; } }
    }

    /// A source of current conditions and an hourly forecast.
    interface IWeatherProvider
    {
        string Name { get; }
        /// The credit the hover panel shows.
        string Attribution { get; }
        Task<WeatherReport> Fetch(double lat, double lon);
    }

    // ---------------------------------------------------------------- National Weather Service: US only, public domain, no key

    class NwsProvider : IWeatherProvider
    {
        public string Name => "National Weather Service";
        public string Attribution => "Forecast and alerts: US National Weather Service";
        const string Geo = "application/geo+json";

        class Point { public double Lat, Lon; public string Hourly, Stations, Place; }
        Point point;
        string stationId, stationFor;

        public static DateTime? Date(string s)
        {
            if (string.IsNullOrEmpty(s)) return null;
            return DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d) ? d.UtcDateTime : (DateTime?)null;
        }

        static string Coord(double lat, double lon) => lat.ToString("0.0000", CultureInfo.InvariantCulture) + "," + lon.ToString("0.0000", CultureInfo.InvariantCulture);

        public async Task<WeatherReport> Fetch(double lat, double lon)
        {
            var p = await ResolvePoint(lat, lon).ConfigureAwait(false);
            // the forecast and the nearest station's observation, side by side
            var hourly = WeatherHttp.Get(p.Hourly, Geo);
            var observation = LatestObservation(p);
            List<WeatherHour> hours; (Sky Sky, bool Day)? first;
            try { (hours, first) = ParseHourly(await hourly.ConfigureAwait(false)); }
            catch (WeatherException) { try { await observation.ConfigureAwait(false); } catch { } throw; }
            WeatherNow now = null;
            try { now = await observation.ConfigureAwait(false); } catch { }
            if (hours.Count == 0) throw new WeatherException("The Weather Service sent no forecast");
            return Merge(now, hours, first, p.Place);
        }

        /// The observation where the station reported, the forecast's first hour where it didn't (stations often leave
        /// the temperature out for a reading or two).
        public static WeatherReport Merge(WeatherNow observation, List<WeatherHour> hours, (Sky Sky, bool Day)? first, string place)
        {
            var n = observation ?? new WeatherNow();
            if (!n.TempC.HasValue && hours.Count > 0) n.TempC = hours[0].TempC;
            if (n.Sky == Sky.Unknown && first.HasValue) n.Sky = first.Value.Sky;
            if (first.HasValue) n.IsDay = first.Value.Day;
            if (n.TempC.HasValue && !n.FeelsC.HasValue) n.FeelsC = WMath.FeelsLike(n.TempC.Value, n.Humidity, n.WindMS);
            return new WeatherReport { Now = n, Hours = hours, Place = place };
        }

        async Task<Point> ResolvePoint(double lat, double lon)
        {
            if (point != null && Math.Abs(point.Lat - lat) < 0.02 && Math.Abs(point.Lon - lon) < 0.02) return point;
            J o;
            try { o = await WeatherHttp.Get("https://api.weather.gov/points/" + Coord(lat, lon), Geo).ConfigureAwait(false); }
            catch (WeatherException e) when (e.Message.Contains("404"))
            {
                throw new WeatherException("The Weather Service only covers the United States — choose Open-Meteo in Settings ▸ Weather");
            }
            var props = o["properties"];
            string h = props["forecastHourly"].Str, s = props["observationStations"].Str;
            if (string.IsNullOrEmpty(h) || string.IsNullOrEmpty(s)) throw new WeatherException("The Weather Service has no forecast grid for this spot");
            var rel = props["relativeLocation"]["properties"];
            var place = string.Join(", ", new[] { rel["city"].Str, rel["state"].Str }.Where(x => !string.IsNullOrEmpty(x)));
            return point = new Point { Lat = lat, Lon = lon, Hourly = h, Stations = s, Place = place == "" ? null : place };
        }

        async Task<WeatherNow> LatestObservation(Point p)
        {
            if (stationId == null || stationFor != p.Stations)
            {
                var list = await WeatherHttp.Get(p.Stations, Geo).ConfigureAwait(false);
                var id = list["features"][0]["properties"]["stationIdentifier"].Str;
                if (string.IsNullOrEmpty(id)) return null;
                stationId = id; stationFor = p.Stations;
            }
            return ParseObservation(await WeatherHttp.Get("https://api.weather.gov/stations/" + stationId + "/observations/latest", Geo).ConfigureAwait(false));
        }

        public static WeatherNow ParseObservation(J o)
        {
            var p = o["properties"];
            var n = new WeatherNow
            {
                TempC = p["temperature"]["value"].Num,
                Humidity = p["relativeHumidity"]["value"].Num,
                WindMS = p["windSpeed"]["value"].Num / WMath.KmhPerMS,          // km/h
                GustMS = p["windGust"]["value"].Num / WMath.KmhPerMS,
                WindDir = p["windDirection"]["value"].Num,
                PressureHPa = (p["seaLevelPressure"]["value"].Num ?? p["barometricPressure"]["value"].Num) / 100,     // Pa
                RainRateMMH = p["precipitationLastHour"]["value"].Num,
            };
            n.FeelsC = p["heatIndex"]["value"].Num ?? p["windChill"]["value"].Num;
            var icon = p["icon"].Str ?? "";
            n.Sky = Skies.FromText(p["textDescription"].Str ?? "");
            if (n.Sky == Sky.Unknown) { var code = IconCode(icon); if (code != null) n.Sky = Skies.FromText(code); }
            n.IsDay = !icon.Contains("/night/");
            n.ObservedAt = Date(p["timestamp"].Str);
            return n;
        }

        /// "https://api.weather.gov/icons/land/day/tsra_hi,40?size=medium" → "tsra_hi"
        public static string IconCode(string url)
        {
            if (string.IsNullOrEmpty(url)) return null;
            var last = url.Split('?')[0].Split('/').LastOrDefault();
            return string.IsNullOrEmpty(last) ? null : last.Split(',')[0];
        }

        public static (List<WeatherHour> Hours, (Sky Sky, bool Day)? First) ParseHourly(J o)
        {
            var hours = new List<WeatherHour>();
            (Sky, bool)? first = null;
            foreach (var p in o["properties"]["periods"].Arr.Take(25))
            {
                var t = Date(p["startTime"].Str); var temp = p["temperature"].Num;
                if (!t.HasValue || !temp.HasValue) continue;
                var c = (p["temperatureUnit"].Str ?? "F") == "C" ? temp.Value : WMath.FToC(temp.Value);
                var sky = Skies.FromText(p["shortForecast"].Str ?? "");
                if (!first.HasValue) first = (sky, p["isDaytime"].Bool ?? true);
                hours.Add(new WeatherHour { Time = t.Value, TempC = c, Pop = p["probabilityOfPrecipitation"]["value"].Num, Sky = sky });
            }
            return (hours, first);
        }

        /// Active alerts for a point. (Used whatever the forecast provider is: outside the US it simply finds none.)
        public static async Task<List<WeatherAlert>> Alerts(double lat, double lon) =>
            ParseAlerts(await WeatherHttp.Get("https://api.weather.gov/alerts/active?point=" + Coord(lat, lon), Geo).ConfigureAwait(false));

        public static List<WeatherAlert> ParseAlerts(J o)
        {
            var list = new List<WeatherAlert>();
            foreach (var f in o["features"].Arr)
            {
                var p = f["properties"];
                var ev = p["event"].Str;
                if (string.IsNullOrEmpty(ev) || p["messageType"].Str == "Cancel") continue;
                var status = p["status"].Str;
                if (status != null && status != "Actual") continue;       // tests and exercises
                list.Add(new WeatherAlert { Event = ev, Headline = p["headline"].Str ?? ev, Expires = Date(p["ends"].Str) ?? Date(p["expires"].Str) });
            }
            return list;
        }
    }

    // ---------------------------------------------------------------- Open-Meteo: worldwide, with 15-minute precipitation

    /// Free without a key for non-commercial use only; with a key from an Open-Meteo subscription it uses their
    /// customer endpoint.
    class OpenMeteoProvider : IWeatherProvider
    {
        public string Name => "Open-Meteo";
        public string Attribution => "Forecast: Open-Meteo.com (CC BY 4.0)";
        readonly string apiKey;
        public OpenMeteoProvider(string key = "") { apiKey = (key ?? "").Trim(); }

        public string Url(double lat, double lon)
        {
            var c = CultureInfo.InvariantCulture;
            var u = "https://" + (apiKey == "" ? "api.open-meteo.com" : "customer-api.open-meteo.com") + "/v1/forecast"
                + "?latitude=" + lat.ToString("0.0000", c) + "&longitude=" + lon.ToString("0.0000", c)
                + "&current=temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,pressure_msl,wind_speed_10m,wind_gusts_10m,wind_direction_10m"
                + "&hourly=temperature_2m,precipitation_probability,weather_code&minutely_15=precipitation&daily=precipitation_sum"
                + "&forecast_hours=25&forecast_minutely_15=8&forecast_days=1&wind_speed_unit=ms&timeformat=unixtime&timezone=auto";
            return apiKey == "" ? u : u + "&apikey=" + Uri.EscapeDataString(apiKey);
        }

        public async Task<WeatherReport> Fetch(double lat, double lon)
        {
            var o = await WeatherHttp.Get(Url(lat, lon)).ConfigureAwait(false);
            return Parse(o, DateTime.UtcNow) ?? throw new WeatherException(o["reason"].Str ?? "Open-Meteo sent no forecast");
        }

        static DateTime Unix(double t) => new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(t);

        public static WeatherReport Parse(J j, DateTime date)
        {
            var c = j["current"];
            if (!c["temperature_2m"].Num.HasValue) return null;
            var n = new WeatherNow
            {
                TempC = c["temperature_2m"].Num, FeelsC = c["apparent_temperature"].Num, Humidity = c["relative_humidity_2m"].Num,
                WindMS = c["wind_speed_10m"].Num, GustMS = c["wind_gusts_10m"].Num, WindDir = c["wind_direction_10m"].Num,
                PressureHPa = c["pressure_msl"].Num, Sky = Skies.FromWmo(c["weather_code"].Int ?? -1), IsDay = (c["is_day"].Int ?? 1) == 1,
                RainTodayMM = j["daily"]["precipitation_sum"][0].Num,
            };
            if (c["time"].Num.HasValue) n.ObservedAt = Unix(c["time"].Num.Value);

            var h = j["hourly"];
            J[] times = h["time"].Arr, temps = h["temperature_2m"].Arr, pops = h["precipitation_probability"].Arr, codes = h["weather_code"].Arr;
            var hours = new List<WeatherHour>();
            for (var i = 0; i < Math.Min(Math.Min(times.Length, temps.Length), 25); i++)
            {
                if (!times[i].Num.HasValue || !temps[i].Num.HasValue) continue;
                hours.Add(new WeatherHour
                {
                    Time = Unix(times[i].Num.Value), TempC = temps[i].Num.Value, Pop = i < pops.Length ? pops[i].Num : null,
                    Sky = i < codes.Length ? Skies.FromWmo(codes[i].Int ?? -1) : Sky.Unknown,
                });
            }

            // 15-minute precipitation: the rate now, and how long until the first wet quarter-hour
            var m = j["minutely_15"];
            J[] mt = m["time"].Arr, mp = m["precipitation"].Arr;
            int? minutes = null;
            for (var i = 0; i < Math.Min(mt.Length, mp.Length); i++)
            {
                if (!mt[i].Num.HasValue || !mp[i].Num.HasValue) continue;
                var start = Unix(mt[i].Num.Value); var p = mp[i].Num.Value;
                if (start <= date && date < start.AddSeconds(900)) n.RainRateMMH = p * 4;       // mm in 15 min → mm/h
                if (!minutes.HasValue && p >= 0.1 && start > date) minutes = Math.Max(1, (int)((start - date).TotalSeconds / 60));
            }
            if (!n.RainRateMMH.HasValue && c["precipitation"].Num.HasValue) n.RainRateMMH = c["precipitation"].Num.Value * 4;
            if ((n.RainRateMMH ?? 0) > 0.05) minutes = null;
            return new WeatherReport { Now = n, Hours = hours, MinutesToRain = minutes };
        }
    }

    /// Turns a typed place (a ZIP or postal code, a town) into a coordinate. Windows has no geocoder an app can call
    /// without an account, so this asks Open-Meteo's free one; "latitude, longitude" needs no lookup at all.
    static class WeatherGeocoder
    {
        /// "33.69, -78.89" → a coordinate, without asking anyone.
        public static (double Lat, double Lon)? ParseCoordinate(string text)
        {
            text = text ?? "";
            var parts = text.Split(new[] { ',', ' ', ';' }, StringSplitOptions.RemoveEmptyEntries)
                .Select(p => double.TryParse(p, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : (double?)null).ToArray();
            if (parts.Length != 2 || parts.Any(p => !p.HasValue) || Math.Abs(parts[0].Value) > 90 || Math.Abs(parts[1].Value) > 180) return null;
            if (!text.Contains(".") && !text.Contains(",")) return null;
            return (parts[0].Value, parts[1].Value);
        }

        public static async Task<(double Lat, double Lon, string Place)?> Find(string text)
        {
            // "Cornelius, NC" → search the town, then prefer the hit in that state or country
            var bits = text.Split(',').Select(b => b.Trim()).Where(b => b != "").ToArray();
            if (bits.Length == 0) return null;
            var o = await WeatherHttp.Get("https://geocoding-api.open-meteo.com/v1/search?count=10&language=en&format=json&name=" + Uri.EscapeDataString(bits[0])).ConfigureAwait(false);
            return Pick(o, bits.Length > 1 ? bits[1] : null);
        }

        public static (double Lat, double Lon, string Place)? Pick(J o, string region)
        {
            var hits = o["results"].Arr.Where(r => r["latitude"].Num.HasValue && r["longitude"].Num.HasValue).ToList();
            if (hits.Count == 0) return null;
            var best = hits[0];
            if (!string.IsNullOrEmpty(region))
            {
                bool Same(string a) => a != null && string.Equals(a, region, StringComparison.OrdinalIgnoreCase);
                bool Matches(J r) => Same(r["admin1"].Str) || Same(r["country"].Str) || Same(r["country_code"].Str) || Same(StateCode(r["admin1"].Str));
                var m = hits.FirstOrDefault(Matches);
                if (m.Exists) best = m;
            }
            var where = best["admin1"].Str;
            var place = string.Join(", ", new[] { best["name"].Str, StateCode(where) ?? where ?? best["country"].Str }.Where(x => !string.IsNullOrEmpty(x)));
            return (best["latitude"].Num.Value, best["longitude"].Num.Value, place);
        }

        static readonly Dictionary<string, string> States = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            { "Alabama", "AL" }, { "Alaska", "AK" }, { "Arizona", "AZ" }, { "Arkansas", "AR" }, { "California", "CA" }, { "Colorado", "CO" }, { "Connecticut", "CT" },
            { "Delaware", "DE" }, { "District of Columbia", "DC" }, { "Florida", "FL" }, { "Georgia", "GA" }, { "Hawaii", "HI" }, { "Idaho", "ID" }, { "Illinois", "IL" },
            { "Indiana", "IN" }, { "Iowa", "IA" }, { "Kansas", "KS" }, { "Kentucky", "KY" }, { "Louisiana", "LA" }, { "Maine", "ME" }, { "Maryland", "MD" },
            { "Massachusetts", "MA" }, { "Michigan", "MI" }, { "Minnesota", "MN" }, { "Mississippi", "MS" }, { "Missouri", "MO" }, { "Montana", "MT" }, { "Nebraska", "NE" },
            { "Nevada", "NV" }, { "New Hampshire", "NH" }, { "New Jersey", "NJ" }, { "New Mexico", "NM" }, { "New York", "NY" }, { "North Carolina", "NC" },
            { "North Dakota", "ND" }, { "Ohio", "OH" }, { "Oklahoma", "OK" }, { "Oregon", "OR" }, { "Pennsylvania", "PA" }, { "Rhode Island", "RI" },
            { "South Carolina", "SC" }, { "South Dakota", "SD" }, { "Tennessee", "TN" }, { "Texas", "TX" }, { "Utah", "UT" }, { "Vermont", "VT" }, { "Virginia", "VA" },
            { "Washington", "WA" }, { "West Virginia", "WV" }, { "Wisconsin", "WI" }, { "Wyoming", "WY" },
        };
        static string StateCode(string name) => name != null && States.TryGetValue(name, out var c) ? c : null;
    }
}
