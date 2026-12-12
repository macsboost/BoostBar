using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;

namespace BoostBar
{
    /// `BoostBar --weather-selftest <report file>` checks the weather gauge's logic without a taskbar: the unit maths,
    /// the parsers (against sample replies from each service and station), the tile arithmetic and the priority ladder
    /// with its hold timers — the same checks as the Mac's `--weather-selftest`, so the two editions agree. The
    /// program has no console, so the results go to the file; the exit code is 0 when every check passes. CI runs it.
    static class WeatherSelfTest
    {
        static int failures, checks;
        static readonly StringBuilder log = new StringBuilder();

        static void Check(string name, bool ok, string detail = "")
        {
            checks++;
            if (ok) log.AppendLine("PASS  " + name); else { failures++; log.AppendLine("FAIL  " + name + "  " + detail); }
        }
        static bool All(params bool[] c) => !c.Contains(false);
        static bool Near(double? a, double b, double tol = 0.05) => a.HasValue && Math.Abs(a.Value - b) <= tol;
        static DateTime Unix(double t) => new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(t);

        public static int Run(string file)
        {
            foreach (var part in new Action[] { Maths, Parsers, Stations, Ladder })
            {
                try { part(); } catch (Exception e) { failures++; log.AppendLine("FAIL  " + part.Method.Name + " threw: " + e); }
            }
            log.AppendLine(failures == 0 ? "weather self-test: all " + checks + " checks passed" : "weather self-test: " + failures + " of " + checks + " checks FAILED");
            try { System.IO.File.WriteAllText(file, log.ToString()); } catch { }
            return failures == 0 ? 0 : 1;
        }

