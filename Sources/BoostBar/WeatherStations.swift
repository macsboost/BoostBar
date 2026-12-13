import Foundation

/// A personal weather station on the local network. Its readings replace the forecast provider's for "now";
/// the provider still supplies the forecast, the alerts and the radar.
protocol StationProvider: AnyObject {
    var name: String { get }
    var capabilities: StationCapabilities { get }
    /// The latest readings (SI units); fields the station hasn't reported yet are nil.
    var reading: WeatherNow { get }
    var strikes: [LightningStrike] { get }
    /// When the station was last heard from.
    var lastHeard: Date? { get }
    /// One line for Settings ("Listening on UDP 50222 — last packet 4 s ago").
    var status: String { get }
    /// Called on the main queue whenever a reading arrives.
    var onUpdate: (() -> Void)? { get set }
    /// How often readings arrive, in seconds (the radar window waits a little longer than this before it calls the
    /// station quiet).
    var readsEvery: TimeInterval { get }
    func start()
    func stop()
}

enum StationKind: Int, CaseIterable {
    case none = 0, tempest, ecowitt, davis

    var title: String {
        switch self {
        case .none: return "None"
        case .tempest: return "Tempest (found automatically on your network)"
        case .ecowitt: return "Ecowitt gateway or console (also sold as Ambient Weather, Froggit)"
        case .davis: return "Davis WeatherLink Live"
        }
    }
    var needsHost: Bool { self == .ecowitt || self == .davis }

    func make(host: String) -> StationProvider? {
        switch self {
        case .none: return nil
        case .tempest: return TempestStation()      // "My Tempest station" builds its own, with the ID and token (WeatherCenter)
        case .ecowitt: return EcowittStation(host: host)
        case .davis: return DavisStation(host: host)
        }
    }
}

private func ago(_ d: Date?) -> String {
    guard let d else { return "nothing heard yet" }
    let s = Int(Date().timeIntervalSince(d))
    return s < 90 ? "last reading \(max(0, s)) s ago" : "last reading \(s / 60) min ago"
}

// MARK: - Tempest: JSON broadcasts on UDP port 50222

/// The Tempest hub's packets, folded into a running state. Separate from the socket so it can be tested.
struct TempestState {
    var reading = WeatherNow()
    var strikes: [LightningStrike] = []
    var lastHeard: Date?
    var serial: String?
    private var rainDay: Int?

    /// Returns true when the packet changed something worth redrawing for.
    @discardableResult
    mutating func apply(_ data: Data, now: Date = Date(), calendar: Calendar = .current, only: Set<String>? = nil) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let type = o["type"] as? String else { return false }
        // with a station ID, only that station's hub and devices count (another Tempest on the network is ignored)
        if let only, !only.isEmpty {
            let from = [o["serial_number"] as? String, o["hub_sn"] as? String].compactMap { $0 }
            guard from.contains(where: only.contains) else { return false }
        }
        let j = JSONPath(o)
        switch type {
        case "obs_st":
            // [time, lull, avg, gust, direction, sample interval, pressure mb, air °C, humidity %, lux, UV, solar,
            //  rain mm in the last interval, precipitation type, strike distance km, strike count, battery V, interval min]
            let ob = j["obs"][0]
            guard ob.array.count >= 13 else { return false }
            let t = ob[0].double.map { Date(timeIntervalSince1970: $0) } ?? now
            reading.windMS = ob[2].double ?? reading.windMS
            reading.gustMS = ob[3].double
            reading.windDir = ob[4].double ?? reading.windDir
            reading.pressureHPa = ob[6].double
            reading.tempC = ob[7].double
            reading.humidity = ob[8].double
            reading.uvIndex = ob[10].double
            reading.solarWm2 = ob[11].double
            if ob.array.count > 16 { reading.batteryV = ob[16].double }
            if let c = reading.tempC { reading.feelsC = WeatherMath.feelsLike(tempC: c, humidity: reading.humidity, windMS: reading.windMS) }
            let minutes = max(1, ob[17].double ?? 1)
            if let mm = ob[12].double {
                reading.rainRateMMH = mm / minutes * 60
                let day = calendar.ordinality(of: .day, in: .era, for: t)
                if day != rainDay { rainDay = day; reading.rainTodayMM = 0 }       // a new day (or the first packet): start counting
                reading.rainTodayMM = (reading.rainTodayMM ?? 0) + mm
            }
            reading.observedAt = t
            serial = o["serial_number"] as? String
            lastHeard = now
            return true
        case "rapid_wind":
            // [time, speed m/s, direction]
            let ob = j["ob"]
            guard let v = ob[1].double else { return false }
            reading.windMS = v
            reading.windDir = ob[2].double ?? reading.windDir
            reading.gustMS = max(reading.gustMS ?? 0, v)
            lastHeard = now
            return true
        case "evt_strike":
            // [time, distance km, energy]
            let e = j["evt"]
            guard let km = e[1].double else { return false }
            strikes.append(LightningStrike(time: e[0].double.map { Date(timeIntervalSince1970: $0) } ?? now, km: km))
            strikes.removeAll { now.timeIntervalSince($0.time) > 3600 }
            lastHeard = now
            return true
        case "evt_precip":
            if (reading.rainRateMMH ?? 0) <= 0 { reading.rainRateMMH = 0.1 }       // rain has begun; the amount comes with the next observation
            lastHeard = now
            return true
        case "hub_status", "device_status":
            lastHeard = now
            return false
        default:
            return false
        }
    }
}

