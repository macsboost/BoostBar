import AppKit

/// `BoostBar --measure-ink`: draws each piece of the bar on its own and prints how much empty space it leaves inside
/// its column on each side ("air"), then draws a whole bar and prints the space you actually see between each pair
/// of neighbours. The layout's even spacing (StatusGraphView.air) is checked against these numbers in CI.
enum InkMeasure {
    static func view(_ setup: (StatusGraphView) -> Void) -> StatusGraphView {
        let v = StatusGraphView(frame: .zero)
        v.appearance = NSAppearance(named: .darkAqua)
        v.showNetwork = false; v.showBattery = false; v.showDisks = false; v.showEyes = false
        v.showCPU = false; v.showGPU = false; v.showMemory = false; v.showThermal = false; v.showBoost = false
        v.showWeather = false; v.showLights = false; v.showClip = false
        v.up = (0..<30).map { 2000 + 9000 * abs(sin(Double($0) * 0.4)) }; v.down = (0..<30).map { 40000 * abs(cos(Double($0) * 0.3)) }
        v.upText = "12 KB/s"; v.downText = "340 KB/s"
        v.battery = BatteryReading(watts: -4.4, percent: 70, externalConnected: false, isCharging: false, fullyCharged: false)
        v.leds = [.init(key: "a", color: .systemGreen)]
        v.cpuCores = (0..<10).map { 0.3 + 0.2 * sin(Double($0)) }; v.cpu = 0.3
        v.gpu = (0..<30).map { 0.3 + 0.2 * sin(Double($0)) }; v.gpuLevel = 0.4
        v.memory = (0..<30).map { _ in 0.6 }; v.memoryLevel = 0.6
        v.thermalTop = "48°"; v.thermalBottom = "FAN OFF"
        v.weatherSymbol = "cloud.fill"; v.weatherText = "54°"
        v.boostLevel = 0.3; v.boostLabel = "CPU"
        setup(v)
        return v
    }

