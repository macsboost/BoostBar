import Foundation
import Security

/// A Tempest station read from Tempest's online service, for when its hub isn't on this network. Tempest gives a
/// station's readings only to its owner, so this needs the owner's access token (tempestwx.com ▸ Settings ▸ Data
/// Authorizations) along with the station ID. Personal use; at most one request a minute.
struct TempestCloudState {
    var reading = WeatherNow()
    var strikes: [LightningStrike] = []
    var name: String?
    var coordinate: (lat: Double, lon: Double)?
    /// When the station itself last reported.
    var observedAt: Date?

    static func url(_ path: String, token: String) -> URL? {
        var c = URLComponents(string: "https://swd.weatherflow.com/swd/rest/" + path)
        c?.queryItems = [URLQueryItem(name: "token", value: token)]
        return c?.url
    }

    /// Tempest's own words for a refused request, or nil when the reply is fine.
    static func refusal(_ o: [String: Any]) -> String? {
        let s = JSONPath(o)["status"]
        guard let code = s["status_code"].int, code != 0 else { return nil }
        return s["status_message"].string ?? "error \(code)"
    }

    /// The latest observation: `observations/station/<id>`. Values are metric whatever units the owner displays.
    /// False when the reply holds no observation.
    mutating func apply(observation o: [String: Any], now: Date = Date()) -> Bool {
        let j = JSONPath(o)
        if let n = j["station_name"].string ?? j["public_name"].string, !n.isEmpty { name = n }
        if let la = j["latitude"].double, let lo = j["longitude"].double, abs(la) <= 90, abs(lo) <= 180, la != 0 || lo != 0 { coordinate = (la, lo) }
        guard let ob = j["obs"].array.first, ob.dict != nil else { return false }
        var r = WeatherNow()
        r.tempC = ob["air_temperature"].double
        r.humidity = ob["relative_humidity"].double
        r.windMS = ob["wind_avg"].double
        r.gustMS = ob["wind_gust"].double
        r.windDir = ob["wind_direction"].double
        r.pressureHPa = ob["sea_level_pressure"].double ?? ob["barometric_pressure"].double ?? ob["station_pressure"].double
        if let mm = ob["precip"].double { r.rainRateMMH = mm * 60 }        // rain in the last minute
        r.rainTodayMM = ob["precip_accum_local_day"].double
        r.uvIndex = ob["uv"].double
        r.solarWm2 = ob["solar_radiation"].double
        if let c = r.tempC { r.feelsC = ob["feels_like"].double ?? WeatherMath.feelsLike(tempC: c, humidity: r.humidity, windMS: r.windMS) }
        let t = ob["timestamp"].double.map { Date(timeIntervalSince1970: $0) }
        r.observedAt = t ?? now
        observedAt = t ?? now
        reading = r
        strikes = []
        if let e = ob["lightning_strike_last_epoch"].double, let km = ob["lightning_strike_last_distance"].double {
            let when = Date(timeIntervalSince1970: e)
            if now.timeIntervalSince(when) < 3600 { strikes = [LightningStrike(time: when, km: km)] }
        }
        return r.tempC != nil || r.windMS != nil
    }

    /// The serial numbers of a station's hub and devices: `stations/<id>`. The local feed names its senders by serial,
    /// so this is how the hub on the network is matched to the station ID.
    static func serials(station o: [String: Any]) -> Set<String> {
        var out = Set<String>()
        for s in JSONPath(o)["stations"].array {
            for d in s["devices"].array { if let n = d["serial_number"].string, !n.isEmpty { out.insert(n) } }
        }
        return out
    }
}

/// The Tempest access token, kept in the Keychain rather than in the app's settings file.
enum TempestToken {
    private static let service = "com.macsboost.boostbar.tempest", account = "access-token"
    private static var cached: String?

    static var value: String {
        get {
            if let c = cached { return c }
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var out: CFTypeRef?
            let v = SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? (out as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? "" : ""
            cached = v
            return v
        }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            cached = v
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
            SecItemDelete(q as CFDictionary)
            guard !v.isEmpty else { return }
            var add = q
            add[kSecValueData as String] = Data(v.utf8)
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
