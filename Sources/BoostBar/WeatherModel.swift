import Foundation

// The weather gauge's data model and the priority ladder that decides what the menu bar tile shows.
// Everything here is plain Foundation (no AppKit, no network), so `BoostBar --weather-selftest` can check it.

/// What the sky is doing, reduced to what the tile has a glyph for.
enum SkyCondition: String {
    case clear, partlyCloudy, cloudy, fog, drizzle, rain, heavyRain, thunder, snow, sleet, windy, unknown

    var isWet: Bool { [.drizzle, .rain, .heavyRain, .thunder, .snow, .sleet].contains(self) }

    /// SF Symbol for the tile and the hover panel.
    func symbol(day: Bool) -> String {
        switch self {
        case .clear: return day ? "sun.max.fill" : "moon.stars.fill"
        case .partlyCloudy: return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case .cloudy, .unknown: return "cloud.fill"
        case .fog: return "cloud.fog.fill"
        case .drizzle: return "cloud.drizzle.fill"
        case .rain: return "cloud.rain.fill"
        case .heavyRain: return "cloud.heavyrain.fill"
        case .thunder: return "cloud.bolt.rain.fill"
        case .snow: return "cloud.snow.fill"
        case .sleet: return "cloud.sleet.fill"
        case .windy: return "wind"
        }
    }

    var title: String {
        switch self {
        case .clear: return "Clear"
        case .partlyCloudy: return "Partly cloudy"
        case .cloudy: return "Cloudy"
        case .fog: return "Fog"
        case .drizzle: return "Drizzle"
        case .rain: return "Rain"
        case .heavyRain: return "Heavy rain"
        case .thunder: return "Thunderstorm"
        case .snow: return "Snow"
        case .sleet: return "Sleet"
        case .windy: return "Windy"
        case .unknown: return "—"
        }
    }

    /// From a National Weather Service icon code or description ("tsra_hi", "Mostly Cloudy", "Light Rain and Fog").
    static func from(text raw: String) -> SkyCondition {
        let t = raw.lowercased()
        func has(_ words: String...) -> Bool { words.contains { t.contains($0) } }
        if has("thunder", "tsra", "tornado", "hurricane", "tropical") { return .thunder }
        if has("sleet", "freezing", "fzra", "ice", "wintry") { return .sleet }
        if has("snow", "blizzard", "flurr") { return .snow }
        if has("heavy rain") { return .heavyRain }
        if has("drizzle") { return .drizzle }
        if has("rain", "shower") { return .rain }
        if has("fog", "haze", "smoke", "mist", "dust") { return .fog }
        if has("wind", "breezy", "blustery") { return .windy }
        if has("partly", "mostly sunny", "mostly clear", "few", "sct") { return .partlyCloudy }
        if has("cloud", "overcast", "bkn", "ovc") { return .cloudy }
        if has("sunny", "clear", "fair", "skc", "hot", "cold") { return .clear }
        return .unknown
    }

    /// From a WMO weather code (Open-Meteo).
    static func from(wmo code: Int) -> SkyCondition {
        switch code {
        case 0: return .clear
        case 1, 2: return .partlyCloudy
        case 3: return .cloudy
        case 45, 48: return .fog
        case 51...55: return .drizzle
        case 56, 57, 66, 67: return .sleet
        case 61, 63, 80, 81: return .rain
        case 65, 82: return .heavyRain
        case 71...77, 85, 86: return .snow
        case 95...99: return .thunder
        default: return .unknown
        }
    }
}

/// Current conditions, in SI units throughout (°C, m/s, hPa, mm). A nil field is one the source doesn't report.
struct WeatherNow {
    var tempC: Double?
    var feelsC: Double?
    var humidity: Double?           // percent
    var windMS: Double?
    var gustMS: Double?
    var windDir: Double?            // degrees the wind blows from
    var pressureHPa: Double?
    var rainRateMMH: Double?
    var rainTodayMM: Double?
    var uvIndex: Double?            // stations that measure sunlight (a Tempest)
    var solarWm2: Double?
    var batteryV: Double?           // the station's own battery, where it reports one
    var sky: SkyCondition = .unknown
    var isDay = true
    var observedAt: Date?