        static void Maths()
        {
            var hi = WMath.CToF(WMath.FeelsLike(36, 60, 2));
            Check("heat index 96.8°F at 60%", Math.Abs(hi - 118.6) < 1, hi.ToString());
            var wc = WMath.CToF(WMath.FeelsLike(WMath.FToC(0), 50, 15 / WMath.MphPerMS));
            Check("wind chill 0°F at 15 mph", Math.Abs(wc + 19.4) < 1, wc.ToString());
            Check("mild air feels like itself", Near(WMath.FeelsLike(18, 50, 3), 18));
            Check("compass", All(WMath.Compass(225) == "SW", WMath.Compass(350) == "N", WMath.Compass(0) == "N", WMath.Compass(90) == "E"));
            WFormat us = new WFormat(WeatherUnits.US), si = new WFormat(WeatherUnits.Metric);
            Check("formats", All(us.Temp(22) == "72°", si.Temp(22) == "22°", us.DistanceShort(5) == "3mi", si.DistanceShort(5) == "5km", us.RateShort(10) == "0.4\"", si.RateShort(10) == "10mm"),
                  us.Temp(22) + " " + us.DistanceShort(5) + " " + us.RateShort(10));
            var t = TileMath.Tile(33.69, -78.89, 7);
            var c = TileMath.Corner(t.X, t.Y, 7); var c2 = TileMath.Corner(t.X + 1, t.Y + 1, 7);
            Check("radar tile for Myrtle Beach", All(t.X == 35, t.Y == 51, Near(c.Lon, -81.5625, 0.001), Near(c.Lat, 34.307, 0.01), c.Lat > 33.69, c2.Lat < 33.69, c.Lon < -78.89, c2.Lon > -78.89),
                  t + " " + c + " " + c2);
            Check("radar zoom", All(WeatherRadar.Zoom(420000, 33.69) == 7, WeatherRadar.Zoom(420000, 48) == 7, WeatherRadar.Zoom(161000, 33.69) == 8, WeatherRadar.Zoom(80500, 33.69) == 9,
                  WeatherRadar.Zoom(805000, 33.69) == 6, WeatherRadar.Zoom(40250, 33.69) == 10,
                  WeatherRadar.WidthFor(RadarSpan.Auto, RadarOutlook.Clear) == 420000, WeatherRadar.WidthFor(RadarSpan.Auto, RadarOutlook.RainForecast) == 161000,
                  WeatherRadar.WidthFor(RadarSpan.Auto, RadarOutlook.Raining) == 80500, WeatherRadar.WidthFor(RadarSpan.Tight, RadarOutlook.Clear) == 40250));
            Check("radar coverage", WeatherRadar.Covers(33.69, -78.89) && !WeatherRadar.Covers(51.5, -0.1));
            Check("RainViewer is worldwide, NEXRAD is not", WeatherRadar.Covers(RadarStyle.RainViewer, 51.5, -0.1) && !WeatherRadar.Covers(RadarStyle.Enhanced, 51.5, -0.1));
            // the OpenStreetMap base map: a tiny vector tile (a city point and a water square) decodes, and the map's
            // scale matches the width asked for
            var tile = Mvt.Decode(Convert.FromBase64String("GkIKBXBsYWNlEg8SBAAAAQEYASIFCYAggBAaBWNsYXNzGgRuYW1lIgYKBGNpdHkiDgoMTXlydGxlIEJlYWNoKIAgeAIaIAoFd2F0ZXISEhgDIg4JAAAayAEAAMgBxwEAByiAIHgC"));
            var place = tile?.FirstOrDefault(l => l.Name == "place")?.Features.FirstOrDefault();
            var water = tile?.FirstOrDefault(l => l.Name == "water")?.Features.FirstOrDefault();
            Check("map tiles decode", tile != null && tile.Count == 2 && place?.Str("name") == "Myrtle Beach" && place.Str("class") == "city" && place.Type == 1
                  && place.Rings[0][0].X == 2048 && place.Rings[0][0].Y == 1024 && water?.Type == 3 && water.Rings[0].Count == 4 && water.Rings[0][1].X == 100);
            var zf = OsmMap.Zoom(420000, 368, 33.69);
            var across = (OsmMap.World(33.69, -78.0, zf).X - OsmMap.World(33.69, -78.89, zf).X) / 368 * 420000;
            Check("map scale", zf > 6 && zf < 7 && Math.Abs(across - 82300) < 2000);
            // the picture's tiles: they cover it edge to edge, and the middle of the picture is the place asked for
            var layout = WeatherRadar.Layout(33.69, -78.89, 420000, 7);
            var mid = layout.Where(p => p.Rect.Contains(0.5f, 0.5f)).ToList();
            Check("radar layout", All(layout.Count >= 2, layout.Count <= 12, mid.Count == 1, mid.Count == 1 && mid[0].X == 35 && mid[0].Y == 51,
                  layout.Min(p => p.Rect.Left) <= 0, layout.Max(p => p.Rect.Right) >= 1, layout.Min(p => p.Rect.Top) <= 0, layout.Max(p => p.Rect.Bottom) >= 1),
                  layout.Count + " tiles, " + string.Join(" ", layout.Select(p => p.X + "/" + p.Y + "@" + p.Rect)));
            var typed = WeatherGeocoder.ParseCoordinate("33.69, -78.89");
            Check("typed coordinates", typed.HasValue && Near(typed.Value.Lat, 33.69) && Near(typed.Value.Lon, -78.89));
            Check("a ZIP code is not a coordinate", !WeatherGeocoder.ParseCoordinate("29577").HasValue && !WeatherGeocoder.ParseCoordinate("Cornelius, NC").HasValue);
            var m = EcowittState.SplitMeasure("29.92 inHg"); var neg = EcowittState.SplitMeasure("-5.2");
            Check("measure splitting", All(m.HasValue && Near(m.Value.Value, 29.92), m.HasValue && m.Value.Unit == "inhg", !EcowittState.SplitMeasure("--.-").HasValue,
                  neg.HasValue && Near(neg.Value.Value, -5.2), EcowittState.SplitMeasure("79%")?.Unit == "%"));
            var pick = WeatherGeocoder.Pick(J.Parse("{\"results\":[{\"name\":\"Cornelius\",\"latitude\":45.52,\"longitude\":-123.06,\"admin1\":\"Oregon\",\"country_code\":\"US\"},{\"name\":\"Cornelius\",\"latitude\":35.4868,\"longitude\":-80.86,\"admin1\":\"North Carolina\",\"country_code\":\"US\"}]}"), "NC");
            Check("place search prefers the state asked for", pick.HasValue && Near(pick.Value.Lat, 35.4868) && pick.Value.Place == "Cornelius, NC", pick?.Place ?? "none");
        }

