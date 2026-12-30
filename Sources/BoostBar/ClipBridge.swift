// ClipBridge inside BoostBar: copy on one of your machines, paste on another. ClipBridge's cores come unchanged from
// clipbridge/mac (see Package.swift and clipbridge/PROTOCOL.md); this file is their shell in BoostBar: the paperclip
// piece's state, its hover (radar or transfer pie), the paste notice, the pairing screen, the speed test and the log.
// The settings are a tab of BoostBar's Settings (see SettingsWindow); nothing goes in the right-click menu.
import AppKit
import LocalAuthentication

/// A size in bytes, for people (ClipBridge's cores call this too).
func human(_ n: Double) -> String {
    if n < 1024 { return String(format: "%.0f bytes", n) }
    if n < 1024 * 1024 { return String(format: "%.1f KB", n / 1024) }
    return String(format: "%.1f MB", n / 1024 / 1024)
}

/// The cores call their own module by name in a few places (`ClipBridge.frame`, where a closure's parameter shadows
/// the function). Here they are part of BoostBar, so this stands in for that module name.
enum ClipBridge {
    static func frame(_ b: Data) -> Data { BoostBar.frame(b) }
}

/// The paperclip, standing upright, in an 18-point box at `origin` (drawn on a 24-point grid, y up).
enum ClipArt {
    static func paperclip(at origin: NSPoint, color: NSColor, slashed: Bool) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)                // the clip spans y 4.5 to 21.25: centre it in the box
        let p = CGMutablePath()                       // the long outer loop, then the inner one
        p.move(to: CGPoint(x: 8, y: 17))
        p.addLine(to: CGPoint(x: 8, y: 8.5))
        p.addArc(center: CGPoint(x: 12, y: 8.5), radius: 4, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 16, y: 18.5))
        p.addArc(center: CGPoint(x: 13.25, y: 18.5), radius: 2.75, startAngle: 0, endAngle: .pi, clockwise: false)
        p.addLine(to: CGPoint(x: 10.5, y: 9.5))
        p.addArc(center: CGPoint(x: 12, y: 9.5), radius: 1.5, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 13.5, y: 16))
        ctx.addPath(p)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
        if slashed {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(1.6)
            ctx.move(to: CGPoint(x: origin.x + 4, y: origin.y + 2))
            ctx.addLine(to: CGPoint(x: origin.x + 14, y: origin.y + 16))
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    // December 2026: the paperclip's other drawings, in the same box and on the same grid as the wire above.
    // Green is "paste works now"; amber is "the last copy didn't go across". Each has a tone for a light menu bar.
    static func green(light: Bool) -> NSColor {
        light ? NSColor(srgbRed: 31 / 255, green: 157 / 255, blue: 58 / 255, alpha: 1) : NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 1)
    }
    static func amber(light: Bool) -> NSColor {
        light ? NSColor(srgbRed: 194 / 255, green: 94 / 255, blue: 0, alpha: 1) : NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 1)
    }

    /// The heavy clip: the outline filled, the inner loop left open (see-through, not painted in the bar's colour).
    /// With `upTo` under 1 only that much of it shows, from the bottom (a transfer filling the clip).
    static func ready(at origin: NSPoint, color: NSColor, upTo fraction: CGFloat = 1) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let f = max(0, min(1, fraction))
        let cg = color.cgColor
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)
        ctx.clip(to: CGRect(x: 0, y: 0, width: 24, height: 3.6 + 18.55 * f))     // the ink spans y 3.6 to 22.15
        ctx.setAlpha(cg.alpha)                        // the fill and its outline overlap: drawn solid, faded as one
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let solid = cg.copy(alpha: 1) ?? cg
        let p = CGMutablePath()                       // the outer loop, closed across the top of the slot
        p.move(to: CGPoint(x: 8, y: 17))
        p.addLine(to: CGPoint(x: 8, y: 8.5))
        p.addArc(center: CGPoint(x: 12, y: 8.5), radius: 4, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 16, y: 18.5))
        p.addArc(center: CGPoint(x: 13.25, y: 18.5), radius: 2.75, startAngle: 0, endAngle: .pi, clockwise: false)
        p.addLine(to: CGPoint(x: 10.5, y: 17))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.setFillColor(solid)
        ctx.setStrokeColor(solid)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.drawPath(using: .fillStroke)
        let cut = CGMutablePath()                     // the inner loop, taken out again
        cut.move(to: CGPoint(x: 10.5, y: 16.3))
        cut.addLine(to: CGPoint(x: 10.5, y: 9.5))
        cut.addArc(center: CGPoint(x: 12, y: 9.5), radius: 1.5, startAngle: .pi, endAngle: 0, clockwise: false)
        cut.addLine(to: CGPoint(x: 13.5, y: 16))
        ctx.addPath(cut)
        ctx.setBlendMode(.destinationOut)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// The "!" that stands in the clip's place, as tall as the clip, when the last copy didn't go across.
    static func bang(at origin: NSPoint, color: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(4)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 12, y: 20))
        ctx.addLine(to: CGPoint(x: 12, y: 11))
        ctx.strokePath()
        ctx.fillEllipse(in: CGRect(x: 9.75, y: 3.65, width: 4.5, height: 4.5))
        ctx.restoreGState()
    }
}

#if !APPSTORE

/// December 2026: the hover's first line when the last copy didn't go across: the reason, and what to do. Machines
/// with the same reason share a sentence; two reasons at most, then "and N more". The same words on every system.
func clipNotDeliveredText(_ n: Engine.NotDelivered) -> String {
    guard let first = n.peers.first else { return "" }
    if n.direction == "in" { return "A copy from \(first.name) broke off before it arrived. Copy it again there." }
    let size = human(Double(n.size))
    var order: [String] = []
    for p in n.peers where !order.contains(p.why) { order.append(p.why) }
    var out: [String] = []
    for why in order.prefix(2) {
        let who = n.peers.filter { $0.why == why }.map { $0.name }
        let many = who.count > 1
        let tail: String
        switch why {
        case "too big for bluetooth": tail = "\(size) is too big for Bluetooth. Put both on the same network."
        case "needs the network": tail = "files this size need the network. Put both on the same network."
        case "over the limit": tail = "\(size) is over the copy limit. Raise it in ClipBridge's settings."
        case "failed": tail = "the transfer broke off. Copy it again."
        case "gone": tail = many ? "they aren't connected now. They get the copy if they are back within 2 minutes."
            : "it isn't connected now. It gets the copy if it is back within 2 minutes."
        default: tail = why + "."
        }
        out.append("Didn't reach \(who.joined(separator: ", ")): \(tail)")
    }
    if order.count > 2 { out.append("and \(order.count - 2) more") }
    return out.joined(separator: " ")
}

/// December 2026: a copy made more than 2 minutes ago on another machine can be fetched by hand (Engine.olderOffer):
/// the hover's line for it, "Copied 6 min ago on Office PC". `age` in seconds. The same words on every system.
func clipOlderText(name: String, age: Double) -> String {
    "Copied \(max(1, Int(age / 60))) min ago on \(name)"
}

/// ... and the menu item that fetches it: "Get the copy from Office PC (6 min ago)".
func clipOlderMenuText(name: String, age: Double) -> String {
    "Get the copy from \(name) (\(max(1, Int(age / 60))) min ago)"
}

/// December 2026: the line above the radar: how many machines are linked, and who is missing ("Shop PC away",
/// "Shop PC and Den Mac away", "Shop PC and 2 more away"). `machines` is each member's name and whether it is linked.
func clipLinkedText(_ machines: [(name: String, linked: Bool)]) -> String {
    if machines.isEmpty { return "On" }
    let up = machines.filter { $0.linked }.count
    let away = machines.filter { !$0.linked }.map { $0.name }
    var s = "On \u{00B7} \(up) of \(machines.count) linked"
    if !away.isEmpty && up > 0 {
        s += " \u{00B7} " + (away.count <= 2 ? away.joined(separator: " and ") : "\(away[0]) and \(away.count - 1) more") + " away"
    }
    return s
}

func clipRate(_ v: Double?) -> String {
    guard let v = v, v > 0 else { return "-" }
    return v >= 1_048_576 ? String(format: "%.2f MB/s", v / 1_048_576) : String(format: "%.1f KB/s", v / 1024)
}

private func clipAgo(_ t: TimeInterval) -> String {
    let d = max(0, now() - t)
    let f = DateFormatter()
    f.dateFormat = "h:mm a"
    let when = f.string(from: Date(timeIntervalSince1970: t))
    if d < 60 { return "just now, \(when)" }
    if d < 3600 { return "\(Int(d / 60)) min ago, \(when)" }
    return when
}

private func shortAgo(_ t: TimeInterval) -> String {
    let d = max(0, now() - t)
    return d < 60 ? "just now" : d < 3600 ? "\(Int(d / 60)) min ago" : "\(Int(d / 3600)) h ago"
}

/// ClipBridge run by BoostBar. Off until it is switched on in Settings ▸ ClipBridge. Only one ClipBridge may run per
/// login, so while the standalone ClipBridge app is running this one stays off. It takes over the beta's identity,
/// group and settings when the beta has run here, so nothing has to be paired again.
final class ClipBridgeHost: NSObject, EngineUI {
    static let shared = ClipBridgeHost()
    static let betaID = "com.macsboost.clipbridge-beta"

    private static let d = UserDefaults.standard
    /// Settings ▸ ClipBridge ▸ Enable ClipBridge (off by default).
    static var enabled: Bool {
        get { d.bool(forKey: "clipBridgeEnabled") }
        set { d.set(newValue, forKey: "clipBridgeEnabled") }
    }
    /// The paperclip piece in the menu bar (on by default once ClipBridge is).
    static var showInBar: Bool {
        get { d.object(forKey: "clipBridgeShowInBar") as? Bool ?? true }
        set { d.set(newValue, forKey: "clipBridgeShowInBar") }
    }
    /// Settings ▸ ClipBridge ▸ Enable Bluetooth (on by default). Off: Bluetooth isn't used at all, network only.
    static var bluetooth: Bool {
        get { d.object(forKey: "clipBridgeBluetooth") as? Bool ?? true }
        set { d.set(newValue, forKey: "clipBridgeBluetooth") }
    }
    /// A transfer that takes a while opens the paperclip's hover by itself, with its progress pie (on by default).
    static var popUpTransfers: Bool {
        get { d.object(forKey: "clipBridgePopUpTransfers") as? Bool ?? true }
        set { d.set(newValue, forKey: "clipBridgePopUpTransfers") }
    }
    /// A transfer's progress bar and speed beside the paperclip in the menu bar (off by default).
    static var progressInBar: Bool {
        get { d.bool(forKey: "clipBridgeProgressInBar") }
        set { d.set(newValue, forKey: "clipBridgeProgressInBar") }
    }

