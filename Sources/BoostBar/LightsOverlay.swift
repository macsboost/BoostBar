import AppKit

/// The holiday lights on the desktop: click-through windows along the screen's edges showing `LightScene`'s strips,
/// the snow behind them, and the timer that runs both. Nothing here runs while the lights are switched off in Settings.
final class LightsController {
    static let shared = LightsController()

    let engine = LightEngine(seed: UInt64(Date().timeIntervalSince1970 * 1000) | 1)
    let gauge = GaugeDriver()
    let stream = LightStreamServer()
    /// A meter's reading, 0...1 (`BoostMetric` raw value, or -1 for whatever the boost gauge reads). Set by the app.
    var reading: ((Int) -> Double)?
    /// The stream's state changed (Settings shows it).
    var onStatus: (() -> Void)?

    private final class Display {
        let screen: NSScreen
        let scene: LightScene
        var windows: [NSWindow] = []
        init(screen: NSScreen, scene: LightScene) { self.screen = screen; self.scene = scene }
    }

    private var displays: [Display] = []
    private var layoutKey = ""
    private var timer: Timer?
    private var interval = 0.0
    private var last = CACurrentMediaTime()
    private var acc = 0.0
    private var hang = 0.0
    private var lit = 0.0
    private var quiet = 0
    private var paused = false
    private var watching = false
    private var frameLeds: [LightEngine.Led] = []
    private var streamFrame: StreamFrame?
    private var snow: [SnowField] = []
    private var snowTimer: Timer?
    private var snowLast = CACurrentMediaTime()
    private var snowClock = 0.0
    private var snowing = 0.0
    private var statusKey = ""
    private var statusAt = 0.0

    /// How many bulbs the main display's string has (a stream sender is set to this).
    var bulbCount: Int { displays.first?.scene.bulbs.count ?? 0 }

    // MARK: The switch

    func toggle() {
        LightPrefs.on.toggle()
        apply()
    }

    private var wantHung: Bool { LightPrefs.enabled && (LightPrefs.on || LightPrefs.switchMode == 0) }
    private var wantLit: Bool { LightPrefs.enabled && LightPrefs.on }

    // MARK: Settings

    /// Bring everything in line with the settings (called at launch, on any change, and when the screens change).
    func apply() {
        watch()
        guard LightPrefs.enabled else {
            teardown(); stream.stop(); stopSnow(); timer?.invalidate(); timer = nil; interval = 0
            hang = 0; lit = 0
            return
        }
        engine.pattern = LightPrefs.pattern
        engine.palette = LightPrefs.palette
        engine.intensity = max(0.1, min(1, LightPrefs.intensity / 100))
        engine.speed = max(0.1, min(1, LightPrefs.speed / 100))
        if LightPrefs.source == .stream {
            stream.start(port: LightPrefs.streamPort, lan: LightPrefs.streamLAN, bigEndian: LightPrefs.streamBigEndian)
        } else { stream.stop(); streamFrame = nil }
        rebuildIfNeeded()
        for d in displays { d.scene.invalidate() }
        applySnow()
        quiet = 0
        retime(fast: true)
    }

    private func screens() -> [NSScreen] {
        if LightPrefs.allDisplays { return NSScreen.screens }
        return NSScreen.main.map { [$0] } ?? Array(NSScreen.screens.prefix(1))
    }

    private func rebuildIfNeeded() {
        let look = LightLook.current
        let list = screens()
        let key = "\(look)|\(LightPrefs.hideFromCapture)|\(LightPrefs.overFullScreen)|" + list.map { "\($0.frame)\($0.visibleFrame)\($0.backingScaleFactor)" }.joined()
        guard key != layoutKey else { return }
        layoutKey = key
        teardown()
        for s in list {
            let f = s.frame, v = s.visibleFrame
            let scene = LightScene(width: Double(f.width), height: Double(f.height), top: Double(f.maxY - v.maxY),
                                   bottom: Double(f.height - (v.minY - f.minY)), pixelScale: Double(s.backingScaleFactor), look: look)
            displays.append(Display(screen: s, scene: scene))
        }
        engine.resize(displays.map { $0.scene.bulbs.count }.max() ?? 0)
        frameLeds = engine.leds
    }

    private func teardown() {
        for d in displays { for w in d.windows { w.orderOut(nil) } }
        displays = []
        layoutKey = ""
    }