        static void Parsers()
        {
            var sky = new (string, Sky)[]
            {
                ("Mostly Cloudy", Sky.Cloudy), ("Partly Sunny", Sky.PartlyCloudy), ("Sunny", Sky.Clear), ("Mostly Clear", Sky.PartlyCloudy),
                ("Chance Showers And Thunderstorms", Sky.Thunder), ("Light Rain", Sky.Rain), ("Scattered Showers", Sky.Rain), ("Heavy Rain", Sky.HeavyRain),
                ("Patchy Fog", Sky.Fog), ("Slight Chance Light Snow", Sky.Snow), ("Freezing Rain", Sky.Sleet), ("tsra_hi", Sky.Thunder), ("bkn", Sky.Cloudy),
                ("skc", Sky.Clear), ("", Sky.Unknown),
            };
            var wrong = sky.Where(s => Skies.FromText(s.Item1) != s.Item2).Select(s => s.Item1 + "→" + Skies.FromText(s.Item1)).ToList();
            Check("sky from Weather Service wording", wrong.Count == 0, string.Join(", ", wrong));
            Check("sky from WMO codes", All(Skies.FromWmo(0) == Sky.Clear, Skies.FromWmo(3) == Sky.Cloudy, Skies.FromWmo(63) == Sky.Rain, Skies.FromWmo(82) == Sky.HeavyRain,
                  Skies.FromWmo(95) == Sky.Thunder, Skies.FromWmo(73) == Sky.Snow));

            // api.weather.gov /stations/{id}/observations/latest
            var obs = NwsProvider.ParseObservation(J.Parse(@"{""properties"":{""timestamp"":""2026-11-28T15:56:00+00:00"",""textDescription"":""Mostly Cloudy"",
              ""icon"":""https://api.weather.gov/icons/land/night/bkn?size=medium"",
              ""temperature"":{""unitCode"":""wmoUnit:degC"",""value"":18.3},""windDirection"":{""value"":220},
              ""windSpeed"":{""unitCode"":""wmoUnit:km_h-1"",""value"":18},""windGust"":{""value"":null},
              ""barometricPressure"":{""value"":101730},""seaLevelPressure"":{""value"":101690},
              ""relativeHumidity"":{""value"":64.2},""windChill"":{""value"":null},""heatIndex"":{""value"":null},
              ""precipitationLastHour"":{""value"":null}}}"));
            Check("Weather Service observation", All(Near(obs.TempC, 18.3), Near(obs.WindMS, 5.0), !obs.GustMS.HasValue, Near(obs.PressureHPa, 1016.9), Near(obs.Humidity, 64.2),
                  obs.Sky == Sky.Cloudy, !obs.IsDay, obs.ObservedAt.HasValue), obs.TempC + " " + obs.WindMS + " " + obs.PressureHPa + " " + obs.Sky + " " + obs.ObservedAt);
            Check("icon code", NwsProvider.IconCode("https://api.weather.gov/icons/land/day/tsra_hi,40?size=medium") == "tsra_hi");

            // api.weather.gov /gridpoints/…/forecast/hourly
            var hourly = NwsProvider.ParseHourly(J.Parse(@"{""properties"":{""periods"":[
              {""number"":1,""startTime"":""2026-11-28T11:00:00-05:00"",""isDaytime"":true,""temperature"":64,""temperatureUnit"":""F"",
               ""probabilityOfPrecipitation"":{""unitCode"":""wmoUnit:percent"",""value"":20},""windSpeed"":""10 mph"",""shortForecast"":""Partly Sunny""},
              {""number"":2,""startTime"":""2026-11-28T12:00:00-05:00"",""isDaytime"":true,""temperature"":66,""temperatureUnit"":""F"",
               ""probabilityOfPrecipitation"":{""unitCode"":""wmoUnit:percent"",""value"":null},""windSpeed"":""12 mph"",""shortForecast"":""Chance Rain Showers""}]}}"));
            var hs = hourly.Hours;
            Check("Weather Service hourly forecast", All(hs.Count == 2, hs.Count == 2 && Near(hs[0].TempC, 17.78), hs.Count == 2 && Near(hs[0].Pop, 20), hs.Count == 2 && !hs[1].Pop.HasValue,
                  hs.Count == 2 && hs[1].Sky == Sky.Rain, hourly.First?.Sky == Sky.PartlyCloudy, hourly.First?.Day == true,
                  hs.Count == 2 && Near((hs[1].Time - hs[0].Time).TotalSeconds, 3600), hs.Count == 2 && hs[0].Time == new DateTime(2026, 11, 28, 16, 0, 0, DateTimeKind.Utc)),
                  hs.Count + " hours" + (hs.Count > 0 ? ", first at " + hs[0].Time.ToString("o") : ""));
            var merged = NwsProvider.Merge(new WeatherNow(), hs, hourly.First, "Myrtle Beach, SC");
            Check("a silent station falls back to the forecast", All(Near(merged.Now.TempC, 17.78), merged.Now.Sky == Sky.PartlyCloudy, merged.Place == "Myrtle Beach, SC"));