    private(set) var engine: Engine?
    private(set) var clip: ClipboardWatcher?
    private(set) var lan: Lan?
    private(set) var ble: Ble?
    private(set) var portmap: PortMapper?
    /// Where its state and log live: the beta's folder when the beta has run here, otherwise BoostBar's own.
    private(set) var dir: URL?
    /// Made, then switched off (or the beta started): it can't be taken apart while BoostBar runs, so it goes quiet
    /// (sends nothing, stops announcing itself, drops its links) and is fully off from the next start.
    private(set) var quiet = false

    /// Set by the app: lay the bar out again (the piece came, went or changed width), or only repaint the piece.
    var relayout: (() -> Void)?
    var redraw: (() -> Void)?
    /// The paperclip piece on screen, to hang the paste notice under (nil while it isn't shown).
    var anchor: (() -> NSRect?)?
    /// The hover is open on the paperclip: redraw it (the radar's sweep, a transfer's progress).
    var hoverFrame: (() -> Void)?
    var hoverOpen = false { didSet { if hoverOpen != oldValue { missedHeld = nil; setHoverTimer() } } }
    /// December 2026: why the last copy didn't go across, kept while the hover that showed it stays open (the engine
    /// forgets it once it has been seen).
    private var missedHeld: String?
    /// December 2026: an older copy another machine still holds (Engine.olderOffer): the menu item that fetches it,
    /// nil when there is none. The clipboard and the paperclip's drawing don't change because of it.
    var olderMenuTitle: String? {
        guard running, let o = engine?.olderOffer() else { return nil }
        return clipOlderMenuText(name: o.name, age: o.age)
    }
    /// What Get answered ("Getting it from Office PC…"), shown in the hover for a few seconds.
    private var olderSaid: (text: String, until: TimeInterval)?
    /// Get was chosen: the engine asks that machine for the copy (it sends on a connection, so not on the main thread).
    @objc func getOlder() {
        guard let e = engine, running else { return }
        spawn {
            let said = e.getOlder()
            DispatchQueue.main.async {
                self.olderSaid = (said, now() + 4)
                self.changed(layout: false)
            }
        }
    }
    /// December 2026: the paperclip's hover opening and closing in ClipBridge's log, with why (the pointer, the
    /// transfer pop-up, a click), so a hover that comes and goes on its own can be told apart from one that lags.
    func noteHover(_ note: String) { engine?.log(["what": "hover", "note": note]) }
    /// Set by the app: open (true) or let go of (false) the paperclip's hover for a transfer that takes a while.
    var autoHover: ((Bool) -> Void)?
    private var autoShown = false

