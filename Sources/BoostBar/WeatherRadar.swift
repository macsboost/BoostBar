import AppKit
import MapKit

/// Web-Mercator tile arithmetic (the scheme radar tiles are cut in).
enum TileMath {
    static func tile(lat: Double, lon: Double, zoom: Int) -> (x: Int, y: Int) {
        let n = pow(2.0, Double(zoom))
        let x = Int(((lon + 180) / 360 * n).rounded(.down))
        let r = lat * .pi / 180
        let y = Int(((1 - asinh(tan(r)) / .pi) / 2 * n).rounded(.down))
        return (min(max(x, 0), Int(n) - 1), min(max(y, 0), Int(n) - 1))
    }

    /// The north-west corner of tile (x, y).
    static func corner(x: Int, y: Int, zoom: Int) -> (lat: Double, lon: Double) {
        let n = pow(2.0, Double(zoom))
        let lon = Double(x) / n * 360 - 180
        let lat = atan(sinh(.pi * (1 - 2 * Double(y) / n))) * 180 / .pi
        return (lat, lon)
    }
}

/// The hover panel's radar: a loop of the last 50 minutes of NEXRAD reflectivity (the Iowa Environmental
/// Mesonet's public tiles, one frame every 10 minutes) over a muted Apple Maps picture of the area.
/// Nothing is downloaded until the panel is first opened, and then at most once every five minutes.
final class WeatherRadar {
    static let size = NSSize(width: 368, height: 172)
    static let attribution = "Radar: NEXRAD via Iowa Environmental Mesonet"
    /// How much ground the picture spans, side to side. `auto` is the regional view, closing in as rain gets nearer.
    enum Span: Int, CaseIterable {
        case auto = 0, wide, regional, local, close, tight

        /// Metres across (nil for auto, which picks by the weather).
        var meters: Double? {
            switch self {
            case .auto: return nil
            case .wide: return 805_000
            case .regional: return 420_000
            case .local: return 161_000
            case .close: return 80_500
            case .tight: return 40_250
            }
        }
        var title: String {
            switch self {
            case .auto: return "Automatic: 260 miles, 100 with rain in the forecast, 50 when it's raining"
            case .wide: return "500 miles across (800 km)"
            case .regional: return "260 miles across (420 km)"
            case .local: return "100 miles across (160 km)"
            case .close: return "50 miles across (80 km)"
            case .tight: return "25 miles across (40 km)"
            }
        }
        /// What the sky is doing, as far as the automatic view cares.
        enum Outlook { case clear, rainForecast, raining }

        static func width(_ span: Span, outlook: Outlook) -> Double {
            if let m = span.meters { return m }
            switch outlook {
            case .clear: return Span.regional.meters!
            case .rainForecast: return Span.local.meters!
            case .raining: return Span.close.meters!
            }
        }
    }

    /// The tile zoom whose tiles are about half the picture's width (so a handful cover it, at close to full sharpness).
    static func zoom(widthMeters: Double, lat: Double) -> Int {
        let around = 40_075_017.0 * cos(lat * .pi / 180)
        return min(10, max(4, Int(log2(2.2 * around / max(widthMeters, 1)).rounded(.down))))
    }
    /// Minutes back, oldest first; the last is the current mosaic.
    private static let lags = [50, 40, 30, 20, 10, 0]
    private var widthMeters = Span.regional.meters!
    private var zoom = 7

    /// Tiles laid out on the map picture: unit rects (0…1, origin top-left) keyed by "x/y".
    private var layout: [(key: String, x: Int, y: Int, rect: CGRect)] = []
    private var base: NSImage?
    private var frames: [[String: NSImage]] = []
    private var center: (lat: Double, lon: Double)?
    private var loadedAt: Date?
    private var loading = false
    private(set) var failed = false
    private var snapshotter: MKMapSnapshotter?
    var onUpdate: (() -> Void)?

    var frameCount: Int { frames.count }
    var isReady: Bool { base != nil && !frames.isEmpty }

    /// NEXRAD covers the contiguous United States (this mosaic doesn't reach Alaska, Hawaii or anywhere abroad).
    static func covers(lat: Double, lon: Double) -> Bool { lat > 23 && lat < 51 && lon > -127 && lon < -65 }

    /// Minutes ago of frame `i`.
    func age(of i: Int) -> Int { Self.lags.indices.contains(i) ? Self.lags[i] : 0 }

    /// Call when the hover panel wants the radar; downloads only if there's nothing fresh.
    /// The mosaic's product code: N0Q is the enhanced picture (256 levels, half a dBZ apart, at twice the detail);
    /// N0R is the standard one (the classic sixteen color bands, 5 dBZ apart).
    static func product(standard: Bool) -> String { standard ? "n0r" : "n0q" }
    private var standard = false

    func refreshIfNeeded(lat: Double, lon: Double, widthMeters width: Double = Span.regional.meters!, standard wantStandard: Bool = false) {
        guard Self.covers(lat: lat, lon: lon), !loading else { return }
        let restyled = wantStandard != standard
        standard = wantStandard
        let moved = (center.map { abs($0.lat - lat) > 0.05 || abs($0.lon - lon) > 0.05 } ?? true) || abs(width - widthMeters) > 1 || restyled
        if !moved, let t = loadedAt, Date().timeIntervalSince(t) < 300 { return }
        loading = true
        failed = false
        if moved || base == nil {
            center = (lat, lon)
            widthMeters = width
            zoom = Self.zoom(widthMeters: width, lat: lat)
            base = nil; frames = []; layout = []
            takeSnapshot(lat: lat, lon: lon)
        } else {
            loadTiles()
        }
    }