    /// Station readings laid over a forecast provider's: whatever the station measures wins.
    func overlaid(with s: WeatherNow) -> WeatherNow {
        var o = self
        if let v = s.tempC { o.tempC = v; o.feelsC = s.feelsC ?? WeatherMath.feelsLike(tempC: v, humidity: s.humidity ?? humidity, windMS: s.windMS ?? windMS) }
        if let v = s.humidity { o.humidity = v }
        if let v = s.windMS { o.windMS = v }
        if let v = s.gustMS { o.gustMS = v }
        if let v = s.windDir { o.windDir = v }
        if let v = s.pressureHPa { o.pressureHPa = v }
        if let v = s.rainRateMMH { o.rainRateMMH = v }
        if let v = s.rainTodayMM { o.rainTodayMM = v }
        if let v = s.observedAt { o.observedAt = v }
        return o
    }
}

/// One hour of forecast.
struct WeatherHour {
    var time: Date
    var tempC: Double
    var pop: Double?                // probability of precipitation, 0…100
    var sky: SkyCondition = .unknown
}

struct WeatherAlert: Equatable {
    var event: String               // "Tornado Warning"
    var headline: String
    var expires: Date?

    /// The short code the tile shows for a life-safety warning, or nil for anything lesser (a watch, an advisory).
    var warningCode: String? {
        let e = event.lowercased()
        guard e.contains("warning") else { return nil }
        if e.contains("tornado") { return "TOR" }
        if e.contains("severe thunderstorm") { return "SVR" }
        if e.contains("flash flood") { return "FFW" }
        if e.contains("hurricane") { return "HUR" }
        if e.contains("storm surge") { return "SRG" }
        if e.contains("extreme wind") { return "EWW" }
        if e.contains("tsunami") { return "TSU" }
        return nil
    }
}

/// A lightning strike a station reported.
struct LightningStrike {
    var time: Date
    var km: Double
}

/// Which readings a station can supply; the ladder skips rungs the active station can't feed.
struct StationCapabilities: OptionSet {
    let rawValue: Int
    static let temperature = StationCapabilities(rawValue: 1)
    static let wind = StationCapabilities(rawValue: 2)
    static let rain = StationCapabilities(rawValue: 4)
    static let lightning = StationCapabilities(rawValue: 8)
    static let pressure = StationCapabilities(rawValue: 16)
}

enum WeatherUnits: Int { case us = 0, metric = 1 }

enum WeatherMath {
    static func cToF(_ c: Double) -> Double { c * 9 / 5 + 32 }
    static func fToC(_ f: Double) -> Double { (f - 32) * 5 / 9 }
    static let mphPerMS = 2.2369362921
    static let kmhPerMS = 3.6
    static let miPerKm = 0.6213711922
    static let mmPerInch = 25.4
    static let hPaPerInHg = 33.8638866667

    /// Heat index above 80 °F with 40% humidity or more, wind chill at or below 50 °F with a breeze, otherwise the
    /// air temperature (the US National Weather Service's formulas).
    static func feelsLike(tempC: Double, humidity: Double?, windMS: Double?) -> Double {
        let f = cToF(tempC)
        if f >= 80, let rh = humidity, rh >= 40 {
            let hi = -42.379 + 2.04901523 * f + 10.14333127 * rh - 0.22475541 * f * rh - 0.00683783 * f * f
                - 0.05481717 * rh * rh + 0.00122874 * f * f * rh + 0.00085282 * f * rh * rh - 0.00000199 * f * f * rh * rh
            return fToC(max(hi, f))
        }
        if f <= 50, let w = windMS, w * mphPerMS >= 3 {
            let v = pow(w * mphPerMS, 0.16)
            return fToC(min(f, 35.74 + 0.6215 * f - 35.75 * v + 0.4275 * f * v))
        }
        return tempC
    }

    static func compass(_ deg: Double) -> String {
        let names = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        let i = Int((deg / 22.5).rounded()) % 16
        return names[(i + 16) % 16]
    }
}

/// Formats SI readings in the user's units.
struct WeatherFormat {
    var units: WeatherUnits