    var running: Bool { engine != nil && !quiet }
    var betaRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.betaID).isEmpty }
    /// Shown in the menu bar: switched on and not hidden (with no group yet it is dim, and a click opens its tab).
    var showsPiece: Bool { Self.enabled && Self.showInBar }

    private var timer: Timer?
    private var hoverTimer: Timer?
    private let radar = ClipRadar()

    // MARK: start and stop

    func setUp() {
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == Self.betaID else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.apply() }   // a quit app lingers in the list a moment
            }
        }
        // after sleep every link is dead though nothing says so yet: drop them so they are made again at once
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self, self.running, let e = self.engine else { return }
            spawn { Thread.sleep(forTimeInterval: 1); e.woke() }       // a moment for the network to come back
        }
        // unlocking means a copy may be coming: call any member that isn't linked, the network first
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                                            object: nil, queue: nil) { [weak self] _ in self?.nudge("unlocked") }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.async { self.apply() }       // once the app has finished starting
    }

    /// Starts, quiets or wakes ClipBridge to match the switch and whether the beta app is running.
    func apply() {
        let want = Self.enabled && !betaRunning
        if want {
            if engine == nil {
                start()
            } else if quiet, let e = engine {
                quiet = false
                e.store.set("enabled", true)
                spawn { e.woke() }
            }
        } else if let e = engine, !quiet {
            quiet = true
            e.store.set("enabled", false)          // no copies sent, no beacons, no Bluetooth advertising
            spawn { e.woke() }                     // and the links it has are dropped
        }
        changed(layout: true)
    }

    /// Something the person did means ClipBridge is about to be used (unlocking, opening the paperclip's hover):
    /// lost links are called again at once rather than at the next 30 s round (Engine.nudge).
    func nudge(_ why: String) {
        guard running, !quiet, let e = engine else { return }
        spawn { e.nudge(why) }
    }

    func setEnabled(_ on: Bool) {
        Self.enabled = on
        apply()
    }

    /// Bluetooth on or off: off, the transport stops advertising and scanning and the links are made again (network only).
    func setBluetooth(_ on: Bool) {
        Self.bluetooth = on
        guard let e = engine else { return }
        e.store.set("bluetooth", on)
        if on && ble == nil { ble = Ble(engine: e) }
        ble?.groupChanged()
        spawn { e.woke() }
        changed(layout: false)
    }

    private func start() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let beta = support.appendingPathComponent("ClipBridge Beta")
        let dir = FileManager.default.fileExists(atPath: beta.appendingPathComponent("state.json").path)
            ? beta : support.appendingPathComponent("BoostBar/ClipBridge")
        let store = Store(dir: dir, name: "\(NSUserName()) on \(Host.current().localizedName ?? "Mac")", platform: "mac")
        store.set("enabled", true)              // BoostBar may have quit while it was switched off
        store.set("bluetooth", Self.bluetooth)  // read by the Bluetooth transport: off, it advertises and scans for nothing
        // December 2026: Settings has no Pause any more (Enable ClipBridge is the on/off), so a pause left from an
        // earlier version would have no way out: it is cleared.
        let wasPaused = store.bool("paused")
        if wasPaused { store.set("paused", false) }
        ClipboardWatcher.cleanReceived(olderThan: 0)
        let clip = ClipboardWatcher()
        let e = Engine(store: store, clip: clip, ui: self)
        e.logURL = dir.appendingPathComponent("log.jsonl")
        clip.engine = e
        let lan = Lan(engine: e)
        let ble = Self.bluetooth ? Ble(engine: e) : nil     // off: not even made, so it never asks for Bluetooth
        let pm = PortMapper(engine: e, port: lan.tcpPort)
        e.portmap = pm
        clip.onPaste = { [weak self] info in self?.showNotice(info) }
        clip.start()
        self.dir = dir
        self.clip = clip; self.lan = lan; self.ble = ble; self.portmap = pm
        engine = e
        if wasPaused { e.log(["what": "unpaused", "note": "a pause from an earlier version was cleared: Settings has no Pause now"]) }
        // the holiday lights keep in step with the other machines of the group over these sessions (LightsSync.swift); Settings ▸ Lights turns it off
        let sync = LightsSyncHost.shared
        sync.me = { [weak e] in e?.meId ?? "" }
        sync.groupId = { [weak self, weak e] in
            guard self?.running == true, let g = e?.group else { return nil }
            let id = strv(g["id"])
            return id.isEmpty ? nil : id
        }
        sync.others = { [weak e] in e?.members().map { strv($0["id"]) }.filter { !$0.isEmpty } ?? [] }
        sync.linked = { [weak e] peer in e?.hasSession(peer) ?? false }
        sync.send = { [weak e] body, to in e?.sendExt(LightsSync.ns, body, to: to) }
        e.onPeerUp = { peer in DispatchQueue.main.async { LightsSyncHost.shared.peerUp(peer) } }
        e.onPeerDown = { peer in DispatchQueue.main.async { LightsSyncHost.shared.peerDown(peer) } }
        e.onExt = { peer, ns, body in
            guard ns == LightsSync.ns else { return }        // another feature's: not ours
            DispatchQueue.main.async { LightsSyncHost.shared.receive(peer, body) }
        }
        sync.attach()
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        e.log(["what": "started", "note": "ClipBridge in BoostBar \(v), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"])
    }

    /// BoostBar is quitting: take the router forward away, and leave the shared state switched on for the beta.
    func willTerminate() {
        if quiet { engine?.store.set("enabled", true) }
        portmap?.remove()
    }

    // MARK: engine callbacks (any thread)

    func stateChanged() { DispatchQueue.main.async { self.changed(layout: false) } }
    func transfer(_ t: Transfer) {}
    func removedFromGroup() { DispatchQueue.main.async { self.info("This Mac was removed from the ClipBridge group.") } }
    func log(_ line: [String: Any]) { DispatchQueue.main.async { self.appendLog(line) } }

    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = "\(strv(peer["name"])) wants to join ClipBridge"
            a.informativeText = "Check that it shows the same number:\n\n\(sas.prefix(3)) \(sas.suffix(3))"
            a.addButton(withTitle: "Approve")
            a.addButton(withTitle: "Don't Allow")
            NSApp.activate(ignoringOtherApps: true)
            respond(a.runModal() == .alertFirstButtonReturn)
        }
    }

    // MARK: the piece

    /// "ready", "alone", "paused" or "off" (see StatusGraphView.clipState).
    var pieceState: String {
        guard let e = engine, !quiet else { return "off" }
        let s = e.status()
        return s == "off" ? "alone" : s
    }

    /// Green for a copy from another machine: one ClipBridge brought, or one from the iPhone or iPad (December 2026).
    var pieceGlow: Bool { running && (clip?.glows ?? false) }

    /// How the other machines are linked: "network" if any is by network, "bluetooth" if the only links are Bluetooth,
    /// nil with none. The paperclip rests white on the network and blue on Bluetooth alone.
    var pieceLink: String? {
        guard running, let e = engine else { return nil }
        let kinds = Set(e.linkInfo().flatMap { $0.links.map(\.kind) })
        return kinds.contains("network") ? "network" : kinds.contains("bluetooth") ? "bluetooth" : nil
    }

    /// December 2026: the last copy didn't go across (Engine.notDelivered): an amber "!" stands in the paperclip's
    /// place until its hover has been opened.
    var pieceMissed: Bool { running && engine?.notDelivered() != nil }

    /// December 2026: a transfer that has run for more than 0.3 s fills the paperclip from the bottom. Not when
    /// Settings shows its bar beside the paperclip.
    var pieceFill: (fraction: Double, direction: String)? {
        guard !Self.progressInBar, let t = shownTransfer(), t.state == "active" else { return nil }
        return (t.fraction, t.direction)
    }

    /// The transfer the bar shows: one running for more than 0.3 s, or one that ended in the last second.
    private func shownTransfer() -> Transfer? {
        guard running, let e = engine else { return nil }
        if let t = e.activeTransfer() { return now() - t.started > 0.3 ? t : nil }
        return e.recentTransfers().filter { t in
            guard let f = t.finished else { return false }
            return now() - f < 1.0 && f - t.started > 0.3
        }.max { ($0.finished ?? 0) < ($1.finished ?? 0) }
    }

    /// The bar beside the paperclip, when Settings has it on: how far, which way, how it ended, and bytes a second.
    var pieceBar: (fraction: Double, direction: String, state: String, rate: Double)? {
        guard Self.progressInBar else { return nil }
        return shownTransfer().map { ($0.fraction, $0.direction, $0.state, $0.state == "active" ? $0.rate() : $0.avgRate()) }
    }

    /// The transfer that opens the hover by itself: running for more than half a second, or one that did and ended
    /// in the last 2.5 s (so its pie is seen to finish).
    private func popUpTransfer() -> Transfer? {
        guard Self.popUpTransfers, running, let e = engine else { return nil }
        if let t = e.activeTransfer() { return now() - t.started > 0.5 ? t : nil }
        return e.recentTransfers().first { t in
            guard let f = t.finished else { return false }
            return now() - f < 2.5 && f - t.started > 0.5
        }
    }

    private var lastLook = ""
    private var lastSize = ""
    private var lastStatus = ""
    private var statusAt = Date.distantPast

    private func tick() {
        noticeTick()
        let pop = popUpTransfer() != nil
        if pop != autoShown { autoShown = pop; autoHover?(pop) }
        let bar = pieceBar
        let size = "\(showsPiece)|\(bar == nil)"        // what changes the piece's width
        // (the clip fills over about 28 pixels: drawn again only when it has moved by one, and this runs 10 times a second)
        let fill = pieceFill.map { "|\(Int($0.fraction * 28))|\($0.direction)" } ?? ""
        let look = size + "|\(pieceState)|\(pieceGlow)|\(pieceLink ?? "")|\(pieceMissed)|"
            + (bar.map { "\(Int($0.fraction * 200))|\($0.direction)|\($0.state)|\(Int($0.rate / 10240))" } ?? "") + fill
        if look != lastLook {
            let layout = size != lastSize
            lastLook = look
            lastSize = size
            if layout { relayout?() } else { redraw?() }
        }
        // the invite code, while one is open
        if let inv = engine?.inviteOpen() {
            note("Invite code\n\(inv.code.prefix(4)) \(inv.code.suffix(4))\n\(Int(inv.until - now())) s left. Type it on the other machine.", key: "invite")
        } else if noteKey == "invite" {
            closeNote()
        }
        // the Settings tab's live lines, about once a second when they change
        if Date().timeIntervalSince(statusAt) > 1 {
            statusAt = Date()
            let s = statusText + "|" + machinesKey
            if s != lastStatus { lastStatus = s; NotificationCenter.default.post(name: .boostBarStateChanged, object: nil) }
        }
    }

    private func changed(layout: Bool) {
        lastLook = ""; lastSize = ""     // the next tick compares afresh
        if layout { relayout?() }
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    // MARK: the hover

    private func setHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        guard hoverOpen else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.hoverFrame?() }
        t.tolerance = 0.005
        RunLoop.main.add(t, forMode: .common)
        hoverTimer = t
    }

    /// The transfer the hover shows: the running one, or one that ended in the last 3 s after more than 0.3 s.
    private func hoverTransfer(_ e: Engine) -> Transfer? {
        if let t = e.activeTransfer() { return t }
        return e.recentTransfers().filter { t in
            guard let f = t.finished else { return false }
            return now() - f < 3 && f - t.started > 0.3
        }.max { ($0.finished ?? 0) < ($1.finished ?? 0) }
    }

    private static let none = HoverContent.Series(label: "", values: [], color: .clear, format: { _ in "" })

    /// The radar of the machines in range and the last transfer; during a transfer, a narrower panel with its pie.
    func hoverContent() -> HoverContent? {
        guard let e = engine, !quiet else {
            var c = HoverContent(title: "ClipBridge", lines: [offText], top: Self.none, bottom: Self.none, timespan: "")
            c.showsChart = false
            return c
        }
        if let t = hoverTransfer(e) {
            let rows = transferStats(t, e)
            let h = max(72, 18 + CGFloat(rows.count) * 17)
            var c = HoverContent(title: transferTitle(t, e), lines: [], top: Self.none, bottom: Self.none, timespan: "")
            c.showsChart = false
            c.width = 320
            c.custom = .init(height: h) { [weak self] r in self?.drawCompact(t, e, rows, in: r) }
            return c
        }
        let rows = idleStats(e)
        // December 2026: why the last copy didn't go across comes first. Read here, the "!" in the bar goes
        // (Engine.notDeliveredSeen); the words stay while this hover is open.
        var missed = e.notDelivered().map { clipNotDeliveredText($0) }
        if hoverOpen {
            if missed != nil { missedHeld = missed; e.notDeliveredSeen() } else { missed = missedHeld }
        }
        let first = missed.map { Self.wrapped($0, width: 368) } ?? []
        // December 2026: an older copy that can be fetched by hand, or for a few seconds what Get answered
        var older: [String] = []
        if let said = olderSaid, now() < said.until { older = [said.text] }
        else if let o = e.olderOffer() { older = [clipOlderText(name: o.name, age: o.age) + " \u{00B7} Get it from the menu"] }
        var c = HoverContent(title: "ClipBridge", lines: first + [subtitle(e)] + older, top: Self.none, bottom: Self.none, timespan: "")
        c.showsChart = false
        let radarH: CGFloat = 190
        c.custom = .init(height: radarH + 10 + CGFloat(rows.count) * 17) { [weak self] r in
            guard let self else { return }
            let box = NSRect(x: r.minX, y: r.minY, width: r.width, height: radarH)
            if let p = self.clip?.shownPreview {        // Dec 28, 2026: a copy that arrived in the last 2 minutes
                self.clip?.wantFirstPicture()
                PreviewDrawing.draw(p, in: box, engine: e)
            } else { self.radar.draw(in: box, engine: e, pairing: false, center: "this Mac") }
            var y = r.minY + radarH + 10
            Self.drawStats(rows, x: r.minX, y: &y, width: r.width)
        }
        return c
    }

    /// A long line as several that fit the hover (its lines are drawn on one row each).
    private static func wrapped(_ s: String, width: CGFloat) -> [String] {
        let at: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)]
        var out: [String] = [], line = ""
        for word in s.split(separator: " ").map({ String($0) }) {
            let next = line.isEmpty ? word : line + " " + word
            if !line.isEmpty && (next as NSString).size(withAttributes: at).width > width {
                out.append(line)
                line = word
            } else { line = next }
        }
        if !line.isEmpty { out.append(line) }
        return out
    }

    private var offText: String {
        if Self.enabled && betaRunning { return "Off while the ClipBridge app is running. Quit it to use ClipBridge here." }
        return Self.enabled ? "Starting…" : "Off. Switch it on in Settings ▸ ClipBridge."
    }

    private func transferTitle(_ t: Transfer, _ e: Engine) -> String {
        let who = t.peers.keys.map { e.nameOf($0) }.sorted().joined(separator: ", ")
        let verb = t.direction == "send" ? (t.state == "active" ? "Sending to" : "Sent to")
            : (t.state == "active" ? "Pasting from" : t.state == "done" ? "Pasted from" : "Paste from")
        return "\(verb) \(who.isEmpty ? "another machine" : who)" + (t.state == "failed" ? ": stopped" : t.state == "cancelled" ? ": cancelled" : "")
    }

    /// What a transfer carries: the paste notice's name for it when it has one.
    private func transferWhat(_ t: Transfer) -> String {
        if let i = notice.info, i.transfer === t { return i.title }
        return describe(kind: t.kind, size: t.size, mime: t.mime, s: t.summary)
    }

    private func subtitle(_ e: Engine) -> String {
        var s: String
        let info = e.linkInfo()
        switch e.status() {
        case "off": s = "No machines yet. Add one in Settings ▸ ClipBridge."
        case "paused": s = "Paused"
        default: s = clipLinkedText(info.map { (name: $0.name, linked: !$0.links.isEmpty) })     // and who is away
        }
        if e.networkOff { s = "Local Network is off: Privacy & Security in System Settings" }
        if let inv = e.inviteOpen() { s += " \u{00B7} code \(inv.code.prefix(4)) \(inv.code.suffix(4))" }
        return s
    }

    private func transferStats(_ t: Transfer, _ e: Engine) -> [(String, String)] {
        let via = Set(t.peers.values.map { $0.path == "bluetooth" ? "Bluetooth" : "network" }).sorted().joined(separator: " + ")
        var out = [("What", transferWhat(t)), ("Size", "\(human(Double(t.doneBytes))) of \(human(Double(t.totalBytes)))")]
        if t.state == "active" {
            out.append(("Speed", "\(human(t.rate()))/s"))
            if let n = t.peers.values.compactMap({ $0.note }).first(where: { $0.hasPrefix("waiting") }) { out.append(("Paused", n)) }
            else { out.append(("Left", t.secondsLeft().map { $0 < 1 ? "almost done" : "\(Int($0.rounded())) s" } ?? "working it out")) }
        } else {
            out.append(("Speed", "avg \(human(t.avgRate()))/s"))
            out.append(("Took", String(format: "%.1f s", max(0.1, (t.finished ?? now()) - t.started))))
        }
        out.append(("Via", via.isEmpty ? "network" : via))
        return out
    }

    private func idleStats(_ e: Engine) -> [(String, String)] {
        guard let lc = e.lastCopy else { return [("Last transfer", "none yet")] }
        let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
        var out = [("Last transfer", "\(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(shortAgo(lc.at))"),
                   ("What", describe(kind: lc.kind, size: lc.size, mime: lc.mime, s: lc.summary))]
        if !lc.note.isEmpty { out.append(("Clipboard", lc.note)) }
        if lc.secs > 0 {
            out.append(("Took", String(format: "%.2f s by %@", lc.secs, lc.paths.map { $0 == "bluetooth" ? "Bluetooth" : "network" }.joined(separator: " + "))))
            out.append(("Speed", "\(human(lc.rate))/s"))
        }
        return out
    }

    private static func drawStats(_ rows: [(String, String)], x: CGFloat, y: inout CGFloat, width: CGFloat) {
        let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
        let va: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                                 .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
        for (l, v) in rows {
            (l as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: la)
            let s = v as NSString
            let w = min(s.size(withAttributes: va).width, width - 60)
            s.draw(with: NSRect(x: x + width - w, y: y, width: w, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: va)
            y += 17
        }
    }

    /// The transfer panel: the pie on the left, the stats beside it.
    private func drawCompact(_ t: Transfer, _ e: Engine, _ rows: [(String, String)], in r: NSRect) {
        let c = NSPoint(x: r.minX + 34, y: r.midY), R: CGFloat = 32
        NSColor.white.withAlphaComponent(0.12).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)).fill()
        let f = CGFloat(max(0, min(1, t.fraction)))
        if f > 0 {
            let p = NSBezierPath()
            p.move(to: c)
            // flipped: start at the top and go clockwise on screen
            p.appendArc(withCenter: c, radius: R, startAngle: -90, endAngle: -90 + 360 * f, clockwise: false)
            p.close()
            (t.state == "failed" || t.state == "cancelled" ? NSColor.systemRed : ClipRadar.blue.withAlphaComponent(0.9)).setFill()
            p.fill()
        }
        let pct = "\(Int((f * 100).rounded()))%" as NSString
        let pa: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        let ps = pct.size(withAttributes: pa)
        pct.draw(at: NSPoint(x: c.x - ps.width / 2, y: c.y - ps.height / 2), withAttributes: pa)
        var y = r.minY + max(0, (r.height - CGFloat(rows.count) * 17) / 2)
        Self.drawStats(rows, x: r.minX + 80, y: &y, width: r.width - 80)
    }

    // MARK: the Settings tab

    /// The live lines at the top of the tab.
    var statusText: String {
        guard let e = engine, !quiet else {
            if Self.enabled && betaRunning { return "Off while the ClipBridge app is running for this login. Quit it, and ClipBridge starts here." }
            if Self.enabled && quiet { return "Starting…" }
            if !Self.enabled && engine != nil { return "Off. It closes its last connections when BoostBar next starts." }
            return ""
        }
        var lines: [String] = []
        let info = e.linkInfo()
        switch e.status() {
        case "off": lines.append("On, no machines yet. Press Pair to add one.")
        case "paused": lines.append("Paused: copies stay on this Mac.")
        default: lines.append("On: \(info.filter { !$0.links.isEmpty }.count) of \(info.count) \(info.count == 1 ? "machine" : "machines") linked.")
        }
        if let lc = e.lastCopy {
            let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
            lines.append("Last transfer: \(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(clipAgo(lc.at)).")
        }
        if e.networkOff { lines.append(LocalNetwork.off) }
        lines.append("Reachable from other networks: \(e.reachText). Bluetooth: \(ble?.note ?? "off").")
        return lines.joined(separator: "\n")
    }

    /// The machines in the group, for the tab: name, how it's linked, and its id.
    var machines: [(id: String, line: String)] {
        guard let e = engine, !quiet else { return [] }
        return e.linkInfo().map { m in
            let how = m.links.isEmpty ? "not linked" : "linked by " + Set(m.links.map { $0.kind == "network" ? "network" : "Bluetooth" }).sorted().joined(separator: " and ")
            return (m.id, "\(m.name): \(how)")
        }
    }
    var machinesKey: String { machines.map { "\($0.id)|\($0.line)" }.joined(separator: ",") + "|\(engine?.group != nil)" }
    var inGroup: Bool { running && engine?.group != nil }

    // MARK: actions

    func removeMember(id: String) {
        guard let e = engine else { return }
        if confirm("Remove \(e.nameOf(id)) from the group?", "It will be refused by every other machine from now on.") {
            spawn { e.removeMember(id) }
        }
    }

    func leaveGroup() {
        guard let e = engine else { return }
        if confirm("Leave the group?", "This Mac stops sharing its clipboard. The other machines keep theirs.") {
            spawn { e.leaveGroup() }
        }
    }

    /// Touch ID or the password, then `then` (skipped when the Mac can ask for neither).
    private func authenticate(_ reason: String, then: @escaping () -> Void) {
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
                if ok { DispatchQueue.main.async(execute: then) }
            }
        } else {
            then()
        }
    }

    private var holdWindow: ClipHoldWindow?
    private var speedWindow: ClipSpeedWindow?

    /// Pair: the pairing screen (hold the same key on both machines), after Touch ID or the password.
    func addMachine() {
        guard let e = engine, running else { return }
        authenticate("pair a machine with ClipBridge") { [weak self] in
            guard let self else { return }
            if let w = self.holdWindow, w.isOpen { w.front(); return }
            let w = ClipHoldWindow(engine: e) { [weak self] in self?.changed(layout: false) }
            w.onShowCode = { [weak self] in self?.showCode() }
            w.onTypeCode = { [weak self] in self?.typeCode() }
            self.holdWindow = w
        }
    }

    /// The code fallback, from the pairing screen: show this Mac's invite code (it already asked for Touch ID).
    private func showCode() {
        guard let e = engine else { return }
        _ = e.startInvite()
        changed(layout: false)
    }

    /// The code fallback: type the code another machine shows.
    private func typeCode() {
        guard let e = engine, let lan else { return }
        let a = NSAlert()
        a.messageText = "Join a group"
        a.informativeText = "On a machine already in the group, press Pair and choose Show a Code, then type its code here."
        let code = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        code.placeholderString = "Invite code"
        let ip = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        ip.placeholderString = "Optional: that machine's IP address"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        box.addSubview(code); box.addSubview(ip)
        a.accessoryView = box
        a.addButton(withTitle: "Join")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = code
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, C.normalizeCode(code.stringValue).count == 8 else { return }
        let c = code.stringValue, addr = ip.stringValue.trimmingCharacters(in: .whitespaces)
        note("Looking for the other machine…", key: "join")
        spawn {
            let onSas: (String, [String: Any]) -> Void = { sas, peer in
                DispatchQueue.main.async {
                    self.note("Joining \(strv(peer["name"]))\n\(sas.prefix(3)) \(sas.suffix(3))\nCheck this number on that machine, then press Approve there.", key: "join")
                }
            }
            var res: String
            if !addr.isEmpty {
                if let p = lan.findInvite(C.inviteKey(c), timeout: 5, address: (addr, Lan.port)) {
                    res = e.joinWithPipe(p, ikey: C.inviteKey(c), onSas: onSas) ? "ok" : "failed"
                } else { res = "not found" }
            } else {
                res = e.join(code: c, onSas: onSas)
            }
            DispatchQueue.main.async {
                self.closeNote()
                self.info(["ok": "Joined.",
                           "failed": "Joining did not complete: it was declined, timed out, or the numbers did not match.",
                           "not found": "No machine with that code was found. If both machines are on the same network, this network may block machines from talking to each other. Try Bluetooth range or a phone hotspot."][res] ?? res)
                self.changed(layout: false)
            }
        }
    }

    func speedTest() {
        guard let e = engine, running else { return }
        if speedWindow == nil { speedWindow = ClipSpeedWindow(engine: e) }
        speedWindow?.show()
    }

    // MARK: small windows

    private var notePanel: NSPanel?
    private var noteLabel: NSTextField?
    private var noteKey = ""

    private func note(_ text: String, key: String) {
        if notePanel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 130), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.title = "ClipBridge"
            p.level = .floating
            p.isReleasedWhenClosed = false
            let l = NSTextField(wrappingLabelWithString: "")
            l.frame = NSRect(x: 16, y: 12, width: 328, height: 106)
            l.alignment = .center
            l.font = .systemFont(ofSize: 15, weight: .medium)
            p.contentView?.addSubview(l)
            p.center()
            // Closed with its close button while it shows the invite code: the code is withdrawn (as on Windows).
            // Without this the next tick found the invitation still open and brought the panel straight back.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.noteKey == "invite" { self.engine?.cancelInvite() }
                self.noteKey = ""
            }
            notePanel = p
            noteLabel = l
        }
        noteKey = key
        if noteLabel?.stringValue != text { noteLabel?.stringValue = text }
        if notePanel?.isVisible == false { notePanel?.orderFrontRegardless() }
    }

    private func closeNote() { noteKey = ""; notePanel?.orderOut(nil) }

    private func info(_ text: String) {
        let a = NSAlert()
        a.messageText = "ClipBridge"
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    private func confirm(_ title: String, _ text: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    // MARK: the log

    private var logWindow: NSWindow?
    private var logText: NSTextView?

    private static func format(_ line: [String: Any]) -> String {
        let keys = ["what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "counter_after_read", "read_ms", "types",
                    "secs", "rate", "to", "note", "content"]
        let t = strv(line["time"])
        return String(t.suffix(12)) + "  " + keys.compactMap { k in line[k].map { "\(k)=\($0)" } }.joined(separator: "  ")
    }

    private func appendLog(_ line: [String: Any]) {
        guard let tv = logText, let st = tv.textStorage else { return }
        st.append(NSAttributedString(string: Self.format(line) + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]))
        tv.scrollToEndOfDocument(nil)
    }

    func showLog() {
        guard let e = engine else { return }
        if logWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "ClipBridge Log"
            w.isReleasedWhenClosed = false
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = w.contentView!.bounds
            scroll.autoresizingMask = [.width, .height]
            w.contentView?.addSubview(scroll)
            logText = scroll.documentView as? NSTextView
            logText?.isEditable = false
            w.center()
            logWindow = w
            e.logSnapshot().suffix(500).forEach { appendLog($0) }
        }
        NSApp.activate(ignoringOtherApps: true)
        logWindow?.makeKeyAndOrderFront(nil)
    }

    func exportLog() {
        guard let e = engine else { return }
        let p = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        p.nameFieldStringValue = "clipbridge-log-\(strv(e.me["name"]).replacingOccurrences(of: " ", with: "_"))-\(f.string(from: Date())).jsonl"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        let text = e.logSnapshot().compactMap { (try? JSONSerialization.data(withJSONObject: $0)).map { String(decoding: $0, as: UTF8.self) } }
            .joined(separator: "\n") + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: the paste notice, under the paperclip

    private let notice = ClipNoticeView()
    private lazy var noticePanel: NSPanel = {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.contentView = notice
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        notice.onClose = { [weak self] in self?.closeNotice(cancel: true) }
        return p
    }()

    private func showNotice(_ info: PasteInfo) {
        guard let e = engine else { return }
        let mode = e.pasteNotice
        if mode == "off" || (mode == "slow" && info.transfer == nil) { return }
        if info.transfer != nil && Self.popUpTransfers { return }     // the hover's pie shows it instead
        notice.info = info
        notice.shownAt = Date()
        notice.endedAt = nil
        noticeTick()
    }

    private func closeNotice(cancel: Bool) {
        if cancel, let t = notice.info?.transfer, t.state == "active" { engine?.cancelTransfer(t.id); return }
        notice.info = nil
        noticePanel.orderOut(nil)
    }

    /// Shows, updates or hides the notice: a quick paste for 1.5 s; a transfer while it runs (with "only transfers over
    /// 1 second", once it has run that long), then 2 s after it is done, or 5 s after it stopped. Hovering keeps it.
    private func noticeTick() {
        guard let info = notice.info, let e = engine else { return }
        let t = info.transfer
        if let t = t, t.state != "active" {
            if notice.endedAt == nil {
                notice.endedAt = Date()
                if e.pasteNotice == "slow" && !noticePanel.isVisible { closeNotice(cancel: false); return }
            }
        } else if t == nil && notice.endedAt == nil {
            notice.endedAt = notice.shownAt
        }
        let hold: TimeInterval = t == nil ? 1.5 : (t?.state == "done" ? 2 : 5)
        if let end = notice.endedAt, Date().timeIntervalSince(end) > hold, !notice.hovering { closeNotice(cancel: false); return }
        if e.pasteNotice == "slow" && t?.state == "active" && Date().timeIntervalSince(notice.shownAt) < 1 { return }
        let size = notice.wantedSize
        var frame = NSRect(origin: .zero, size: size)
        if let a = anchor?() {
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(a) }) ?? NSScreen.main
            var x = a.midX - size.width / 2
            if let s = screen { x = max(s.visibleFrame.minX + 4, min(x, s.visibleFrame.maxX - size.width - 4)) }
            frame.origin = NSPoint(x: x, y: a.minY - size.height - 6)
        } else if let s = NSScreen.main {                // the paperclip is hidden: the right end of the menu bar
            frame.origin = NSPoint(x: s.visibleFrame.maxX - size.width - 8, y: s.visibleFrame.maxY - size.height - 6)
        }
        noticePanel.setFrame(frame, display: true)
        notice.needsDisplay = true
        if !noticePanel.isVisible { noticePanel.orderFrontRegardless() }
    }
}