/// A UDP socket that shares its port (the Tempest app and other listeners can run alongside).
final class UDPListener {
    private var source: DispatchSourceRead?

    func start(port: UInt16, onPacket: @escaping (Data) -> Void) -> Bool {
        stop()
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        let len = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, len)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, len)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: 0)          // INADDR_ANY
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { close(fd); return false }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .utility))
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                let d = Data(buf[0..<n])
                DispatchQueue.main.async { onPacket(d) }
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        return true
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    deinit { stop() }
}

final class TempestStation: StationProvider {
    static let port: UInt16 = 50222
    /// How long the hub can be silent before the local feed counts as gone (and the online one may take over).
    static let localSilence: TimeInterval = 90
    let name = "Tempest"
    let capabilities: StationCapabilities = [.temperature, .wind, .rain, .lightning, .pressure]
    var onUpdate: (() -> Void)?
    /// The station's own name and location, once the online service has told us (only with an ID and a token).
    var onPlace: ((_ coordinate: (lat: Double, lon: Double), _ name: String) -> Void)?
    private let listener = UDPListener()
    private var state = TempestState()
    private var listening = false

    // the online side: only with a station ID and the owner's access token
    private let stationID: String
    private let token: String
    private var cloud = TempestCloudState()
    private var cloudHeard: Date?
    private var cloudError: String?
    private var serials = Set<String>()
    private var askedSerials = Date.distantPast
    private var timer: Timer?
    private var fetching = false