    private func takeSnapshot(lat: Double, lon: Double) {
        let o = MKMapSnapshotter.Options()
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        o.region = MKCoordinateRegion(center: c, latitudinalMeters: widthMeters * Double(Self.size.height / Self.size.width),
                                      longitudinalMeters: widthMeters)
        o.size = Self.size
        o.mapType = .mutedStandard
        o.pointOfInterestFilter = .excludingAll
        o.showsBuildings = false
        o.appearance = NSAppearance(named: .darkAqua)
        let s = MKMapSnapshotter(options: o)
        snapshotter = s
        s.start(with: .main) { [weak self] snap, _ in
            guard let self else { return }
            self.snapshotter = nil
            guard let snap else { self.loading = false; self.failed = true; self.onUpdate?(); return }
            self.base = snap.image
            // Work out which way the snapshot's y axis runs rather than assume it: a point to the north either has
            // the smaller y (origin top-left) or the larger (origin bottom-left).
            let w = Double(WeatherRadar.size.width), h = Double(WeatherRadar.size.height)
            let north = snap.point(for: CLLocationCoordinate2D(latitude: lat + 0.5, longitude: lon))
            let south = snap.point(for: CLLocationCoordinate2D(latitude: lat - 0.5, longitude: lon))
            let topLeft = north.y < south.y
            func unit(_ la: Double, _ lo: Double) -> CGPoint {
                let p = snap.point(for: CLLocationCoordinate2D(latitude: la, longitude: lo))
                let y = topLeft ? Double(p.y) : h - Double(p.y)
                return CGPoint(x: Double(p.x) / w, y: y / h)
            }
            let zoom = self.zoom
            let t = TileMath.tile(lat: lat, lon: lon, zoom: zoom)
            var out: [(key: String, x: Int, y: Int, rect: CGRect)] = []
            for dy in -2...2 { for dx in -2...2 {
                let x = t.x + dx, y = t.y + dy
                guard x >= 0, y >= 0 else { continue }
                let nw = TileMath.corner(x: x, y: y, zoom: zoom), se = TileMath.corner(x: x + 1, y: y + 1, zoom: zoom)
                let a = unit(nw.lat, nw.lon), b = unit(se.lat, se.lon)
                let r = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
                if r.width > 0, r.height > 0, r.intersects(CGRect(x: 0, y: 0, width: 1, height: 1)) { out.append(("\(x)/\(y)", x, y, r)) }
            } }
            self.layout = out
            self.loadTiles()
        }
    }

    private func loadTiles() {
        guard !layout.isEmpty else { loading = false; failed = true; onUpdate?(); return }
        var fresh = Array(repeating: [String: NSImage](), count: Self.lags.count)
        let group = DispatchGroup()
        var got = 0
        for (i, lag) in Self.lags.enumerated() {
            let name = "nexrad-\(Self.product(standard: standard))-900913"
            let layer = lag == 0 ? name : name + String(format: "-m%02dm", lag)
            for t in layout {
                guard let url = URL(string: "https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/\(layer)/\(zoom)/\(t.x)/\(t.y).png") else { continue }
                group.enter()
                WeatherHTTP.data(url) { r in
                    if case .success(let d) = r, let img = NSImage(data: d) { fresh[i][t.key] = img; got += 1 }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.loading = false
            if got > 0 { self.frames = fresh; self.loadedAt = Date(); self.failed = false } else { self.failed = self.frames.isEmpty }
            self.onUpdate?()
        }
    }

    /// Draws the map and one radar frame into `r`, in a flipped (origin top-left) view.
    func draw(in r: NSRect, frame: Int, metric: Bool = false) {
        let clip = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        NSColor.white.withAlphaComponent(0.06).setFill()
        r.fill()
        if let base { base.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        if frames.indices.contains(frame) {
            for t in layout {
                guard let img = frames[frame][t.key] else { continue }
                let tr = NSRect(x: r.minX + t.rect.minX * r.width, y: r.minY + t.rect.minY * r.height,
                                width: t.rect.width * r.width, height: t.rect.height * r.height)
                img.draw(in: tr, from: .zero, operation: .sourceOver, fraction: 0.8, respectFlipped: true,
                         hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)])
            }
        }
        // you are here
        let dot = NSRect(x: r.midX - 3, y: r.midY - 3, width: 6, height: 6)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: dot).fill()
        NSGraphicsContext.restoreGraphicsState()

        let small: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(0.75)]
        let caption: String
        if !isReady { caption = failed ? "Radar unavailable" : "Loading radar…" }
        else { let a = age(of: frame); caption = a == 0 ? "now" : "\(a) min ago" }
        (caption as NSString).draw(at: NSPoint(x: r.minX + 6, y: r.maxY - 15), withAttributes: small)
        if isReady {
            let across = (metric ? String(format: "%.0f km", (widthMeters / 1000 / 10).rounded() * 10)
                                 : String(format: "%.0f mi", (widthMeters / 1609.344 / 10).rounded() * 10)) + " across"
            let w = (across as NSString).size(withAttributes: small).width
            (across as NSString).draw(at: NSPoint(x: r.maxX - 6 - w, y: r.maxY - 15), withAttributes: small)
        }
    }
}