/// The paste notice: what was pasted, from where, and for files sent when pasted, a live progress bar with a × to stop.
final class ClipNoticeView: NSView {
    var info: PasteInfo?
    var shownAt = Date(), endedAt: Date?
    var hovering = false
    var onClose: (() -> Void)?
    override var isFlipped: Bool { true }
    var closeRect: NSRect { NSRect(x: bounds.width - 24, y: 6, width: 18, height: 18) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        if closeRect.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil)) { onClose?() }
    }

    var wantedSize: NSSize {
        var h: CGFloat = 60
        if info?.detail != nil { h += 17 }
        if info?.transfer != nil { h += 40 }
        return NSSize(width: 340, height: max(h, info?.thumb != nil ? 76 : 0))
    }

    override func draw(_ dirty: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        guard let info = info else { return }
        var x: CGFloat = 12
        if let t = info.thumb {
            t.draw(in: NSRect(x: 10, y: 10, width: 56, height: 56), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x = 76
        }
        let w = bounds.width - x - 30
        func text(_ s: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
            let st = NSMutableParagraphStyle(); st.lineBreakMode = .byTruncatingMiddle
            (s as NSString).draw(in: NSRect(x: x, y: y, width: w, height: 17), withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: st])
        }
        let tr = info.transfer
        let state = tr?.state ?? "done"
        let head = tr == nil ? "Ready to paste from \(info.from)"
            : state == "active" ? "Pasting from \(info.from)" : state == "done" ? "Pasted from \(info.from)" : "Paste stopped"
        text(head, 10, .systemFont(ofSize: 12, weight: .semibold), .labelColor)
        text(info.title, 28, .systemFont(ofSize: 12), .labelColor)
        var y: CGFloat = 46
        if let d = info.detail { text(d, y, .systemFont(ofSize: 11), .secondaryLabelColor); y += 17 }
        let c = closeRect
        NSColor.tertiaryLabelColor.setStroke()
        let xp = NSBezierPath(); xp.lineWidth = 1.5
        xp.move(to: NSPoint(x: c.minX + 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.maxX - 5, y: c.maxY - 5))
        xp.move(to: NSPoint(x: c.maxX - 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.minX + 5, y: c.maxY - 5))
        xp.stroke()
        let frac = tr?.fraction ?? 1
        let bar = NSRect(x: x, y: y + 2, width: bounds.width - x - 12, height: 6)
        NSColor.black.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        (state == "failed" || state == "cancelled" ? NSColor.systemRed : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: max(6, bar.width * CGFloat(frac)), height: bar.height), xRadius: 3, yRadius: 3).fill()
        guard let t = tr else { return }
        var line: String
        if state == "active" {
            line = "\(human(Double(t.doneBytes))) of \(human(Double(t.totalBytes)))  ·  \(human(t.rate()))/s"
            if let left = t.secondsLeft() { line += "  ·  about \(Int(left.rounded())) s left" }
        } else if state == "done" {
            line = String(format: "Done: %@ in %.0f s", human(Double(t.doneBytes)), max(1, (t.finished ?? now()) - t.started))
        } else {
            line = state == "cancelled" ? "Cancelled" : "Stopped"
        }
        text(line, y + 14, .monospacedDigitSystemFont(ofSize: 11, weight: .regular), .secondaryLabelColor)
        if let n = t.peers.values.compactMap({ $0.note }).first, state == "active" { text(n, y + 30, .systemFont(ofSize: 11), .systemOrange) }
    }
}