    init(stationID: String = "", token: String = "") {
        self.stationID = stationID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var online: Bool { !stationID.isEmpty && !token.isEmpty }
    private var localIsLive: Bool { state.lastHeard.map { Date().timeIntervalSince($0) < Self.localSilence } ?? false }

    var reading: WeatherNow { localIsLive || cloudHeard == nil ? state.reading : cloud.reading }
    var strikes: [LightningStrike] { localIsLive || cloudHeard == nil ? state.strikes : cloud.strikes }
    var lastHeard: Date? { localIsLive ? state.lastHeard : (cloudHeard ?? state.lastHeard) }
    /// Read from Tempest online (once a minute) rather than heard from the hub on this network (every 3 s).
    var readOnline: Bool { !localIsLive && cloudHeard != nil }
    var readsEvery: TimeInterval { readOnline ? 60 : 3 }
    var status: String {
        let who = cloud.name ?? state.serial ?? "station"
        if localIsLive { return "Hub on this network: Tempest \(who), \(ago(state.lastHeard))." }
        if online {
            if let h = cloudHeard, Date().timeIntervalSince(h) < 180 { return "Away from the hub: Tempest \(who) read online, \(ago(cloud.observedAt))." }
            if let e = cloudError { return "The hub isn't on this network, and Tempest's online service said: \(e)" }
            return "The hub isn't on this network. Asking Tempest's online service…"
        }
        guard listening else { return "Couldn't open UDP port \(Self.port) on this Mac." }
        if state.lastHeard == nil {
            return "Listening on UDP port \(Self.port), nothing heard yet. The hub must be on this network, and macOS must allow BoostBar under Privacy & Security ▸ Local Network."
        }
        return "Tempest \(who): the hub isn't on this network now (\(ago(state.lastHeard)))."
    }

    func start() {
        listening = listener.start(port: Self.port) { [weak self] data in
            guard let self else { return }
            if self.state.apply(data, only: self.serials) { self.onUpdate?() }
        }
        guard online else { return }
        poll()
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 6
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { listener.stop(); listening = false; timer?.invalidate(); timer = nil }

    /// Once a minute: the station's serials if we don't have them (hourly retries), and, while the hub is silent, its
    /// latest observation from the online service.
    private func poll() {
        if serials.isEmpty, Date().timeIntervalSince(askedSerials) > 3600, let u = TempestCloudState.url("stations/\(stationID)", token: token) {
            askedSerials = Date()
            WeatherHTTP.json(u) { [weak self] r in
                if case .success(let o) = r, TempestCloudState.refusal(o) == nil { self?.serials = TempestCloudState.serials(station: o) }
            }
        }
        // the first time we always ask, for the station's name and location
        guard !fetching, !localIsLive || cloud.coordinate == nil,
              let u = TempestCloudState.url("observations/station/\(stationID)", token: token) else { return }
        fetching = true
        WeatherHTTP.json(u) { [weak self] r in
            guard let self else { return }
            self.fetching = false
            switch r {
            case .failure(let e):
                let m = e.localizedDescription
                self.cloudError = m.contains("401") || m.contains("403") ? "that access token isn't accepted for station \(self.stationID). Check both." : m
            case .success(let o):
                if let no = TempestCloudState.refusal(o) {
                    self.cloudError = no.uppercased().contains("UNAUTHORIZED") ? "that access token isn't accepted for station \(self.stationID). Check both." : no
                    return
                }
                let now = Date()
                let got = self.cloud.apply(observation: o, now: now)
                if let c = self.cloud.coordinate { self.onPlace?(c, self.cloud.name ?? "") }
                // a station that hasn't reported for 20 minutes isn't "now"
                if got, let t = self.cloud.observedAt, now.timeIntervalSince(t) < 1200 { self.cloudHeard = now; self.cloudError = nil }
                else { self.cloudHeard = nil; self.cloudError = got ? "the station hasn't reported for a while." : "no readings for station \(self.stationID)." }
                self.onUpdate?()
            }
        }
    }
}

// MARK: - Stations polled over HTTP on the local network

class PolledStation {
    let host: String
    var onUpdate: (() -> Void)?
    fileprivate(set) var lastHeard: Date?
    fileprivate var lastError: String?
    private var timer: Timer?
    private let interval: TimeInterval

    init(host raw: String, interval: TimeInterval) {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["http://", "https://"] where h.lowercased().hasPrefix(p) { h = String(h.dropFirst(p.count)) }
        while h.hasSuffix("/") { h.removeLast() }
        host = h
        self.interval = interval
    }

    var url: URL? { nil }
    /// Subclasses fold the reply into their reading; false = not the reply expected.
    func ingest(_ o: [String: Any], now: Date) -> Bool { false }

    func start() {
        stop()
        guard !host.isEmpty else { lastError = "Enter the station's address."; return }
        poll()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = interval * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func poll() {
        guard let url else { lastError = "“\(host)” isn't an address BoostBar can use."; return }
        WeatherHTTP.json(url) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let e): self.lastError = e.localizedDescription
            case .success(let o):
                let now = Date()
                if self.ingest(o, now: now) { self.lastHeard = now; self.lastError = nil; self.onUpdate?() }
                else { self.lastError = "\(self.host) answered, but not like this kind of station." }
            }
        }
    }

    fileprivate func statusLine(_ what: String) -> String {
        if host.isEmpty { return "Enter the station's address on your network (for example 192.168.1.50)." }
        if let e = lastError, lastHeard.map({ Date().timeIntervalSince($0) > interval * 3 }) ?? true { return "\(what) at \(host): \(e)" }
        return "\(what) at \(host), \(ago(lastHeard))."
    }
}