            // api.weather.gov /alerts/active?point=…
            var alerts = NwsProvider.ParseAlerts(J.Parse(@"{""features"":[
              {""properties"":{""event"":""Tornado Warning"",""status"":""Actual"",""messageType"":""Alert"",""headline"":""Tornado Warning issued"",""expires"":""2026-11-28T17:00:00-05:00"",""ends"":""2026-11-28T16:45:00-05:00""}},
              {""properties"":{""event"":""Rip Current Statement"",""status"":""Actual"",""messageType"":""Update"",""headline"":""Rip Current Statement"",""expires"":""2026-11-29T00:00:00-05:00"",""ends"":null}},
              {""properties"":{""event"":""Flood Warning"",""status"":""Actual"",""messageType"":""Cancel"",""headline"":""cancelled"",""expires"":""2026-11-28T17:00:00-05:00""}},
              {""properties"":{""event"":""Severe Thunderstorm Warning"",""status"":""Test"",""messageType"":""Alert"",""headline"":""test""}}]}"));
            Check("Weather Service alerts", alerts.Count == 2 && All(alerts[0].WarningCode == "TOR", alerts[1].WarningCode == null, alerts[0].Expires.HasValue,
                  alerts[0].Expires == new DateTime(2026, 11, 28, 21, 45, 0, DateTimeKind.Utc), alerts[0].Expires < alerts[1].Expires), alerts.Count + " alerts");
            string Code(string e) => new WeatherAlert { Event = e }.WarningCode;
            Check("warning codes", All(Code("Severe Thunderstorm Warning") == "SVR", Code("Flash Flood Warning") == "FFW", Code("Hurricane Warning") == "HUR",
                  Code("Tornado Watch") == null, Code("Wind Advisory") == null));

            // api.open-meteo.com /v1/forecast (timeformat=unixtime, wind in m/s)
            const long t0 = 1795878000;
            var om = OpenMeteoProvider.Parse(J.Parse(("{'current':{'time':T0,'temperature_2m':12.4,'relative_humidity_2m':71,'apparent_temperature':10.9,'is_day':0," +
                "'precipitation':0.0,'weather_code':3,'pressure_msl':1009.6,'wind_speed_10m':4.2,'wind_gusts_10m':9.8,'wind_direction_10m':250}," +
                "'hourly':{'time':[T0,T1,T2],'temperature_2m':[12.4,12.0,11.1],'precipitation_probability':[10,55,80],'weather_code':[3,61,63]}," +
                "'minutely_15':{'time':[T0,M1,M2,M3],'precipitation':[0.0,0.0,0.3,0.6]},'daily':{'time':[T0],'precipitation_sum':[1.8]}}")
                .Replace('\'', '"').Replace("T0", t0.ToString()).Replace("T1", (t0 + 3600).ToString()).Replace("T2", (t0 + 7200).ToString())
                .Replace("M1", (t0 + 900).ToString()).Replace("M2", (t0 + 1800).ToString()).Replace("M3", (t0 + 2700).ToString())), Unix(t0 + 300));
            Check("Open-Meteo forecast", om != null && All(Near(om.Now.TempC, 12.4), Near(om.Now.FeelsC, 10.9), Near(om.Now.GustMS, 9.8), om.Now.Sky == Sky.Cloudy, !om.Now.IsDay,
                  om.Hours.Count == 3, om.Hours.Count == 3 && om.Hours[2].Sky == Sky.Rain, Near(om.Now.RainRateMMH, 0), Near(om.Now.RainTodayMM, 1.8), om.MinutesToRain == 25),
                  om == null ? "nothing parsed" : om.Now.TempC + " " + om.Hours.Count + " hours, rain in " + om.MinutesToRain);
            string keyed = new OpenMeteoProvider(" abc123 ").Url(51.5, -0.12), free = new OpenMeteoProvider().Url(51.5, -0.12);
            Check("Open-Meteo key switches to the customer endpoint", All(keyed.StartsWith("https://customer-api.open-meteo.com/"), keyed.Contains("apikey=abc123"),
                  free.StartsWith("https://api.open-meteo.com/"), !free.Contains("apikey")), keyed);
        }

