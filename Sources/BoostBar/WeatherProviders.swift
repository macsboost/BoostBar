import Foundation

/// What a forecast source hands back for one place.
struct WeatherReport {
    var now: WeatherNow
    var hours: [WeatherHour] = []
    /// Minutes until rain starts, when the source has 15-minute data.
    var minutesToRain: Int?
    var place: String?
}

/// A source of current conditions and an hourly forecast. Completions arrive on the main queue.
protocol WeatherProvider {
    var name: String { get }
    /// The credit the hover panel shows.
    var attribution: String { get }
    func fetch(lat: Double, lon: Double, completion: @escaping (Result<WeatherReport, Error>) -> Void)
}

struct WeatherError: LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// Small JSON-over-HTTP helper shared by the providers and the station polls.
enum WeatherHTTP {
    static let userAgent: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "BoostBar/\(v) (https://github.com/macsboost/BoostBar)"
    }()

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: c)
    }()

    static func data(_ url: URL, accept: String? = nil, completion: @escaping (Result<Data, Error>) -> Void) {
        var req = URLRequest(url: url)
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        session.dataTask(with: req) { data, resp, err in
            let result: Result<Data, Error>
            if let err { result = .failure(err) }
            else if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                result = .failure(WeatherError("HTTP \(http.statusCode) from \(url.host ?? "server")"))
            } else { result = .success(data ?? Data()) }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    static func json(_ url: URL, accept: String? = nil, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        data(url, accept: accept) { r in
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let d):
                if let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { completion(.success(o)) }
                else { completion(.failure(WeatherError("Unreadable reply from \(url.host ?? "server")"))) }
            }
        }
    }
}

/// Digs through decoded JSON without a tower of casts.
struct JSONPath {
    let value: Any?
    init(_ v: Any?) { value = v }
    subscript(key: String) -> JSONPath { JSONPath((value as? [String: Any])?[key]) }
    subscript(index: Int) -> JSONPath {
        guard let a = value as? [Any], a.indices.contains(index) else { return JSONPath(nil) }
        return JSONPath(a[index])
    }
    var double: Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
    var int: Int? { double.map { Int($0) } }
    var string: String? { value as? String }
    var array: [JSONPath] { (value as? [Any])?.map { JSONPath($0) } ?? [] }
    var dict: [String: Any]? { value as? [String: Any] }
}

// MARK: - National Weather Service (api.weather.gov): US only, public domain, no key

final class NWSProvider: WeatherProvider {
    let name = "National Weather Service"
    let attribution = "Forecast and alerts: US National Weather Service"

    private struct Point { var lat: Double; var lon: Double; var hourly: URL; var stations: URL; var place: String? }
    private var point: Point?
    private var station: (id: String, forPoint: String)?

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        if let d = iso.date(from: s) { return d }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private static func coord(_ lat: Double, _ lon: Double) -> String { String(format: "%.4f,%.4f", lat, lon) }