    /// Ink columns (in points) of the view drawn at 4x on a clear background.
    static func ink(_ v: StatusGraphView) -> (w: CGFloat, cols: [Bool])? {
        let w = v.layoutSegments(height: 22)
        v.frame = NSRect(x: 0, y: 0, width: w, height: 22)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(w)) * 4, pixelsHigh: 88, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = v.bounds.size
        v.cacheDisplay(in: v.bounds, to: rep)
        var cols = [Bool](repeating: false, count: rep.pixelsWide)
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { cols[x] = true; break }
        }
        return (w, cols)
    }

    static func run() {
        typealias Case = (String, (StatusGraphView) -> Void)
        let cases: [Case] = [
            ("eyes", { $0.showEyes = true; $0.santaMode = 2 }),
            ("eyes+santa", { $0.showEyes = true; $0.santaMode = 1 }),
            ("network graph", { $0.showNetwork = true }),
            ("network slim", { $0.showNetwork = true; $0.netDisplay = 3 }),
            ("network plate", { $0.showNetwork = true; $0.netPlate = .init(level: -0.6, tint: nil) }),
            ("network numbers", { $0.showNetwork = true; $0.netDisplay = 2 }),
            ("network graph only", { $0.showNetwork = true; $0.netDisplay = 1 }),
            ("battery", { $0.showBattery = true }),
            ("disk small", { $0.showDisks = true; $0.ledSize = 0 }),
            ("disk medium", { $0.showDisks = true; $0.ledSize = 1 }),
            ("disk large", { $0.showDisks = true; $0.ledSize = 2 }),
            ("cpu gauge", { $0.showCPU = true; $0.cpuStyle = 0 }),
            ("cpu gauge dome", { $0.showCPU = true; $0.cpuStyle = 0; $0.cpuPlate = .init(level: -0.6, tint: nil) }),
            ("cpu bars", { $0.showCPU = true; $0.cpuStyle = 1 }),
            ("cpu slim", { $0.showCPU = true; $0.cpuStyle = 2 }),
            ("gpu chart", { $0.showGPU = true; $0.gpuStyle = 0 }),
            ("gpu slim", { $0.showGPU = true; $0.gpuStyle = 2 }),
            ("gpu chart plate", { $0.showGPU = true; $0.gpuStyle = 0; $0.gpuPlate = .init(level: -0.6, tint: nil) }),
            ("gpu gauge", { $0.showGPU = true; $0.gpuStyle = 1 }),
            ("gpu gauge dome", { $0.showGPU = true; $0.gpuStyle = 1; $0.gpuPlate = .init(level: -0.6, tint: nil) }),
            ("memory chart", { $0.showMemory = true; $0.memoryStyle = 0 }),
            ("memory slim", { $0.showMemory = true; $0.memoryStyle = 2 }),
            ("memory chart plate", { $0.showMemory = true; $0.memoryStyle = 0; $0.memPlate = .init(level: -0.6, tint: nil) }),
            ("memory gauge", { $0.showMemory = true; $0.memoryStyle = 1 }),
            ("memory gauge dome", { $0.showMemory = true; $0.memoryStyle = 1; $0.memPlate = .init(level: -0.6, tint: nil) }),
            ("cpu bars plate", { $0.showCPU = true; $0.cpuStyle = 1; $0.cpuPlate = .init(level: -0.6, tint: nil) }),
            ("thermal", { $0.showThermal = true }),
            ("boost", { $0.showBoost = true }),
            ("boost dome", { $0.showBoost = true; $0.boostPlate = .init(level: -0.6, tint: nil) }),
            ("weather", { $0.showWeather = true }),
            ("clipbridge", { $0.showClip = true }),
            ("clipbridge sending", { $0.showClip = true; $0.clipBar = (0.4, "send", "active", 2_400_000) }),
            ("weather sun", { $0.showWeather = true; $0.weatherSymbol = "sun.max.fill"; $0.weatherText = "72°" }),
            ("label CPU gauge", { $0.showCPU = true; $0.verticalLabels = true }),
            ("label weather", { $0.showWeather = true; $0.verticalLabels = true }),
            ("label memory", { $0.showMemory = true; $0.verticalLabels = true }),
            ("label disks", { $0.showDisks = true; $0.verticalLabels = true }),
            ("label thermal", { $0.showThermal = true; $0.verticalLabels = true }),
            ("label network", { $0.showNetwork = true; $0.verticalLabels = true }),
            ("lights", { $0.showLights = true; $0.showLightSwitch = true }),
            ("lights+snow", { $0.showLights = true; $0.showLightSwitch = true; $0.showSnowSwitch = true }),
        ]
        print("AIR piece: column start..end, ink start..end, air left / right (points)")
        for (name, setup) in cases {
            let v = view(setup)
            guard let (_, cols) = ink(v), let e = v.extents.first else { print("AIR \(name): not drawn"); continue }
            guard let a = cols.firstIndex(of: true), let b = cols.lastIndex(of: true) else { print("AIR \(name): no ink"); continue }
            let il = CGFloat(a) / 4, ir = CGFloat(b + 1) / 4
            print(String(format: "AIR %@: %.2f..%.2f ink %.2f..%.2f air %.2f / %.2f", name, e.minX, e.maxX, il, ir, il - e.minX, e.maxX - ir))
        }
        // a whole bar like Mac's: the space you see between neighbours
        for bar in [view {
            $0.showEyes = true; $0.santaMode = 1; $0.showNetwork = true; $0.showBattery = true; $0.showWeather = true
            $0.showClip = true; $0.showDisks = true; $0.ledSize = 1; $0.showBoost = true; $0.boostPlate = .init(level: -0.6, tint: nil)
            $0.showMemory = true; $0.memoryStyle = 2; $0.showGPU = true; $0.gpuStyle = 2
            $0.showLights = true; $0.showSnowSwitch = true
            $0.order = [.eyes, .network, .gpu, .memory, .battery, .weather, .clipbridge, .disks, .boost, .lights]
        }, view {
            $0.verticalLabels = true; $0.showNetwork = true; $0.showCPU = true; $0.cpuStyle = 1; $0.showDisks = true
            $0.showThermal = true; $0.showClip = true; $0.showLights = true; $0.showWeather = true; $0.showMemory = true; $0.memoryStyle = 1
            $0.order = [.network, .disks, .cpu, .memory, .thermal, .clipbridge, .weather, .lights]
        }, view {      // split at the notch with the light switch right after the network (it vanished in 1.3.195)
            $0.showEyes = true; $0.santaMode = 1; $0.showNetwork = true; $0.showLights = true; $0.showLightSwitch = true; $0.showCPU = true; $0.cpuStyle = 1
            $0.showMemory = true; $0.memoryStyle = 2; $0.showBattery = true; $0.showBoost = true
            $0.order = [.eyes, .network, .lights, .cpu, .memory, .battery, .boost]
        }] {
        // a split bar draws each half on its own: every piece must show when only its own part of the bar is drawn
        _ = bar.layoutSegments(height: 22)
        guard bar.extents.count > 1 else { print("FAIL slices: nothing laid out"); exit(1) }
        for e in bar.extents {
            let r = bar.rect(of: e.seg)
            bar.sliceSpan = (e.minX, e.maxX)
            let shown = ink(bar).map { $0.1[max(0, Int(e.minX * 4))..<min($0.1.count, Int(e.maxX * 4))].contains(true) } ?? false
            bar.sliceSpan = nil
            if !shown || r.minX < e.minX - 0.01 || r.maxX > e.maxX + 0.01 {
                print("FAIL slice: \(e.seg.rawValue) drawn=\(shown) rect \(r.minX)..\(r.maxX), its part of the bar \(e.minX)..\(e.maxX)"); exit(1)
            }
        }
        print("PASS slices: each of \(bar.extents.count) pieces draws on its own")
        if let (_, cols) = ink(bar) {
            var gaps: [String] = []
            var gapValues: [CGFloat] = []
            for (p, n) in zip(bar.extents, bar.extents.dropFirst()) {
                // the run of empty columns nearest the boundary between the two columns
                var x = Int((p.maxX + n.minX) / 2 * 4)
                while x > 0 && !cols[x] { x -= 1 }
                var y = Int((p.maxX + n.minX) / 2 * 4)
                while y < cols.count - 1 && !cols[y] { y += 1 }
                gapValues.append(CGFloat(y - x - 1) / 4)
                gaps.append(String(format: "%@|%@ %.2f", p.seg.rawValue, n.seg.rawValue, CGFloat(y - x - 1) / 4))
            }
            print("GAPS " + gaps.joined(separator: ", "))
            // every gap but the eyes' (the Santa hat's pom keeps room to swing) should be the bar's even gap
            let off = zip(bar.extents, bar.extents.dropFirst()).enumerated().filter { i, pair in
                pair.0.seg != .eyes && abs(gapValues[i] - StatusGraphView.pieceGap) > 0.75
            }
            if !off.isEmpty { print("FAIL spacing: \(off.map { "\($0.1.0.seg.rawValue)|\($0.1.1.seg.rawValue) \(gapValues[$0.0])" })"); exit(1) }
            print("PASS spacing")
        }
        }
        exit(0)
    }
}