        static void Stations()
        {
            // Tempest hub broadcasts (the layouts in WeatherFlow's UDP reference)
            var tempest = new TempestState();
            var now = Unix(1588948700);
            var a = tempest.Apply(@"{""serial_number"":""ST-00000512"",""type"":""obs_st"",""hub_sn"":""HB-00013030"",
              ""obs"":[[1588948614,0.18,0.22,0.27,144,6,1017.57,22.37,50.26,328,0.03,3,0.25,1,7,2,2.410,1]],""firmware_revision"":129}", now);
            var r = tempest.Reading;
            Check("Tempest observation", All(a, Near(r.TempC, 22.37), Near(r.Humidity, 50.26), Near(r.PressureHPa, 1017.57), Near(r.WindMS, 0.22), Near(r.GustMS, 0.27),
                  Near(r.RainRateMMH, 15), Near(r.RainTodayMM, 0.25), tempest.Serial == "ST-00000512"), r.TempC + " " + r.RainRateMMH + " " + tempest.Serial);
            tempest.Apply(@"{""serial_number"":""ST-00000512"",""type"":""rapid_wind"",""hub_sn"":""HB-00013030"",""ob"":[1588948620,2.3,128]}", now);
            Check("Tempest rapid wind", All(Near(r.WindMS, 2.3), Near(r.WindDir, 128), Near(r.GustMS, 2.3)));
            tempest.Apply(@"{""serial_number"":""ST-00000512"",""type"":""evt_strike"",""hub_sn"":""HB-00013030"",""evt"":[1588948650,27,3848]}", now);
            Check("Tempest lightning strike", tempest.Strikes.Count == 1 && Near(tempest.Strikes[0].Km, 27));
            Check("Tempest ignores other chatter", !tempest.Apply(@"{""type"":""hub_status"",""serial_number"":""HB-00013030"",""uptime"":1670133}", now) && !tempest.Apply("not json", now));

            // with a station ID: only that station's serials count
            var mine = new TempestState();
            var only = new HashSet<string> { "ST-00000512", "HB-00013030" };
            var other = mine.Apply(@"{""serial_number"":""ST-00099999"",""type"":""rapid_wind"",""hub_sn"":""HB-00099999"",""ob"":[1588948620,9.9,10]}", now, only);
            var own = mine.Apply(@"{""serial_number"":""ST-00000512"",""type"":""rapid_wind"",""hub_sn"":""HB-00013030"",""ob"":[1588948620,2.3,128]}", now, only);
            Check("Tempest keeps to its own station", !other && own && Near(mine.Reading.WindMS, 2.3));
            // Tempest's online service (observations/station/<id> and stations/<id>)
            var cloud = new TempestCloudState();
            var obs = J.Parse(@"{""station_id"":12345,""station_name"":""Back Yard"",""latitude"":35.4868,""longitude"":-80.8601,
              ""status"":{""status_code"":0,""status_message"":""SUCCESS""},""station_units"":{""units_temp"":""f""},
              ""obs"":[{""timestamp"":1588948614,""air_temperature"":22.4,""station_pressure"":990.1,""sea_level_pressure"":1017.6,
                ""relative_humidity"":50,""precip"":0.25,""precip_accum_local_day"":3.5,""wind_avg"":2.1,""wind_direction"":144,""wind_gust"":4.0,
                ""feels_like"":22.9,""lightning_strike_last_epoch"":1588948000,""lightning_strike_last_distance"":12}]}");
            var got = cloud.Apply(obs, now);
            var cr = cloud.Reading;
            Check("Tempest online observation", All(got, Near(cr.TempC, 22.4), Near(cr.Humidity, 50), Near(cr.PressureHPa, 1017.6), Near(cr.WindMS, 2.1), Near(cr.GustMS, 4.0),
                  Near(cr.RainRateMMH, 15), Near(cr.RainTodayMM, 3.5), Near(cr.FeelsC, 22.9), cloud.Name == "Back Yard",
                  cloud.Coordinate.HasValue && Near(cloud.Coordinate.Value.Lat, 35.4868), cloud.Strikes.Count == 1));
            Check("Tempest online refusal", TempestCloudState.Refusal(J.Parse(@"{""status"":{""status_code"":401,""status_message"":""UNAUTHORIZED""}}")) == "UNAUTHORIZED"
                  && TempestCloudState.Refusal(obs) == null);
            var meta = J.Parse(@"{""stations"":[{""station_id"":12345,""devices"":[{""serial_number"":""HB-00013030""},{""serial_number"":""ST-00000512""}]}],""status"":{""status_code"":0}}");
            Check("Tempest station serials", TempestCloudState.Serials(meta).SetEquals(new[] { "HB-00013030", "ST-00000512" }));

            // Ecowitt gateway, set to US units, with the lightning sensor
            var eco = new EcowittState();
            var e1 = eco.Apply(J.Parse(@"{""common_list"":[{""id"":""0x02"",""val"":""64.4"",""unit"":""F""},{""id"":""0x07"",""val"":""79%""},{""id"":""0x03"",""val"":""57.7"",""unit"":""F""},
               {""id"":""0x0B"",""val"":""4.47 mph""},{""id"":""0x0C"",""val"":""11.2 mph""},{""id"":""0x0A"",""val"":""220""}],
             ""rain"":[{""id"":""0x0D"",""val"":""0.00 in""},{""id"":""0x0E"",""val"":""0.30 in/Hr""},{""id"":""0x10"",""val"":""0.12 in""}],
             ""wh25"":[{""intemp"":""71.2"",""unit"":""F"",""inhumi"":""45%"",""abs"":""29.80 inHg"",""rel"":""29.92 inHg""}],
             ""lightning"":[{""distance"":""8.7 mi"",""timestamp"":""--/--/---- --:--:--"",""count"":""0"",""battery"":""5""}]}"), now);
            var er = eco.Reading;
            Check("Ecowitt live data (US units)", All(e1, Near(er.TempC, 18.0), Near(er.Humidity, 79), Near(er.WindMS, 2.0, 0.01), Near(er.GustMS, 5.0, 0.01), Near(er.RainRateMMH, 7.62),
                  Near(er.RainTodayMM, 3.05, 0.01), Near(er.PressureHPa, 1013.2, 0.1), eco.HasLightning, eco.Strikes.Count == 0),
                  er.TempC + " " + er.WindMS + " " + er.RainRateMMH + " " + er.PressureHPa + " strikes " + eco.Strikes.Count);
            eco.Apply(J.Parse(@"{""common_list"":[{""id"":""0x02"",""val"":""17.7"",""unit"":""C""},{""id"":""0x0B"",""val"":""1.6 m/s""}],
             ""lightning"":[{""distance"":""12 km"",""timestamp"":""--/--/---- --:--:--"",""count"":""1"",""battery"":""5""}]}"), now.AddSeconds(30));
            Check("Ecowitt metric units and a new strike", All(Near(er.TempC, 17.7), Near(er.WindMS, 1.6), eco.Strikes.Count == 1, eco.Strikes.Count == 1 && Near(eco.Strikes[0].Km, 12)),
                  er.TempC + " " + eco.Strikes.Count);
            Check("Ecowitt rejects another device's reply", !new EcowittState().Apply(J.Parse(@"{""data"":{""conditions"":[]}}"), now));

            // Davis WeatherLink Live
            var davis = DavisParser.Parse(J.Parse(@"{""data"":{""did"":""001D0A700002"",""ts"":1531754005,""conditions"":[
              {""lsid"":48308,""data_structure_type"":1,""txid"":1,""temp"":62.7,""hum"":1.1,""dew_point"":-0.3,""heat_index"":5.5,""wind_chill"":6.0,
               ""wind_speed_last"":2,""wind_dir_last"":201,""wind_speed_hi_last_10_min"":8,""rain_size"":1,""rain_rate_last"":30,""rainfall_daily"":63},
              {""lsid"":3187671188,""data_structure_type"":4,""temp_in"":78.0,""hum_in"":41.1},
              {""lsid"":48307,""data_structure_type"":3,""bar_sea_level"":30.008,""bar_trend"":null,""bar_absolute"":30.008}]},""error"":null}"), now);
            Check("Davis WeatherLink Live", davis != null && All(Near(davis.TempC, 17.06), Near(davis.WindMS, 0.894, 0.01), Near(davis.GustMS, 3.576, 0.01), Near(davis.RainRateMMH, 7.62),
                  Near(davis.RainTodayMM, 16.0, 0.01), Near(davis.PressureHPa, 1016.2, 0.1)), davis == null ? "nothing parsed" : davis.TempC + " " + davis.WindMS + " " + davis.PressureHPa);
            Check("Davis rejects another device's reply", DavisParser.Parse(J.Parse(@"{""common_list"":[]}"), now) == null);
        }