    func fetch(lat: Double, lon: Double, completion: @escaping (Result<WeatherReport, Error>) -> Void) {
        resolvePoint(lat: lat, lon: lon) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let p):
                // the forecast and the nearest station's observation, side by side
                var hours: [WeatherHour]?, hoursError: Error?
                var first: (sky: SkyCondition, day: Bool)?
                var now: WeatherNow?
                let group = DispatchGroup()
                group.enter()
                WeatherHTTP.json(p.hourly, accept: "application/geo+json") { r in
                    if case .success(let o) = r {
                        let parsed = NWSProvider.parseHourly(o)
                        hours = parsed.hours; first = parsed.first
                    } else if case .failure(let e) = r { hoursError = e }
                    group.leave()
                }
                group.enter()
                self.latestObservation(p) { o in now = o; group.leave() }
                group.notify(queue: .main) {
                    guard let hours, !hours.isEmpty else {
                        completion(.failure(hoursError ?? WeatherError("The Weather Service sent no forecast")))
                        return
                    }
                    completion(.success(NWSProvider.merge(observation: now, hours: hours, first: first, place: p.place)))
                }
            }
        }
    }

    /// The observation where the station reported, the forecast's first hour where it didn't (stations often leave
    /// the temperature out for a reading or two).
    static func merge(observation: WeatherNow?, hours: [WeatherHour], first: (sky: SkyCondition, day: Bool)?, place: String?) -> WeatherReport {
        var n = observation ?? WeatherNow()
        if n.tempC == nil { n.tempC = hours.first?.tempC }
        if n.sky == .unknown, let f = first { n.sky = f.sky }
        if let f = first { n.isDay = f.day }
        if let t = n.tempC, n.feelsC == nil { n.feelsC = WeatherMath.feelsLike(tempC: t, humidity: n.humidity, windMS: n.windMS) }
        return WeatherReport(now: n, hours: hours, minutesToRain: nil, place: place)
    }

    private func resolvePoint(lat: Double, lon: Double, completion: @escaping (Result<Point, Error>) -> Void) {
        if let p = point, abs(p.lat - lat) < 0.02, abs(p.lon - lon) < 0.02 { completion(.success(p)); return }
        guard let url = URL(string: "https://api.weather.gov/points/\(Self.coord(lat, lon))") else { return }
        WeatherHTTP.json(url, accept: "application/geo+json") { [weak self] r in
            switch r {
            case .failure(let e):
                let m = e.localizedDescription
                completion(.failure(m.contains("404") ? WeatherError("The Weather Service only covers the United States — choose Open-Meteo in Settings ▸ Weather") : e))
            case .success(let o):
                let props = JSONPath(o)["properties"]
                guard let h = props["forecastHourly"].string.flatMap(URL.init(string:)),
                      let s = props["observationStations"].string.flatMap(URL.init(string:)) else {
                    completion(.failure(WeatherError("The Weather Service has no forecast grid for this spot")))
                    return
                }
                let rel = props["relativeLocation"]["properties"]
                let place = [rel["city"].string, rel["state"].string].compactMap { $0 }.joined(separator: ", ")
                let p = Point(lat: lat, lon: lon, hourly: h, stations: s, place: place.isEmpty ? nil : place)
                self?.point = p
                completion(.success(p))
            }
        }
    }

    private func latestObservation(_ p: Point, completion: @escaping (WeatherNow?) -> Void) {
        let key = p.stations.absoluteString
        func observe(_ id: String) {
            guard let url = URL(string: "https://api.weather.gov/stations/\(id)/observations/latest") else { completion(nil); return }
            WeatherHTTP.json(url, accept: "application/geo+json") { r in
                if case .success(let o) = r { completion(NWSProvider.parseObservation(o)) } else { completion(nil) }
            }
        }
        if let s = station, s.forPoint == key { observe(s.id); return }
        WeatherHTTP.json(p.stations, accept: "application/geo+json") { [weak self] r in
            guard case .success(let o) = r, let id = JSONPath(o)["features"][0]["properties"]["stationIdentifier"].string else { completion(nil); return }
            self?.station = (id, key)
            observe(id)
        }
    }

    static func parseObservation(_ o: [String: Any]) -> WeatherNow {
        let p = JSONPath(o)["properties"]
        var n = WeatherNow()
        n.tempC = p["temperature"]["value"].double
        n.humidity = p["relativeHumidity"]["value"].double
        n.windMS = p["windSpeed"]["value"].double.map { $0 / WeatherMath.kmhPerMS }         // km/h
        n.gustMS = p["windGust"]["value"].double.map { $0 / WeatherMath.kmhPerMS }
        n.windDir = p["windDirection"]["value"].double
        n.pressureHPa = (p["seaLevelPressure"]["value"].double ?? p["barometricPressure"]["value"].double).map { $0 / 100 }     // Pa
        n.rainRateMMH = p["precipitationLastHour"]["value"].double
        if let hi = p["heatIndex"]["value"].double { n.feelsC = hi } else if let wc = p["windChill"]["value"].double { n.feelsC = wc }
        let icon = p["icon"].string ?? ""
        n.sky = SkyCondition.from(text: p["textDescription"].string ?? "")
        if n.sky == .unknown, let code = Self.iconCode(icon) { n.sky = SkyCondition.from(text: code) }
        n.isDay = !icon.contains("/night/")
        n.observedAt = date(p["timestamp"].string)
        return n
    }

    /// "https://api.weather.gov/icons/land/day/tsra_hi,40?size=medium" → "tsra_hi"
    static func iconCode(_ url: String) -> String? {
        guard let last = url.split(separator: "?").first?.split(separator: "/").last else { return nil }
        return last.split(separator: ",").first.map(String.init)
    }

    static func parseHourly(_ o: [String: Any]) -> (hours: [WeatherHour], first: (sky: SkyCondition, day: Bool)?) {
        var hours: [WeatherHour] = []
        var first: (sky: SkyCondition, day: Bool)?
        for p in JSONPath(o)["properties"]["periods"].array.prefix(25) {
            guard let t = date(p["startTime"].string), let temp = p["temperature"].double else { continue }
            let c = (p["temperatureUnit"].string ?? "F") == "C" ? temp : WeatherMath.fToC(temp)
            let sky = SkyCondition.from(text: p["shortForecast"].string ?? "")
            if first == nil { first = (sky, (p["isDaytime"].value as? Bool) ?? true) }
            hours.append(WeatherHour(time: t, tempC: c, pop: p["probabilityOfPrecipitation"]["value"].double, sky: sky))
        }
        return (hours, first)
    }

    /// Active alerts for a point. (Used whatever the forecast provider is: outside the US it simply finds none.)
    static func alerts(lat: Double, lon: Double, completion: @escaping (Result<[WeatherAlert], Error>) -> Void) {
        guard let url = URL(string: "https://api.weather.gov/alerts/active?point=\(coord(lat, lon))") else { return }
        WeatherHTTP.json(url, accept: "application/geo+json") { r in
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let o): completion(.success(parseAlerts(o)))
            }
        }
    }

    static func parseAlerts(_ o: [String: Any]) -> [WeatherAlert] {
        JSONPath(o)["features"].array.compactMap { f -> WeatherAlert? in
            let p = f["properties"]
            guard let event = p["event"].string, p["messageType"].string != "Cancel" else { return nil }
            if let status = p["status"].string, status != "Actual" { return nil }      // tests and exercises
            return WeatherAlert(event: event, headline: p["headline"].string ?? event,
                                expires: date(p["ends"].string) ?? date(p["expires"].string))
        }
    }
}

