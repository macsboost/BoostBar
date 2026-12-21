import AppKit
import ApplicationServices
import IOKit.ps

/// The holiday lights on the desktop: click-through windows along the screen's edges showing `LightScene`'s strips,
/// the snow behind them, and the timer that runs both. Nothing here runs while the lights are switched off in Settings.
final class LightsController {
    static let shared = LightsController()

    let engine = LightEngine(seed: UInt64(Date().timeIntervalSince1970 * 1000) | 1)
    let gauge = GaugeDriver()
    let stream = LightStreamServer()
    let dmx = LightDMXServer()
    let openRGB = OpenRGBClient()
    /// A meter's reading, 0...1 (`BoostMetric` raw value, or -1 for whatever the boost gauge reads). Set by the app.
    var reading: ((Int) -> Double)?
    /// The stream's state changed (Settings shows it).
    var onStatus: (() -> Void)?

    private final class Display {
        let screen: NSScreen
        var scene: LightScene
        var spans: [LightScene.Span]
        /// One click-through window over the whole screen; each of the scene's strips is a layer in it.
        var host: NSWindow?
        /// A second one down on the desktop, behind every window, for the screen-edge string when it isn't in the foreground.
        var back: NSWindow?
        /// The app windows over the screen-edge string, which hide it there when it hangs behind them.
        var edgeHoles: [[Double]] = []
        var layers: [CALayer] = []
        init(screen: NSScreen, scene: LightScene, spans: [LightScene.Span]) { self.screen = screen; self.scene = scene; self.spans = spans }
    }

    private var displays: [Display] = []
    private var layoutKey = ""
    private var timer: Timer?
    /// While a string is hanging, coming down or switching, frames come from the display (60 a second, in step with
    /// the screen) instead of the timer. A CADisplayLink on macOS 14 and later; nil otherwise.
    private var link: AnyObject?
    private final class LinkTarget: NSObject {
        let fire: () -> Void
        init(_ fire: @escaping () -> Void) { self.fire = fire }
        @objc func tick(_ sender: AnyObject) { fire() }
    }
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
    /// The snow the weather calls for right now, 0...3 (set by the app; nil or 0 while the weather gauge is off).
    var weatherSnow: (() -> Int)?
    private var weatherAt = 0.0
    /// The weather's wind: speed and gust in metres a second, and the compass direction it blows from (set by the app).
    var weatherWind: (() -> (speed: Double, from: Double, gust: Double)?)?
    private var windAt = -100.0
    private var weatherLevel = -1
    /// The snow to show: the chosen amount, or what the weather is doing.
    var snowLevel: Int { LightPrefs.snow >= 4 ? max(0, min(3, weatherSnow?() ?? 0)) : LightPrefs.snow }
    private var windowsAt = 0.0
    // following a dragged window: which one, where it was last, and when a mouse button was last down
    private var dragID = 0
    private var dragRect = CGRect.zero
    // swinging: how far the dragged window moved this step and how fast it was going, the pointer, and the Mac's motion
    private var dragMoved = (x: 0.0, y: 0.0)
    private var dragVel = (x: 0.0, y: 0.0)
    private var pointerWas: NSPoint?
    private var pointerVel = (x: 0.0, y: 0.0)
    /// Switches the Mac's motion sensor on or off for the lights (set by the app; there may be no sensor).
    var wantMotion: ((Bool) -> Void)?
    private var motionOn = false
    private var tiltNow = 0.0, tiltUsed = 0.0, shakeSum = 0.0, shakeCount = 0
    // the same readings for the snow, which steps on its own timer: gravity's sideways part, and the shake since its last step
    private var snowGravityX = 0.0, snowShakeSum = 0.0, snowShakeCount = 0
    private var motionForBulbs: Bool { LightPrefs.enabled && LightPrefs.physics && LightPrefs.tilt && wantHung }
    private var motionForSnow: Bool { LightPrefs.snowTilt && !snow.isEmpty }

    /// The motion sensor's reading: gravity's sideways part and the Mac's sideways acceleration, both in g.
    func motion(gravityX: Double, shakeX: Double) {
        tiltNow = -asin(max(-1, min(1, gravityX)))
        shakeSum += shakeX; shakeCount += 1
        snowGravityX = gravityX; snowShakeSum += shakeX; snowShakeCount += 1
        if motionForBulbs, quiet >= 45, abs(shakeX) > 0.04 || abs(tiltNow - tiltUsed) > 0.03 { quiet = 0; retime(fast: true) }
    }

    /// The sensor runs while the bulbs or the snow use it, and not otherwise.
    private func syncMotion() {
        let want = !paused && (motionForBulbs || motionForSnow)
        guard want != motionOn else { return }
        motionOn = want
        wantMotion?(want)
        if !want { tiltNow = 0; shakeSum = 0; shakeCount = 0; snowGravityX = 0; snowShakeSum = 0; snowShakeCount = 0 }
    }

    /// The pointer moved: if it is over a string that hangs still, wake up so it can nudge the bulbs.
    private func pointerMoved() {
        guard LightPrefs.enabled, LightPrefs.physics, !paused, quiet >= 45, hang > 0 else { return }
        let m = NSEvent.mouseLocation
        for d in displays where d.scene.canSwing {
            let x = Double(m.x - d.screen.frame.minX), y = Double(d.screen.frame.maxY - m.y)
            for st in d.scene.strips where x >= st.x && x <= st.x + st.w && y >= st.y && y <= st.y + st.h { quiet = 0; retime(fast: true); return }
        }
    }

    /// Lets everything that pushes the bulbs act for `dt` seconds. True while any bulb is still moving.
    private func swing(_ dt: Double) -> Bool {
        let step = max(0.001, min(dt, 0.064))
        // the dragged window's speed, and from its change the pull on its strings
        let vx = dragMoved.x / step, vy = dragMoved.y / step
        var push = LightScene.Push()
        push.tag = dragID
        push.ax = max(-30000, min(30000, (vx - dragVel.x) / step)); push.ay = max(-30000, min(30000, (vy - dragVel.y) / step))
        dragVel = (vx, vy); dragMoved = (0, 0)
        if abs(tiltNow - tiltUsed) > 0.012 { tiltUsed = tiltNow }
        push.lean = motionOn && motionForBulbs ? max(-0.7, min(0.7, tiltUsed)) : 0
        push.shake = motionOn && motionForBulbs && shakeCount > 0 ? max(-1.5, min(1.5, shakeSum / Double(shakeCount))) : 0
        shakeSum = 0; shakeCount = 0
        let m = NSEvent.mouseLocation
        if let was = pointerWas, dt < 0.2 {
            pointerVel = (Double(m.x - was.x) / step, Double(m.y - was.y) / step)
        } else { pointerVel = (0, 0) }
        pointerWas = m
        var active = false
        for d in displays where d.scene.canSwing {
            push.px = Double(m.x - d.screen.frame.minX); push.py = Double(d.screen.frame.maxY - m.y)
            push.pvx = pointerVel.x; push.pvy = -pointerVel.y
            if d.scene.swingStep(step, push) { active = true }
        }
        return active
    }
    private var wasDown = false
    private var lastDownAt = -10.0
    /// The app windows from the last full look, front first (window number and frame, y down from the first display's top).
    private static var lastWindows: [(id: Int, rect: CGRect)] = []
    /// When each window was first seen, so short-lived ones (tooltips, hover previews, the button that pops up over selected text) get no string.
    private static var firstSeen: [Int: CFTimeInterval] = [:]
    /// Whether each process is an ordinary app with a Dock icon. Helpers that float bits of interface over other apps are not.
    private static var regularApp: [pid_t: Bool] = [:]
    /// Which process is a menu-bar app (no Dock icon, but its own windows), and which of their windows are real ones.
    private static var menuBarApp: [pid_t: Bool] = [:]
    private static var properWindow: [Int: Bool] = [:]