/// "17.7", "79%", "1.6 m/s", "0.0 mm/Hr", "29.92 inHg" → the number and whatever follows it.
func splitMeasure(_ s: String) -> (value: Double, unit: String)? {
    let t = s.trimmingCharacters(in: .whitespaces)
    var end = t.startIndex
    for i in t.indices {
        let ch = t[i]
        if ch.isNumber || ch == "." || (ch == "-" && i == t.startIndex) { end = t.index(after: i) } else { break }
    }
    guard let v = Double(t[t.startIndex..<end]) else { return nil }
    return (v, t[end...].trimmingCharacters(in: .whitespaces).lowercased())
}

/// Ecowitt gateways and consoles: GET /get_livedata_info. Values come as text in whatever units the gateway is set to.
struct EcowittState {
    var reading = WeatherNow()
    var strikes: [LightningStrike] = []
    var hasLightning = false
    private var lastStrikeKey: String?

    static func tempC(_ v: Double, _ unit: String) -> Double { unit.contains("f") ? WeatherMath.fToC(v) : v }
    static func speedMS(_ v: Double, _ unit: String) -> Double {
        if unit.contains("mph") { return v / WeatherMath.mphPerMS }
        if unit.contains("km") { return v / WeatherMath.kmhPerMS }
        if unit.contains("kn") { return v * 0.514444 }
        if unit.contains("ft") { return v * 0.3048 }
        return v
    }
    static func mm(_ v: Double, _ unit: String) -> Double { unit.hasPrefix("in") ? v * WeatherMath.mmPerInch : v }
    static func hPa(_ v: Double, _ unit: String) -> Double {
        if unit.contains("inhg") { return v * WeatherMath.hPaPerInHg }
        if unit.contains("mmhg") { return v * 1.3332239 }
        return v
    }
    static func km(_ v: Double, _ unit: String) -> Double { unit.contains("mi") ? v / WeatherMath.miPerKm : v }

    private static let stampFormats = ["MM/dd/yyyy HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "dd/MM/yyyy HH:mm:ss"]
    static func stamp(_ s: String) -> Date? {
        for f in stampFormats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = f
            if let d = df.date(from: s) { return d }
        }
        return nil
    }

    mutating func apply(_ o: [String: Any], now: Date = Date()) -> Bool {
        let j = JSONPath(o)
        let common = j["common_list"].array
        guard !common.isEmpty || j["rain"].value != nil || j["piezoRain"].value != nil || j["wh25"].value != nil else { return false }
        func item(_ list: [JSONPath], _ id: String) -> (value: Double, unit: String)? {
            guard let e = list.first(where: { ($0["id"].string ?? "").lowercased() == id.lowercased() }),
                  let raw = e["val"].string ?? e["val"].double.map({ String($0) }),
                  var m = splitMeasure(raw) else { return nil }
            if m.unit.isEmpty, let u = e["unit"].string { m.unit = u.lowercased() }
            return m
        }
        if let t = item(common, "0x02") { reading.tempC = Self.tempC(t.value, t.unit) }
        if let h = item(common, "0x07") { reading.humidity = h.value }
        if let d = item(common, "0x0A") { reading.windDir = d.value }
        if let w = item(common, "0x0B") { reading.windMS = Self.speedMS(w.value, w.unit) }
        if let g = item(common, "0x0C") { reading.gustMS = Self.speedMS(g.value, g.unit) }
        // a tipping-bucket gauge reports under "rain", the newer haptic one under "piezoRain"
        for key in ["rain", "piezoRain"] {
            let list = j[key].array
            if let r = item(list, "0x0E") { reading.rainRateMMH = Self.mm(r.value, r.unit) }
            if let d = item(list, "0x10") { reading.rainTodayMM = Self.mm(d.value, d.unit) }
        }
        if let rel = j["wh25"][0]["rel"].string.flatMap(splitMeasure) ?? j["wh25"][0]["abs"].string.flatMap(splitMeasure) {
            reading.pressureHPa = Self.hPa(rel.value, rel.unit)
        }
        if let c = reading.tempC { reading.feelsC = WeatherMath.feelsLike(tempC: c, humidity: reading.humidity, windMS: reading.windMS) }
        reading.observedAt = now

        // lightning (the optional WH57 sensor): a strike is a change in what the gateway last reported
        let l = j["lightning"][0]
        if let dist = l["distance"].string {
            hasLightning = true
            let when = l["timestamp"].string ?? l["date"].string ?? ""
            let key = "\(dist)|\(when)|\(l["count"].string ?? "")"
            if let m = splitMeasure(dist) {
                let parsed = Self.stamp(when)
                if key != lastStrikeKey, lastStrikeKey != nil || parsed != nil {
                    strikes.append(LightningStrike(time: parsed ?? now, km: Self.km(m.value, m.unit)))
                }
            }
            lastStrikeKey = key
            strikes.removeAll { now.timeIntervalSince($0.time) > 3600 }
        }
        return true
    }
}