    static func overlayWindow(_ rect: NSRect, below: Int, retro: Bool) -> NSWindow {
        let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - below)
        var how: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if LightPrefs.overFullScreen { how.insert(.fullScreenAuxiliary) }
        w.collectionBehavior = how
        w.sharingType = LightPrefs.hideFromCapture ? .none : .readOnly
        let v = NSView(frame: NSRect(origin: .zero, size: rect.size))
        v.wantsLayer = true
        v.layer?.contentsGravity = .resize
        v.layer?.magnificationFilter = retro ? .nearest : .linear
        v.layer?.minificationFilter = retro ? .nearest : .linear
        w.contentView = v
        return w
    }

    private func showWindows(_ d: Display) {
        guard d.windows.isEmpty else { return }
        let f = d.screen.frame
        for st in d.scene.strips {
            let r = NSRect(x: f.minX + CGFloat(st.x), y: f.maxY - CGFloat(st.y + st.h), width: CGFloat(st.w), height: CGFloat(st.h))
            let w = Self.overlayWindow(r, below: 1, retro: d.scene.look.retro)
            w.orderFrontRegardless()
            d.windows.append(w)
        }
        d.scene.invalidate()
    }

    // MARK: Running

    private func watch() {
        guard !watching else { return }
        watching = true
        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.apply() }
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.setPaused(true) }
        }
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.setPaused(false) }
        }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.setPaused(true) }
        dn.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.setPaused(false) }
    }

    private func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if p { timer?.invalidate(); timer = nil; interval = 0; snowTimer?.invalidate(); snowTimer = nil } else if LightPrefs.enabled {
            last = CACurrentMediaTime(); snowLast = last
            retime(fast: true); applySnow()
        }
    }

    private var frameTime: Double { ProcessInfo.processInfo.isLowPowerModeEnabled ? 1.0 / 15 : 1.0 / 30 }

    private func retime(fast: Bool) {
        guard !paused else { return }
        let want = fast ? frameTime : 0.5
        if timer != nil, abs(want - interval) < 0.001 { return }
        timer?.invalidate()
        interval = want
        let t = Timer(timeInterval: want, repeats: true) { [weak self] _ in self?.step() }
        t.tolerance = want * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func step() {
        let now = CACurrentMediaTime()
        let dt = min(0.6, max(0, now - last))
        last = now
        guard LightPrefs.enabled else { return }

        // the switch: off goes dark first and then (if it takes them down) reels the string in; on is the reverse
        let takes = LightPrefs.switchMode == 1
        var moved = false
        if !wantLit, lit > 0 { lit = max(0, lit - dt / (takes ? 0.6 : 0.2)); moved = true }
        else if !wantHung, hang > 0 { hang = max(0, hang - dt / 1.4); moved = true }
        else if wantHung, hang < 1 { hang = min(1, hang + dt / (hang == 0 && !takes ? 0.001 : 1.2)); moved = true }
        else if wantLit, lit < 1 { lit = min(1, lit + dt / (takes ? 0.6 : 0.2)); moved = true }

        if hang <= 0, !wantHung {
            for d in displays where !d.windows.isEmpty { for w in d.windows { w.orderOut(nil) }; d.windows = [] }
            retime(fast: false)
            reportStatus(now)
            return
        }
        for d in displays { showWindows(d) }

        // the 8-bit style steps at about 12 frames a second, like an old animated GIF (the reel-in runs smoothly)
        let retro = displays.first?.scene.look.retro ?? false
        acc += dt
        if retro, !moved, acc < 1.0 / 12 { return }
        let d = min(acc, 0.5); acc = 0

        let n = engine.count
        if frameLeds.count != n { frameLeds = engine.leds }
        var scaleBrightness = true
        var source = LightPrefs.source
        if source == .stream {
            if let f = stream.next(now: Date().timeIntervalSince1970) { streamFrame = f }
            // no frames for five seconds: back to the pattern until they resume
            if let f = streamFrame, Date().timeIntervalSince1970 - stream.lastFrameAt < 5 {
                f.fill(&frameLeds, stretch: LightPrefs.streamStretch)
                scaleBrightness = false
            } else { source = .pattern }
        }
        if source == .gauge {
            gauge.feed(reading?(LightPrefs.gaugeMetric) ?? 0, dt: d)
            switch LightPrefs.gaugeMode {
            case .intensity: engine.intensity = 0.1 + 0.9 * gauge.level; source = .pattern
            case .speed: engine.speed = 0.1 + 0.9 * gauge.level; source = .pattern
            default: gauge.fill(&frameLeds, mode: LightPrefs.gaugeMode); scaleBrightness = false
            }
        }
        if source == .pattern { engine.step(d); frameLeds = engine.leds }

        var changed = false
        for disp in displays {
            disp.scene.cap = LightPrefs.snowPiles && LightPrefs.snow > 0 ? min(3, Int(snowing / 40)) : 0
            guard disp.scene.render(leds: frameLeds, hang: hang, lit: lit, inten: engine.intensity, scaleBrightness: scaleBrightness) else { continue }
            changed = true
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for (i, st) in disp.scene.strips.enumerated() where i < disp.windows.count {
                disp.windows[i].contentView?.layer?.contents = disp.scene.image(st)
            }
            CATransaction.commit()
        }
        // a steady string draws once and then only checks in twice a second
        quiet = changed || moved ? 0 : quiet + 1
        retime(fast: quiet < 45)
        reportStatus(now)
    }

    private func reportStatus(_ now: Double) {
        guard LightPrefs.source == .stream, now - statusAt > 1 else { return }
        statusAt = now
        let s = stream.snapshot
        let key = "\(s.listening)|\(s.clients)|\(s.error ?? "")|\(s.leds)|\(Int(s.fps))|\(s.looksSwapped)"
        if key != statusKey { statusKey = key; onStatus?() }
    }

    /// One line for Settings.
    var streamStatus: String {
        guard LightPrefs.enabled, LightPrefs.source == .stream else { return "Off. Choose the light stream under “Driven by” to listen." }
        let s = stream.snapshot
        var out = s.listening ? "Listening on \(s.address)." : (s.error ?? "Starting…")
        if s.listening {
            out += s.clients == 0 ? " No sender connected." : " \(s.clients) sender\(s.clients == 1 ? "" : "s") connected, \(Int(s.fps.rounded())) frames a second, \(s.leds) LEDs a frame."
            if let e = s.error { out += " " + e }
        }
        if s.looksSwapped { out += " That looked like the other byte order: try the byte-order switch below." }
        return out + " This string has \(bulbCount) bulbs."
    }

    // MARK: Snow

    private func applySnow() {
        let level = LightPrefs.enabled ? LightPrefs.snow : 0
        let list = level > 0 ? screens() : []
        let key = list.map { "\($0.frame)\($0.visibleFrame)" }.joined()
        if level > 0, snow.map(\.key).joined() != key {
            for s in snow { s.close() }
            snow = list.map { SnowField(screen: $0, key: "\($0.frame)\($0.visibleFrame)") }
        }
        for s in snow { s.configure(level: level, retro: LightPrefs.retro, piles: LightPrefs.snowPiles) }
        if level == 0 { snowing = 0 }
        if !snow.isEmpty, snowTimer == nil, !paused {
            snowLast = CACurrentMediaTime()
            let t = Timer(timeInterval: frameTime, repeats: true) { [weak self] _ in self?.snowStep() }
            t.tolerance = frameTime * 0.2
            RunLoop.main.add(t, forMode: .common)
            snowTimer = t
        }
    }

    private func stopSnow() {
        for s in snow { s.close() }
        snow = []
        snowTimer?.invalidate(); snowTimer = nil
        snowing = 0
    }

    private func snowStep() {
        let now = CACurrentMediaTime()
        let dt = min(0.1, max(0, now - snowLast))
        snowLast = now
        snowClock += dt
        if LightPrefs.snow > 0 { snowing += dt }
        let mouse = NSEvent.mouseLocation
        var alive = false
        for s in snow where s.step(dt: dt, t: snowClock, mouse: mouse, wisps: LightPrefs.snowWisps) { alive = true }
        if !alive { stopSnow() }      // switched off and the last drift has melted
    }
}

