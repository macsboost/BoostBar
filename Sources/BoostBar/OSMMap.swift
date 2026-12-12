import AppKit
import Foundation

/// The base map under the hover panel's radar: OpenStreetMap data from OpenFreeMap's free vector tiles
/// (OpenMapTiles schema), drawn here in a dark style: land and water, country and state lines, the main roads and
/// a few city names. No key, no account; tiles are cached on disk and fetched only while the weather panel wants
/// the radar. Credit: "© OpenMapTiles · © OpenStreetMap".
enum OSMMap {
    static let credit = "© OpenMapTiles © OpenStreetMap"
    private static let tileJSON = URL(string: "https://tiles.openfreemap.org/planet")!

    /// Where a place lands on the picture, as a fraction of its width and height from the top left.
    typealias Projector = (Double, Double) -> CGPoint

    // MARK: projection (web mercator, 256-point tiles)

    static func world(lat: Double, lon: Double, zoom z: Double) -> (x: Double, y: Double) {
        let n = 256 * pow(2, z)
        let la = max(-85.05112878, min(85.05112878, lat)) * .pi / 180
        return ((lon + 180) / 360 * n, (1 - log(tan(la) + 1 / cos(la)) / .pi) / 2 * n)
    }

    /// The fractional zoom at which `widthMeters` of ground spans `points` across.
    static func zoom(widthMeters: Double, points: Double, lat: Double) -> Double {
        log2(156543.03392 * cos(lat * .pi / 180) * points / max(widthMeters, 1))
    }

    // MARK: drawing

    /// Draws the map for a place and a width of ground into a picture of `size` points, then calls back on the main
    /// queue with the picture and how to place things on it (nil if no tiles could be had).
    static func render(lat: Double, lon: Double, widthMeters: Double, size: NSSize, scale: CGFloat = 2,
                       completion: @escaping (NSImage?, Projector?) -> Void) {
        let zf = zoom(widthMeters: widthMeters, points: Double(size.width), lat: lat)
        let zt = max(0, min(14, Int(floor(zf))))
        let c = world(lat: lat, lon: lon, zoom: zf)
        let left = c.x - Double(size.width) / 2, top = c.y - Double(size.height) / 2
        let k = pow(2, zf - Double(zt))                 // view points per tile-zoom point
        let t0x = Int(floor(left / k / 256)), t1x = Int(floor((left + Double(size.width)) / k / 256))
        let t0y = Int(floor(top / k / 256)), t1y = Int(floor((top + Double(size.height)) / k / 256))
        let n = 1 << zt
        var want: [(x: Int, y: Int)] = []
        let rows = Array(stride(from: max(0, t0y), through: min(n - 1, t1y), by: 1))
        for ty in rows { for tx in t0x...t1x { want.append(((tx % n + n) % n, ty)) } }
        let project: Projector = { la, lo in
            let p = world(lat: la, lon: lo, zoom: zf)
            return CGPoint(x: (p.x - left) / Double(size.width), y: (p.y - top) / Double(size.height))
        }
        tiles(zoom: zt, want: want) { got in
            guard !got.isEmpty else { DispatchQueue.main.async { completion(nil, nil) }; return }
            DispatchQueue.global(qos: .utility).async {
                // tiles keyed by the x they should be drawn at (a tile can be wanted twice across the date line)
                var placed: [(ox: Double, oy: Double, layers: [MVT.Layer])] = []
                for ty in rows { for tx in t0x...t1x {
                    if let l = got["\((tx % n + n) % n)/\(ty)"] { placed.append((Double(tx) * 256 * k - left, Double(ty) * 256 * k - top, l)) }
                } }
                let img = draw(placed, k: k, zoom: zt, size: size, scale: scale)
                DispatchQueue.main.async { completion(img, project) }
            }
        }
    }