/// The radar: the machines in range with a phosphor sweep. The distance from the middle is the last ping (1 ms near
/// the middle, 300 ms at the edge) or, for machines not yet paired, the Bluetooth signal strength; the angle is fixed
/// per machine and means nothing. Blue is Bluetooth alone, green the network, grey away. On the pairing screen, machines that
/// could pair (and machines showing a code) are amber and bright, and machines already in the group very dim.
final class ClipRadar {
    static let blue = NSColor(srgbRed: 0.24, green: 0.76, blue: 1, alpha: 1)
    static let green = NSColor(srgbRed: 0.24, green: 0.82, blue: 0.35, alpha: 1)
    // December 2026, the same on every system: green is the network (also with Bluetooth beside it), blue is Bluetooth
    // alone, yellow is a machine that isn't paired. The beam keeps its own light blue.
    static let amber = NSColor(srgbRed: 1, green: 0.86, blue: 0.16, alpha: 1)
    static let turn: CGFloat = 2                    // seconds for one turn of the beam
    private var angle: CGFloat = 0
    private var lastFrame = Date()
    private var lit: [String: Date] = [:]
    private var trail: (radius: CGFloat, image: NSImage)?
    /// December 2026: like a real radar, a dot changes only when the beam passes it. What was painted at the last pass:
    private var shown: [String: Blip] = [:]
    private var ghosts: [String: (r: CGFloat, at: Date)] = [:]      // where a dot was before it moved, fading for one turn
    private var gone: [String: Date] = [:]                          // a machine that left, fading out after the beam passed

    /// How bright the beam's wake is, `phi` radians behind it: a bright edge right behind the beam, then a smooth fade
    /// over about two and a half seconds (300 degrees at one turn in 3 s), easing out to nothing.
    static func trailAlpha(_ phi: CGFloat) -> CGFloat {
        let end: CGFloat = 300 * .pi / 180, fade: CGFloat = 40 * .pi / 180
        guard phi <= end else { return 0 }
        var a = 0.55 * exp(-1.1 * phi / (2 * .pi / 3))
        if phi > end - fade { let t = (end - phi) / fade; a *= t * t * (3 - 2 * t) }
        return min(1, a + 0.3 * exp(-phi / (10 * .pi / 180)))
    }