// MARK: - Open-Meteo: worldwide, with 15-minute precipitation

/// Free without a key for non-commercial use only; with a key from an Open-Meteo subscription it uses their
/// customer endpoint.
final class OpenMeteoProvider: WeatherProvider {
    let name = "Open-Meteo"
    let attribution = "Forecast: Open-Meteo.com (CC BY 4.0)"
    var apiKey: String

    init(apiKey: String = "") { self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    func url(lat: Double, lon: Double) -> URL? {
        var c = URLComponents()
        c.scheme = "https"
        c.host = apiKey.isEmpty ? "api.open-meteo.com" : "customer-api.open-meteo.com"
        c.path = "/v1/forecast"
        c.queryItems = [
            .init(name: "latitude", value: String(format: "%.4f", lat)),
            .init(name: "longitude", value: String(format: "%.4f", lon)),
            .init(name: "current", value: "temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,pressure_msl,wind_speed_10m,wind_gusts_10m,wind_direction_10m"),
            .init(name: "hourly", value: "temperature_2m,precipitation_probability,weather_code"),
            .init(name: "minutely_15", value: "precipitation"),
            .init(name: "daily", value: "precipitation_sum"),
            .init(name: "forecast_hours", value: "25"),
            .init(name: "forecast_minutely_15", value: "8"),
            .init(name: "forecast_days", value: "1"),
            .init(name: "wind_speed_unit", value: "ms"),
            .init(name: "timeformat", value: "unixtime"),
            .init(name: "timezone", value: "auto"),
        ]
        if !apiKey.isEmpty { c.queryItems?.append(.init(name: "apikey", value: apiKey)) }
        return c.url
    }

    func fetch(lat: Double, lon: Double, completion: @escaping (Result<WeatherReport, Error>) -> Void) {
        guard let url = url(lat: lat, lon: lon) else { return }
        WeatherHTTP.json(url) { r in
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let o):
                if let report = OpenMeteoProvider.parse(o, now: Date()) { completion(.success(report)) }
                else { completion(.failure(WeatherError(JSONPath(o)["reason"].string ?? "Open-Meteo sent no forecast"))) }
            }
        }
    }

    static func parse(_ o: [String: Any], now date: Date) -> WeatherReport? {
        let j = JSONPath(o)
        let c = j["current"]
        guard let temp = c["temperature_2m"].double else { return nil }
        var n = WeatherNow()
        n.tempC = temp
        n.feelsC = c["apparent_temperature"].double
        n.humidity = c["relative_humidity_2m"].double
        n.windMS = c["wind_speed_10m"].double
        n.gustMS = c["wind_gusts_10m"].double
        n.windDir = c["wind_direction_10m"].double
        n.pressureHPa = c["pressure_msl"].double
        n.sky = SkyCondition.from(wmo: c["weather_code"].int ?? -1)
        n.isDay = (c["is_day"].int ?? 1) == 1
        n.observedAt = c["time"].double.map { Date(timeIntervalSince1970: $0) }
        n.rainTodayMM = j["daily"]["precipitation_sum"][0].double

        let h = j["hourly"]
        let times = h["time"].array, temps = h["temperature_2m"].array, pops = h["precipitation_probability"].array, codes = h["weather_code"].array
        var hours: [WeatherHour] = []
        for i in 0..<min(times.count, temps.count, 25) {
            guard let t = times[i].double, let v = temps[i].double else { continue }
            hours.append(WeatherHour(time: Date(timeIntervalSince1970: t), tempC: v,
                                     pop: i < pops.count ? pops[i].double : nil,
                                     sky: i < codes.count ? SkyCondition.from(wmo: codes[i].int ?? -1) : .unknown))
        }

        // 15-minute precipitation: the rate now, and how long until the first wet quarter-hour
        let m = j["minutely_15"]
        let mt = m["time"].array, mp = m["precipitation"].array
        var minutes: Int?
        for i in 0..<min(mt.count, mp.count) {
            guard let t = mt[i].double, let p = mp[i].double else { continue }
            let start = Date(timeIntervalSince1970: t)
            if start <= date, date < start.addingTimeInterval(900) { n.rainRateMMH = p * 4 }       // mm in 15 min → mm/h
            if minutes == nil, p >= 0.1, start > date { minutes = max(1, Int(start.timeIntervalSince(date) / 60)) }
        }
        if n.rainRateMMH == nil, let p = c["precipitation"].double { n.rainRateMMH = p * 4 }
        if (n.rainRateMMH ?? 0) > 0.05 { minutes = nil }
        return WeatherReport(now: n, hours: hours, minutesToRain: minutes, place: nil)
    }
}