    func temp(_ c: Double) -> String { String(format: "%.0f°", units == .us ? WeatherMath.cToF(c) : c) }
    func speedValue(_ ms: Double) -> Double { ms * (units == .us ? WeatherMath.mphPerMS : WeatherMath.kmhPerMS) }
    var speedUnit: String { units == .us ? "mph" : "km/h" }
    func speed(_ ms: Double) -> String { String(format: "%.0f %@", speedValue(ms), speedUnit) }
    func distanceShort(_ km: Double) -> String {
        units == .us ? String(format: "%.0fmi", max(1, (km * WeatherMath.miPerKm).rounded())) : String(format: "%.0fkm", max(1, km.rounded()))
    }
    func distance(_ km: Double) -> String {
        units == .us ? String(format: "%.0f mi", max(1, (km * WeatherMath.miPerKm).rounded())) : String(format: "%.0f km", max(1, km.rounded()))
    }
    /// Rain rate for the tile: `1.2"` or `30mm` (per hour).
    func rateShort(_ mmh: Double) -> String {
        units == .us ? String(format: "%.1f\"", mmh / WeatherMath.mmPerInch) : String(format: "%.0fmm", mmh)
    }
    func rate(_ mmh: Double) -> String {
        units == .us ? String(format: "%.2f in/h", mmh / WeatherMath.mmPerInch) : String(format: "%.1f mm/h", mmh)
    }
    func rain(_ mm: Double) -> String {
        units == .us ? String(format: "%.2f in", mm / WeatherMath.mmPerInch) : String(format: "%.1f mm", mm)
    }
    func pressure(_ hPa: Double) -> String {
        units == .us ? String(format: "%.2f inHg", hPa / WeatherMath.hPaPerInHg) : String(format: "%.0f hPa", hPa)
    }
}

// MARK: - The priority ladder

/// The rungs of the ladder, most urgent first. The highest active rung is what the tile shows.
enum WeatherRung: Int, CaseIterable, Comparable {
    case warning = 1, lightning, heavyRain, wind, rainSoon, temperature, advisory, baseline

    static func < (a: WeatherRung, b: WeatherRung) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .warning: return "Life-safety warnings (tornado, severe thunderstorm, flash flood, hurricane)"
        case .lightning: return "Lightning nearby (needs a station with a lightning sensor)"
        case .heavyRain: return "Heavy rain right now"
        case .wind: return "Strong gusts"
        case .rainSoon: return "Rain arriving within the hour"
        case .temperature: return "Dangerous heat, wind chill or a freeze"
        case .advisory: return "Watches and advisories (a dot on the glyph)"
        case .baseline: return "Temperature"
        }
    }

    /// Rungs the user can switch off in Settings.
    static var optional: [WeatherRung] { [.warning, .lightning, .heavyRain, .wind, .rainSoon, .temperature, .advisory] }
}

enum WeatherTint { case plain, red, yellow, amber, blue }

/// What the menu bar tile shows.
struct WeatherTile {
    var rung: WeatherRung = .baseline
    var symbol = "cloud.fill"
    var text = "--°"
    var tint: WeatherTint = .plain
    /// Something lower on the ladder is also active (it's listed in the hover panel).
    var dot = false
    /// No fresh reading for a while.
    var dim = false
    /// "Showing lightning: 4 mi, 3 min ago" — why the tile shows what it shows.
    var reason = ""
    /// Every active rung, most urgent first, described for the hover panel.
    var active: [(rung: WeatherRung, text: String)] = []
}

struct WeatherLadderSettings {
    var units: WeatherUnits = .us
    var disabled: Set<WeatherRung> = []
    /// Pin the tile to glyph + temperature whatever is going on.
    var temperatureOnly = false
    var gustMS = 30 / WeatherMath.mphPerMS             // 30 mph
    var lightningKm = 10 / WeatherMath.miPerKm         // 10 miles
    var popPercent = 60.0
    var heavyRainMMH = 7.6                             // 0.3 in an hour: the Weather Service's "heavy"
    var heatIndexC = WeatherMath.fToC(100)
    var windChillC = WeatherMath.fToC(20)
    var freezeC = 0.0
}

struct WeatherLadderInput {
    var now = Date()
    var current: WeatherNow?
    /// When the current conditions last arrived (a fetch that succeeded, or a station packet).
    var updatedAt: Date?
    var alerts: [WeatherAlert] = []
    /// Chance of precipitation over the coming hour, 0…100.
    var nextHourPop: Double?
    /// Minutes until rain starts, from a provider with 15-minute data.
    var minutesToRain: Int?
    var strikes: [LightningStrike] = []
    /// nil = no station connected.
    var station: StationCapabilities?
}