    /// The whole wake as one picture, the beam pointing right (angle 0), worked out pixel by pixel once per size and
    /// then turned with the beam. Drawn as slices it showed a seam between each pair of slices.
    private func trailImage(radius R: CGFloat) -> NSImage? {
        if let t = trail, t.radius == R { return t.image }
        let scale: CGFloat = 2, n = Int((2 * R * scale).rounded(.up))
        guard n > 0, let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.bindMemory(to: UInt8.self, capacity: n * n * 4) else { return nil }
        let rgb: (CGFloat, CGFloat, CGFloat) = (0.24, 0.76, 1)
        for y in 0..<n {
            for x in 0..<n {
                // row 0 is the top of the picture: y grows downwards, as in the flipped view the radar draws in
                let dx = (CGFloat(x) + 0.5) / scale - R, dy = (CGFloat(y) + 0.5) / scale - R
                let cover = min(1, max(0, (R - hypot(dx, dy)) * scale + 0.5))
                guard cover > 0 else { continue }
                var phi = -atan2(dy, dx)
                if phi < 0 { phi += 2 * .pi }
                // a touch of noise (under one step of 256) keeps the slow fade from showing as bands
                let h = UInt32(truncatingIfNeeded: x &* 73856093 ^ y &* 19349663) &* 2654435761
                let dither = (CGFloat(h >> 24) / 255 - 0.5) / 255
                let a = min(1, max(0, Self.trailAlpha(phi) * cover + dither))
                let i = (y * n + x) * 4
                data[i] = UInt8(rgb.0 * a * 255); data[i + 1] = UInt8(rgb.1 * a * 255); data[i + 2] = UInt8(rgb.2 * a * 255)
                data[i + 3] = UInt8(a * 255)
            }
        }
        guard let cg = ctx.makeImage() else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: 2 * R, height: 2 * R))
        trail = (R, img)
        return img
    }

    /// `ring` (December 2026): linked by Bluetooth alone. Drawn as a ring, the network as a filled dot, so the
    /// difference doesn't rest on colour alone.
    private struct Blip { let key: String, label: String, a: CGFloat, r: CGFloat, color: NSColor, cap: CGFloat, away: Bool, ring: Bool }

    private func blips(_ found: [RadarBlip], pairing: Bool) -> [Blip] {
        found.map { b in
            var h: UInt32 = 2166136261
            for c in b.key.utf8 { h = (h ^ UInt32(c)) &* 16777619 }
            let color = b.kind != "member" ? Self.amber : b.link == "bluetooth" ? Self.blue : Self.green
            return Blip(key: b.key, label: b.label, a: CGFloat(h % 3600) / 3600 * 2 * .pi, r: b.radius, color: color,
                        cap: pairing && b.kind == "member" ? 0.22 : 1, away: b.link == nil,
                        ring: b.kind == "member" && b.link == "bluetooth")
        }
    }

    /// The background, the rings, the beam's wake and the beam itself (the build's snapshots draw this too).
    func drawSweep(in r: NSRect, angle: CGFloat, pairing: Bool = false) {
        let white = NSColor.white
        white.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        let c = NSPoint(x: r.midX, y: r.midY), R = min(r.width, r.height) / 2 - 6
        white.withAlphaComponent(0.13).setStroke()
        // range rings where a machine answers in 1, 10 and 100 ms (Hold.radius(pingMs:)), and the rim
        for k in [0.18, 0.49, 0.80, 1.0] as [CGFloat] {
            let p = NSBezierPath(ovalIn: NSRect(x: c.x - R * k, y: c.y - R * k, width: 2 * R * k, height: 2 * R * k)); p.lineWidth = 1; p.stroke()
        }
        let ticks = NSBezierPath()                       // a mark every 30 degrees round the rim
        for i in 0..<12 {
            let a = CGFloat(i) * .pi / 6
            ticks.move(to: NSPoint(x: c.x + (R - 4) * cos(a), y: c.y + (R - 4) * sin(a)))
            ticks.line(to: NSPoint(x: c.x + R * cos(a), y: c.y + R * sin(a)))
        }
        white.withAlphaComponent(0.3).setStroke()
        ticks.lineWidth = 1; ticks.stroke()
        white.withAlphaComponent(0.13).setStroke()
        if !pairing {
            let ra: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: white.withAlphaComponent(0.32)]
            for (k, name) in [(0.18, "1 ms"), (0.49, "10 ms"), (0.80, "100 ms")] as [(CGFloat, String)] {
                (name as NSString).draw(at: NSPoint(x: c.x + 3, y: c.y - R * k - 10), withAttributes: ra)
            }
        }
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: c.x - R, y: c.y)); cross.line(to: NSPoint(x: c.x + R, y: c.y))
        cross.move(to: NSPoint(x: c.x, y: c.y - R)); cross.line(to: NSPoint(x: c.x, y: c.y + R))
        cross.lineWidth = 1; cross.stroke()
        // phosphor: the beam's wake, one smooth picture turned to follow the beam
        if let img = trailImage(radius: R), let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: c.x, y: c.y)
            ctx.rotate(by: angle)
            img.draw(in: NSRect(x: -R, y: -R, width: 2 * R, height: 2 * R), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            ctx.restoreGState()
        }
        if pairing {          // the pairing screen is for reading the names: the wake is turned down behind them
            NSColor(srgbRed: 32 / 255, green: 32 / 255, blue: 36 / 255, alpha: 0.47).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)).fill()
        }
        let beam = NSBezierPath()
        beam.move(to: c); beam.line(to: NSPoint(x: c.x + R * cos(angle), y: c.y + R * sin(angle)))
        NSColor(srgbRed: 0.59, green: 0.88, blue: 1, alpha: 0.95).setStroke()
        beam.lineWidth = 1.5; beam.stroke()
        white.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)).fill()
    }

    /// December 2026, the pairing screen: a name on a dark tag, so it reads over the sweep: beside the dot, else
    /// under or over it (only under it when `side` is 0), inside the radar and off the other names and dots; if nothing
    /// is free, moved down.
    private func tag(_ text: String, x: CGFloat, y: CGFloat, side: CGFloat, color: NSColor, in r: NSRect, _ tags: inout [NSRect]) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .center
        let at: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: color, .paragraphStyle: para]
        let w = min((text as NSString).size(withAttributes: at).width.rounded(.up) + 16, r.width - 8), h: CGFloat = 21
        func place(_ tx: CGFloat, _ ty: CGFloat) -> NSRect {
            NSRect(x: max(r.minX + 4, min(tx, r.maxX - 4 - w)), y: max(r.minY + 2, min(ty, r.maxY - 2 - h)), width: w, height: h)
        }
        var spots: [NSRect] = []
        if side == 0 {
            spots = [place(x - w / 2, y)]
        } else {
            if x + side + w <= r.maxX - 4 { spots.append(place(x + side, y - h / 2)) }
            if x - side - w >= r.minX + 4 { spots.append(place(x - side - w, y - h / 2)) }
            for sy in [y + 8, y - 8 - h] {
                for sx in [x - w / 2, x - 14, x + 14 - w] { spots.append(place(sx, sy)) }
            }
        }
        var t = spots[0]
        if let free = spots.first(where: { s in !tags.contains { $0.intersects(s) } }) {
            t = free
        } else if side == 0 {
            return                                            // this machine's own name: only where there's room
        } else {
            while let hit = tags.first(where: { $0.intersects(t) && $0.maxY + 2 + h <= r.maxY }) { t.origin.y = hit.maxY + 2 }
        }
        tags.append(t)
        NSColor(srgbRed: 14 / 255, green: 14 / 255, blue: 18 / 255, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: t, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(in: t.insetBy(dx: 4, dy: 2), withAttributes: at)
    }

    /// Draws in a flipped view, stepping the sweep by the time since the last frame (one turn in 2 s).
    func draw(in r: NSRect, engine e: Engine?, pairing: Bool, center label: String, demo: [RadarBlip]? = nil) {
        let t = Date(), since = t.timeIntervalSince(lastFrame)
        let dt = CGFloat(min(0.1, since))
        lastFrame = t
        let a0 = angle
        angle += dt * 2 * .pi / Self.turn
        func passed(_ a: CGFloat) -> Bool {
            let d = (a - a0).truncatingRemainder(dividingBy: 2 * .pi)
            return (d < 0 ? d + 2 * .pi : d) <= angle - a0
        }
        let live = blips(demo ?? e?.radar(pairing: pairing) ?? [], pairing: pairing)
        // (not drawn for a second: it was off screen, and starts from what is true now)
        if since > 1 || demo != nil { shown = [:]; ghosts = [:]; gone = [:]; for b in live { shown[b.key] = b } }
        for b in live where passed(b.a) || shown[b.key] == nil && shown.isEmpty {     // painted as the beam crosses it
            if let old = shown[b.key], abs(old.r - b.r) > 0.02 { ghosts[b.key] = (old.r, t) }
            shown[b.key] = b
            gone[b.key] = nil
            if !b.away { lit[b.key] = t }
        }
        let keys = Set(live.map { $0.key })
        for (k, b) in shown where !keys.contains(k) {
            if let g = gone[k] { if t.timeIntervalSince(g) > Double(Self.turn) { shown[k] = nil; gone[k] = nil; ghosts[k] = nil } }
            else if passed(b.a) { gone[k] = t }         // it left: not painted again, and fades out over one turn
        }
        ghosts = ghosts.filter { t.timeIntervalSince($0.value.at) < Double(Self.turn) }
        let all = shown.values.sorted { $0.key < $1.key }
        if angle > 2 * .pi * 1000 { angle = angle.truncatingRemainder(dividingBy: 2 * .pi) }

        drawSweep(in: r, angle: angle, pairing: pairing)
        let white = NSColor.white
        let c = NSPoint(x: r.midX, y: r.midY), R = min(r.width, r.height) / 2 - 6
        var tags: [NSRect] = []
        if pairing {
            // the dots first: no name covers one
            tags = [NSRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)] + all.map {
                NSRect(x: c.x + R * $0.r * cos($0.a) - 6, y: c.y + R * $0.r * sin($0.a) - 6, width: 12, height: 12)
            }
        } else {
            (label as NSString).draw(at: NSPoint(x: c.x - 18, y: c.y + 6),
                                     withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: white.withAlphaComponent(0.55)])
        }
        for b in all {
            let p = NSPoint(x: c.x + R * b.r * cos(b.a), y: c.y + R * b.r * sin(b.a))
            let age = lit[b.key].map { Date().timeIntervalSince($0) } ?? 99
            // brightest as the beam crosses it, then fading to a quarter until the next pass
            var k = (b.away ? 0.25 : max(0.25, 1 - 0.75 * CGFloat(age) / Self.turn)) * b.cap
            if pairing { k = b.away ? 0.5 : b.cap < 1 ? 0.6 : 1 }        // steady dots
            if let g = gone[b.key] { k *= max(0, 1 - CGFloat(Date().timeIntervalSince(g)) / Self.turn) }
            if let old = ghosts[b.key] {                                  // where it was before: a fading ghost
                let q = NSPoint(x: c.x + R * old.r * cos(b.a), y: c.y + R * old.r * sin(b.a))
                b.color.withAlphaComponent(0.3 * max(0, 1 - CGFloat(Date().timeIntervalSince(old.at)) / Self.turn)).setFill()
                NSBezierPath(ovalIn: NSRect(x: q.x - 3, y: q.y - 3, width: 6, height: 6)).fill()
            }
            if b.ring && !b.away {
                b.color.withAlphaComponent(k).setStroke()
                let o = NSBezierPath(ovalIn: NSRect(x: p.x - 3.6, y: p.y - 3.6, width: 7.2, height: 7.2))
                o.lineWidth = 1.8
                o.stroke()
            } else {
                (b.away ? white : b.color).withAlphaComponent(k).setFill()
                NSBezierPath(ovalIn: NSRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)).fill()
            }
            if !b.away && age < 0.4 && b.cap == 1 {                       // a ring flares as the beam passes
                let g = 4.5 + CGFloat(age) * 22
                b.color.withAlphaComponent(0.5 * (1 - CGFloat(age) / 0.4)).setStroke()
                NSBezierPath(ovalIn: NSRect(x: p.x - g, y: p.y - g, width: 2 * g, height: 2 * g)).stroke()
            }
            if pairing {
                tag(b.away ? "\(b.label): away" : b.label, x: p.x, y: p.y, side: 10,
                    color: b.cap == 1 ? Self.amber : b.away ? NSColor(white: 0.75, alpha: 1) : white, in: r, &tags)
                continue
            }
            let text = (b.away ? "\(b.label): away" : b.label) as NSString
            let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                     .foregroundColor: white.withAlphaComponent((b.away ? 0.4 : 0.45 + 0.5 * k) * (b.cap < 1 ? 0.6 : 1))]
            let lw = text.size(withAttributes: la).width
            let lx = p.x + 8 + lw > r.maxX - 4 ? p.x - 8 - lw : p.x + 8
            text.draw(at: NSPoint(x: lx, y: p.y - 7), withAttributes: la)
        }
        if pairing { tag(label, x: c.x, y: c.y + 8, side: 0, color: white, in: r, &tags) }
    }
}