    /// Whether a menu-bar app's window is a proper window (a log, its settings) rather than a pop-up. With
    /// Accessibility allowed, macOS says whether it is a standard titled window; without it, it has to be a fair size.
    private static func isProperWindow(pid: pid_t, rect r: CGRect) -> Bool {
        guard AXIsProcessTrusted() else { return r.width >= 320 && r.height >= 200 }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return r.width >= 320 && r.height >= 200 }
        for w in windows {
            var pv: CFTypeRef?, sv: CFTypeRef?
            var p = CGPoint.zero, z = CGSize.zero
            guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
                  AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
                  let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID(),
                  AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &z),
                  abs(p.x - r.minX) < 2, abs(p.y - r.minY) < 2, abs(z.width - r.width) < 2, abs(z.height - r.height) < 2 else { continue }
            var sub: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sub)
            return (sub as? String) == (kAXStandardWindowSubrole as String)
        }
        return false
    }
    private static let settle: CFTimeInterval = 0.8
    /// How long the last full look at the window list took, and the last single-window look, in milliseconds.
    private(set) var scanMs = 0.0
    private(set) var quickScanMs = 0.0
    private var coveredAt = 0.0

    /// How many bulbs the main display's string has (a stream sender is set to this).
    var bulbCount: Int { displays.first?.scene.bulbs.count ?? 0 }

    // MARK: The switch

    func toggle() {
        LightPrefs.on.toggle()
        apply()
        // the string starts moving at once, not at the next tick
        if !paused, LightPrefs.enabled { step() }
    }

    func toggleSnow() {
        LightPrefs.snowOn.toggle()
        apply()
    }

    private var wantHung: Bool { LightPrefs.enabled && (LightPrefs.on || LightPrefs.switchMode == 0) }
    private var wantLit: Bool { LightPrefs.enabled && LightPrefs.on }
    /// A string is on its way up or down, or its bulbs are switching on or off.
    private var animating: Bool { LightPrefs.enabled && ((wantLit ? lit < 1 : lit > 0) || (wantHung ? hang < 1 : hang > 0)) }

    // MARK: Settings

    /// Bring everything in line with the settings (called at launch, on any change, and when the screens change).
    func apply() {
        LightPrefs.migrate()       // cheap; catches the first December day on a Mac that stays running
        watch()
        syncMotion()
        guard LightPrefs.enabled else {
            teardown(); stream.stop(); dmx.stop(); openRGB.stop()
            hang = 0; lit = 0
            applySnow()
            // snow on its own still needs a slow tick: the weather's snow and stepping aside for full-screen apps
            if LightPrefs.snowActive { retime(fast: false) } else { stopLink(); timer?.invalidate(); timer = nil; interval = 0 }
            return
        }
        engine.pattern = LightPrefs.pattern
        engine.palette = LightPrefs.palette
        engine.intensity = max(0.1, min(1, LightPrefs.intensity / 100))
        engine.speed = max(0.1, min(1, LightPrefs.speed / 100))
        if LightPrefs.source == .stream {
            stream.start(port: LightPrefs.streamPort, lan: LightPrefs.streamLAN, bigEndian: LightPrefs.streamBigEndian)
        } else { stream.stop(); streamFrame = nil }
        if LightPrefs.source == .dmx { dmx.start(lan: LightPrefs.streamLAN) } else { dmx.stop() }
        if !LightPrefs.openRGB { openRGB.stop() }
        rebuildIfNeeded()
        for d in displays { d.scene.invalidate(); d.host?.alphaValue = CGFloat(1 - max(0, min(90, LightPrefs.transparency)) / 100); d.back?.alphaValue = d.host?.alphaValue ?? 1 }
        applySnow()
        quiet = 0
        retime(fast: true)
    }

    private func screens() -> [NSScreen] {
        if LightPrefs.allDisplays { return NSScreen.screens }
        return NSScreen.main.map { [$0] } ?? Array(NSScreen.screens.prefix(1))
    }

    private func makeScene(_ s: NSScreen, _ look: LightLook, _ spans: [LightScene.Span]) -> LightScene {
        let f = s.frame, v = s.visibleFrame
        return LightScene(width: Double(f.width), height: Double(f.height), top: Double(f.maxY - v.maxY),
                          bottom: Double(f.height - (v.minY - f.minY)), pixelScale: Double(s.backingScaleFactor), look: look, spans: spans)
    }

    /// The extra strings on a display: the ones the user hung there, and (if chosen) the top of each app window.
    private func spans(for s: NSScreen, index: Int) -> [LightScene.Span] {
        let w = Double(s.frame.width), h = Double(s.frame.height)
        var out: [LightScene.Span] = []
        for st in LightPrefs.strings where st.display == index || (st.display >= NSScreen.screens.count && index == 0) {
            let dx = (st.x1 - st.x0) * w, dy = (st.y1 - st.y0) * h
            out.append(.init(x0: st.x0 * w, y0: st.y0 * h, x1: st.x1 * w, y1: st.y1 * h, sag: min(70, (dx * dx + dy * dy).squareRoot() * 0.08) + LightPrefs.swag * 0.3))
        }
        if LightPrefs.onWindows { out += Self.windowSpans(on: s) }
        return out
    }

    /// The uncovered parts of the top edge of each app window on a screen, front window first.
    static func windowSpans(on screen: NSScreen) -> [LightScene.Span] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        // window bounds come with y running down from the top of the first display
        let f = screen.frame, sx = Double(f.minX), sy = Double((NSScreen.screens.first?.frame.height ?? f.height) - f.maxY)
        let top = Double(f.maxY - screen.visibleFrame.maxY)
        // BoostBar's own Settings and About windows count like any other: they get a string, and they hide strings behind them.
        // (The lights, the snow and the string editor sit on other window layers, so they are never in this list.)
        var front: [CGRect] = []
        var out: [LightScene.Span] = []
        var seen: [(id: Int, rect: CGRect)] = []
        defer { lastWindows = seen }
        let now = CACurrentMediaTime(), me = ProcessInfo.processInfo.processIdentifier
        let ids = Set(list.compactMap { $0[kCGWindowNumber as String] as? Int })
        firstSeen = firstSeen.filter { ids.contains($0.key) }
        let pids = Set(list.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        regularApp = regularApp.filter { pids.contains($0.key) }
        menuBarApp = menuBarApp.filter { pids.contains($0.key) }
        properWindow = properWindow.filter { ids.contains($0.key) }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05, let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width > 40, r.height > 30 else { continue }
            guard front.count < 40 else { break }
            let id = w[kCGWindowNumber as String] as? Int ?? 0
            // Every window hides the strings behind it, whoever it belongs to. Only ordinary app windows, proper windows
            // of menu-bar apps, and BoostBar's own Settings and About get a string of their own, once they have stayed
            // up a moment; pop-ups, tooltips and hover previews don't.
            let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let born = firstSeen[id] ?? { firstSeen[id] = now; return now }()
            var strung = r.width > 160 && r.height > 100 && now - born >= settle
            if strung, pid != me {
                let regular = regularApp[pid] ?? {
                    let v = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
                    regularApp[pid] = v; return v
                }()
                if !regular {
                    let menuBar = menuBarApp[pid] ?? {
                        let v = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .accessory
                        menuBarApp[pid] = v; return v
                    }()
                    strung = menuBar && (properWindow[id] ?? {
                        let v = isProperWindow(pid: pid, rect: r)
                        properWindow[id] = v; return v
                    }())
                }
            }
            guard strung else { front.append(r); continue }
            defer { front.append(r) }
            seen.append((id, r))
            let y = (Double(r.minY) - sy).rounded()
            guard y >= top - 1, y < Double(f.height) - 30 else { continue }
            // take away what the windows in front of this one cover
            var parts: [(Double, Double)] = [(Double(r.minX), Double(r.maxX))]
            for c in front where c.minY <= r.minY && c.maxY > r.minY + 2 {
                var next: [(Double, Double)] = []
                for (a, z) in parts {
                    if Double(c.maxX) <= a || Double(c.minX) >= z { next.append((a, z)); continue }
                    if Double(c.minX) > a { next.append((a, Double(c.minX))) }
                    if Double(c.maxX) < z { next.append((Double(c.maxX), z)) }
                }
                parts = next
            }
            for (a, z) in parts {
                let x0 = (a - sx).rounded() + 8, x1 = (z - sx).rounded() - 8
                // the bulbs hang below the edge, so a window in front that starts a little lower still has to hide them
                let holes = front.filter { Double($0.maxY) - sy > y - 6 && Double($0.minY) - sy < y + 160 }
                    .map { [Double($0.minX) - sx, Double($0.minY) - sy, Double($0.maxX) - sx, Double($0.maxY) - sy] }
                if x1 - x0 > 70, x1 > 0, x0 < Double(f.width) { out.append(.init(x0: x0, y0: y, x1: x1, y1: y, sag: LightPrefs.swag * 0.3, tag: id, holes: holes)) }
            }
        }
        return out
    }

    /// The screen-edge string hangs behind the app windows (mid or background), so it follows them.
    private var edgeBehind: Bool { LightPrefs.layer != 0 && (LightPrefs.edge != 0 || !LightPrefs.strings.isEmpty) }
    /// While the string editor is open the strings hung by hand come to the front, so they can be seen and grabbed.
    private var mineInFront: Bool { LightStringEditor.shared.isOpen }
    private var tracksWindows: Bool { LightPrefs.onWindows || edgeBehind }

    /// Every app window on a screen as [left, top, right, bottom] in that screen's points from its top-left corner.
    static func windowRects(on screen: NSScreen) -> [[Double]] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let f = screen.frame, sx = Double(f.minX), sy = Double((NSScreen.screens.first?.frame.height ?? f.height) - f.maxY)
        var out: [[Double]] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  r.width > 40, r.height > 30, out.count < 40 else { continue }
            out.append([Double(r.minX) - sx, Double(r.minY) - sy, Double(r.maxX) - sx, Double(r.maxY) - sy])
        }
        return out
    }

    /// What the screen's own string is doing about the windows over it right now, for Settings: which layer it is
    /// really on, how many windows it is being hidden behind, and whether a second BoostBar is drawing lights as well.
    var layerStatus: String {
        guard LightPrefs.enabled, LightPrefs.edge != 0 else { return "" }
        var parts: [String] = []
        let me = NSRunningApplication.current
        let others = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == me.bundleIdentifier && $0.processIdentifier != me.processIdentifier }
        if let o = others.first {
            parts.append("Another copy of BoostBar is running too (\(o.bundleURL?.path ?? "from somewhere else")) and draws its own lights over these: quit that one.")
        }
        if LightPrefs.layer == 0 {
            parts.append("Now: in front of everything.")
        } else {
            let n = displays.reduce(0) { $0 + $1.edgeHoles.count }
            let level = displays.compactMap { $0.back?.level.rawValue }.first
            parts.append("Now: " + (LightPrefs.layer == 1 ? "behind app windows" : "on the desktop")
                         + (n == 0 ? ", with no window over it" : n == 1 ? ", hidden behind 1 window" : ", hidden behind \(n) windows")
                         + (level.map { " (window level \($0))." } ?? " (waiting for its window)."))
        }
        return parts.joined(separator: " ")
    }

    /// Behind the app windows, the screen-edge string is hidden wherever one of them lies over it. (Its own window
    /// sits below theirs as well; this makes sure of it, and costs nothing while no window touches the string.)
    private func hideEdgeBehindWindows(_ d: Display) {
        var holes: [[Double]] = []
        if edgeBehind {
            let edges = d.scene.strips.filter(\.back)
            holes = Self.windowRects(on: d.screen).filter { r in edges.contains { r[2] > $0.x && r[0] < $0.x + $0.w && r[3] > $0.y && r[1] < $0.y + $0.h } }
        }
        guard holes != d.edgeHoles else { return }
        d.edgeHoles = holes
        for st in d.scene.strips where st.back { st.holes = mineInFront && !st.edge ? [] : holes }
        d.scene.invalidate()
    }

    private func rebuildIfNeeded() {
        let look = LightLook.current
        let list = screens()
        let key = "\(look)|\(LightPrefs.layer)|\(mineInFront)|\(LightPrefs.hideFromCapture)|\(LightPrefs.overFullScreen)|" + list.map { "\($0.frame)\($0.visibleFrame)\($0.backingScaleFactor)" }.joined()
        if key != layoutKey {
            layoutKey = key
            for d in displays { d.host?.orderOut(nil); d.back?.orderOut(nil) }
            displays = []
            for (i, s) in list.enumerated() {
                let sp = spans(for: s, index: i)
                displays.append(Display(screen: s, scene: makeScene(s, look, sp), spans: sp))
            }
            for d in displays { hideEdgeBehindWindows(d) }
        } else {
            // only the strings changed (a window moved, or one was hung): that display gets a new scene, its window stays
            for (i, d) in displays.enumerated() {
                let sp = spans(for: d.screen, index: i)
                guard sp != d.spans else { hideEdgeBehindWindows(d); continue }
                let old = d.scene
                d.spans = sp; d.scene = makeScene(d.screen, look, sp)
                d.scene.adoptSwing(from: old)
                d.scene.adoptFilament(from: old)
                d.edgeHoles = [[-1]]
                hideEdgeBehindWindows(d)
                if d.host != nil { syncLayers(d) }
            }
        }
        engine.resize(max(1, displays.map { $0.scene.bulbs.count }.max() ?? 0))
        if frameLeds.count != engine.count { frameLeds = engine.leds }
    }

    private func teardown() {
        for d in displays { d.host?.orderOut(nil); d.back?.orderOut(nil) }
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
        guard d.host == nil else { return }
        let w = Self.overlayWindow(d.screen.frame, below: 1, retro: false)
        w.alphaValue = CGFloat(1 - max(0, min(90, LightPrefs.transparency)) / 100)
        w.orderFrontRegardless()
        d.host = w
        if LightPrefs.layer != 0 {
            // mid: just under the app windows, so they cover the string and it covers the desktop's icons and widgets;
            // background: just above the wallpaper, so the icons and widgets cover it too
            let b = Self.overlayWindow(d.screen.frame, below: 1, retro: false)
            b.level = LightPrefs.layer == 1 ? NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
                                            : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            b.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            b.alphaValue = w.alphaValue
            b.orderFrontRegardless()
            d.back = b
        }
        syncLayers(d)
    }

    /// One layer per strip, laid where the strip is on the screen.
    private func syncLayers(_ d: Display) {
        guard let root = d.host?.contentView?.layer else { return }
        let backRoot = d.back?.contentView?.layer
        let strips = d.scene.strips, h = d.screen.frame.height
        CATransaction.begin(); CATransaction.setDisableActions(true)
        while d.layers.count > strips.count { d.layers.removeLast().removeFromSuperlayer() }
        while d.layers.count < strips.count { let l = CALayer(); l.contentsGravity = .resize; root.addSublayer(l); d.layers.append(l) }
        for (i, st) in strips.enumerated() {
            let behind = st.edge || (st.mine && !mineInFront)
            let l = d.layers[i], home = behind ? backRoot ?? root : root
            // a layer keeps its picture until the new one is drawn, unless it now shows a different strip
            let same = l.superlayer === home && abs(Double(l.bounds.width) - st.w) < 0.5 && abs(Double(l.bounds.height) - st.h) < 0.5
            if l.superlayer !== home { l.removeFromSuperlayer(); home.addSublayer(l) }
            l.frame = CGRect(x: st.x, y: Double(h) - (st.y + st.h), width: st.w, height: st.h)
            if !same { l.contents = nil }
            l.magnificationFilter = d.scene.look.retro ? .nearest : .linear
            l.minificationFilter = d.scene.look.retro ? .nearest : .linear
        }
        CATransaction.commit()
        d.scene.invalidate()
    }

    /// Puts each strip's layer where its strip is now (after a string was moved; nothing is redrawn).
    private func positionLayers(_ d: Display) {
        let h = Double(d.screen.frame.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, st) in d.scene.strips.enumerated() where i < d.layers.count {
            d.layers[i].frame = CGRect(x: st.x, y: h - (st.y + st.h), width: st.w, height: st.h)
        }
        CATransaction.commit()
    }

    /// One window's frame, asked for on its own (cheap enough for every frame of a drag).
    private static func frame(ofWindow id: Int) -> CGRect? {
        guard id != 0, let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]],
              let b = list.first?[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: b as CFDictionary)
    }

    private var dragActive: Bool { tracksWindows && CACurrentMediaTime() - lastDownAt < 0.5 }

    /// A mouse button went down somewhere: wake up at once if the lights follow windows.
    private func pressed() {
        guard LightPrefs.enabled, tracksWindows, !paused else { return }
        lastDownAt = CACurrentMediaTime()
        retime(fast: true)
    }

    /// Keeps the strings on app windows where the windows are. While a button is down the window under the pointer is
    /// asked for by itself every frame and its string is slid along with it, not redrawn; the whole list (which strings
    /// other windows cover, new and closed windows) is read ten times a second during a drag and four times otherwise.
    private func trackWindows(_ now: Double) {
        guard tracksWindows else { dragID = 0; return }
        let down = NSEvent.pressedMouseButtons & 1 != 0
        if down { lastDownAt = now }
        func fullLook() {
            let t0 = CACurrentMediaTime()
            windowsAt = now; rebuildIfNeeded()
            scanMs = (CACurrentMediaTime() - t0) * 1000
            if dragID != 0 { dragRect = Self.lastWindows.first { $0.id == dragID }?.rect ?? dragRect }
        }
        if down, !wasDown {
            fullLook()
            let m = NSEvent.mouseLocation, top = NSScreen.screens.first?.frame.height ?? 0
            let p = CGPoint(x: m.x, y: top - m.y)
            dragID = Self.lastWindows.first { $0.rect.contains(p) }?.id ?? 0
            dragRect = Self.lastWindows.first { $0.id == dragID }?.rect ?? .zero
        }
        wasDown = down
        if down, dragID != 0 {
            let t0 = CACurrentMediaTime()
            let r = Self.frame(ofWindow: dragID)
            quickScanMs = (CACurrentMediaTime() - t0) * 1000
            if let r, r != dragRect {
                if r.size == dragRect.size {
                    let dx = Double(r.minX - dragRect.minX), dy = Double(r.minY - dragRect.minY), id = dragID
                    dragRect = r
                    dragMoved.x += dx; dragMoved.y += dy
                    for d in displays where d.scene.translate(tag: id, dx: dx, dy: dy) {
                        d.spans = d.spans.map { var s = $0; if s.tag == id { s.x0 += dx; s.x1 += dx; s.y0 += dy; s.y1 += dy }; return s }
                        positionLayers(d)
                    }
                } else { fullLook() }        // resized: its string is a different length now
            }
        }
        if now - windowsAt > (now - lastDownAt < 0.5 ? 0.1 : 0.25) { fullLook() }
        if !down, now - lastDownAt > 0.5 { dragID = 0 }
    }

    private func hideWindows(_ d: Display) {
        d.host?.orderOut(nil); d.host = nil; d.back?.orderOut(nil); d.back = nil; d.layers = []
    }

    // MARK: Running

    private func watch() {
        guard !watching else { return }
        watching = true
        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.apply() }
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.sleeping = true; self?.updatePaused() }
        }
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.sleeping = false; self?.updatePaused() }
        }
        // mouse-down anywhere (no permission needed for mouse events): a dragged window is followed from its first frame
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in self?.pressed() }
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.pointerMoved() }
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] e in self?.pointerMoved(); return e }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.sleeping = true; self?.updatePaused() }
        dn.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.sleeping = false; self?.updatePaused() }
        // a full-screen app may now cover the screen: look again
        for n in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                self?.checkCovered()
            }
        }
        // Reduce Motion: the pattern holds still and no snow falls
        ws.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            self?.applySnow()
        }
    }

    private var sleeping = false, covered = false
    private var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var powerCheckedAt = 0.0, onBatteryCached = false

    private func updatePaused() { setPaused(sleeping || covered); syncMotion() }

    /// A full-screen app covers every screen with lights (a game, a video) and the lights aren't set to show over it:
    /// nothing would be seen, so the timers stop until it goes away.
    private func checkCovered() {
        var now = false
        if !LightPrefs.overFullScreen, let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let me = ProcessInfo.processInfo.processIdentifier
            let sizes = screens().map { $0.frame.size }
            var coveredSizes = Set<String>()
            for w in info where (w[kCGWindowLayer as String] as? Int) == 0 && (w[kCGWindowOwnerPID as String] as? Int32) != me {
                guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], let bw = b["Width"], let bh = b["Height"] else { continue }
                if let s = sizes.first(where: { abs($0.width - bw) < 1 && abs($0.height - bh) < 1 }) { coveredSizes.insert("\(s)") }
            }
            now = !sizes.isEmpty && sizes.allSatisfy { coveredSizes.contains("\($0)") }
        }
        guard now != covered else { return }
        covered = now
        updatePaused()
    }

    /// On battery the lights and the snow step 15 times a second (checked every ten seconds).
    private var onBattery: Bool {
        let now = CACurrentMediaTime()
        if now - powerCheckedAt > 10 {
            powerCheckedAt = now
            if let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
               let type = IOPSGetProvidingPowerSourceType(snap)?.takeUnretainedValue() {
                onBatteryCached = (type as String) == kIOPMBatteryPowerKey
            }
        }
        return onBatteryCached
    }

    private func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if p { stopLink(); timer?.invalidate(); timer = nil; interval = 0; snowTimer?.invalidate(); snowTimer = nil } else if LightPrefs.enabled || LightPrefs.snowActive {
            last = CACurrentMediaTime(); snowLast = last
            retime(fast: LightPrefs.enabled); applySnow()
        }
    }

    // hanging and taking down run at 60 even on battery: they last a second or two
    private var frameTime: Double { dragActive || animating ? 1.0 / 60 : (ProcessInfo.processInfo.isLowPowerModeEnabled || onBattery ? 1.0 / 15 : 1.0 / 30) }

    private func stopLink() {
        guard let l = link else { return }
        if #available(macOS 14, *) { (l as? CADisplayLink)?.invalidate() }
        link = nil
    }

    private func retime(fast: Bool) {
        guard !paused else { return }
        // a string on the move: frames in step with the display, capped at 60 (a 120 Hz screen gets every other one)
        if fast, animating, #available(macOS 14, *), let screen = NSScreen.main ?? NSScreen.screens.first {
            if link == nil {
                timer?.invalidate(); timer = nil; interval = 0
                let target = LinkTarget { [weak self] in self?.step() }
                let l = screen.displayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
                l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                l.add(to: .main, forMode: .common)
                link = l
            }
            return
        }
        stopLink()
        let want = fast ? frameTime : (tracksWindows ? 0.25 : 0.5)
        if timer != nil, abs(want - interval) < 0.001 { return }
        timer?.invalidate()
        interval = want
        let t = Timer(timeInterval: want, repeats: true) { [weak self] _ in self?.step() }
        t.tolerance = want <= 1.0 / 59 ? 0.002 : want * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func step() {
        // one transaction for the whole step: a string that is rebuilt (a window moved) and its new picture reach the
        // screen together, never the emptied layer on its own
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let now = CACurrentMediaTime()
        let dt = min(0.6, max(0, now - last))
        last = now
        // snow that follows the weather: look again every half minute
        if LightPrefs.snow >= 4, now - weatherAt > 30 {
            weatherAt = now
            let l = snowLevel
            if l != weatherLevel { weatherLevel = l; applySnow() }
        }
        guard LightPrefs.enabled else {
            // snow on its own: step aside for full-screen apps as the lights do
            if LightPrefs.snowActive, now - coveredAt > 2 { coveredAt = now; checkCovered() }
            return
        }

        // the switch: off goes dark first and then (if it takes them down) reels the string in; on is the reverse
        let takes = LightPrefs.switchMode == 1
        var moved = false
        // the first frame after an idle spell can come late: the string never jumps ahead for it
        let adt = min(dt, 0.05)
        if !wantLit, lit > 0 { lit = max(0, lit - adt / (takes ? 0.6 : 0.2)); moved = true }
        else if !wantHung, hang > 0 { hang = max(0, hang - adt / 1.4); moved = true }
        else if wantHung, hang < 1 { hang = min(1, hang + adt / (hang == 0 && !takes ? 0.001 : 1.2)); moved = true }
        else if wantLit, lit < 1 { lit = min(1, lit + adt / (takes ? 0.6 : 0.2)); moved = true }

        if hang <= 0, !wantHung {
            for d in displays where d.host != nil { hideWindows(d) }
            retime(fast: false)
            reportStatus(now)
            return
        }
        trackWindows(now)
        if now - coveredAt > 2 { coveredAt = now; checkCovered(); if paused { return } }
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
        if source == .dmx {
            // Art-Net or sACN; no packets for five seconds: back to the pattern until they resume
            if dmx.live { dmx.fill(&frameLeds, first: LightPrefs.dmxUniverse, rgbw: LightPrefs.dmxRGBW); scaleBrightness = false } else { source = .pattern }
        }
        if source == .gauge {
            gauge.feed(reading?(LightPrefs.gaugeMetric) ?? 0, dt: d)
            switch LightPrefs.gaugeMode {
            case .intensity: engine.intensity = 0.1 + 0.9 * gauge.level; source = .pattern
            case .speed: engine.speed = 0.1 + 0.9 * gauge.level; source = .pattern
            default: gauge.fill(&frameLeds, mode: LightPrefs.gaugeMode); scaleBrightness = false
            }
        }
        // Reduce Motion: the pattern holds still (the stream, DMX and the gauge still show what they're sent)
        // in step with the other machines (LightsSync): every machine shows the same string, worked out from UTC
        // time and the shared settings
        LightsSyncHost.shared.tick()
        if source == .pattern, LightPrefs.source == .pattern, !reduceMotion, LightsSyncHost.shared.fill(&frameLeds) {}
        else if source == .pattern { if !reduceMotion { engine.step(d) }; frameLeds = engine.leds }

        if LightPrefs.physics, !reduceMotion { if swing(d) { moved = true } } else { for disp in displays { disp.scene.stillSwing() } }
        if LightPrefs.openRGB {
            openRGB.push(frameLeds, on: wantLit && hang > 0, scale: scaleBrightness ? 0.35 + 0.65 * engine.intensity : 1, address: LightPrefs.openRGBAddress)
        }
        var changed = false
        for disp in displays {
            disp.scene.cap = LightPrefs.snowPiles && snowLevel > 0 ? min(3, Int(snowing / 40)) : 0
            // icicles drip: a bulb's delay below the one above, as fast as the drip speed says
            disp.scene.dripDelay = LightPrefs.source == .pattern && !reduceMotion ? LightPrefs.dripDelay(LightPrefs.dripSpeed) : 0
            disp.scene.dripClock = CACurrentMediaTime()
            disp.scene.filament = reduceMotion ? 0 : LightPrefs.filament
            disp.scene.filamentClock = disp.scene.dripClock
            guard disp.scene.render(leds: frameLeds, hang: LightScene.ease(hang), lit: LightScene.ease(lit), inten: engine.intensity, scaleBrightness: scaleBrightness) else { continue }
            changed = true
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for (i, st) in disp.scene.strips.enumerated() where i < disp.layers.count {
                disp.layers[i].contents = disp.scene.image(st)
            }
            CATransaction.commit()
        }
        // a steady string draws once and then only checks in twice a second
        quiet = changed || moved ? 0 : quiet + 1
        retime(fast: quiet < 45 || dragActive)
        retimeSnow()
        reportStatus(now)
    }

    private func reportStatus(_ now: Double) {
        guard LightPrefs.source == .stream || LightPrefs.source == .dmx, now - statusAt > 1 else { return }
        statusAt = now
        if LightPrefs.source == .dmx { let k = dmx.status; if k != statusKey { statusKey = k; onStatus?() }; return }
        let s = stream.snapshot
        let key = "\(s.listening)|\(s.clients)|\(s.error ?? "")|\(s.leds)|\(Int(s.fps))|\(s.looksSwapped)"
        if key != statusKey { statusKey = key; onStatus?() }
    }

    /// One line for Settings.
    var streamStatus: String {
        if LightPrefs.enabled, LightPrefs.source == .dmx { return dmx.status + " This string has \(bulbCount) bulbs (\(LightPrefs.dmxRGBW ? 128 : 170) to a universe)." }
        guard LightPrefs.enabled, LightPrefs.source == .stream else { return "Off. Choose the light stream or DMX under “Driven by” to listen." }
        let s = stream.snapshot
        var out = s.listening ? "Listening on \(s.address)." : (s.error ?? "Starting…")
        if s.listening {
            out += s.clients == 0 ? " No sender connected." : " \(s.clients) sender\(s.clients == 1 ? "" : "s") connected, \(Int(s.fps.rounded())) frames a second, \(s.leds) LEDs a frame."
            if let e = s.error { out += " " + e }
        }
        if s.looksSwapped { out += " That looked like the other byte order: try the byte-order switch below." }
        return out + " This string has \(bulbCount) bulbs."
    }

    /// This computer's addresses on the network (IPv4, not the loopback one).
    static var localAddresses: [String] {
        var out: [String] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var at = first
        while let a = at {
            at = a.pointee.ifa_next
            guard let sa = a.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  a.pointee.ifa_flags & UInt32(IFF_UP) != 0, a.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 { out.append(String(cString: host)) }
        }
        return out
    }

    /// One line for Settings: where a sender points.
    var addressLine: String {
        let ips = Self.localAddresses
        let net = LightPrefs.streamLAN ? (ips.isEmpty ? "no network address found" : ips.joined(separator: " or ")) : "not open to the network (tick the box below)"
        return "Send to: 127.0.0.1 from this computer; from another device, \(net). Light stream: TCP port \(LightPrefs.streamPort). Art-Net: UDP port 6454. sACN: UDP port 5568."
    }

    /// One line for Settings: what following the app windows costs.
    var trackingStatus: String {
        guard LightPrefs.enabled, LightPrefs.onWindows else { return "" }
        return String(format: "Window tracking: the last full look took %.1f ms, the last look at one dragged window %.2f ms.", scanMs, quickScanMs)
    }

    // MARK: Snow

    /// The snow steps 15 times a second on battery or while the lights are steady, 30 otherwise.
    private func retimeSnow() {
        guard let t = snowTimer else { return }
        let want = onBattery || quiet >= 45 ? 1.0 / 15 : frameTime
        guard abs(t.timeInterval - want) > 0.001 else { return }
        t.invalidate()
        let n = Timer(timeInterval: want, repeats: true) { [weak self] _ in self?.snowStep() }
        n.tolerance = want * 0.2
        RunLoop.main.add(n, forMode: .common)
        snowTimer = n
    }

    private func applySnow() {
        windAt = -100
        let level = LightPrefs.snowActive && !reduceMotion ? snowLevel : 0     // no falling snow with Reduce Motion
        let list = level > 0 ? screens() : []
        let key = list.map { "\($0.frame)\($0.visibleFrame)" }.joined()
        if level > 0, snow.map(\.key).joined() != key {
            for s in snow { s.close() }
            snow = list.map { SnowField(screen: $0, key: "\($0.frame)\($0.visibleFrame)") }
        }
        for s in snow { s.configure(level: level, retro: LightPrefs.retro, piles: LightPrefs.snowPiles) }
        if level == 0 { snowing = 0 }
        syncMotion()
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
        syncMotion()
    }

    private func snowStep() {
        let now = CACurrentMediaTime()
        let dt = min(0.1, max(0, now - snowLast))
        snowLast = now
        snowClock += dt
        if snowClock - windAt > 20 || snowClock < windAt {       // the weather's wind, looked at every twenty seconds
            windAt = snowClock
            let wind = LightPrefs.snowWind ? weatherWind?() : nil
            for s in snow {
                s.drift = wind.map { LightPrefs.snowDrift(speedMS: $0.speed, fromDeg: $0.from) } ?? 0
                s.gustScale = wind.map { 1 + min(3, max(0, $0.gust - $0.speed) / 3) } ?? 1
            }
        }
        if snowLevel > 0 { snowing += dt }
        let mouse = NSEvent.mouseLocation
        var alive = false
        // the MacBook's motion: which way is down (gravity's sideways part, in g) and how hard it was shaken since the last step
        let useMotion = motionOn && LightPrefs.snowTilt
        let tilt = useMotion && abs(snowGravityX) > 0.02 ? max(-1, min(1, snowGravityX)) : 0
        let shake = useMotion && snowShakeCount > 0 ? max(-1.5, min(1.5, snowShakeSum / Double(snowShakeCount))) : 0
        snowShakeSum = 0; snowShakeCount = 0
        for s in snow where s.step(dt: dt, t: snowClock, mouse: mouse, wisps: LightPrefs.snowWisps, tilt: tilt, shake: shake) { alive = true }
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
    /// The weather's wind: a steady sideways drift (points a second) and how much stronger the gusts are than usual.
    var drift = 0.0
    var gustScale = 1.0
    /// Little whirls shed behind the moving pointer, alternately to its left and right: where, how they drift, which
    /// way and how hard they turn, and how old they are.
    private var eddies: [(x: Double, y: Double, vx: Double, vy: Double, spin: Double, age: Double)] = []
    private var eddyTravel = 0.0
    private var eddySide = 1.0
    private static let eddyLife = 1.7, eddyRadius = 55.0
    private var rng = LRand(s: 0x2545F4914F6CDD1D)

    init(screen: NSScreen, key: String) {
        self.screen = screen; self.key = key
        let f = screen.frame
        w = Double(f.width); h = Double(f.height)
        ground = Double(f.height - (screen.visibleFrame.minY - f.minY))
        window = LightsController.overlayWindow(f, below: 2, retro: false)
        root = window.contentView?.layer ?? CALayer()
        // the snow works with y running down, like the lights; the window's layer has y running up, so every point
        // is turned over (h - y) where it is handed to a layer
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

    /// How fast a tilt carries a flake sideways (points a second): gravity's sideways part `g` (in g, + is down to the
    /// right), more for near flakes than far ones. The same rule as BoostBar for Android (120 dp a second at full tilt).
    static func tiltDrift(_ g: Double, z: Double) -> Double { g * 120 * z }

    /// The drifts slump to a natural slope; on a tilted MacBook the slope that holds leans downhill, so the snow slides
    /// that way, and spills off the downhill edge of the screen.
    static func slump(_ heights: inout [Double], tilt: Double, dt: Double) {
        let n = heights.count
        guard n > 1 else { return }
        let lean = tilt * 6         // a column's worth of extra height difference the tilt pushes downhill
        for i in 0..<(n - 1) {
            let d = heights[i] - heights[i + 1] + lean
            if abs(d) > 1.4 {
                var m = (abs(d) - 1.4) * 0.25 * (d > 0 ? 1 : -1)
                m = d > 0 ? min(m, heights[i]) : max(m, -heights[i + 1])
                heights[i] -= m; heights[i + 1] += m
            }
        }
        if abs(tilt) > 0.08 {
            let edge = tilt > 0 ? n - 1 : 0
            heights[edge] *= exp(-dt * abs(tilt) * 4)
        }
    }

    /// Advances the snow. Returns false once it is switched off and nothing is left on screen. `tilt`: gravity's
    /// sideways part (g, + is down to the right); `shake`: the Mac's sideways acceleration this step (g).
    func step(dt: Double, t: Double, mouse: NSPoint, wisps: Bool, tilt: Double = 0, shake: Double = 0) -> Bool {
        let f0 = screen.frame
        let mx = Double(mouse.x - f0.minX), my = Double(f0.maxY - mouse.y)
        let inside = mx >= 0 && my >= 0 && mx <= w && my <= h
        var mvx = 0.0, mvy = 0.0
        if let lm = lastMouse, dt > 0 { mvx = Double(mouse.x - lm.x) / dt; mvy = -Double(mouse.y - lm.y) / dt }
        lastMouse = mouse
        let mspeed = (mvx * mvx + mvy * mvy).squareRoot()
        // eddies: every so often along its path a fast pointer leaves a whirl spinning off to one side, then the other
        for i in eddies.indices { eddies[i].age += dt; eddies[i].x += eddies[i].vx * dt; eddies[i].y += eddies[i].vy * dt }
        eddies.removeAll { $0.age > Self.eddyLife }
        if wisps, inside, mspeed > 60, mspeed < 20_000, !flakes.isEmpty {
            eddyTravel += mspeed * dt
            if eddyTravel > 75 {
                eddyTravel = 0; eddySide = -eddySide
                let ux = mvx / mspeed, uy = mvy / mspeed
                if eddies.count >= 12 { eddies.removeFirst() }
                eddies.append((mx - uy * 30 * eddySide, my + ux * 30 * eddySide, mvx * 0.12, mvy * 0.12, eddySide * min(mspeed, 1800) * 0.24, 0))
            }
        }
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
            if !eddies.isEmpty {
                // each whirl carries the flakes round it (fastest at its rim, fading as it ages), again by depth
                let k = 0.12 + 0.88 * f.z * f.z, R = Self.eddyRadius
                for e in eddies {
                    let dx = f.x - e.x, dy = f.y - e.y, r2 = dx * dx + dy * dy
                    if r2 > R * R * 6 || r2 < 1 { continue }
                    let r = r2.squareRoot(), q = r / R
                    let pull = e.spin * (1 - e.age / Self.eddyLife) * q * exp(0.5 * (1 - q * q)) * k / r
                    wx -= dy * pull; wy += dx * pull
                }
            }
            let fallV = 20 + 55 * f.z
            // a shake: the screen moves under the flakes, so they lurch the other way (near ones most)
            if shake != 0 { f.vx -= shake * 1500 * dt * (0.3 + 0.7 * f.z) }
            // the pointer, the weather's wind and gusts, and the tilt all add up
            let tx = wx + (sin(t * 0.8 + f.phase) * (5 + 9 * f.z) + gust * gustScale * (0.3 + 0.7 * f.z)) + drift * (0.35 + 0.65 * f.z)
                + Self.tiltDrift(tilt, z: f.z)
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
            layers[i].position = CGPoint(x: x, y: h - y)
        }

        // the drifts: they slump to a natural slope, the pointer brushes them away, and they melt once the snow stops
        let tall = heights.max() ?? 0
        if tall > 0 {
            if !piles || level == 0 {
                let keep = exp(-dt / 1.6)
                for i in heights.indices { heights[i] = heights[i] < 0.3 ? 0 : heights[i] * keep }
                pileDirty = true
            } else {
                Self.slump(&heights, tilt: tilt, dt: dt)
                if tilt != 0 { pileDirty = true }
                // a hard shake knocks snow off the drifts
                if abs(shake) > 0.35 {
                    let keep = exp(-dt * abs(shake) * 3)
                    for i in heights.indices { heights[i] *= keep }
                    pileDirty = true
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
            p.move(to: CGPoint(x: 0, y: h - (ground + 1)))
            for (i, hgt) in heights.enumerated() {
                let y = h - (ground - (retro ? (hgt / 3).rounded() * 3 : hgt))
                if retro { p.addLine(to: CGPoint(x: Double(i) * col, y: y)); p.addLine(to: CGPoint(x: Double(i + 1) * col, y: y)) }
                else { p.addLine(to: CGPoint(x: (Double(i) + 0.5) * col, y: y)) }
            }
            p.addLine(to: CGPoint(x: w, y: h - (ground + 1)))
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

    /// `snow`: the snow switch, an icy blue plate with a small flake above the lever.
    static func draw(in r: NSRect, on: Bool, decorator: Bool, snow: Bool = false) {
        let ph = min(r.height - 3, 18), pw: CGFloat = 11
        let plate = NSRect(x: (r.midX - pw / 2).rounded() + 0.5, y: (r.midY - ph / 2).rounded() + 0.5, width: pw - 1, height: ph - 1)
        let p = NSBezierPath(roundedRect: plate, xRadius: 1.6, yRadius: 1.6)
        (snow ? NSColor(calibratedRed: 0.80, green: 0.90, blue: 1.0, alpha: 1) : NSColor(calibratedRed: 0.95, green: 0.93, blue: 0.87, alpha: 1)).setFill(); p.fill()
        NSColor(calibratedWhite: 0.25, alpha: 0.75).setStroke(); p.lineWidth = 0.6; p.stroke()
        NSColor(calibratedWhite: 0.45, alpha: 1).setFill()
        if snow {
            // a tiny flake where the top screw would be (three crossing strokes)
            let c = NSPoint(x: plate.midX, y: plate.maxY - 2.3), f = NSBezierPath()
            for a in stride(from: 0.0, to: Double.pi, by: Double.pi / 3) {
                let dx = CGFloat(cos(a)) * 1.6, dy = CGFloat(sin(a)) * 1.6
                f.move(to: NSPoint(x: c.x - dx, y: c.y - dy)); f.line(to: NSPoint(x: c.x + dx, y: c.y + dy))
            }
            NSColor(calibratedRed: 0.15, green: 0.4, blue: 0.85, alpha: 1).setStroke(); f.lineWidth = 0.6; f.stroke()
            NSColor(calibratedWhite: 0.45, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: plate.midX - 0.6, y: plate.minY + 1.5, width: 1.2, height: 1.2)).fill()
        } else {
            for y in [plate.maxY - 2.1, plate.minY + 2.1] { NSBezierPath(ovalIn: NSRect(x: plate.midX - 0.6, y: y - 0.6, width: 1.2, height: 1.2)).fill() }
        }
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

// MARK: - Hanging your own strings

/// A see-through sheet over every display for hanging strings by hand: drag from one point to another to hang one,
/// drag an end to move it, Option-click (or right-click) a string to take it down.
final class LightStringEditor {
    static let shared = LightStringEditor()
    private var windows: [NSWindow] = []
    var isOpen: Bool { !windows.isEmpty }

    final class Sheet: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    func open() {
        guard windows.isEmpty else { return }
        for (i, s) in NSScreen.screens.enumerated() {
            let w = Sheet(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false; w.isReleasedWhenClosed = false
            w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 2)     // under the lights, so they show as they will hang
            w.collectionBehavior = [.canJoinAllSpaces, .stationary]
            let v = SheetView(frame: NSRect(origin: .zero, size: s.frame.size))
            v.display = i
            v.onDone = { [weak self] in self?.close() }
            w.contentView = v
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(v)
            windows.append(w)
        }
        NSApp.activate(ignoringOtherApps: true)
        LightsController.shared.apply()      // the strings hung by hand come to the front while they're edited
    }

    func close() {
        for w in windows { w.orderOut(nil) }
        windows = []
        LightsController.shared.apply()      // and go back to their layer
    }

    final class SheetView: NSView {
        var display = 0
        var onDone: (() -> Void)?
        /// Which of the saved strings is being dragged, and which end (0 or 1).
        private var grab: (index: Int, end: Int)?
        private lazy var done: NSButton = {
            let b = NSButton(title: "Done", target: self, action: #selector(finish))
            b.bezelStyle = .rounded; b.keyEquivalent = "\r"
            return b
        }()

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        @objc private func finish() { onDone?() }
        override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onDone?() } else { super.keyDown(with: event) } }

        override func viewDidMoveToWindow() {
            if done.superview == nil { addSubview(done) }
            done.sizeToFit()
            done.frame.origin = NSPoint(x: bounds.midX - done.frame.width / 2, y: bounds.maxY - 150)
        }

        private func frac(_ p: NSPoint) -> (Double, Double) { (Double(p.x / bounds.width), Double(1 - p.y / bounds.height)) }
        private func point(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: x * Double(bounds.width), y: (1 - y) * Double(bounds.height)) }
        private var mine: [(index: Int, s: LightString)] { LightPrefs.strings.enumerated().filter { $0.element.display == display }.map { (index: $0.offset, s: $0.element) } }

        private func save(_ all: [LightString]) {
            LightPrefs.strings = all
            LightsController.shared.apply()
            needsDisplay = true
        }

        override func mouseDown(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            var all = LightPrefs.strings
            if event.modifierFlags.contains(.option) { remove(at: p); return }
            for m in mine {
                for (e, q) in [point(m.s.x0, m.s.y0), point(m.s.x1, m.s.y1)].enumerated() where hypot(q.x - p.x, q.y - p.y) < 16 { grab = (m.index, e); return }
            }
            let f = frac(p)
            all.append(LightString(display: display, x0: f.0, y0: f.1, x1: f.0, y1: f.1))
            grab = (all.count - 1, 1)
            LightPrefs.strings = all
        }

        override func rightMouseDown(with event: NSEvent) { remove(at: convert(event.locationInWindow, from: nil)) }

        private func remove(at p: NSPoint) {
            var all = LightPrefs.strings
            for m in mine {
                let a = point(m.s.x0, m.s.y0), b = point(m.s.x1, m.s.y1)
                let vx = b.x - a.x, vy = b.y - a.y, t = max(0, min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / max(1, vx * vx + vy * vy)))
                if hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy)) < 22 { all.remove(at: m.index); save(all); return }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let g = grab else { return }
            var all = LightPrefs.strings
            guard all.indices.contains(g.index) else { return }
            let f = frac(convert(event.locationInWindow, from: nil))
            if g.end == 0 { all[g.index].x0 = min(1, max(0, f.0)); all[g.index].y0 = min(1, max(0, f.1)) }
            else { all[g.index].x1 = min(1, max(0, f.0)); all[g.index].y1 = min(1, max(0, f.1)) }
            save(all)
        }

        override func mouseUp(with event: NSEvent) {
            defer { grab = nil }
            guard let g = grab else { return }
            var all = LightPrefs.strings
            guard all.indices.contains(g.index) else { return }
            // a click without a drag leaves no string
            let s = all[g.index], a = point(s.x0, s.y0), b = point(s.x1, s.y1)
            if hypot(a.x - b.x, a.y - b.y) < 40 { all.remove(at: g.index) }
            save(all)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor(calibratedWhite: 0, alpha: 0.28).setFill(); bounds.fill()
            let text = "Drag to hang a string of lights. Drag an end to move it. Option-click or right-click a string to take it down."
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
            let size = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.maxY - 110), withAttributes: attrs)
            for m in mine {
                let a = point(m.s.x0, m.s.y0), b = point(m.s.x1, m.s.y1)
                let line = NSBezierPath(); line.move(to: a); line.line(to: b)
                line.lineWidth = 1; line.setLineDash([4, 4], count: 2, phase: 0)
                NSColor(calibratedWhite: 1, alpha: 0.6).setStroke(); line.stroke()
                for q in [a, b] {
                    let dot = NSBezierPath(ovalIn: NSRect(x: q.x - 6, y: q.y - 6, width: 12, height: 12))
                    NSColor.white.setFill(); dot.fill()
                    NSColor.systemGreen.setStroke(); dot.lineWidth = 2; dot.stroke()
                }
            }
        }
    }
}