    private static func draw(_ placed: [(ox: Double, oy: Double, layers: [MVT.Layer])], k: Double, zoom: Int,
                             size: NSSize, scale: CGFloat) -> NSImage? {
        let pw = Int(size.width * scale), ph = Int(size.height * scale)
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // flip to top-left origin, points
        ctx.translateBy(x: 0, y: CGFloat(ph)); ctx.scaleBy(x: scale, y: -scale)
        ctx.setFillColor(CGColor(srgbRed: 0.118, green: 0.133, blue: 0.153, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setLineJoin(.round); ctx.setLineCap(.round)

        func path(_ f: MVT.Feature, _ ox: Double, _ oy: Double, extent: Double) -> CGPath {
            let p = CGMutablePath(), s = 256 * k / extent
            for ring in f.rings {
                guard let first = ring.first else { continue }
                p.move(to: CGPoint(x: ox + first.x * s, y: oy + first.y * s))
                for q in ring.dropFirst() { p.addLine(to: CGPoint(x: ox + q.x * s, y: oy + q.y * s)) }
                if f.type == 3 { p.closeSubpath() }
            }
            return p
        }
        func each(_ layer: String, _ body: (MVT.Feature, Double, Double, Double) -> Void) {
            for t in placed { for l in t.layers where l.name == layer { for f in l.features { body(f, t.ox, t.oy, l.extent) } } }
        }

        // water
        ctx.setFillColor(CGColor(srgbRed: 0.059, green: 0.137, blue: 0.2, alpha: 1))
        each("water") { f, ox, oy, e in guard f.type == 3 else { return }; ctx.addPath(path(f, ox, oy, extent: e)); ctx.fillPath(using: .evenOdd) }
        if zoom >= 8 {
            ctx.setStrokeColor(CGColor(srgbRed: 0.059, green: 0.137, blue: 0.2, alpha: 1)); ctx.setLineWidth(1)
            each("waterway") { f, ox, oy, e in guard f.string("class") == "river" else { return }; ctx.addPath(path(f, ox, oy, extent: e)); ctx.strokePath() }
        }
        // roads, biggest last so they sit on top
        let roads: [(String, CGFloat, CGColor, Int)] = [
            ("primary", 0.6, CGColor(srgbRed: 0.33, green: 0.35, blue: 0.38, alpha: 1), 8),
            ("trunk", 0.9, CGColor(srgbRed: 0.55, green: 0.46, blue: 0.31, alpha: 1), 5),
            ("motorway", 1.2, CGColor(srgbRed: 0.72, green: 0.54, blue: 0.29, alpha: 1), 4),
        ]
        for (cls, w, col, minZ) in roads where zoom >= minZ {
            ctx.setStrokeColor(col); ctx.setLineWidth(w)
            each("transportation") { f, ox, oy, e in
                guard f.type == 2, f.string("class") == cls, f.string("brunnel") != "tunnel" else { return }
                ctx.addPath(path(f, ox, oy, extent: e)); ctx.strokePath()
            }
        }
        // borders: states dashed, then countries
        ctx.setStrokeColor(CGColor(srgbRed: 0.42, green: 0.45, blue: 0.49, alpha: 1)); ctx.setLineWidth(0.7); ctx.setLineDash(phase: 0, lengths: [3, 2])
        each("boundary") { f, ox, oy, e in
            guard let a = f.int("admin_level"), a >= 3, a <= 4, f.int("maritime") != 1 else { return }
            ctx.addPath(path(f, ox, oy, extent: e)); ctx.strokePath()
        }
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setStrokeColor(CGColor(srgbRed: 0.62, green: 0.65, blue: 0.69, alpha: 1)); ctx.setLineWidth(1.1)
        each("boundary") { f, ox, oy, e in
            guard f.int("admin_level") == 2, f.int("maritime") != 1 else { return }
            ctx.addPath(path(f, ox, oy, extent: e)); ctx.strokePath()
        }

        // city names: the most important first, none overlapping, none on top of the "you are here" dot
        var names: [(name: String, at: CGPoint, rank: Int)] = []
        let classes = zoom >= 9 ? ["city", "town", "village"] : ["city", "town"]
        each("place") { f, ox, oy, e in
            guard f.type == 1, let cls = f.string("class"), let ci = classes.firstIndex(of: cls),
                  let name = f.string("name:latin") ?? f.string("name:en") ?? f.string("name"),
                  let p = f.rings.first?.first else { return }
            let s = 256 * k / e
            names.append((name, CGPoint(x: ox + p.x * s, y: oy + p.y * s), ci * 100 + (f.int("rank") ?? 50)))
        }
        names.sort { $0.rank < $1.rank }
        let gc = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = gc
        let font = NSFont.systemFont(ofSize: 9, weight: .medium)
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.9); shadow.shadowBlurRadius = 2; shadow.shadowOffset = .zero
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.72), .shadow: shadow]
        var taken: [CGRect] = [CGRect(x: size.width / 2 - 10, y: size.height / 2 - 10, width: 20, height: 20)]
        var shown = 0
        for n in names where shown < 9 {
            let sz = (n.name as NSString).size(withAttributes: attrs)
            let r = CGRect(x: n.at.x + 3, y: n.at.y - sz.height / 2, width: sz.width, height: sz.height)
            guard r.minX > 2, r.maxX < size.width - 2, r.minY > 14, r.maxY < size.height - 18,     // clear of the credit and captions
                  !taken.contains(where: { $0.insetBy(dx: -4, dy: -2).intersects(r) }) else { continue }
            taken.append(r); shown += 1
            NSColor.white.withAlphaComponent(0.55).setFill()
            NSBezierPath(ovalIn: CGRect(x: n.at.x - 1.3, y: n.at.y - 1.3, width: 2.6, height: 2.6)).fill()
            (n.name as NSString).draw(at: r.origin, withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: size)
    }

