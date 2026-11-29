using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace BoostBar
{
    // The weather gauge's data model and the priority ladder that decides what the strip's tile shows: a port of the
    // Mac's WeatherModel.swift, with the same thresholds and hold times. Nothing here touches the screen or the
    // network, so `BoostBar --weather-selftest` can check it.

    /// What the sky is doing, reduced to what the tile has a glyph for.
    enum Sky { Clear, PartlyCloudy, Cloudy, Fog, Drizzle, Rain, HeavyRain, Thunder, Snow, Sleet, Windy, Unknown }

    /// The tile's glyphs (drawn as shapes by StripRenderer: Windows has no weather symbol font to lean on).
    enum WeatherGlyph
    {
        Sun, Moon, CloudSun, CloudMoon, Cloud, Fog, Drizzle, Rain, HeavyRain, Thunder, Snow, Sleet, Wind,
        Tornado, Hurricane, Warning, Bolt, Umbrella, ThermoHot, ThermoCold, Snowflake,
    }

    static class Skies
    {
        public static bool IsWet(this Sky s) => s == Sky.Drizzle || s == Sky.Rain || s == Sky.HeavyRain || s == Sky.Thunder || s == Sky.Snow || s == Sky.Sleet;

        public static WeatherGlyph Glyph(this Sky s, bool day)
        {
            switch (s)
            {
                case Sky.Clear: return day ? WeatherGlyph.Sun : WeatherGlyph.Moon;
                case Sky.PartlyCloudy: return day ? WeatherGlyph.CloudSun : WeatherGlyph.CloudMoon;
                case Sky.Fog: return WeatherGlyph.Fog;
                case Sky.Drizzle: return WeatherGlyph.Drizzle;
                case Sky.Rain: return WeatherGlyph.Rain;
                case Sky.HeavyRain: return WeatherGlyph.HeavyRain;
                case Sky.Thunder: return WeatherGlyph.Thunder;
                case Sky.Snow: return WeatherGlyph.Snow;
                case Sky.Sleet: return WeatherGlyph.Sleet;
                case Sky.Windy: return WeatherGlyph.Wind;
                default: return WeatherGlyph.Cloud;
            }
        }

        public static string Title(this Sky s)
        {
            switch (s)
            {
                case Sky.Clear: return "Clear";
                case Sky.PartlyCloudy: return "Partly cloudy";
                case Sky.Cloudy: return "Cloudy";
                case Sky.Fog: return "Fog";
                case Sky.Drizzle: return "Drizzle";
                case Sky.Rain: return "Rain";
                case Sky.HeavyRain: return "Heavy rain";
                case Sky.Thunder: return "Thunderstorm";
                case Sky.Snow: return "Snow";
                case Sky.Sleet: return "Sleet";
                case Sky.Windy: return "Windy";
                default: return "—";
            }
        }

        /// From a National Weather Service icon code or description ("tsra_hi", "Mostly Cloudy", "Light Rain and Fog").
        public static Sky FromText(string raw)
        {
            var t = (raw ?? "").ToLowerInvariant();
            bool Has(params string[] words) => words.Any(w => t.Contains(w));
            if (Has("thunder", "tsra", "tornado", "hurricane", "tropical")) return Sky.Thunder;
            if (Has("sleet", "freezing", "fzra", "ice", "wintry")) return Sky.Sleet;
            if (Has("snow", "blizzard", "flurr")) return Sky.Snow;
            if (Has("heavy rain")) return Sky.HeavyRain;
            if (Has("drizzle")) return Sky.Drizzle;
            if (Has("rain", "shower")) return Sky.Rain;
            if (Has("fog", "haze", "smoke", "mist", "dust")) return Sky.Fog;
            if (Has("wind", "breezy", "blustery")) return Sky.Windy;
            if (Has("partly", "mostly sunny", "mostly clear", "few", "sct")) return Sky.PartlyCloudy;
            if (Has("cloud", "overcast", "bkn", "ovc")) return Sky.Cloudy;
            if (Has("sunny", "clear", "fair", "skc", "hot", "cold")) return Sky.Clear;
            return Sky.Unknown;
        }

        /// From a WMO weather code (Open-Meteo).
        public static Sky FromWmo(int code)
        {
            if (code == 0) return Sky.Clear;
            if (code == 1 || code == 2) return Sky.PartlyCloudy;
            if (code == 3) return Sky.Cloudy;
            if (code == 45 || code == 48) return Sky.Fog;
            if (code >= 51 && code <= 55) return Sky.Drizzle;
            if (code == 56 || code == 57 || code == 66 || code == 67) return Sky.Sleet;
            if (code == 61 || code == 63 || code == 80 || code == 81) return Sky.Rain;
            if (code == 65 || code == 82) return Sky.HeavyRain;
            if ((code >= 71 && code <= 77) || code == 85 || code == 86) return Sky.Snow;
            if (code >= 95 && code <= 99) return Sky.Thunder;
            return Sky.Unknown;
        }
    }

    /// Current conditions, in SI units throughout (°C, m/s, hPa, mm). A null field is one the source doesn't report.
    class WeatherNow
    {
        public double? TempC, FeelsC, Humidity, WindMS, GustMS, WindDir, PressureHPa, RainRateMMH, RainTodayMM;
        public Sky Sky = Sky.Unknown;
        public bool IsDay = true;
        public DateTime? ObservedAt;

        public WeatherNow Clone() => (WeatherNow)MemberwiseClone();

        /// Station readings laid over a forecast provider's: whatever the station measures wins.
        public WeatherNow Overlaid(WeatherNow s)
        {
            var o = Clone();
            if (s.TempC.HasValue) { o.TempC = s.TempC; o.FeelsC = s.FeelsC ?? WMath.FeelsLike(s.TempC.Value, s.Humidity ?? Humidity, s.WindMS ?? WindMS); }
            if (s.Humidity.HasValue) o.Humidity = s.Humidity;
            if (s.WindMS.HasValue) o.WindMS = s.WindMS;
            if (s.GustMS.HasValue) o.GustMS = s.GustMS;
            if (s.WindDir.HasValue) o.WindDir = s.WindDir;
            if (s.PressureHPa.HasValue) o.PressureHPa = s.PressureHPa;
            if (s.RainRateMMH.HasValue) o.RainRateMMH = s.RainRateMMH;
            if (s.RainTodayMM.HasValue) o.RainTodayMM = s.RainTodayMM;
            if (s.ObservedAt.HasValue) o.ObservedAt = s.ObservedAt;
            return o;
        }
    }

    /// One hour of forecast.
    class WeatherHour { public DateTime Time; public double TempC; public double? Pop; public Sky Sky = Sky.Unknown; }

    class WeatherAlert
    {
        public string Event = "", Headline = "";
        public DateTime? Expires;

        /// The short code the tile shows for a life-safety warning, or null for anything lesser (a watch, an advisory).
        public string WarningCode
        {
            get
            {
                var e = Event.ToLowerInvariant();
                if (!e.Contains("warning")) return null;
                if (e.Contains("tornado")) return "TOR";
                if (e.Contains("severe thunderstorm")) return "SVR";
                if (e.Contains("flash flood")) return "FFW";
                if (e.Contains("hurricane")) return "HUR";
                if (e.Contains("storm surge")) return "SRG";
                if (e.Contains("extreme wind")) return "EWW";
                if (e.Contains("tsunami")) return "TSU";
                return null;
            }
        }
    }

    /// A lightning strike a station reported.
    class LightningStrike { public DateTime Time; public double Km; }

    /// Which readings a station can supply; the ladder skips rungs the active station can't feed.
    [Flags] enum StationCaps { None = 0, Temperature = 1, Wind = 2, Rain = 4, Lightning = 8, Pressure = 16 }

    enum WeatherUnits { US = 0, Metric = 1 }

    static class WMath
    {
        public static readonly CultureInfo C = CultureInfo.InvariantCulture;
        public static double CToF(double c) => c * 9 / 5 + 32;
        public static double FToC(double f) => (f - 32) * 5 / 9;
        public const double MphPerMS = 2.2369362921, KmhPerMS = 3.6, MiPerKm = 0.6213711922, MmPerInch = 25.4, HPaPerInHg = 33.8638866667;

        /// Heat index above 80 °F with 40% humidity or more, wind chill at or below 50 °F with a breeze, otherwise the
        /// air temperature (the US National Weather Service's formulas).
        public static double FeelsLike(double tempC, double? humidity, double? windMS)
        {
            var f = CToF(tempC);
            if (f >= 80 && humidity.HasValue && humidity.Value >= 40)
            {
                var rh = humidity.Value;
                var hi = -42.379 + 2.04901523 * f + 10.14333127 * rh - 0.22475541 * f * rh - 0.00683783 * f * f
                    - 0.05481717 * rh * rh + 0.00122874 * f * f * rh + 0.00085282 * f * rh * rh - 0.00000199 * f * f * rh * rh;
                return FToC(Math.Max(hi, f));
            }
            if (f <= 50 && windMS.HasValue && windMS.Value * MphPerMS >= 3)
            {
                var v = Math.Pow(windMS.Value * MphPerMS, 0.16);
                return FToC(Math.Min(f, 35.74 + 0.6215 * f - 35.75 * v + 0.4275 * f * v));
            }
            return tempC;
        }

        public static string Compass(double deg)
        {
            string[] names = { "N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW" };
            var i = (int)Math.Round(deg / 22.5, MidpointRounding.AwayFromZero) % 16;
            return names[(i + 16) % 16];
        }

        public static string N(double v, string fmt = "0") { var s = v.ToString(fmt, C); return s == "-0" ? "0" : s; }
    }

    /// Formats SI readings in the user's units.
    class WFormat
    {
        public WeatherUnits Units;
        public WFormat(WeatherUnits u) { Units = u; }
        bool US => Units == WeatherUnits.US;

        public string Temp(double c) => WMath.N(US ? WMath.CToF(c) : c) + "°";
        public double SpeedValue(double ms) => ms * (US ? WMath.MphPerMS : WMath.KmhPerMS);
        public string SpeedUnit => US ? "mph" : "km/h";
        public string Speed(double ms) => WMath.N(SpeedValue(ms)) + " " + SpeedUnit;
        public string DistanceShort(double km) => US ? WMath.N(Math.Max(1, Math.Round(km * WMath.MiPerKm))) + "mi" : WMath.N(Math.Max(1, Math.Round(km))) + "km";
        public string Distance(double km) => US ? WMath.N(Math.Max(1, Math.Round(km * WMath.MiPerKm))) + " mi" : WMath.N(Math.Max(1, Math.Round(km))) + " km";
        /// Rain rate for the tile: 1.2" or 30mm (per hour).
        public string RateShort(double mmh) => US ? WMath.N(mmh / WMath.MmPerInch, "0.0") + "\"" : WMath.N(mmh) + "mm";
        public string Rate(double mmh) => US ? WMath.N(mmh / WMath.MmPerInch, "0.00") + " in/h" : WMath.N(mmh, "0.0") + " mm/h";
        public string Rain(double mm) => US ? WMath.N(mm / WMath.MmPerInch, "0.00") + " in" : WMath.N(mm, "0.0") + " mm";
        public string Pressure(double hPa) => US ? WMath.N(hPa / WMath.HPaPerInHg, "0.00") + " inHg" : WMath.N(hPa) + " hPa";
    }

    // ---------------------------------------------------------------- the priority ladder

    /// The rungs of the ladder, most urgent first. The highest active rung is what the tile shows.
    enum WeatherRung { Warning = 1, Lightning, HeavyRain, Wind, RainSoon, Temperature, Advisory, Baseline }

    static class Rungs
    {
        /// Rungs the user can switch off in Settings.
        public static readonly WeatherRung[] Optional =
            { WeatherRung.Warning, WeatherRung.Lightning, WeatherRung.HeavyRain, WeatherRung.Wind, WeatherRung.RainSoon, WeatherRung.Temperature, WeatherRung.Advisory };

        public static string Title(WeatherRung r)
        {
            switch (r)
            {
                case WeatherRung.Warning: return "Life-safety warnings (tornado, severe thunderstorm, flash flood, hurricane)";
                case WeatherRung.Lightning: return "Lightning nearby (needs a station with a lightning sensor)";
                case WeatherRung.HeavyRain: return "Heavy rain right now";
                case WeatherRung.Wind: return "Strong gusts";
                case WeatherRung.RainSoon: return "Rain arriving within the hour";
                case WeatherRung.Temperature: return "Dangerous heat, wind chill or a freeze";
                case WeatherRung.Advisory: return "Watches and advisories (a dot on the glyph)";
                default: return "Temperature";
            }
        }
    }

    enum WeatherTint { Plain, Red, Yellow, Amber, Blue }

    /// What the strip's tile shows.
    class WeatherTile
    {
        public WeatherRung Rung = WeatherRung.Baseline;
        public WeatherGlyph Glyph = WeatherGlyph.Cloud;
        public string Text = "--°";
        public WeatherTint Tint = WeatherTint.Plain;
        /// Something lower on the ladder is also active (it's listed in the hover panel).
        public bool Dot;
        /// No fresh reading for a while.
        public bool Dim;
        /// "Showing lightning: 4 mi, 3 min ago" — why the tile shows what it shows.
        public string Reason = "";
        /// Every active rung, most urgent first, described for the hover panel.
        public List<(WeatherRung Rung, string Text)> Active = new List<(WeatherRung, string)>();
        public WeatherTile Clone() => (WeatherTile)MemberwiseClone();
    }

    class LadderSettings
    {
        public WeatherUnits Units = WeatherUnits.US;
        public HashSet<WeatherRung> Disabled = new HashSet<WeatherRung>();
        /// Pin the tile to glyph + temperature whatever is going on.
        public bool TemperatureOnly;
        public double GustMS = 30 / WMath.MphPerMS;             // 30 mph
        public double LightningKm = 10 / WMath.MiPerKm;         // 10 miles
        public double PopPercent = 60;
        public double HeavyRainMMH = 7.6;                       // 0.3 in an hour: the Weather Service's "heavy"
        public double HeatIndexC = WMath.FToC(100), WindChillC = WMath.FToC(20), FreezeC = 0;
    }

    class LadderInput
    {
        public DateTime Now = DateTime.UtcNow;
        public WeatherNow Current;
        /// When the current conditions last arrived (a fetch that succeeded, or a station packet).
        public DateTime? UpdatedAt;
        public List<WeatherAlert> Alerts = new List<WeatherAlert>();
        /// Chance of precipitation over the coming hour, 0…100.
        public double? NextHourPop;
        /// Minutes until rain starts, from a provider with 15-minute data.
        public int? MinutesToRain;
        public List<LightningStrike> Strikes = new List<LightningStrike>();
        /// null = no station connected.
        public StationCaps? Station;
    }

    /// Decides what the tile shows. It remembers when each rung was last tripped, so a rung escalates at once but only
    /// lets go after its condition has stayed clear for a hold time, and enter and exit thresholds differ: the tile
    /// never flickers at a boundary.
    class WeatherLadder
    {
        public LadderSettings Settings = new LadderSettings();
        readonly Dictionary<WeatherRung, DateTime> lastHeld = new Dictionary<WeatherRung, DateTime>();
        readonly HashSet<WeatherRung> activeRungs = new HashSet<WeatherRung>();
        int coldKind;       // what tripped the temperature rung: 1 heat, 2 wind chill, 3 freeze

        public const double StaleAfter = 20 * 60, DeadAfter = 60 * 60;
        static double Hold(WeatherRung r) => r == WeatherRung.HeavyRain || r == WeatherRung.RainSoon ? 5 * 60 : r == WeatherRung.Wind || r == WeatherRung.Temperature ? 10 * 60 : 0;

        public void Reset() { lastHeld.Clear(); activeRungs.Clear(); coldKind = 0; }

        public WeatherTile Evaluate(LadderInput i)
        {
            var s = Settings;
            var fmt = new WFormat(s.Units);
            var now = i.Now;
            var tile = new WeatherTile();
            var age = i.UpdatedAt.HasValue ? (now - i.UpdatedAt.Value).TotalSeconds : double.PositiveInfinity;
            var dead = i.Current == null || age > DeadAfter;
            tile.Dim = age > StaleAfter;
            var c = dead ? null : i.Current;

            // baseline: glyph + temperature
            var sky = c?.Sky ?? Sky.Unknown;
            if (c?.RainRateMMH != null && c.RainRateMMH.Value > 0.05 && !sky.IsWet())
                sky = c.RainRateMMH.Value >= s.HeavyRainMMH ? Sky.HeavyRain : Sky.Rain;      // the station feels rain the forecast didn't call
            var baseGlyph = sky.Glyph(c?.IsDay ?? true);
            var baseText = c?.TempC != null ? fmt.Temp(c.TempC.Value) : "--°";

            // A rung with hysteresis: `enter` trips it, `stay` keeps it up once tripped, and it lets go only after
            // `stay` has been false for the rung's hold time.
            bool Latched(WeatherRung rung, bool enter, bool stay)
            {
                var was = activeRungs.Contains(rung);
                if (enter || (was && stay)) { lastHeld[rung] = now; activeRungs.Add(rung); return true; }
                if (was && lastHeld.TryGetValue(rung, out var t) && (now - t).TotalSeconds < Hold(rung)) return true;
                activeRungs.Remove(rung);
                return false;
            }

            var found = new List<(WeatherRung Rung, WeatherGlyph Glyph, string Text, WeatherTint Tint, string Why)>();
            bool On(WeatherRung r) => !s.Disabled.Contains(r);

            // 1. life-safety warnings: up at once, down when the warning expires
            var live = i.Alerts.Where(a => !a.Expires.HasValue || a.Expires.Value > now).ToList();
            var warnings = live.Where(a => a.WarningCode != null).ToList();
            if (On(WeatherRung.Warning) && warnings.Count > 0)
            {
                var w = warnings[0]; var code = w.WarningCode;
                var g = code == "TOR" ? WeatherGlyph.Tornado : code == "HUR" ? WeatherGlyph.Hurricane : WeatherGlyph.Warning;
                found.Add((WeatherRung.Warning, g, code, WeatherTint.Red, w.Event + (warnings.Count > 1 ? " (+" + (warnings.Count - 1) + " more)" : "")));
            }

            // 2. lightning: a strike inside the radius, held for 30 minutes after the last one
            if (On(WeatherRung.Lightning) && i.Station.HasValue && (i.Station.Value & StationCaps.Lightning) != 0)
            {
                var near = i.Strikes.Where(k => k.Km <= s.LightningKm && (now - k.Time).TotalSeconds < 30 * 60 && k.Time <= now.AddSeconds(60)).ToList();
                if (near.Count > 0)
                {
                    // the closest in the last 10 minutes, or the most recent one while the hold runs out
                    var last = near.OrderBy(k => k.Time).Last();
                    var recent = near.Where(k => (now - k.Time).TotalSeconds < 10 * 60).ToList();
                    var show = recent.Count > 0 ? recent.OrderBy(k => k.Km).First() : last;
                    var mins = Math.Max(0, (int)((now - show.Time).TotalSeconds / 60));
                    found.Add((WeatherRung.Lightning, WeatherGlyph.Bolt, fmt.DistanceShort(show.Km), WeatherTint.Yellow,
                               "lightning: " + fmt.Distance(show.Km) + ", " + (mins == 0 ? "just now" : mins + " min ago")));
                }
            }

            // 3. heavy rain right now
            if (On(WeatherRung.HeavyRain) && c?.RainRateMMH != null)
            {
                var r = c.RainRateMMH.Value;
                if (Latched(WeatherRung.HeavyRain, r >= s.HeavyRainMMH, r >= s.HeavyRainMMH * 0.65))
                    found.Add((WeatherRung.HeavyRain, WeatherGlyph.HeavyRain, fmt.RateShort(r), WeatherTint.Plain, "heavy rain: " + fmt.Rate(r)));
            }
            else activeRungs.Remove(WeatherRung.HeavyRain);

            // 4. damaging wind
            var gust = c?.GustMS ?? c?.WindMS;
            if (On(WeatherRung.Wind) && gust.HasValue)
            {
                var g = gust.Value;
                if (Latched(WeatherRung.Wind, g >= s.GustMS, g >= s.GustMS - 5 / WMath.MphPerMS))
                    found.Add((WeatherRung.Wind, WeatherGlyph.Wind, WMath.N(fmt.SpeedValue(g)), WeatherTint.Plain, "gusts: " + fmt.Speed(g)));
            }
            else activeRungs.Remove(WeatherRung.Wind);

            // 5. rain arriving soon, while it's dry
            var raining = (c?.RainRateMMH ?? 0) > 0.05 || sky.IsWet();
            if (On(WeatherRung.RainSoon) && !raining && c != null)
            {
                if (i.MinutesToRain.HasValue && i.MinutesToRain.Value > 0 && i.MinutesToRain.Value <= 60)
                {
                    var m = i.MinutesToRain.Value;
                    lastHeld[WeatherRung.RainSoon] = now; activeRungs.Add(WeatherRung.RainSoon);
                    found.Add((WeatherRung.RainSoon, WeatherGlyph.Umbrella, m + "m", WeatherTint.Plain, "rain in about " + m + " min"));
                }
                else if (i.NextHourPop.HasValue && Latched(WeatherRung.RainSoon, i.NextHourPop.Value >= s.PopPercent, i.NextHourPop.Value >= s.PopPercent - 10))
                {
                    var p = WMath.N(i.NextHourPop.Value) + "%";
                    found.Add((WeatherRung.RainSoon, WeatherGlyph.Umbrella, p, WeatherTint.Plain, "rain likely within the hour: " + p));
                }
            }
            else activeRungs.Remove(WeatherRung.RainSoon);

            // 6. dangerous temperature: the feels-like figure replaces the air temperature
            if (On(WeatherRung.Temperature) && c?.TempC != null)
            {
                var t = c.TempC.Value;
                var feels = c.FeelsC ?? WMath.FeelsLike(t, c.Humidity, c.WindMS);
                const double margin = 2 * 5.0 / 9;      // 2 °F
                bool hot = feels >= s.HeatIndexC, chill = feels <= s.WindChillC, frozen = t <= s.FreezeC;
                var stayHot = coldKind == 1 && feels >= s.HeatIndexC - margin;
                var stayChill = coldKind == 2 && feels <= s.WindChillC + margin;
                var stayFrozen = coldKind == 3 && t <= s.FreezeC + margin;
                if (hot) coldKind = 1; else if (chill) coldKind = 2; else if (frozen && !stayHot && !stayChill) coldKind = 3;
                if (Latched(WeatherRung.Temperature, hot || chill || frozen, stayHot || stayChill || stayFrozen))
                {
                    if (coldKind == 1) found.Add((WeatherRung.Temperature, WeatherGlyph.ThermoHot, fmt.Temp(feels), WeatherTint.Amber, "feels like " + fmt.Temp(feels) + " (heat index)"));
                    else if (coldKind == 2) found.Add((WeatherRung.Temperature, WeatherGlyph.ThermoCold, fmt.Temp(feels), WeatherTint.Blue, "feels like " + fmt.Temp(feels) + " (wind chill)"));
                    else found.Add((WeatherRung.Temperature, WeatherGlyph.Snowflake, fmt.Temp(t), WeatherTint.Blue, "freezing: " + fmt.Temp(t)));
                }
                else coldKind = 0;
            }
            else { activeRungs.Remove(WeatherRung.Temperature); coldKind = 0; }

            // 7. watches and advisories: a dot, never the number
            var lesser = live.Where(a => a.WarningCode == null).ToList();
            if (On(WeatherRung.Advisory) && lesser.Count > 0)
                found.Add((WeatherRung.Advisory, baseGlyph, baseText, WeatherTint.Plain, string.Join(", ", lesser.Select(a => a.Event))));

            tile.Active = found.Select(f => (f.Rung, char.ToUpperInvariant(f.Why[0]) + f.Why.Substring(1))).ToList();
            var winners = s.TemperatureOnly ? found.Take(0).ToList() : found.Where(f => f.Rung != WeatherRung.Advisory).ToList();
            if (winners.Count > 0)
            {
                var w = winners[0];
                tile.Rung = w.Rung; tile.Glyph = w.Glyph; tile.Text = w.Text; tile.Tint = w.Tint;
                tile.Reason = "Showing " + w.Why;
                tile.Dot = found.Any(f => f.Rung > w.Rung);
            }
            else
            {
                tile.Rung = WeatherRung.Baseline; tile.Glyph = baseGlyph; tile.Text = baseText;
                tile.Dot = found.Count > 0;
                if (dead) tile.Reason = i.Current == null ? "Waiting for the first reading" : "No fresh reading for over an hour";
            }
            if (dead) tile.Dim = true;
            return tile;
        }
    }
}