        static void Ladder()
        {
            var t0 = Unix(1800000000);
            LadderInput Input(double at = 0, double? temp = 22, Sky sky = Sky.Clear, Action<LadderInput> change = null)
            {
                var i = new LadderInput { Now = t0.AddSeconds(at) };
                i.Current = new WeatherNow { TempC = temp, Sky = sky, Humidity = 50, WindMS = 2 };
                i.UpdatedAt = i.Now;
                change?.Invoke(i);
                return i;
            }
            var tornado = new WeatherAlert { Event = "Tornado Warning", Expires = t0.AddSeconds(1800) };
            var advisory = new WeatherAlert { Event = "Wind Advisory", Expires = t0.AddSeconds(7200) };
            const StationCaps allCaps = StationCaps.Temperature | StationCaps.Wind | StationCaps.Rain | StationCaps.Lightning | StationCaps.Pressure;
            LightningStrike Strike(double ago, double km) => new LightningStrike { Time = t0.AddSeconds(-ago), Km = km };
            string D(WeatherTile x) => x.Rung + " " + x.Glyph + " “" + x.Text + "” " + x.Tint + (x.Dot ? " dot" : "") + (x.Dim ? " dim" : "") + ", " + x.Reason;

            var l = new WeatherLadder();
            var t = l.Evaluate(Input());
            Check("baseline: glyph and temperature", All(t.Rung == WeatherRung.Baseline, t.Text == "72°", t.Glyph == WeatherGlyph.Sun, !t.Dot, !t.Dim, t.Tint == WeatherTint.Plain), D(t));
            t = l.Evaluate(Input(change: i => i.Current.IsDay = false));
            Check("baseline at night", t.Glyph == WeatherGlyph.Moon);

            // warnings outrank everything, and what they outrank becomes the dot
            t = l.Evaluate(Input(change: i => { i.Alerts = new List<WeatherAlert> { advisory, tornado }; i.Station = allCaps; i.Strikes = new List<LightningStrike> { Strike(60, 5) }; }));
            Check("a tornado warning takes the tile", All(t.Rung == WeatherRung.Warning, t.Text == "TOR", t.Glyph == WeatherGlyph.Tornado, t.Tint == WeatherTint.Red, t.Dot, t.Active.Count == 3), D(t));
            t = l.Evaluate(Input(1900, change: i => i.Alerts = new List<WeatherAlert> { tornado }));
            Check("a warning clears when it expires", t.Rung == WeatherRung.Baseline && !t.Dot, D(t));

            // lightning: needs a station that senses it, shows the closest recent strike, holds 30 minutes
            l = new WeatherLadder();
            var strike = Strike(120, 5);
            t = l.Evaluate(Input(change: i => { i.Station = allCaps; i.Strikes = new List<LightningStrike> { strike, Strike(30, 9) }; }));
            Check("lightning takes the tile", All(t.Rung == WeatherRung.Lightning, t.Text == "3mi", t.Tint == WeatherTint.Yellow, t.Reason.Contains("2 min ago")), D(t));
            t = l.Evaluate(Input(20 * 60, change: i => { i.Station = allCaps; i.Strikes = new List<LightningStrike> { strike }; }));
            Check("lightning holds for 30 minutes", t.Rung == WeatherRung.Lightning, D(t));
            t = l.Evaluate(Input(31 * 60, change: i => { i.Station = allCaps; i.Strikes = new List<LightningStrike> { strike }; }));
            Check("lightning lets go after 30 minutes", t.Rung == WeatherRung.Baseline, D(t));
            t = l.Evaluate(Input(change: i => { i.Station = StationCaps.Temperature | StationCaps.Wind; i.Strikes = new List<LightningStrike> { strike }; }));
            Check("no lightning rung without a lightning sensor", t.Rung == WeatherRung.Baseline);
            t = l.Evaluate(Input(change: i => { i.Station = allCaps; i.Strikes = new List<LightningStrike> { Strike(60, 30) }; }));
            Check("distant lightning is ignored", t.Rung == WeatherRung.Baseline);
            l.Settings.Units = WeatherUnits.Metric;
            t = l.Evaluate(Input(change: i => { i.Station = allCaps; i.Strikes = new List<LightningStrike> { strike }; }));
            Check("metric lightning distance", t.Text == "5km", t.Text);

            // wind: enters at 30 mph, stays down to 25, then holds 10 minutes
            l = new WeatherLadder();
            t = l.Evaluate(Input(change: i => i.Current.GustMS = 13));
            Check("29 mph gusts don't trip the wind rung", t.Rung == WeatherRung.Baseline, D(t));
            t = l.Evaluate(Input(10, change: i => i.Current.GustMS = 14));
            Check("31 mph gusts take the tile", All(t.Rung == WeatherRung.Wind, t.Text == "31", t.Glyph == WeatherGlyph.Wind), D(t));
            t = l.Evaluate(Input(20, change: i => i.Current.GustMS = 12));
            Check("wind stays above its exit threshold", t.Rung == WeatherRung.Wind && t.Text == "27", D(t));
            t = l.Evaluate(Input(30, change: i => i.Current.GustMS = 10));
            Check("wind holds after dropping", t.Rung == WeatherRung.Wind, D(t));
            t = l.Evaluate(Input(30 + 11 * 60, change: i => i.Current.GustMS = 10));
            Check("wind lets go after 10 calm minutes", t.Rung == WeatherRung.Baseline, D(t));

            // rain: heavy rain shows its rate, light rain only changes the glyph, rain on the way shows a chance or a countdown
            l = new WeatherLadder();
            t = l.Evaluate(Input(change: i => i.Current.RainRateMMH = 10));
            Check("heavy rain takes the tile", All(t.Rung == WeatherRung.HeavyRain, t.Text == "0.4\"", t.Glyph == WeatherGlyph.HeavyRain), D(t));
            l = new WeatherLadder();
            t = l.Evaluate(Input(change: i => i.Current.RainRateMMH = 1));
            Check("light rain changes the glyph only", All(t.Rung == WeatherRung.Baseline, t.Text == "72°", t.Glyph == WeatherGlyph.Rain), D(t));
            t = l.Evaluate(Input(change: i => i.NextHourPop = 70));
            Check("rain likely within the hour", All(t.Rung == WeatherRung.RainSoon, t.Text == "70%", t.Glyph == WeatherGlyph.Umbrella), D(t));
            t = l.Evaluate(Input(60, change: i => i.NextHourPop = 55));
            Check("rain chance stays above its exit threshold", t.Rung == WeatherRung.RainSoon, D(t));
            t = l.Evaluate(Input(120, change: i => { i.NextHourPop = 70; i.MinutesToRain = 12; }));
            Check("a countdown when the source has 15-minute data", t.Rung == WeatherRung.RainSoon && t.Text == "12m", D(t));
            t = l.Evaluate(Input(180, sky: Sky.Rain, change: i => i.NextHourPop = 90));
            Check("no 'rain soon' while it's raining", t.Rung == WeatherRung.Baseline && t.Glyph == WeatherGlyph.Rain, D(t));

            // dangerous temperatures show the feels-like figure
            l = new WeatherLadder();
            t = l.Evaluate(Input(temp: 36, change: i => i.Current.Humidity = 60));
            Check("heat index takes the tile", All(t.Rung == WeatherRung.Temperature, t.Text == "119°", t.Tint == WeatherTint.Amber), D(t));
            l = new WeatherLadder();
            t = l.Evaluate(Input(temp: -12, change: i => i.Current.WindMS = 8));
            Check("wind chill takes the tile", All(t.Rung == WeatherRung.Temperature, t.Text == "-7°", t.Tint == WeatherTint.Blue, t.Glyph == WeatherGlyph.ThermoCold), D(t));
            l = new WeatherLadder();
            t = l.Evaluate(Input(temp: -5, change: i => i.Current.WindMS = 0));
            Check("a freeze takes the tile", All(t.Rung == WeatherRung.Temperature, t.Text == "23°", t.Glyph == WeatherGlyph.Snowflake), D(t));
            t = l.Evaluate(Input(60, temp: 0.5, change: i => i.Current.WindMS = 0));
            Check("a freeze stays within its margin", t.Rung == WeatherRung.Temperature, D(t));
            t = l.Evaluate(Input(120 + 11 * 60, temp: 4, change: i => i.Current.WindMS = 0));
            Check("a freeze lets go once it warms", t.Rung == WeatherRung.Baseline && t.Text == "39°", D(t));

            // advisories, stale data, the user's switches
            l = new WeatherLadder();
            t = l.Evaluate(Input(change: i => i.Alerts = new List<WeatherAlert> { advisory }));
            Check("an advisory is a dot, not a number", All(t.Rung == WeatherRung.Baseline, t.Text == "72°", t.Dot), D(t));
            t = l.Evaluate(Input(change: i => i.UpdatedAt = t0.AddSeconds(-30 * 60)));
            Check("stale after 20 minutes", t.Dim && t.Text == "72°", D(t));
            t = l.Evaluate(Input(change: i => i.UpdatedAt = t0.AddSeconds(-2 * 3600)));
            Check("blank after an hour", t.Dim && t.Text == "--°", D(t));
            t = l.Evaluate(Input(change: i => { i.Current = null; i.UpdatedAt = null; i.Alerts = new List<WeatherAlert> { tornado }; }));
            Check("a warning shows even with no reading", t.Rung == WeatherRung.Warning && t.Text == "TOR", D(t));
            l.Settings.TemperatureOnly = true;
            t = l.Evaluate(Input(change: i => i.Alerts = new List<WeatherAlert> { tornado }));
            Check("temperature only: pinned, with the dot", All(t.Rung == WeatherRung.Baseline, t.Text == "72°", t.Dot), D(t));
            l = new WeatherLadder();
            l.Settings.Disabled = new HashSet<WeatherRung> { WeatherRung.Wind };
            t = l.Evaluate(Input(change: i => i.Current.GustMS = 20));
            Check("a rung switched off never takes the tile", t.Rung == WeatherRung.Baseline, D(t));
        }
    }
}