    // MARK: tiles (OpenFreeMap), cached on disk

    private static var template: String?
    private static var templateAt = Date.distantPast
    private static let cacheDir: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("BoostBar/osm", isDirectory: true)

    private static func tiles(zoom z: Int, want: [(x: Int, y: Int)], completion: @escaping ([String: [MVT.Layer]]) -> Void) {
        withTemplate { tpl in
            var out: [String: [MVT.Layer]] = [:]
            let lock = NSLock(), group = DispatchGroup()
            for t in Set(want.map { "\($0.x)/\($0.y)" }) {
                group.enter()
                tile("\(z)/\(t)", template: tpl) { data in
                    if let data, let layers = MVT.decode(data) { lock.lock(); out[t] = layers; lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .global(qos: .utility)) { completion(out) }
        }
    }

    /// The versioned tile address from the TileJSON (looked up once a day; the last one is remembered).
    private static func withTemplate(_ then: @escaping (String?) -> Void) {
        if let template, Date().timeIntervalSince(templateAt) < 86400 { then(template); return }
        WeatherHTTP.json(tileJSON) { r in
            if case .success(let j) = r, let t = (j["tiles"] as? [String])?.first {
                template = t; templateAt = Date(); UserDefaults.standard.set(t, forKey: "osm.tileTemplate")
            } else if template == nil {
                template = UserDefaults.standard.string(forKey: "osm.tileTemplate")
            }
            then(template)
        }
    }

    /// One tile: from the cache if it is under a day old, else downloaded (a stale copy up to 30 days old is used
    /// when the download fails, so the map still shows offline).
    private static func tile(_ zxy: String, template: String?, completion: @escaping (Data?) -> Void) {
        let file = cacheDir?.appendingPathComponent(zxy + ".pbf")
        var stale: Data?
        if let file, let a = try? FileManager.default.attributesOfItem(atPath: file.path), let m = a[.modificationDate] as? Date,
           let d = try? Data(contentsOf: file) {
            let age = Date().timeIntervalSince(m)
            if age < 86400 { completion(d); return }
            if age < 30 * 86400 { stale = d }
        }
        let parts = zxy.split(separator: "/")
        guard let template, parts.count == 3,
              let url = URL(string: template.replacingOccurrences(of: "{z}", with: String(parts[0]))
                                            .replacingOccurrences(of: "{x}", with: String(parts[1]))
                                            .replacingOccurrences(of: "{y}", with: String(parts[2]))) else { completion(stale); return }
        WeatherHTTP.data(url) { r in
            guard case .success(var d) = r, !d.isEmpty else { completion(stale); return }
            if let u = gunzip(d) { d = u }
            if let file {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? d.write(to: file)
            }
            completion(d)
        }
    }

    /// Tiles normally arrive already unzipped by URLSession; this handles one that was served as a bare gzip file.
    static func gunzip(_ d: Data) -> Data? {
        guard d.count > 18, d[d.startIndex] == 0x1f, d[d.startIndex + 1] == 0x8b, d[d.startIndex + 2] == 8 else { return nil }
        let flags = d[d.startIndex + 3]
        var i = d.startIndex + 10
        if flags & 4 != 0, i + 2 <= d.endIndex { i += 2 + Int(d[i]) + Int(d[i + 1]) << 8 }
        if flags & 8 != 0 { while i < d.endIndex, d[i] != 0 { i += 1 }; i += 1 }
        if flags & 16 != 0 { while i < d.endIndex, d[i] != 0 { i += 1 }; i += 1 }
        if flags & 2 != 0 { i += 2 }
        guard i < d.endIndex - 8 else { return nil }
        return try? (d.subdata(in: i..<(d.endIndex - 8)) as NSData).decompressed(using: .zlib) as Data
    }
}

/// A reader for Mapbox Vector Tiles (protobuf): layers, features, their tags and geometry.
enum MVT {
    struct Feature {
        var type = 0                    // 1 point, 2 line, 3 polygon
        var rings: [[(x: Double, y: Double)]] = []
        var tags: [String: Value] = [:]
        func string(_ k: String) -> String? { if case .s(let s)? = tags[k] { return s }; return nil }
        func int(_ k: String) -> Int? {
            switch tags[k] { case .i(let i)?: return i; case .d(let d)?: return Int(d); case .s(let s)?: return Int(s); default: return nil }
        }
    }
    enum Value { case s(String), i(Int), d(Double), b(Bool) }
    struct Layer { var name = ""; var extent = 4096.0; var features: [Feature] = [] }

    private struct Reader {
        let d: [UInt8]; var i: Int; let end: Int
        init(_ d: [UInt8], _ i: Int = 0, _ end: Int? = nil) { self.d = d; self.i = i; self.end = end ?? d.count }
        var more: Bool { i < end }
        mutating func varint() -> UInt64? {
            var v: UInt64 = 0, s: UInt64 = 0
            while i < end { let b = d[i]; i += 1; v |= UInt64(b & 0x7f) << s; if b < 0x80 { return v }; s += 7; if s > 63 { return nil } }
            return nil
        }
        mutating func key() -> (field: Int, wire: Int)? { guard let k = varint() else { return nil }; return (Int(k >> 3), Int(k & 7)) }
        mutating func bytes() -> Range<Int>? {
            guard let n = varint(), i + Int(n) <= end else { return nil }
            defer { i += Int(n) }; return i..<(i + Int(n))
        }
        mutating func skip(_ wire: Int) -> Bool {
            switch wire {
            case 0: return varint() != nil
            case 1: i += 8; return i <= end
            case 2: return bytes() != nil
            case 5: i += 4; return i <= end
            default: return false
            }
        }
        mutating func fixed64() -> UInt64? {
            guard i + 8 <= end else { return nil }
            var v: UInt64 = 0; for k in 0..<8 { v |= UInt64(d[i + k]) << (8 * UInt64(k)) }; i += 8; return v
        }
        mutating func fixed32() -> UInt32? {
            guard i + 4 <= end else { return nil }
            var v: UInt32 = 0; for k in 0..<4 { v |= UInt32(d[i + k]) << (8 * UInt32(k)) }; i += 4; return v
        }
        mutating func packed() -> [UInt64] {
            guard let r = bytes() else { return [] }
            var sub = Reader(d, r.lowerBound, r.upperBound), out: [UInt64] = []
            while sub.more, let v = sub.varint() { out.append(v) }
            return out
        }
    }

    static func zigzag(_ v: UInt64) -> Int64 { Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1) }

    static func decode(_ data: Data) -> [Layer]? {
        let d = [UInt8](data)
        var r = Reader(d), layers: [Layer] = []
        while r.more {
            guard let k = r.key() else { return nil }
            if k.field == 3, k.wire == 2, let range = r.bytes() { if let l = layer(d, range) { layers.append(l) } }
            else if !r.skip(k.wire) { return nil }
        }
        return layers
    }

    private static func layer(_ d: [UInt8], _ range: Range<Int>) -> Layer? {
        var r = Reader(d, range.lowerBound, range.upperBound)
        var l = Layer(), keys: [String] = [], values: [Value] = [], raw: [Range<Int>] = []
        while r.more {
            guard let k = r.key() else { return nil }
            switch (k.field, k.wire) {
            case (1, 2): if let b = r.bytes() { l.name = String(decoding: d[b], as: UTF8.self) }
            case (2, 2): if let b = r.bytes() { raw.append(b) }
            case (3, 2): if let b = r.bytes() { keys.append(String(decoding: d[b], as: UTF8.self)) }
            case (4, 2): if let b = r.bytes() { values.append(value(d, b)) }
            case (5, 0): if let v = r.varint() { l.extent = Double(v) }
            default: if !r.skip(k.wire) { return nil }
            }
        }
        // only the layers the map draws are worth unpacking
        guard ["water", "waterway", "transportation", "boundary", "place"].contains(l.name) else { return l }
        for b in raw { if let f = feature(d, b, keys, values) { l.features.append(f) } }
        return l
    }

    private static func value(_ d: [UInt8], _ range: Range<Int>) -> Value {
        var r = Reader(d, range.lowerBound, range.upperBound), out = Value.s("")
        while r.more {
            guard let k = r.key() else { break }
            switch (k.field, k.wire) {
            case (1, 2): if let b = r.bytes() { out = .s(String(decoding: d[b], as: UTF8.self)) }
            case (2, 5): if let v = r.fixed32() { out = .d(Double(Float(bitPattern: v))) }
            case (3, 1): if let v = r.fixed64() { out = .d(Double(bitPattern: v)) }
            case (4, 0): if let v = r.varint() { out = .i(Int(Int64(bitPattern: v))) }
            case (5, 0): if let v = r.varint() { out = .i(Int(clamping: v)) }
            case (6, 0): if let v = r.varint() { out = .i(Int(zigzag(v))) }
            case (7, 0): if let v = r.varint() { out = .b(v != 0) }
            default: if !r.skip(k.wire) { return out }
            }
        }
        return out
    }

    private static func feature(_ d: [UInt8], _ range: Range<Int>, _ keys: [String], _ values: [Value]) -> Feature? {
        var r = Reader(d, range.lowerBound, range.upperBound)
        var f = Feature(), tags: [UInt64] = [], geom: [UInt64] = []
        while r.more {
            guard let k = r.key() else { return nil }
            switch (k.field, k.wire) {
            case (2, 2): tags = r.packed()
            case (3, 0): f.type = Int(r.varint() ?? 0)
            case (4, 2): geom = r.packed()
            default: if !r.skip(k.wire) { return nil }
            }
        }
        var t = 0
        while t + 1 < tags.count {
            let ki = Int(tags[t]), vi = Int(tags[t + 1]); t += 2
            if keys.indices.contains(ki), values.indices.contains(vi) { f.tags[keys[ki]] = values[vi] }
        }
        // geometry commands: MoveTo(1), LineTo(2), ClosePath(7), with zigzag deltas
        var x: Int64 = 0, y: Int64 = 0, g = 0, ring: [(x: Double, y: Double)] = []
        while g < geom.count {
            let cmd = geom[g] & 7, count = Int(geom[g] >> 3); g += 1
            switch cmd {
            case 1, 2:
                for _ in 0..<count {
                    guard g + 1 < geom.count else { break }
                    x += zigzag(geom[g]); y += zigzag(geom[g + 1]); g += 2
                    if cmd == 1 {
                        if !ring.isEmpty { f.rings.append(ring) }
                        ring = [(Double(x), Double(y))]
                        if f.type == 1 { f.rings.append(ring); ring = [] }
                    } else { ring.append((Double(x), Double(y))) }
                }
            case 7: break
            default: g = geom.count
            }
        }
        if !ring.isEmpty { f.rings.append(ring) }
        return f
    }
}