final class EcowittStation: PolledStation, StationProvider {
    let name = "Ecowitt"
    private var state = EcowittState()

    init(host: String) { super.init(host: host, interval: 30) }
    var readsEvery: TimeInterval { 30 }

    var capabilities: StationCapabilities {
        var c: StationCapabilities = [.temperature, .wind, .rain, .pressure]
        if state.hasLightning { c.insert(.lightning) }
        return c
    }
    var reading: WeatherNow { state.reading }
    var strikes: [LightningStrike] { state.strikes }
    var status: String { statusLine("Ecowitt") }
    override var url: URL? { URL(string: "http://\(host)/get_livedata_info?") }
    override func ingest(_ o: [String: Any], now: Date) -> Bool { state.apply(o, now: now) }
}

/// Davis WeatherLink Live: GET /v1/current_conditions (US units: °F, mph, inHg, rain in bucket counts).
enum DavisParser {
    static func parse(_ o: [String: Any], now: Date = Date()) -> WeatherNow? {
        let conditions = JSONPath(o)["data"]["conditions"].array
        guard !conditions.isEmpty else { return nil }
        var n = WeatherNow()
        var found = false
        for c in conditions {
            switch c["data_structure_type"].int ?? 0 {
            case 1:     // the outdoor sensor suite
                guard n.tempC == nil else { continue }
                if let f = c["temp"].double { n.tempC = WeatherMath.fToC(f); found = true }
                n.humidity = c["hum"].double
                n.windMS = (c["wind_speed_last"].double ?? c["wind_speed_avg_last_1_min"].double).map { $0 / WeatherMath.mphPerMS }
                n.gustMS = c["wind_speed_hi_last_10_min"].double.map { $0 / WeatherMath.mphPerMS }
                n.windDir = c["wind_dir_last"].double
                if let hi = c["thsw_index"].double ?? c["heat_index"].double, let f = c["temp"].double, f >= 80 { n.feelsC = WeatherMath.fToC(hi) }
                else if let wc = c["wind_chill"].double { n.feelsC = WeatherMath.fToC(wc) }
                // rain comes in bucket tips: the size of a tip depends on the collector fitted
                let tip: Double
                switch c["rain_size"].int ?? 1 {
                case 2: tip = 0.2
                case 3: tip = 0.1
                case 4: tip = 0.001 * WeatherMath.mmPerInch
                default: tip = 0.01 * WeatherMath.mmPerInch
                }
                n.rainRateMMH = c["rain_rate_last"].double.map { $0 * tip }
                n.rainTodayMM = c["rainfall_daily"].double.map { $0 * tip }
            case 3:     // the barometer
                if let p = c["bar_sea_level"].double { n.pressureHPa = p * WeatherMath.hPaPerInHg; found = true }
            default: break
            }
        }
        guard found else { return nil }
        n.observedAt = now
        return n
    }
}

final class DavisStation: PolledStation, StationProvider {
    let name = "Davis WeatherLink Live"
    let capabilities: StationCapabilities = [.temperature, .wind, .rain, .pressure]
    private(set) var reading = WeatherNow()
    let strikes: [LightningStrike] = []

    init(host: String) { super.init(host: host, interval: 10) }
    var readsEvery: TimeInterval { 10 }

    var status: String { statusLine("WeatherLink Live") }
    override var url: URL? { URL(string: "http://\(host)/v1/current_conditions") }
    override func ingest(_ o: [String: Any], now: Date) -> Bool {
        guard let n = DavisParser.parse(o, now: now) else { return false }
        reading = n
        return true
    }
}