/// Decides what the tile shows. It remembers when each rung was last tripped, so a rung escalates at once but only
/// lets go after its condition has stayed clear for a hold time, and enter and exit thresholds differ: the tile
/// never flickers at a boundary.
final class WeatherLadder {
    var settings = WeatherLadderSettings()
    /// When each rung's condition last held (at its exit threshold once active, at its enter threshold before).
    private var lastHeld: [WeatherRung: Date] = [:]
    private var activeRungs: Set<WeatherRung> = []
    private var coldKind = 0        // what tripped the temperature rung: 1 heat, 2 wind chill, 3 freeze

    static let staleAfter: TimeInterval = 20 * 60
    static let deadAfter: TimeInterval = 60 * 60

    private static let hold: [WeatherRung: TimeInterval] = [
        .heavyRain: 5 * 60, .wind: 10 * 60, .rainSoon: 5 * 60, .temperature: 10 * 60,
    ]

    func reset() { lastHeld = [:]; activeRungs = []; coldKind = 0 }

    func evaluate(_ i: WeatherLadderInput) -> WeatherTile {
        let s = settings
        let fmt = WeatherFormat(units: s.units)
        let now = i.now
        var tile = WeatherTile()
        let age = i.updatedAt.map { now.timeIntervalSince($0) }
        let dead = i.current == nil || (age ?? .infinity) > Self.deadAfter
        tile.dim = (age ?? .infinity) > Self.staleAfter
        let c = dead ? nil : i.current

        // baseline: glyph + temperature
        var sky = c?.sky ?? .unknown
        if let r = c?.rainRateMMH, r > 0.05, !sky.isWet { sky = r >= s.heavyRainMMH ? .heavyRain : .rain }   // the station feels rain the forecast didn't call
        let baseSymbol = sky.symbol(day: c?.isDay ?? true)
        let baseText = c?.tempC.map(fmt.temp) ?? "--°"

        /// A rung with hysteresis: `enter` trips it, `stay` keeps it up once tripped, and it lets go only after
        /// `stay` has been false for the rung's hold time.
        func latched(_ rung: WeatherRung, enter: Bool, stay: Bool) -> Bool {
            let was = activeRungs.contains(rung)
            if enter || (was && stay) { lastHeld[rung] = now; activeRungs.insert(rung); return true }
            if was, let t = lastHeld[rung], now.timeIntervalSince(t) < (Self.hold[rung] ?? 0) { return true }
            activeRungs.remove(rung)
            return false
        }

        var found: [(rung: WeatherRung, symbol: String, text: String, tint: WeatherTint, why: String)] = []
        func on(_ r: WeatherRung) -> Bool { !s.disabled.contains(r) }

        // 1. life-safety warnings: up at once, down when the warning expires
        let live = i.alerts.filter { $0.expires.map { $0 > now } ?? true }
        let warnings = live.filter { $0.warningCode != nil }
        if on(.warning), let w = warnings.first, let code = w.warningCode {
            let sym = code == "TOR" ? "tornado" : code == "HUR" ? "hurricane" : "exclamationmark.triangle.fill"
            found.append((.warning, sym, code, .red, w.event + (warnings.count > 1 ? " (+\(warnings.count - 1) more)" : "")))
        }

        // 2. lightning: a strike inside the radius, held for 30 minutes after the last one
        if on(.lightning), i.station?.contains(.lightning) == true {
            let near = i.strikes.filter { $0.km <= s.lightningKm && now.timeIntervalSince($0.time) < 30 * 60 && $0.time <= now.addingTimeInterval(60) }
            if let last = near.max(by: { $0.time < $1.time }) {
                // the closest in the last 10 minutes, or the most recent one while the hold runs out
                let recent = near.filter { now.timeIntervalSince($0.time) < 10 * 60 }
                let show = recent.min(by: { $0.km < $1.km }) ?? last
                let mins = max(0, Int(now.timeIntervalSince(show.time) / 60))
                found.append((.lightning, "bolt.fill", fmt.distanceShort(show.km), .yellow,
                              "lightning: \(fmt.distance(show.km)), \(mins == 0 ? "just now" : "\(mins) min ago")"))
            }
        }

        // 3. heavy rain right now
        if on(.heavyRain), let r = c?.rainRateMMH {
            if latched(.heavyRain, enter: r >= s.heavyRainMMH, stay: r >= s.heavyRainMMH * 0.65) {
                found.append((.heavyRain, "cloud.heavyrain.fill", fmt.rateShort(r), .plain, "heavy rain: \(fmt.rate(r))"))
            }
        } else { activeRungs.remove(.heavyRain) }

        // 4. damaging wind
        if on(.wind), let g = c?.gustMS ?? c?.windMS {
            if latched(.wind, enter: g >= s.gustMS, stay: g >= s.gustMS - 5 / WeatherMath.mphPerMS) {
                found.append((.wind, "wind", String(format: "%.0f", fmt.speedValue(g)), .plain, "gusts: \(fmt.speed(g))"))
            }
        } else { activeRungs.remove(.wind) }

        // 5. rain arriving soon, while it's dry
        let raining = (c?.rainRateMMH ?? 0) > 0.05 || sky.isWet
        if on(.rainSoon), !raining, c != nil {
            if let m = i.minutesToRain, m > 0, m <= 60 {
                lastHeld[.rainSoon] = now; activeRungs.insert(.rainSoon)
                found.append((.rainSoon, "umbrella.fill", "\(m)m", .plain, "rain in about \(m) min"))
            } else if let p = i.nextHourPop, latched(.rainSoon, enter: p >= s.popPercent, stay: p >= s.popPercent - 10) {
                found.append((.rainSoon, "umbrella.fill", String(format: "%.0f%%", p), .plain, String(format: "rain likely within the hour: %.0f%%", p)))
            }
        } else { activeRungs.remove(.rainSoon) }

        // 6. dangerous temperature: the feels-like figure replaces the air temperature
        if on(.temperature), let t = c?.tempC {
            let feels = c?.feelsC ?? WeatherMath.feelsLike(tempC: t, humidity: c?.humidity, windMS: c?.windMS)
            let margin = 2 * 5.0 / 9      // 2 °F
            let hot = feels >= s.heatIndexC, chill = feels <= s.windChillC, frozen = t <= s.freezeC
            let stayHot = coldKind == 1 && feels >= s.heatIndexC - margin
            let stayChill = coldKind == 2 && feels <= s.windChillC + margin
            let stayFrozen = coldKind == 3 && t <= s.freezeC + margin
            if hot { coldKind = 1 } else if chill { coldKind = 2 } else if frozen, !stayHot, !stayChill { coldKind = 3 }
            if latched(.temperature, enter: hot || chill || frozen, stay: stayHot || stayChill || stayFrozen) {
                switch coldKind {
                case 1: found.append((.temperature, "thermometer.sun.fill", fmt.temp(feels), .amber, "feels like \(fmt.temp(feels)) (heat index)"))
                case 2: found.append((.temperature, "thermometer.snowflake", fmt.temp(feels), .blue, "feels like \(fmt.temp(feels)) (wind chill)"))
                default: found.append((.temperature, "snowflake", fmt.temp(t), .blue, "freezing: \(fmt.temp(t))"))
                }
            } else { coldKind = 0 }
        } else { activeRungs.remove(.temperature); coldKind = 0 }

        // 7. watches and advisories: a dot, never the number
        let lesser = live.filter { $0.warningCode == nil }
        if on(.advisory), !lesser.isEmpty {
            found.append((.advisory, baseSymbol, baseText, .plain, lesser.map(\.event).joined(separator: ", ")))
        }

        tile.active = found.map { f in (rung: f.rung, text: f.why.prefix(1).uppercased() + String(f.why.dropFirst())) }
        let winner = s.temperatureOnly ? nil : found.first { $0.rung != .advisory }
        if let w = winner {
            tile.rung = w.rung; tile.symbol = w.symbol; tile.text = w.text; tile.tint = w.tint
            tile.reason = "Showing " + w.why
            tile.dot = found.contains { $0.rung > w.rung }
        } else {
            tile.rung = .baseline; tile.symbol = baseSymbol; tile.text = baseText
            tile.dot = !found.isEmpty
            if dead { tile.reason = i.current == nil ? "Waiting for the first reading" : "No fresh reading for over an hour" }
        }
        if dead { tile.dim = true }
        return tile
    }
}