/// For the build's snapshots: the radar's sweep with no machines, the beam at a fixed angle.
final class ClipRadarSweepSnapshot: NSView {
    override var isFlipped: Bool { true }
    private let radar = ClipRadar()
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.125, alpha: 1).setFill()       // the hover panel's dark background
        bounds.fill()
        radar.drawSweep(in: bounds, angle: -0.9)
    }
}

/// The radar as a view of its own (the pairing screen's), redrawn 30 times a second while it is on screen.
final class ClipRadarView: NSView {
    weak var engine: Engine?
    var pairing = false
    var demo: [RadarBlip]?                          // made-up machines, for the build's snapshots
    private let radar = ClipRadar()
    private var timer: Timer?
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func draw(_ dirty: NSRect) {
        guard engine != nil || demo != nil else { return }
        radar.draw(in: bounds, engine: engine, pairing: pairing, center: "this Mac", demo: demo)
    }
}

/// Pair: the pairing screen. Open it on both machines, hold the same number key on both for a second or two, let go
/// together, and check that both show the same number. It reads keys only while it is in front, so it needs no keyboard permission.
/// Below the radar, the code fallback for machines that aren't side by side.
final class ClipHoldWindow: NSObject, NSWindowDelegate {
    private let engine: Engine?          // nil: the build's snapshot, with made-up machines
    private let changed: () -> Void
    private let win: NSWindow
    private let ready = NSTextField(wrappingLabelWithString: "")
    private let code = NSTextField(labelWithString: "")
    private let result = NSTextField(wrappingLabelWithString: "")
    /// One-key pairing: the 6-digit number and this person's yes or no, shown only while it is asked.
    private let number = NSTextField(labelWithString: "")
    private var asking = NSStackView()
    private let yes = NSButton()
    /// December 2026: with one machine ready, Pair goes straight to the number (PROTOCOL.md section 6b).
    private let pair = NSButton()
    private var respond: ((Bool) -> Void)?
    @objc private func pairOne() {
        guard let engine else { return }
        pair.isHidden = true
        result.stringValue = "Pairing…"
        engine.holdPairOne(ask: asker(), done: finisher())
    }
    @objc private func numberYes() { answer(true) }
    @objc private func numberNo() { answer(false) }
    private let tracker = Hold.Tracker()
    /// The numeric keypad's digits (kVK_ANSI_Keypad0 to 9): they don't count, so the window says so.
    private static let keypad: Set<UInt16> = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]
    private let radar = ClipRadarView()
    private var monitor: Any?
    private var timer: Timer?
    private(set) var isOpen = true

    var onShowCode: (() -> Void)?, onTypeCode: (() -> Void)?
    @objc private func showCode() { onShowCode?() }
    @objc private func typeCode() { onTypeCode?() }

    init(engine: Engine?, changed: @escaping () -> Void) {
        self.engine = engine
        self.changed = changed
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 540), styleMask: [.titled, .closable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "Pair"
        win.isReleasedWhenClosed = false
        win.delegate = self
        let head = NSTextField(wrappingLabelWithString: "Open Pair on both machines and put them side by side.")
        head.font = .boldSystemFont(ofSize: 16)
        // December 2026: one line and the radar; the number keys are drawn on the phone only.
        let steps = NSTextField(wrappingLabelWithString: "With one other machine ready, press Pair on either one. With several, press the same number key on both at the same moment, hold a second or two, and let go of both together. Then check that both show the same number.")
        steps.font = .systemFont(ofSize: 14)
        ready.font = .systemFont(ofSize: 14, weight: .medium)
        code.font = .systemFont(ofSize: 20, weight: .semibold)
        code.isHidden = true
        result.font = .boldSystemFont(ofSize: 14)
        number.font = .monospacedDigitSystemFont(ofSize: 32, weight: .bold)
        number.isHidden = true
        yes.title = "They Match"; yes.bezelStyle = .rounded; yes.target = self; yes.action = #selector(numberYes)
        let no = NSButton(title: "They Don't", target: self, action: #selector(numberNo))
        pair.title = "Pair"; pair.bezelStyle = .rounded; pair.target = self; pair.action = #selector(pairOne)
        pair.isHidden = true
        for b in [yes, no, pair] { b.refusesFirstResponder = true } // a key still held must not press one
        asking = NSStackView(views: [yes, no])
        asking.isHidden = true
        let other = NSTextField(labelWithString: "Not side by side? Use a code instead:")
        other.font = .systemFont(ofSize: 14)
        let show = NSButton(title: "Show a Code", target: self, action: #selector(showCode))
        let type = NSButton(title: "Type a Code…", target: self, action: #selector(typeCode))
        let codes = NSStackView(views: [show, type])
        radar.engine = engine
        radar.pairing = true
        radar.translatesAutoresizingMaskIntoConstraints = false
        let radarBox = NSView()
        radarBox.wantsLayer = true
        radarBox.layer?.backgroundColor = NSColor(srgbRed: 32 / 255, green: 32 / 255, blue: 36 / 255, alpha: 1).cgColor
        radarBox.layer?.cornerRadius = 8
        radarBox.translatesAutoresizingMaskIntoConstraints = false
        radarBox.addSubview(radar)
        NSLayoutConstraint.activate([radarBox.widthAnchor.constraint(equalToConstant: 460), radarBox.heightAnchor.constraint(equalToConstant: 250),
                                     radar.leadingAnchor.constraint(equalTo: radarBox.leadingAnchor, constant: 8),
                                     radar.trailingAnchor.constraint(equalTo: radarBox.trailingAnchor, constant: -8),
                                     radar.topAnchor.constraint(equalTo: radarBox.topAnchor, constant: 8),
                                     radar.bottomAnchor.constraint(equalTo: radarBox.bottomAnchor, constant: -8)])
        let stack = NSStackView(views: [head, steps, radarBox, ready, pair, code, result, number, asking, other, codes])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: v.leadingAnchor), stack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: v.topAnchor), stack.bottomAnchor.constraint(equalTo: v.bottomAnchor),
                                     head.widthAnchor.constraint(equalToConstant: 460), steps.widthAnchor.constraint(equalToConstant: 460), result.widthAnchor.constraint(equalToConstant: 460),
                                     ready.widthAnchor.constraint(equalToConstant: 460)])
        win.contentView = v
        guard let engine else {
            radar.demo = [RadarBlip(key: "a", label: "ready to pair", radius: 0.5, kind: "ready", link: "network"),
                          RadarBlip(key: "pc", label: "SHOP-PC", radius: 0.62, kind: "member", link: "network"),
                          RadarBlip(key: "moto", label: "moto g stylus 5G - 2024", radius: 0.94, kind: "member", link: nil)]
            ready.stringValue = "1 other machine is ready."
            code.stringValue = "Your code: 4821 7730   (118 s left)"
            code.isHidden = false
            showNumber("482913", from: "SHOP-PC") { _ in }
            return
        }
        engine.openHold()
        engine.holdListen(ask: asker(), done: finisher())   // December 2026: Pair pressed on the other machine
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            guard let self, ev.window === self.win else { return ev }
            let code = Hold.scan(mac: ev.keyCode)
            if ev.type == .keyDown {
                if Self.keypad.contains(ev.keyCode) { self.result.stringValue = "Use the number keys on the top row, not the keypad." }
                self.tracker.keyDown(code, ev.timestamp)
            } else if let got = self.tracker.keyUp(code, ev.timestamp) { self.release(got.0, got.1) }
            return nil                                       // swallowed: no beep
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        win.center()
        front()
    }

    /// The window's contents as a PNG (`--snapshot-settings`, a layout check in CI).
    static func snapshot(to dir: String) {
        let w = ClipHoldWindow(engine: nil) {}
        guard let v = w.win.contentView else { return }
        for (name, look) in [("pair_light", NSAppearance.Name.aqua), ("pair_dark", .darkAqua)] {
            w.win.appearance = NSAppearance(named: look)
            w.win.setContentSize(v.fittingSize)
            w.win.backgroundColor = .windowBackgroundColor
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.windowBackgroundColor.setFill()
                v.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            print("pairing snapshot", name, Int(v.bounds.width), "x", Int(v.bounds.height))
        }
    }

    func front() {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func tick() {
        guard let engine else { return }
        if engine.holdIdle { win.close(); return }          // left open with nothing pressed
        let n = engine.holdReady().count
        let one = engine.holdOne() != nil
        var t = n == 0 ? "Waiting for the other machine to open its pairing screen…"
            : one ? "1 other machine is ready. Press Pair, here or there."
            : n == 1 ? "1 other machine is ready." : "\(n) other machines are ready. Only the one you press together with counts."
        let hide = !one || respond != nil
        if pair.isHidden != hide { pair.isHidden = hide }
        if let inv = engine.inviteOpen() {
            t = "Type this code on the other machine."
            code.stringValue = "Your code: \(inv.code.prefix(4)) \(inv.code.suffix(4))   (\(Int(inv.until - now())) s left)"
            code.isHidden = false
        } else { code.isHidden = true }
        if ready.stringValue != t { ready.stringValue = t }
    }

    private func release(_ keys: [Int], _ ms: Int) {
        result.stringValue = "Pairing…"
        engine?.holdRelease(keys: keys, ms: ms, ask: asker(), done: finisher())
    }

    /// Shows the number, for a key release and for Pair alike (the engine calls from another thread).
    private func asker() -> Engine.AskNumber {
        return { [weak self] peer, sas, respond in
            DispatchQueue.main.async {
                guard let self, self.isOpen else { return respond(false) }
                self.pair.isHidden = true
                self.showNumber(sas, from: strv(peer["name"]), respond)
            }
        }
    }

    /// How a try ended, for a key release and for Pair alike.
    private func finisher() -> (String, String) -> Void {
        return { [weak self] r, note in
            DispatchQueue.main.async {
                guard let self else { return }
                self.respond = nil
                self.number.isHidden = true
                self.asking.isHidden = true
                self.result.stringValue = r == "paired" ? "Paired with \(note)." : note
                self.changed()
                if r == "paired" || r == "closed" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (r == "paired" ? 1.5 : 2.5)) { self.win.close() }
                }
            }
        }
    }

    /// Both people compare the number, and neither machine pairs before its own person says yes.
    private func showNumber(_ sas: String, from name: String, _ respond: @escaping (Bool) -> Void) {
        self.respond = respond
        let note = engineNote
        result.stringValue = "\(name.isEmpty ? "The other machine" : name) must show this same number now. If it doesn't, press They Don't." + (note.isEmpty ? "" : " " + note)
        yes.isEnabled = false                       // not pressed by habit
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.yes.isEnabled = true }
        number.stringValue = "\(sas.prefix(3)) \(sas.suffix(3))"
        number.isHidden = false
        asking.isHidden = false
    }

    private var engineNote: String { engine?.holdNote() ?? "" }

    private func answer(_ yes: Bool) {
        guard let r = respond else { return }
        respond = nil
        asking.isHidden = true
        result.stringValue = yes ? "Waiting for the other machine to confirm…" : "Not paired."
        r(yes)
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        answer(false)
        timer?.invalidate()
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        engine?.closeHold()
        changed()
    }
}

