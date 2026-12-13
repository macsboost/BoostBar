import AppKit
import WebKit

/// The big radar window, opened by clicking the weather piece: the live map with the radar loop, a time slider and
/// the controls the hover panel leaves out, plus warnings, rain timing and the weather station's readings.
/// The page is Resources/RadarWindow.html (shared with Windows and Linux); the app hands it the place, the units
/// and the latest readings.
final class RadarWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    static let shared = RadarWindow()
    private var window: NSWindow?
    private var web: WKWebView?
    private var loaded = false
    weak var weather: WeatherCenter?

    func show(weather w: WeatherCenter) {
        weather = w
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); update(); return }
        guard let url = Bundle.main.url(forResource: "RadarWindow", withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8) else {
            NSSound.beep(); return
        }
        let cfg = WKWebViewConfiguration()
        let boot = "window.boostbar = \(Self.json(config()));"
        cfg.userContentController.addUserScript(WKUserScript(source: boot, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let v = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 720), configuration: cfg)
        v.navigationDelegate = self
        v.setValue(false, forKey: "drawsBackground")
        // a made-up https origin, so the page's remembered choices (localStorage) stick between openings
        v.loadHTMLString(html, baseURL: URL(string: "https://radar.boostbar.invalid/"))
        let win = NSWindow(contentRect: v.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        win.title = "Radar" + (Prefs.weatherPlace.isEmpty ? "" : " · " + Prefs.weatherPlace)
        win.contentView = v
        win.minSize = NSSize(width: 520, height: 380)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.setFrameAutosaveName("BoostBarRadarWindow")
        if !win.setFrameUsingName("BoostBarRadarWindow") { win.center() }
        window = win; web = v; loaded = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Fresh readings for an open window (called when the weather changes).
    func update() {
        guard loaded, let web else { return }
        web.evaluateJavaScript("window.bbUpdate && window.bbUpdate(\(Self.json(live())))", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; update() }

    /// Links in the page (the map credits) open in the browser rather than in this window.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let u = action.request.url { NSWorkspace.shared.open(u); decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func windowWillClose(_ notification: Notification) {
        web?.stopLoading(); window?.contentView = nil
        window = nil; web = nil; loaded = false     // nothing keeps running once it's closed
    }

    private func config() -> [String: Any] {
        let c = Prefs.weatherCoordinate ?? (lat: 33.6891, lon: -78.8867)
        var o: [String: Any] = ["lat": c.lat, "lon": c.lon, "place": Prefs.weatherPlace,
                                "fahrenheit": Prefs.weatherUnits == .us, "miles": Prefs.weatherUnits == .us, "zoom": 7]
        for (k, v) in live() { o[k] = v }
        return o
    }

    private func live() -> [String: Any] {
        var o: [String: Any] = [:]
        if let n = weather?.current { o["now"] = Self.reading(n) }
        // the hover panel's chart: the next 24 hours, temperature and chance of rain
        o["hours"] = (weather?.nextHours ?? []).map { h -> [String: Any] in
            var d: [String: Any] = ["t": h.time.timeIntervalSince1970, "tempC": h.tempC]
            if let p = h.pop { d["pop"] = p }
            return d
        }
        if let p = weather?.pressureChange { o["pressureChange"] = ["hPa": p.hPa, "hours": p.hours] }
        o["station"] = weather?.stationSnapshot.map { s -> [String: Any] in
            var d: [String: Any] = ["name": s.name, "reading": Self.reading(s.reading),
                                    "strikes": s.strikes.filter { Date().timeIntervalSince($0.time) < 3600 }.map { ["km": $0.km] }]
            if let h = s.lastHeard { d["heardSecondsAgo"] = Date().timeIntervalSince(h) }
            if self.weather?.stationSeesLightning == true { d["caps"] = ["lightning"] }
            d["readsEvery"] = self.weather?.stationReadsEvery ?? 60
            if self.weather?.stationReadOnline == true { d["online"] = true }
            // the last hour of wind, a sample a minute: minutes ago, average and gust
            d["wind"] = (self.weather?.stationWindLog ?? []).map { w -> [Double] in
                [Date().timeIntervalSince(w.time) / 60, w.windMS, w.gustMS ?? w.windMS]
            }
            return d
        } ?? NSNull()
        return o
    }

    private static func reading(_ n: WeatherNow) -> [String: Any] {
        var r: [String: Any] = [:]
        func put(_ k: String, _ v: Double?) { if let v, v.isFinite { r[k] = v } }
        put("tempC", n.tempC); put("feelsC", n.feelsC); put("humidity", n.humidity); put("windMS", n.windMS)
        put("gustMS", n.gustMS); put("windDir", n.windDir); put("pressureHPa", n.pressureHPa)
        put("rainRateMMH", n.rainRateMMH); put("rainTodayMM", n.rainTodayMM)
        put("uv", n.uvIndex); put("solarWm2", n.solarWm2); put("batteryV", n.batteryV)
        return r
    }

    static func json(_ o: Any) -> String {
        guard JSONSerialization.isValidJSONObject(o), let d = try? JSONSerialization.data(withJSONObject: o),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
}