// MARK: - Snow

/// One display's snow: a click-through window behind the lights, a layer per flake.
///
/// Flakes sit at a depth from 0 (far: small, slow, faint) to 1 (near: big, fast, bright). The pointer stirs a coarse
/// grid of wind as it moves; every flake drifts on that wind, but by depth: the near ones are swept right along, the
/// middle ones are nudged, the far ones barely notice, so a sweep of the mouse peels the layers apart.
final class SnowField {
    struct Flake { var x = 0.0, y = 0.0, vx = 0.0, vy = 0.0, z = 0.0, size = 2.0, phase = 0.0 }

    let key: String
    private let screen: NSScreen
    private let window: NSWindow
    private let root: CALayer
    private let pile = CAShapeLayer()
    private var flakes: [Flake] = []
    private var layers: [CALayer] = []
    private var level = 0
    private var retro = false
    private var piles = false
    private let w: Double, h: Double, ground: Double
    private static let gw = 32, gh = 18
    private var wind = [Double](repeating: 0, count: gw * gh * 2)
    private var windAlive = false
    private var heights: [Double] = []
    private let col = 4.0
    private var pileAt = 0.0
    private var pileDirty = false
    private var lastMouse: NSPoint?
    private var rng = LRand(s: 0x2545F4914F6CDD1D)

