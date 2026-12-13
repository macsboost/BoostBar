import AppKit
import CoreLocation

/// Where the weather is for: this Mac's location (asked for once, kept to about a kilometre), or a place typed
/// into Settings (a ZIP code, a town, or "latitude, longitude").
final class WeatherLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var asked = false
    private var answered: (() -> Void)?
    private var lastRequest = Date.distantPast
    private(set) var problem: String?
    var onChange: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    var status: String {
        if let problem { return problem }
        guard let c = Prefs.weatherCoordinate else {
            if Prefs.weatherStationPlace { return "Waiting for your station's location from Tempest…" }
            return Prefs.weatherManual ? "Type a ZIP code, a town, or latitude, longitude." : "Finding this Mac's location…"
        }
        let place = Prefs.weatherPlace
        return (place.isEmpty ? "" : "\(place), ") + String(format: "%.2f, %.2f", c.lat, c.lon)
    }

    /// "33.69, -78.89" → a coordinate, without asking anyone.
    static func parseCoordinate(_ text: String) -> (lat: Double, lon: Double)? {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).compactMap { Double($0) }
        guard parts.count == 2, abs(parts[0]) <= 90, abs(parts[1]) <= 180, text.contains(".") || text.contains(",") else { return nil }
        return (parts[0], parts[1])
    }

    func refresh() {
        if Prefs.weatherStationPlace {
            problem = nil
            // another place's coordinate must not stand in for the station's
            if !Prefs.weatherResolved.hasPrefix("tempest:"), Prefs.weatherCoordinate != nil { Prefs.weatherCoordinate = nil; Prefs.weatherPlace = ""; onChange?() }
        } else if Prefs.weatherManual { resolveManual() } else {
            // coming back from the station's place: find this Mac afresh
            if Prefs.weatherResolved.hasPrefix("tempest:") { Prefs.weatherCoordinate = nil; Prefs.weatherPlace = ""; Prefs.weatherResolved = ""; lastRequest = .distantPast }
            locate()
        }
    }

    /// "My Tempest station": the station's own location and name, from Tempest's online service.
    func useStation(_ c: (lat: Double, lon: Double), name: String, id: String) {
        guard Prefs.weatherStationPlace else { return }
        let key = "tempest:" + id
        if Prefs.weatherResolved == key, let o = Prefs.weatherCoordinate, abs(o.lat - c.lat) < 0.011, abs(o.lon - c.lon) < 0.011,
           Prefs.weatherPlace == name || name.isEmpty { return }
        store(c, place: name, resolvedFrom: key)
    }

    private func resolveManual() {
        let text = Prefs.weatherPlaceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { problem = nil; return }
        if text == Prefs.weatherResolved, Prefs.weatherCoordinate != nil { problem = nil; return }
        if let c = Self.parseCoordinate(text) {
            store(c, place: "", resolvedFrom: text)
            name(c)
            return
        }
        geocoder.cancelGeocode()
        geocoder.geocodeAddressString(text) { [weak self] marks, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let m = marks?.first, let loc = m.location else {
                    self.problem = "Couldn't find “\(text)”. Try a ZIP code, “Town, State”, or latitude, longitude."
                    self.onChange?()
                    return
                }
                self.store((loc.coordinate.latitude, loc.coordinate.longitude), place: WeatherLocation.placeName(m), resolvedFrom: text)
            }
        }
    }

    private func locate() {
        switch manager.authorizationStatus {
        case .notDetermined:
            if !asked {
                asked = true
                // in turn with the other first-run prompts; done when answered (or after a minute)
                PromptQueue.add { [weak self] done in
                    guard let self, self.manager.authorizationStatus == .notDetermined else { done(); return }
                    self.answered = done
                    self.manager.requestWhenInUseAuthorization()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { done() }
                }
            }
            problem = Prefs.weatherCoordinate == nil ? "Allow BoostBar in the Location Services prompt, or type a place below." : nil
        case .denied, .restricted:
            problem = "Location Services is off for BoostBar (System Settings ▸ Privacy & Security ▸ Location Services). Type a place below instead."
        default:
            problem = nil
            guard Date().timeIntervalSince(lastRequest) > 60 else { return }
            lastRequest = Date()
            manager.requestLocation()
        }
    }

    private func store(_ c: (lat: Double, lon: Double), place: String, resolvedFrom: String) {
        let old = Prefs.weatherCoordinate
        Prefs.weatherCoordinate = c
        Prefs.weatherPlace = place
        Prefs.weatherResolved = resolvedFrom
        problem = nil
        if old == nil || abs(old!.lat - c.lat) > 0.005 || abs(old!.lon - c.lon) > 0.005 || !place.isEmpty { onChange?() }
    }

    private static func placeName(_ m: CLPlacemark) -> String {
        [m.locality ?? m.subAdministrativeArea, m.administrativeArea ?? m.country].compactMap { $0 }.joined(separator: ", ")
    }

    private func name(_ c: (lat: Double, lon: Double)) {
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(CLLocation(latitude: c.lat, longitude: c.lon)) { [weak self] marks, _ in
            DispatchQueue.main.async {
                guard let m = marks?.first else { return }
                let n = WeatherLocation.placeName(m)
                if !n.isEmpty, n != Prefs.weatherPlace { Prefs.weatherPlace = n; self?.onChange?() }
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard Prefs.weatherUsesMac, let l = locations.last else { return }
        let c = (lat: l.coordinate.latitude, lon: l.coordinate.longitude)
        let old = Prefs.weatherCoordinate
        // the same spot to within a kilometre or so: keep what's stored (and its name)
        if let o = old, abs(o.lat - c.lat) < 0.011, abs(o.lon - c.lon) < 0.011 { problem = nil; return }
        store(c, place: "", resolvedFrom: "")
        name(c)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if Prefs.weatherCoordinate == nil, Prefs.weatherUsesMac {
            problem = "Couldn't get this Mac's location (\(error.localizedDescription)). Type a place below instead."
            onChange?()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus != .notDetermined, let f = answered { answered = nil; f() }
        guard Prefs.showWeather, Prefs.weatherUsesMac else { return }
        locate()
        onChange?()
    }
}

/// The weather gauge's engine: keeps a forecast, the alerts and (optionally) a local station's readings fresh,
/// runs them through the priority ladder, and builds the hover panel.
final class WeatherCenter {
    let location = WeatherLocation()
    let radar = WeatherRadar()
    private let ladder = WeatherLadder()

    private var provider: WeatherProvider = NWSProvider()
    private var providerKey = ""
    private var station: StationProvider?
    private var stationKey = ""

    private var report: WeatherReport?
    private var reportAt: Date?
    private var reportFor: (lat: Double, lon: Double)?
    private var alerts: [WeatherAlert] = []
    private var lastForecastTry = Date.distantPast
    private var lastAlertTry = Date.distantPast
    private var lastLocationTry = Date.distantPast
    private var fetching = false
    private(set) var lastError: String?
    /// Pressure every ten minutes over the last three hours, for the trend.
    private var pressureLog: [(time: Date, hPa: Double)] = []
    /// The station's wind over the last hour, a sample a minute, for the radar window's chart.
    private(set) var stationWindLog: [(time: Date, windMS: Double, gustMS: Double?)] = []

    private(set) var running = false
    /// What the menu bar shows right now (refreshed by `tick`).
    private(set) var tile = WeatherTile()
    private var fullTile = WeatherTile()

    /// Called when something Settings shows has changed (a fetch finished, the location moved, a station spoke up).
    var onChange: (() -> Void)?
    /// Called (at most every few seconds) as a station's readings arrive, so Settings can show them live.
    var onStationReading: (() -> Void)?
    /// Called while the hover panel is open, each time the radar loop steps.
    var onHoverFrame: (() -> Void)?
    private var hoverTimer: Timer?
    private var radarStep = 0

    private static let forecastEvery: TimeInterval = 600
    private static let retryEvery: TimeInterval = 120
    private static let alertsEvery: TimeInterval = 180
    private static let stationSilence: TimeInterval = 180

    init() {
        location.onChange = { [weak self] in self?.locationChanged() }
        radar.onUpdate = { [weak self] in self?.onHoverFrame?() }
    }

    var format: WeatherFormat { WeatherFormat(units: Prefs.weatherUnits) }

    // MARK: Settings

    func applySettings() {
        let on = Prefs.showWeather
        if !on {
            if running { station?.stop(); station = nil; stationKey = ""; hoverEnded() }
            running = false
            return
        }
        running = true

        var s = WeatherLadderSettings()
        s.units = Prefs.weatherUnits
        s.disabled = Prefs.weatherRungsOff
        s.temperatureOnly = Prefs.weatherTempOnly
        s.gustMS = Prefs.weatherGust / WeatherMath.mphPerMS
        s.lightningKm = Prefs.weatherLightning / WeatherMath.miPerKm
        s.popPercent = Prefs.weatherPop
        ladder.settings = s

        let pk = "\(Prefs.weatherProvider)|\(Prefs.weatherOpenMeteoKey)"
        if pk != providerKey {
            providerKey = pk
            provider = Prefs.weatherProvider == 1 ? OpenMeteoProvider(apiKey: Prefs.weatherOpenMeteoKey) : NWSProvider()
            report = nil; reportAt = nil; lastError = nil
            lastForecastTry = .distantPast
        }

        // "My Tempest station" is always the Tempest, with its ID and token for when the hub isn't on this network
        let follow = Prefs.weatherFollowStation
        let kind = follow ? StationKind.tempest : Prefs.weatherStation
        let id = Prefs.weatherTempestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let sk = follow ? "follow|\(id)|\(TempestToken.value.hashValue)" : "\(kind.rawValue)|\(kind.needsHost ? Prefs.weatherStationHost : "")"
        if sk != stationKey {
            stationKey = sk
            station?.stop()
            if follow {
                let t = TempestStation(stationID: id, token: TempestToken.value)
                t.onPlace = { [weak self] c, name in self?.location.useStation(c, name: name, id: id) }
                station = t
            } else {
                station = kind.make(host: Prefs.weatherStationHost)
            }
            var first = true
            var told = Date.distantPast
            stationWindLog = []
            station?.onUpdate = { [weak self] in
                if first { first = false; self?.onChange?() }     // Settings shows "last reading …"
                // …and the readings themselves, kept current (a Tempest speaks every three seconds; that's often enough)
                if Date().timeIntervalSince(told) >= 3 { told = Date(); self?.onStationReading?() }
                self?.logStationWind()
            }
            station?.start()
        }

        location.refresh()
        lastLocationTry = Date()
        tick()
    }

    private func locationChanged() {
        report = nil; reportAt = nil; alerts = []; lastError = nil
        lastForecastTry = .distantPast; lastAlertTry = .distantPast
        ladder.reset()
        if running { tick() }
        onChange?()
    }

    // MARK: Once a second

    func tick() {
        guard running else { return }
        let now = Date()
        if Prefs.weatherUsesMac, now.timeIntervalSince(lastLocationTry) > 3 * 3600 {
            lastLocationTry = now
            location.refresh()
        }
        if let c = Prefs.weatherCoordinate {
            let due = report == nil || lastError != nil ? Self.retryEvery : Self.forecastEvery
            if !fetching, now.timeIntervalSince(lastForecastTry) >= due { fetchForecast(c) }
            if now.timeIntervalSince(lastAlertTry) >= Self.alertsEvery { fetchAlerts(c) }
        }
        evaluate(now)
    }

    private func fetchForecast(_ c: (lat: Double, lon: Double)) {
        fetching = true
        lastForecastTry = Date()
        let key = providerKey
        provider.fetch(lat: c.lat, lon: c.lon) { [weak self] r in
            guard let self else { return }
            self.fetching = false
            guard key == self.providerKey else { return }      // the provider was switched while this was in flight
            switch r {
            case .failure(let e):
                self.lastError = e.localizedDescription
            case .success(let rep):
                self.report = rep
                self.reportAt = Date()
                self.reportFor = c
                self.lastError = nil
                if let p = rep.place, !p.isEmpty, Prefs.weatherPlace.isEmpty { Prefs.weatherPlace = p }
            }
            self.evaluate(Date())
            self.onChange?()
        }
    }

    private func fetchAlerts(_ c: (lat: Double, lon: Double)) {
        lastAlertTry = Date()
        // the Weather Service only covers the US and its territories; don't ask about anywhere else
        guard c.lat > 13, c.lat < 72, c.lon < -64 || c.lon > 144 else { alerts = []; return }
        NWSProvider.alerts(lat: c.lat, lon: c.lon) { [weak self] r in
            if case .success(let a) = r { self?.alerts = a }
        }
    }

    /// Current conditions: the provider's, with a station's readings laid over them while the station is talking.
    private var stationIsLive: Bool {
        guard let h = station?.lastHeard else { return false }
        return Date().timeIntervalSince(h) < Self.stationSilence
    }

    /// The weather station, while it is talking, for the radar window: (name, reading, strikes, last heard).
    var stationSnapshot: (name: String, reading: WeatherNow, strikes: [LightningStrike], lastHeard: Date?)? {
        guard stationIsLive, let s = station else { return nil }
        return (s.name, s.reading, s.strikes, s.lastHeard)
    }

    var current: WeatherNow? {
        guard stationIsLive, let s = station else { return report?.now }
        return (report?.now ?? WeatherNow()).overlaid(with: s.reading)
    }

    private var updatedAt: Date? {
        let live = stationIsLive ? station?.lastHeard : nil
        return [reportAt, live].compactMap { $0 }.max()
    }

    /// The chance of precipitation over the hour ahead.
    private func nextHourPop(_ now: Date) -> Double? {
        report?.hours.filter { $0.time.addingTimeInterval(3600) > now && $0.time <= now.addingTimeInterval(3600) }.compactMap(\.pop).max()
    }

    private func evaluate(_ now: Date) {
        let cur = current
        if let p = cur?.pressureHPa, pressureLog.last.map({ now.timeIntervalSince($0.time) >= 600 }) ?? true {
            pressureLog.append((now, p))
            pressureLog.removeAll { now.timeIntervalSince($0.time) > 3 * 3600 + 60 }
        }
        var i = WeatherLadderInput()
        i.now = now
        i.current = cur
        i.updatedAt = updatedAt
        i.alerts = alerts
        i.nextHourPop = nextHourPop(now)
        i.minutesToRain = report?.minutesToRain.flatMap { m -> Int? in
            guard let at = reportAt else { return nil }
            let left = m - Int(now.timeIntervalSince(at) / 60)
            return left > 0 ? left : nil
        }
        if stationIsLive, let s = station { i.station = s.capabilities; i.strikes = s.strikes }
        fullTile = ladder.evaluate(i)
        var t = fullTile
        // opt-in: alternate the urgent reading with the temperature every four seconds (the glyph stays)
        if Prefs.weatherCycle, t.rung != .baseline, Int(now.timeIntervalSinceReferenceDate / 4) % 2 == 1, let c = cur?.tempC {
            t.text = format.temp(c)
        }
        tile = t
    }

    // MARK: Settings read-outs

    var summary: String {
        guard running else { return "" }
        if Prefs.weatherCoordinate == nil { return "" }
        if let e = lastError, report == nil { return "No forecast yet: \(e)" }
        guard let c = current else { return "Fetching the forecast…" }
        var parts: [String] = []
        if let t = c.tempC { parts.append(format.temp(t)) }
        if c.sky != .unknown { parts.append(c.sky.title.lowercased()) }
        if let w = c.windMS { parts.append("wind \(format.speed(w))") }
        var s = "Now: " + parts.joined(separator: ", ") + " (from \(sourceName))."
        if let e = lastError { s += " Last update failed: \(e)" }
        return s
    }

    var stationStatus: String { running ? (station?.status ?? "") : "" }

    /// What the station itself is reporting right now, for Settings (empty unless it is being received).
    var stationReadings: String {
        guard running, stationIsLive, let s = station else { return "" }
        let f = format, r = s.reading
        var a: [String] = [], b: [String] = []
        if let v = r.tempC { a.append("Temperature \(f.temp(v))") }
        if let v = r.feelsC, let t = r.tempC, abs(v - t) >= 1 { a.append("feels \(f.temp(v))") }
        if let v = r.humidity { a.append(String(format: "Humidity %.0f%%", v)) }
        if let w = r.windMS {
            var t = "Wind " + (w < 0.5 ? "calm" : (r.windDir.map { WeatherMath.compass($0) + " " } ?? "") + f.speed(w))
            if let g = r.gustMS, g > w + 0.5 { t += String(format: ", gusts %.0f", f.speedValue(g)) }
            a.append(t)
        }
        if let p = r.pressureHPa { b.append("Pressure \(f.pressure(p))") }
        if let v = r.rainRateMMH { b.append(v > 0.05 ? "Raining \(f.rate(v))" : "No rain") }
        if let v = r.rainTodayMM { b.append("Rain today \(f.rain(v))") }
        if s.capabilities.contains(.lightning) {
            let recent = s.strikes.filter { Date().timeIntervalSince($0.time) < 3600 }
            if let near = recent.min(by: { $0.km < $1.km }) {
                b.append("Lightning: \(recent.count) strike\(recent.count == 1 ? "" : "s") in the last hour, nearest \(f.distance(near.km))")
            } else {
                b.append("No lightning in the last hour")
            }
        }
        let lines = [a, b].filter { !$0.isEmpty }.map { $0.joined(separator: "  ·  ") }
        return lines.isEmpty ? "" : "Receiving from your \(s.name):\n" + lines.joined(separator: "\n")
    }

    /// What makes the automatic radar view close in: raining, snowing or storming here now, or rain on the way
    /// (an even chance or better, or a wet sky, in any of the next twelve hours).
    private var outlook: WeatherRadar.Span.Outlook {
        if fullTile.active.contains(where: { $0.rung == .warning || $0.rung == .lightning || $0.rung == .heavyRain }) { return .raining }
        if let c = current, c.sky.isWet || (c.rainRateMMH ?? 0) > 0.1 { return .raining }
        let now = Date()
        let ahead = (report?.hours ?? []).filter { $0.time.addingTimeInterval(3600) > now && $0.time <= now.addingTimeInterval(12 * 3600) }
        return ahead.contains { ($0.pop ?? 0) >= 50 || $0.sky.isWet } ? .rainForecast : .clear
    }

    private func refreshRadar() {
        guard Prefs.weatherRadar, let c = Prefs.weatherCoordinate else { return }
        radar.refreshIfNeeded(lat: c.lat, lon: c.lon, widthMeters: WeatherRadar.Span.width(Prefs.weatherRadarSpan, outlook: outlook),
                              style: Prefs.weatherRadarStyle)
    }

    private var sourceName: String {
        if stationIsLive, let s = station { return "your \(s.name) station and \(provider.name)" }
        return provider.name
    }

    // MARK: Hover panel

    func hoverBegan() {
        guard running, hoverTimer == nil else { return }
        refreshRadar()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.radarStep += 1
            if self.radarStep % 600 == 0 { self.refreshRadar() }
            if self.showsRadar { self.onHoverFrame?() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        hoverTimer = t
    }

    func hoverEnded() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private var showsRadar: Bool {
        guard Prefs.weatherRadar, let c = Prefs.weatherCoordinate else { return false }
        return Prefs.weatherRadarStyle.covers(lat: c.lat, lon: c.lon)
    }

    /// The loop plays through, then rests on the newest frame for a moment.
    private var radarFrame: Int {
        let n = radar.frameCount
        guard n > 0 else { return 0 }
        return min(n - 1, radarStep % (n + 4))
    }

    private func logStationWind() {
        guard let r = station?.reading, let w = r.windMS else { return }
        let now = Date()
        if let last = stationWindLog.last, now.timeIntervalSince(last.time) < 60 { return }
        stationWindLog.append((now, w, r.gustMS))
        stationWindLog.removeAll { now.timeIntervalSince($0.time) > 3600 }
    }

    /// How far the pressure has moved over the last few hours (at least 50 minutes of readings), for the radar window.
    var pressureChange: (hPa: Double, hours: Double)? {
        guard let first = pressureLog.first, let last = pressureLog.last else { return nil }
        let span = last.time.timeIntervalSince(first.time)
        guard span >= 3000 else { return nil }
        return (last.hPa - first.hPa, span / 3600)
    }

    /// Whether the station measures lightning (so the radar window can say "None" rather than leave it out).
    var stationSeesLightning: Bool { station?.capabilities.contains(.lightning) ?? false }
    /// How often the station's readings arrive, and whether they come from Tempest online rather than the network.
    var stationReadsEvery: TimeInterval { station?.readsEvery ?? 60 }
    var stationReadOnline: Bool { (station as? TempestStation)?.readOnline ?? false }

    /// The next 24 hours of the forecast, the same hours the hover panel's chart draws.
    var nextHours: [WeatherHour] { Array((report?.hours ?? []).prefix(25)) }

    private func pressureTrend(_ now: Double) -> String {
        guard let first = pressureLog.first, let last = pressureLog.last, last.time.timeIntervalSince(first.time) >= 3000 else { return "" }
        let d = now - first.hPa
        return d > 1 ? " rising" : d < -1 ? " falling" : " steady"
    }

    func hoverContent() -> HoverContent? {
        guard running else { return nil }
        let f = format
        let cur = current
        let t = fullTile
        var title = "Weather"
        if let c = cur {
            var bits: [String] = []
            if let v = c.tempC { bits.append(f.temp(v)) }
            if c.sky != .unknown { bits.append(c.sky.title) }
            if !bits.isEmpty { title += ": " + bits.joined(separator: " ") }
        }
        if !Prefs.weatherPlace.isEmpty { title += "  ·  " + Prefs.weatherPlace }

        var lines: [String] = []
        if !t.reason.isEmpty { lines.append(t.reason) }
        for a in t.active where a.rung != t.rung { lines.append("• " + a.text) }
        if Prefs.weatherCoordinate == nil { lines.append(location.status) }
        else if cur == nil { lines.append(lastError.map { "No forecast yet: \($0)" } ?? "Fetching the forecast…") }
        if let c = cur {
            var a: [String] = []
            if let v = c.feelsC, let temp = c.tempC, abs(v - temp) >= 1 { a.append("Feels \(f.temp(v))") }
            if let h = c.humidity { a.append(String(format: "Humidity %.0f%%", h)) }
            if let w = c.windMS {
                var s = "Wind " + (w < 0.5 ? "calm" : (c.windDir.map { WeatherMath.compass($0) + " " } ?? "") + f.speed(w))
                if let g = c.gustMS, g > w + 1.5 { s += String(format: ", gusts %.0f", f.speedValue(g)) }
                a.append(s)
            }
            if !a.isEmpty { lines.append(a.joined(separator: "  ·  ")) }
            var b: [String] = []
            if let p = c.pressureHPa { b.append("Pressure \(f.pressure(p))\(pressureTrend(p))") }
            if let r = c.rainRateMMH, r > 0.05 { b.append("Rain \(f.rate(r))") }
            if let r = c.rainTodayMM { b.append("Today \(f.rain(r))") }
            if !b.isEmpty { lines.append(b.joined(separator: "  ·  ")) }
        }

        let hours = Array((report?.hours ?? []).prefix(25))
        let withRadar = showsRadar
        let frame = radarFrame
        let radar = self.radar
        var credits = [provider.attribution]
        if stationIsLive, let s = station { credits.insert("Now: your \(s.name) station", at: 0) }
        if withRadar { credits.append(WeatherRadar.attribution) }
        let chartH: CGFloat = hours.count > 1 ? 92 : 0
        let radarH: CGFloat = withRadar ? WeatherRadar.size.height + 8 : 0
        let creditH: CGFloat = CGFloat(credits.count) * 12 + 4

        var c = HoverContent(title: title, lines: lines,
                             top: .init(label: "", values: [], color: .clear, format: { _ in "" }),
                             bottom: .init(label: "", values: [], color: .clear, format: { _ in "" }), timespan: "")
        c.showsChart = false
        c.custom = .init(height: chartH + radarH + creditH) { r in
            var y = r.minY
            if chartH > 0 {
                WeatherCenter.drawForecast(hours, in: NSRect(x: r.minX, y: y, width: r.width, height: chartH - 8), format: f)
                y += chartH
            }
            if withRadar {
                radar.draw(in: NSRect(x: r.minX, y: y, width: r.width, height: WeatherRadar.size.height), frame: frame, metric: f.units == .metric)
                y += radarH
            }
            let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
            for line in credits {
                (line as NSString).draw(at: NSPoint(x: r.minX, y: y + 2), withAttributes: small)
                y += 12
            }
        }
        return c
    }

    /// A made-up stormy afternoon, for the Settings snapshots (`--snapshot-settings`) that check the panel's layout.
    static func sampleHover() -> HoverContent {
        let f = WeatherFormat(units: .us)
        let start = Date(timeIntervalSince1970: 1_795_878_000)
        let hours = (0..<25).map { i -> WeatherHour in
            let x = Double(i)
            return WeatherHour(time: start.addingTimeInterval(x * 3600), tempC: 22 + 6 * sin((x - 3) / 24 * 2 * .pi),
                               pop: max(0, 85 - abs(x - 5) * 22), sky: .rain)
        }
        let radar = WeatherRadar()
        let credits = ["Now: your Tempest station", "Forecast and alerts: US National Weather Service", WeatherRadar.attribution]
        var c = HoverContent(title: "Weather: 74° Thunderstorm  ·  Myrtle Beach, SC",
                             lines: ["Showing lightning: 4 mi, 3 min ago", "• Rain likely within the hour: 80%", "• Wind Advisory",
                                     "Feels 77°  ·  Humidity 78%  ·  Wind SW 14 mph, gusts 26", "Pressure 29.71 inHg falling  ·  Today 0.12 in"],
                             top: .init(label: "", values: [], color: .clear, format: { _ in "" }),
                             bottom: .init(label: "", values: [], color: .clear, format: { _ in "" }), timespan: "")
        c.showsChart = false
        c.custom = .init(height: 92 + WeatherRadar.size.height + 8 + CGFloat(credits.count) * 12 + 4) { r in
            var y = r.minY
            drawForecast(hours, in: NSRect(x: r.minX, y: y, width: r.width, height: 84), format: f)
            y += 92
            radar.draw(in: NSRect(x: r.minX, y: y, width: r.width, height: WeatherRadar.size.height), frame: 0)
            y += WeatherRadar.size.height + 8
            let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
            for line in credits {
                (line as NSString).draw(at: NSPoint(x: r.minX, y: y + 2), withAttributes: small)
                y += 12
            }
        }
        return c
    }

    /// The next 24 hours: the temperature as a line, the chance of rain as bars behind it. Drawn in a flipped view.
    static func drawForecast(_ hours: [WeatherHour], in r: NSRect, format f: WeatherFormat) {
        NSColor.white.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        guard hours.count > 1 else { return }
        let plot = NSRect(x: r.minX + 6, y: r.minY + 16, width: r.width - 12, height: r.height - 32)
        let step = plot.width / CGFloat(hours.count - 1)
        let dim = NSColor.white.withAlphaComponent(0.6)
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium), .foregroundColor: dim]

        // chance of rain: bars from the bottom, full height = 100%
        let rainColor = NSColor.systemTeal
        for (i, h) in hours.enumerated() {
            guard let p = h.pop, p >= 5 else { continue }
            let bh = plot.height * CGFloat(min(100, p) / 100)
            let bw = max(2, step - 2)
            rainColor.withAlphaComponent(0.4).setFill()
            NSBezierPath(rect: NSRect(x: plot.minX + CGFloat(i) * step - bw / 2, y: plot.maxY - bh, width: bw, height: bh)).fill()
        }

        // temperature
        let temps = hours.map(\.tempC)
        let lo = temps.min() ?? 0, hi = temps.max() ?? 1
        let range = max(hi - lo, 2)
        func pt(_ i: Int) -> NSPoint {
            NSPoint(x: plot.minX + CGFloat(i) * step, y: plot.maxY - plot.height * CGFloat((temps[i] - lo) / range))
        }
        let line = NSBezierPath()
        for i in temps.indices { i == 0 ? line.move(to: pt(i)) : line.line(to: pt(i)) }
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        NSColor.systemOrange.setStroke()
        line.stroke()

        // labels: the high and the low where they fall, the clock along the bottom
        if let iHi = temps.firstIndex(of: hi), let iLo = temps.firstIndex(of: lo) {
            for (i, above) in [(iHi, true), (iLo, false)] where hi - lo >= 1 || above {
                let s = NSAttributedString(string: f.temp(temps[i]), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold),
                                                                                .foregroundColor: NSColor.white])
                let w = s.size().width
                let p = pt(i)
                let x = min(max(p.x - w / 2, r.minX + 4), r.maxX - w - 4)
                s.draw(at: NSPoint(x: x, y: above ? p.y - 13 : p.y + 2))
            }
        }
        let clock = DateFormatter()
        clock.setLocalizedDateFormatFromTemplate("j")
        for i in stride(from: 0, to: hours.count, by: 6) {
            let label = i == 0 ? "now" : clock.string(from: hours[i].time)
            let w = (label as NSString).size(withAttributes: small).width
            let x = min(max(plot.minX + CGFloat(i) * step - w / 2, r.minX + 4), r.maxX - w - 4)
            (label as NSString).draw(at: NSPoint(x: x, y: r.maxY - 14), withAttributes: small)
        }
        let maxPop = hours.compactMap(\.pop).max() ?? 0
        let legend = String(format: "rain chance up to %.0f%%", maxPop)
        let lw = (legend as NSString).size(withAttributes: small).width
        (legend as NSString).draw(at: NSPoint(x: r.maxX - lw - 6, y: r.minY + 3), withAttributes: small)
        ("next 24 hours" as NSString).draw(at: NSPoint(x: r.minX + 6, y: r.minY + 3), withAttributes: small)
    }
}