/// The speed test: choose a machine, test the network or Bluetooth link, watch it run.
final class ClipSpeedWindow: NSObject {
    let engine: Engine
    private let win: NSWindow
    private let who = NSPopUpButton()
    private let net = NSButton(title: "Test Network (10 MB)", target: nil, action: nil)
    private let ble = NSButton(title: "Test Bluetooth (256 KB)", target: nil, action: nil)
    private let both = NSButton(title: "Test Both Roles", target: nil, action: nil)
    private let role = NSPopUpButton()
    private let roleKeys = ["auto", "me", "other"]
    private let halt = NSButton(title: "Stop", target: nil, action: nil)
    private let links = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let live = NSTextField(labelWithString: " ")
    private let bar = NSProgressIndicator()
    private let results = NSTextView()
    private var running = false
    private var stop = false
    private var ids: [String] = []

    init(engine: Engine) {
        self.engine = engine
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380), styleMask: [.titled, .closable, .resizable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "ClipBridge Speed Test"
        win.isReleasedWhenClosed = false
        for (b, sel) in [(net, #selector(testNet)), (ble, #selector(testBle)), (both, #selector(testBoth)), (halt, #selector(doStop))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded
        }
        who.target = self; who.action = #selector(refresh)
        both.toolTip = "Bluetooth test with the current side connecting, then with the other side connecting"
        role.addItems(withTitles: ["Automatic", "This Mac connects", "The other machine connects"])
        role.selectItem(at: roleKeys.firstIndex(of: engine.bleRoleSetting) ?? 0)
        role.target = self; role.action = #selector(setRole)
        live.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar
        results.isEditable = false
        results.font = .systemFont(ofSize: 12)
        let scroll = NSScrollView()
        scroll.documentView = results
        scroll.hasVerticalScroller = true
        results.autoresizingMask = [.width]
        let buttons = NSStackView(views: [net, ble, both, halt])
        let top = NSStackView(views: [NSTextField(labelWithString: "Machine"), who])
        let roleRow = NSStackView(views: [NSTextField(labelWithString: "Bluetooth role (testing)"), role])
        let stack = NSStackView(views: [top, buttons, roleRow, links, status, bar, live, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        win.contentView = NSView()
        win.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: win.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: win.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: win.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: win.contentView!.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            who.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.win.isVisible, !self.running else { return }
            self.refresh()
        }
    }

    func show() {
        who.removeAllItems()
        ids = engine.members().map { strv($0["id"]) }
        for m in engine.members() { who.addItem(withTitle: strv(m["name"])) }
        refresh()
        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private var mid: String? { who.indexOfSelectedItem >= 0 && who.indexOfSelectedItem < ids.count ? ids[who.indexOfSelectedItem] : nil }

    @objc private func refresh() {
        guard let m = mid else {
            links.stringValue = "No other machine in the group yet."
            net.isEnabled = false; ble.isEnabled = false; both.isEnabled = false; halt.isEnabled = false
            return
        }
        let n = engine.hasSession(m, kind: "network"), b = engine.hasSession(m, kind: "bluetooth")
        links.stringValue = "Network: \(n ? "connected" : "not connected")     Bluetooth: \(b ? "connected" : "not connected")     Copies go by: \((engine.route(m) ?? "nothing").capitalized)"
        net.isEnabled = n && !running
        ble.isEnabled = b && !running
        both.isEnabled = b && !running
        halt.isEnabled = running
    }

    @objc private func setRole() {
        let v = roleKeys[max(0, role.indexOfSelectedItem)]
        let e = engine
        spawn { e.setBleRoleSetting(v) }
    }

    @objc private func testBoth() {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m)
        spawn {
            let out = self.engine.speedTestBothRoles(m, progress: { phase, done, total, rate, _, note in
                DispatchQueue.main.async {
                    self.status.stringValue = "Bluetooth: \(phase) \(done / 1024) of \(total / 1024) KB" + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = clipRate(rate)
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var lines = ["\(f.string(from: Date()))  Bluetooth, both roles:"]
            for o in out {
                if let r = o.result, let p = r.pingMs {
                    lines.append("    \(o.who): ping \(Int(p)) ms, to \(name) \(clipRate(r.up)), from \(name) \(clipRate(r.down))")
                } else {
                    lines.append("    \(o.who): " + (self.engine.lastSpeedNote ?? "not tested"))
                }
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: lines.joined(separator: "\n") + "\n",
                    attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }

    @objc private func testNet() { start("network") }
    @objc private func testBle() { start("bluetooth") }
    @objc private func doStop() { stop = true }

    private func start(_ kind: String) {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m), title = kind == "network" ? "Network" : "Bluetooth"
        let words = ["ping": "Round trip", "up": "Sending", "down": "Receiving"]
        spawn {
            let r = self.engine.speedTest(m, kind: kind, progress: { phase, done, total, rate, el, note in
                DispatchQueue.main.async {
                    if phase == "ping" {
                        self.status.stringValue = "\(title) to \(name): \(note)"
                        self.bar.doubleValue = 0
                        return
                    }
                    self.status.stringValue = String(format: "%@ to %@: %@ %.2f of %.2f MB, %.1f s", title, name, words[phase] ?? phase,
                                                     Double(done) / 1_048_576, Double(total) / 1_048_576, el) + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = "\(words[phase] ?? phase) \(clipRate(rate))"
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var line = "\(f.string(from: Date()))  \(title) to \(name): "
            if let r = r {
                let sz = { (n: Int) in n >= 1_048_576 ? "\(n / 1_048_576) MB" : "\(n / 1024) KB" }
                line += r.pingMs.map { String(format: "ping %.0f ms, ", $0) } ?? "ping failed, "
                line += "sending \(clipRate(r.up)) (\(sz(r.upSize))), receiving \(clipRate(r.down)) (\(sz(r.downSize)))"
                if r.fallback { line += ". Slow link: tested with the smaller size." }
                if kind == "bluetooth", let up = r.up, up > 0 { line += String(format: " A 4 MB copy would take about %.0f s.", 4 * 1_048_576 / up) }
            } else {
                line += self.engine.lastSpeedNote ?? "not connected by \(kind)."
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: line + "\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }
}

#endif