    init(screen: NSScreen, key: String) {
        self.screen = screen; self.key = key
        let f = screen.frame
        w = Double(f.width); h = Double(f.height)
        ground = Double(f.height - (screen.visibleFrame.minY - f.minY))
        window = LightsController.overlayWindow(f, below: 2, retro: false)
        root = window.contentView?.layer ?? CALayer()
        root.isGeometryFlipped = true           // y runs down, like the lights
        pile.fillColor = NSColor(calibratedRed: 0.96, green: 0.98, blue: 1, alpha: 0.96).cgColor
        pile.actions = ["path": NSNull()]
        root.addSublayer(pile)
        heights = [Double](repeating: 0, count: Int(w / col) + 2)
    }

    func close() { window.orderOut(nil) }

    func configure(level: Int, retro: Bool, piles: Bool) {
        self.piles = piles
        guard level != self.level || retro != self.retro else { return }
        self.level = level; self.retro = retro
        let want = level == 0 ? 0 : min(900, Int(w * h / 9000 * [0, 1, 2.2, 4.5][min(3, level)]))
        while flakes.count > want { flakes.removeLast(); layers.removeLast().removeFromSuperlayer() }
        while flakes.count < want {
            var f = Flake()
            spawn(&f, anywhere: true)
            flakes.append(f)
            let l = CALayer()
            l.actions = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull()]
            root.insertSublayer(l, below: pile)
            layers.append(l)
        }
        for i in flakes.indices { dress(i) }
        if level > 0 { window.orderFrontRegardless() }
    }

    private func spawn(_ f: inout Flake, anywhere: Bool) {
        f.z = rng.next()
        f.x = rng.next() * w
        f.y = anywhere ? rng.next() * ground : -6 - rng.next() * 30
        f.phase = rng.next() * 6.283
        f.size = 1.4 + 3.2 * f.z * f.z
        f.vx = 0; f.vy = 20 + 55 * f.z
    }

    private func dress(_ i: Int) {
        let f = flakes[i], l = layers[i]
        let s = retro ? (f.z > 0.72 ? 6.0 : 3.0) : f.size
        l.bounds = CGRect(x: 0, y: 0, width: s, height: s)
        l.cornerRadius = retro ? 0 : CGFloat(s / 2)
        l.backgroundColor = NSColor(calibratedRed: retro ? 0.88 : 1, green: retro ? 0.92 : 1, blue: 1, alpha: 1).cgColor
        l.opacity = Float(retro ? (f.z > 0.35 ? 1 : 0.7) : 0.45 + 0.5 * f.z)
    }

    /// Advances the snow. Returns false once it is switched off and nothing is left on screen.
    func step(dt: Double, t: Double, mouse: NSPoint, wisps: Bool) -> Bool {
        let f0 = screen.frame
        let mx = Double(mouse.x - f0.minX), my = Double(f0.maxY - mouse.y)
        let inside = mx >= 0 && my >= 0 && mx <= w && my <= h
        var mvx = 0.0, mvy = 0.0
        if let lm = lastMouse, dt > 0 { mvx = Double(mouse.x - lm.x) / dt; mvy = -Double(mouse.y - lm.y) / dt }
        lastMouse = mouse
        let mspeed = (mvx * mvx + mvy * mvy).squareRoot()
        let gw = Self.gw, gh = Self.gh, cw = w / Double(gw), ch = h / Double(gh)

        // the pointer stirs the air: a push along its path, and a shove outwards on either side of it
        if wisps, inside, mspeed > 30, !flakes.isEmpty {
            let ux = mvx / mspeed, uy = mvy / mspeed, nx = -uy, ny = ux, R = 120.0
            let sp = min(mspeed, 2400)
            let x0 = max(0, Int((mx - R) / cw)), x1 = min(gw - 1, Int((mx + R) / cw)), y0 = max(0, Int((my - R) / ch)), y1 = min(gh - 1, Int((my + R) / ch))
            if x0 <= x1, y0 <= y1 {
                for gy in y0...y1 { for gx in x0...x1 {
                    let rx = (Double(gx) + 0.5) * cw - mx, ry = (Double(gy) + 0.5) * ch - my
                    let dist = (rx * rx + ry * ry).squareRoot()
                    if dist > R { continue }
                    let fall = (1 - dist / R) * (1 - dist / R)
                    let side = max(-1, min(1, (rx * nx + ry * ny) / 45))
                    let i = (gy * gw + gx) * 2
                    wind[i] = max(-900, min(900, wind[i] + fall * sp * (ux * 0.5 + nx * side * 0.42) * min(1, dt * 12)))
                    wind[i + 1] = max(-900, min(900, wind[i + 1] + fall * sp * (uy * 0.5 + ny * side * 0.42) * min(1, dt * 12)))
                } }
                windAlive = true
            }
        }
        if windAlive {
            let keep = exp(-dt / 0.75)
            var most = 0.0
            for i in wind.indices { wind[i] *= keep; most = max(most, abs(wind[i])) }
            if most < 0.5 { windAlive = false; for i in wind.indices { wind[i] = 0 } }
        }

        let gust = 10 * sin(t * 0.13) + 7 * sin(t * 0.31 + 1)
        let pull = min(1, dt * 3.5)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for i in flakes.indices {
            var f = flakes[i]
            var wx = 0.0, wy = 0.0
            if windAlive {
                let gx = max(0, min(gw - 1, Int(f.x / cw))), gy = max(0, min(gh - 1, Int(f.y / ch)))
                // layered: the near flakes ride the wind, the far ones barely feel it
                let k = 0.12 + 0.88 * f.z * f.z
                wx = wind[(gy * gw + gx) * 2] * k; wy = wind[(gy * gw + gx) * 2 + 1] * k
            }
            let fallV = 20 + 55 * f.z
            let tx = wx + (sin(t * 0.8 + f.phase) * (5 + 9 * f.z) + gust * (0.3 + 0.7 * f.z))
            f.vx += (tx - f.vx) * pull
            f.vy += (fallV + wy - f.vy) * pull
            f.x += f.vx * dt; f.y += f.vy * dt
            if f.x < -8 { f.x += w + 16 } else if f.x > w + 8 { f.x -= w + 16 }
            let c = max(0, min(heights.count - 1, Int(f.x / col)))
            if f.y >= ground - heights[c] || f.y < -80 {
                if f.y > 0, piles, level > 0, heights[c] < 44 {
                    let add = f.size * 0.45
                    heights[c] += add * 0.5
                    if c > 0 { heights[c - 1] += add * 0.25 }
                    if c + 1 < heights.count { heights[c + 1] += add * 0.25 }
                    pileDirty = true
                }
                spawn(&f, anywhere: false)
                flakes[i] = f
                dress(i)
            } else { flakes[i] = f }
            let x = retro ? (f.x / 3).rounded() * 3 : f.x, y = retro ? (f.y / 3).rounded() * 3 : f.y
            layers[i].position = CGPoint(x: x, y: y)
        }

        // the drifts: they slump to a natural slope, the pointer brushes them away, and they melt once the snow stops
        let tall = heights.max() ?? 0
        if tall > 0 {
            if !piles || level == 0 {
                let keep = exp(-dt / 1.6)
                for i in heights.indices { heights[i] = heights[i] < 0.3 ? 0 : heights[i] * keep }
                pileDirty = true
            } else {
                for i in 0..<(heights.count - 1) {
                    let d = heights[i] - heights[i + 1]
                    if abs(d) > 1.4 { let m = (abs(d) - 1.4) * 0.25 * (d > 0 ? 1 : -1); heights[i] -= m; heights[i + 1] += m }
                }
                let c = Int(mx / col)
                if inside, mspeed > 20, c >= 0, c < heights.count, my > ground - heights[c] - 10 {
                    for j in max(0, c - 5)...min(heights.count - 1, c + 5) {
                        let cut = 1 - 0.6 * (1 - Double(abs(j - c)) / 6)
                        if heights[j] > 0.2 { heights[j] *= cut; pileDirty = true }
                    }
                }
            }
        }
        if pileDirty, t - pileAt > 0.2 {
            pileAt = t; pileDirty = false
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: ground + 1))
            for (i, hgt) in heights.enumerated() {
                let y = ground - (retro ? (hgt / 3).rounded() * 3 : hgt)
                if retro { p.addLine(to: CGPoint(x: Double(i) * col, y: y)); p.addLine(to: CGPoint(x: Double(i + 1) * col, y: y)) }
                else { p.addLine(to: CGPoint(x: (Double(i) + 0.5) * col, y: y)) }
            }
            p.addLine(to: CGPoint(x: w, y: ground + 1))
            p.closeSubpath()
            pile.path = p
        }
        CATransaction.commit()
        return level > 0 || (heights.max() ?? 0) > 0.3
    }
}

// MARK: - The switch in the bar

/// The lights' control drawn as a wall switch: a toggle lever, or a decorator (rocker) paddle.
enum LightSwitchArt {
    static let width: CGFloat = 12

    static func draw(in r: NSRect, on: Bool, decorator: Bool) {
        let ph = min(r.height - 3, 18), pw: CGFloat = 11
        let plate = NSRect(x: (r.midX - pw / 2).rounded() + 0.5, y: (r.midY - ph / 2).rounded() + 0.5, width: pw - 1, height: ph - 1)
        let p = NSBezierPath(roundedRect: plate, xRadius: 1.6, yRadius: 1.6)
        NSColor(calibratedRed: 0.95, green: 0.93, blue: 0.87, alpha: 1).setFill(); p.fill()
        NSColor(calibratedWhite: 0.25, alpha: 0.75).setStroke(); p.lineWidth = 0.6; p.stroke()
        NSColor(calibratedWhite: 0.45, alpha: 1).setFill()
        for y in [plate.maxY - 2.1, plate.minY + 2.1] { NSBezierPath(ovalIn: NSRect(x: plate.midX - 0.6, y: y - 0.6, width: 1.2, height: 1.2)).fill() }
        if decorator {
            // a rocker: the pressed half sits in shadow (top for on)
            let pad = NSRect(x: plate.midX - 3, y: plate.minY + 3.6, width: 6, height: plate.height - 7.2)
            let whole = NSBezierPath(roundedRect: pad, xRadius: 0.8, yRadius: 0.8)
            NSColor(calibratedWhite: 0.99, alpha: 1).setFill(); whole.fill()
            let half = NSRect(x: pad.minX, y: on ? pad.midY : pad.minY, width: pad.width, height: pad.height / 2)
            NSColor(calibratedWhite: 0.74, alpha: 1).setFill(); NSBezierPath(rect: half).fill()
            NSColor(calibratedWhite: 0.3, alpha: 0.8).setStroke(); whole.lineWidth = 0.5; whole.stroke()
            let mid = NSBezierPath(); mid.move(to: NSPoint(x: pad.minX, y: pad.midY)); mid.line(to: NSPoint(x: pad.maxX, y: pad.midY)); mid.lineWidth = 0.5; mid.stroke()
            if on { NSColor(calibratedRed: 0.3, green: 0.95, blue: 0.35, alpha: 1).setFill(); NSBezierPath(ovalIn: NSRect(x: pad.midX - 0.7, y: pad.minY + 0.9, width: 1.4, height: 1.4)).fill() }
        } else {
            // a toggle: the lever up for on, down for off, in a slot
            let slot = NSRect(x: plate.midX - 2, y: plate.midY - 3.6, width: 4, height: 7.2)
            NSColor(calibratedWhite: 0.62, alpha: 1).setFill(); NSBezierPath(roundedRect: slot, xRadius: 0.8, yRadius: 0.8).fill()
            let lever = NSRect(x: plate.midX - 1.6, y: on ? slot.midY - 0.4 : slot.minY - 1.2, width: 3.2, height: 5.2)
            let l = NSBezierPath(roundedRect: lever, xRadius: 1, yRadius: 1)
            NSColor(calibratedWhite: on ? 1 : 0.9, alpha: 1).setFill(); l.fill()
            NSColor(calibratedWhite: 0.2, alpha: 0.85).setStroke(); l.lineWidth = 0.5; l.stroke()
        }
    }
}
